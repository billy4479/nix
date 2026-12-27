"""Priority single-active-worker job queue with suspend/resume and TTL storage."""

from __future__ import annotations

import logging
import shutil
import threading
import time
import uuid
from collections import deque
from collections.abc import Callable
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any

log = logging.getLogger("speech.jobs")

TERMINAL_STATES = ("completed", "failed", "cancelled")
PRIORITY_HIGH = "high"
PRIORITY_LOW = "low"
VALID_PRIORITIES = (PRIORITY_HIGH, PRIORITY_LOW)


class JobCancelledError(Exception):
    """Raised when a job is cancelled while running."""


@dataclass
class JobResult:
    content_type: str
    filename: str
    output_path: Path | None = None
    text: str | None = None
    json_data: dict[str, Any] | None = None


@dataclass
class Job:
    id: str
    kind: str  # "stt" or "tts"
    params: dict[str, Any]
    job_dir: Path
    priority: str = PRIORITY_LOW
    status: str = "queued"
    created_at: float = field(default_factory=time.time)
    started_at: float | None = None
    finished_at: float | None = None
    error: str | None = None
    result: JobResult | None = None
    done_event: threading.Event = field(default_factory=threading.Event, repr=False)
    cancel_event: threading.Event = field(default_factory=threading.Event, repr=False)
    _hook_lock: threading.Lock = field(default_factory=threading.Lock, repr=False)
    _resume_cond: threading.Condition = field(init=False, repr=False)
    _suspended: bool = field(default=False, repr=False)
    _cancel_hook: Callable[[], None] | None = field(default=None, repr=False)
    _suspend_hook: Callable[[], None] | None = field(default=None, repr=False)
    _resume_hook: Callable[[], None] | None = field(default=None, repr=False)

    def __post_init__(self) -> None:
        self._resume_cond = threading.Condition(self._hook_lock)

    def set_process_hooks(
        self,
        *,
        cancel: Callable[[], None] | None = None,
        suspend: Callable[[], None] | None = None,
        resume: Callable[[], None] | None = None,
    ) -> None:
        with self._hook_lock:
            self._cancel_hook = cancel
            self._suspend_hook = suspend
            self._resume_hook = resume
            if cancel is not None and self.cancel_event.is_set():
                try:
                    cancel()
                except Exception:
                    pass
            elif suspend is not None and self._suspended:
                try:
                    suspend()
                except Exception:
                    pass

    def set_cancel_hook(self, hook: Callable[[], None] | None) -> None:
        self.set_process_hooks(cancel=hook)

    def request_suspend(self) -> None:
        with self._hook_lock:
            if self._suspended or self.cancel_event.is_set():
                return
            self._suspended = True
            hook = self._suspend_hook
            if hook is not None:
                try:
                    hook()
                except Exception:
                    pass

    def request_resume(self) -> None:
        with self._hook_lock:
            if not self._suspended:
                return
            self._suspended = False
            hook = self._resume_hook
            if hook is not None:
                try:
                    hook()
                except Exception:
                    pass
            self._resume_cond.notify_all()

    def request_cancel(self) -> None:
        with self._hook_lock:
            self.cancel_event.set()
            self._suspended = False
            hook = self._cancel_hook
            if hook is not None:
                try:
                    hook()
                except Exception:
                    pass
            self._resume_cond.notify_all()

    def wait_if_suspended(self) -> None:
        with self._hook_lock:
            while self._suspended and not self.cancel_event.is_set():
                self._resume_cond.wait()
        if self.cancel_event.is_set():
            raise JobCancelledError("cancelled")


Runner = Callable[[Job], JobResult]


class JobManager:
    """Two-tier priority queue shared by API (low) and CLI (high) jobs.

    Only one job actively uses CPU at a time. When a high-priority job arrives
    while a low-priority job is running, the low-priority job is suspended and
    resumed once all queued high-priority jobs finish.
    """

    def __init__(
        self,
        work_dir: Path,
        runner: Runner,
        *,
        ttl_seconds: int = 3600,
        max_jobs: int = 64,
        max_store_bytes: int = 300 * 1024 * 1024,
        cleanup_interval: float = 30.0,
    ) -> None:
        self.work_dir = work_dir
        self.work_dir.mkdir(parents=True, exist_ok=True)
        self._runner = runner
        self._ttl_seconds = ttl_seconds
        self._max_jobs = max_jobs
        self._max_store_bytes = max_store_bytes
        self._cleanup_interval = cleanup_interval

        self._lock = threading.Lock()
        self._cond = threading.Condition(self._lock)
        self._jobs: dict[str, Job] = {}
        self._high_queue: deque[str] = deque()
        self._low_queue: deque[str] = deque()
        self._running_high_id: str | None = None
        self._running_low_id: str | None = None
        self._stop = threading.Event()
        self._high_worker_thread = threading.Thread(
            target=self._high_worker_loop, name="speech-worker-high", daemon=True
        )
        self._low_worker_thread = threading.Thread(
            target=self._low_worker_loop, name="speech-worker-low", daemon=True
        )
        self._cleanup_thread = threading.Thread(
            target=self._cleanup_loop, name="speech-cleanup", daemon=True
        )

    def start(self) -> None:
        self._high_worker_thread.start()
        self._low_worker_thread.start()
        self._cleanup_thread.start()

    def stop(self) -> None:
        with self._cond:
            self._stop.set()
            for jid in (self._running_high_id, self._running_low_id):
                if jid is not None:
                    job = self._jobs.get(jid)
                    if job is not None:
                        job.request_cancel()
            self._cond.notify_all()
        self._high_worker_thread.join(timeout=5)
        self._low_worker_thread.join(timeout=5)
        self._cleanup_thread.join(timeout=2)

    def create_job_dir(self) -> tuple[str, Path]:
        job_id = uuid.uuid4().hex[:12]
        job_dir = self.work_dir / job_id
        job_dir.mkdir(parents=True, exist_ok=True)
        return job_id, job_dir

    def submit(
        self,
        job_id: str,
        kind: str,
        params: dict[str, Any],
        job_dir: Path,
        *,
        priority: str = PRIORITY_LOW,
    ) -> Job:
        if priority not in VALID_PRIORITIES:
            raise ValueError(f"unsupported priority {priority!r}")
        job = Job(
            id=job_id,
            kind=kind,
            params=params,
            job_dir=job_dir,
            priority=priority,
        )
        with self._cond:
            self._jobs[job_id] = job
            if priority == PRIORITY_HIGH:
                self._high_queue.append(job_id)
                self._suspend_running_low_locked()
            else:
                self._low_queue.append(job_id)
            self._cond.notify_all()
        self.cleanup()
        return job

    def get(self, job_id: str) -> Job | None:
        with self._lock:
            return self._jobs.get(job_id)

    def list_jobs(self) -> list[dict[str, Any]]:
        with self._lock:
            jobs = sorted(self._jobs.values(), key=lambda j: j.created_at, reverse=True)
            return [self._serialize_locked(j) for j in jobs]

    def serialize(self, job: Job) -> dict[str, Any]:
        with self._lock:
            return self._serialize_locked(job)

    def stats(self) -> dict[str, Any]:
        with self._lock:
            low_job = (
                self._jobs.get(self._running_low_id) if self._running_low_id else None
            )
            suspended = (
                1 if low_job is not None and low_job.status == "suspended" else 0
            )
            running = (1 if self._running_high_id is not None else 0) + (
                1 if low_job is not None and low_job.status == "running" else 0
            )
            return {
                "queued": len(self._high_queue) + len(self._low_queue),
                "queued_high": len(self._high_queue),
                "queued_low": len(self._low_queue),
                "running": running,
                "suspended": suspended,
                "total_stored": len(self._jobs),
            }

    def cancel(self, job_id: str) -> Job | None:
        with self._cond:
            job = self._jobs.get(job_id)
            if job is None:
                return None
            if job.status in TERMINAL_STATES:
                return job
            if job.status == "queued":
                job.status = "cancelled"
                job.finished_at = time.time()
                job.error = "cancelled"
                if job_id in self._high_queue:
                    self._high_queue.remove(job_id)
                if job_id in self._low_queue:
                    self._low_queue.remove(job_id)
                job.cancel_event.set()
                job.done_event.set()
                self._maybe_resume_low_locked()
                self._cond.notify_all()
                return job
            # Job is currently running or suspended: signal cancellation.
            job.request_cancel()
            self._cond.notify_all()
            return job

    def _suspend_running_low_locked(self) -> None:
        if self._running_low_id is None:
            return
        low_job = self._jobs.get(self._running_low_id)
        if low_job is not None and low_job.status == "running":
            low_job.status = "suspended"
            low_job.request_suspend()
            log.info("suspended low-priority job %s for high-priority work", low_job.id)

    def _maybe_resume_low_locked(self) -> None:
        if self._high_queue or self._running_high_id is not None:
            return
        if self._running_low_id is None:
            return
        low_job = self._jobs.get(self._running_low_id)
        if low_job is not None and low_job.status == "suspended":
            low_job.status = "running"
            low_job.request_resume()
            log.info("resumed low-priority job %s", low_job.id)

    def _serialize_locked(self, job: Job) -> dict[str, Any]:
        pos: int | None = None
        if job.status == "queued":
            if job.priority == PRIORITY_HIGH:
                try:
                    pos = list(self._high_queue).index(job.id) + 1
                except ValueError:
                    pos = None
            else:
                try:
                    low_idx = list(self._low_queue).index(job.id)
                    low_running = (
                        self._jobs.get(self._running_low_id)
                        if self._running_low_id
                        else None
                    )
                    suspended_offset = (
                        1
                        if low_running is not None and low_running.status == "suspended"
                        else 0
                    )
                    pos = len(self._high_queue) + suspended_offset + low_idx + 1
                except ValueError:
                    pos = None
        elif job.status == "running":
            pos = 0
        return {
            "id": job.id,
            "kind": job.kind,
            "priority": job.priority,
            "status": job.status,
            "queue_position": pos,
            "created_at": round(job.created_at, 3),
            "started_at": round(job.started_at, 3) if job.started_at else None,
            "finished_at": round(job.finished_at, 3) if job.finished_at else None,
            "error": job.error,
            "params": {k: v for k, v in job.params.items() if k != "input_path"},
        }

    def _high_worker_loop(self) -> None:
        while True:
            with self._cond:
                while not self._high_queue and not self._stop.is_set():
                    self._cond.wait()
                if self._stop.is_set():
                    return
                job_id = self._high_queue.popleft()
                job = self._jobs.get(job_id)
                if job is None or job.status != "queued" or job.cancel_event.is_set():
                    self._maybe_resume_low_locked()
                    self._cond.notify_all()
                    continue
                self._suspend_running_low_locked()
                job.status = "running"
                job.started_at = time.time()
                self._running_high_id = job_id

            self._execute_job(job, is_high=True)

    def _low_worker_loop(self) -> None:
        while True:
            with self._cond:
                while (
                    not self._low_queue
                    or self._high_queue
                    or self._running_high_id is not None
                ) and not self._stop.is_set():
                    self._cond.wait()
                if self._stop.is_set():
                    return
                job_id = self._low_queue.popleft()
                job = self._jobs.get(job_id)
                if job is None or job.status != "queued" or job.cancel_event.is_set():
                    continue
                job.status = "running"
                job.started_at = time.time()
                self._running_low_id = job_id

            self._execute_job(job, is_high=False)

    def _execute_job(self, job: Job, *, is_high: bool) -> None:
        try:
            result = self._runner(job)
            with self._cond:
                if job.cancel_event.is_set():
                    job.status = "cancelled"
                    job.error = "cancelled"
                else:
                    job.result = result
                    job.status = "completed"
        except JobCancelledError:
            with self._cond:
                job.status = "cancelled"
                job.error = "cancelled"
        except Exception as exc:
            log.exception("job %s (%s) failed", job.id, job.kind)
            with self._cond:
                if job.cancel_event.is_set():
                    job.status = "cancelled"
                    job.error = "cancelled"
                else:
                    job.status = "failed"
                    job.error = str(exc)
        finally:
            job.set_process_hooks(cancel=None, suspend=None, resume=None)
            with self._cond:
                job.finished_at = time.time()
                if is_high:
                    self._running_high_id = None
                    self._maybe_resume_low_locked()
                else:
                    self._running_low_id = None
                self._cond.notify_all()
            job.done_event.set()
            self.cleanup()

    def _cleanup_loop(self) -> None:
        while not self._stop.wait(self._cleanup_interval):
            try:
                self.cleanup()
            except Exception:
                log.exception("cleanup error")

    def cleanup(self) -> None:
        now = time.time()
        to_remove: list[Path] = []
        with self._lock:
            # 1. Remove expired terminal jobs.
            for jid, job in list(self._jobs.items()):
                if job.status in TERMINAL_STATES and job.finished_at is not None:
                    if now - job.finished_at > self._ttl_seconds:
                        del self._jobs[jid]
                        to_remove.append(job.job_dir)

            # 2. Enforce max_jobs cap by evicting oldest terminal jobs.
            if len(self._jobs) > self._max_jobs:
                terminal = sorted(
                    (j for j in self._jobs.values() if j.status in TERMINAL_STATES),
                    key=lambda j: j.finished_at or j.created_at,
                )
                for job in terminal:
                    if len(self._jobs) <= self._max_jobs:
                        break
                    del self._jobs[job.id]
                    to_remove.append(job.job_dir)

            # 3. Enforce max_store_bytes cap across terminal jobs.
            if self._max_store_bytes > 0:
                total_bytes = sum(_dir_size(j.job_dir) for j in self._jobs.values())
                if total_bytes > self._max_store_bytes:
                    terminal = sorted(
                        (j for j in self._jobs.values() if j.status in TERMINAL_STATES),
                        key=lambda j: j.finished_at or j.created_at,
                    )
                    for job in terminal:
                        if total_bytes <= self._max_store_bytes:
                            break
                        sz = _dir_size(job.job_dir)
                        del self._jobs[job.id]
                        to_remove.append(job.job_dir)
                        total_bytes -= sz

        for path in to_remove:
            shutil.rmtree(path, ignore_errors=True)


def _dir_size(path: Path) -> int:
    total = 0
    if not path.exists():
        return 0
    for entry in path.rglob("*"):
        if entry.is_file():
            try:
                total += entry.stat().st_size
            except OSError:
                pass
    return total
