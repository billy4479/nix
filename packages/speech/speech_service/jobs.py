"""Single-worker FIFO job queue with ephemeral TTL-bounded storage."""

from __future__ import annotations

import logging
import queue
import shutil
import threading
import time
import uuid
from collections.abc import Callable
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any

log = logging.getLogger("speech.jobs")

TERMINAL_STATES = ("completed", "failed", "cancelled")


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
    status: str = "queued"
    created_at: float = field(default_factory=time.time)
    started_at: float | None = None
    finished_at: float | None = None
    error: str | None = None
    result: JobResult | None = None
    done_event: threading.Event = field(default_factory=threading.Event, repr=False)
    cancel_event: threading.Event = field(default_factory=threading.Event, repr=False)
    _cancel_hook: Callable[[], None] | None = field(default=None, repr=False)

    def set_cancel_hook(self, hook: Callable[[], None] | None) -> None:
        self._cancel_hook = hook
        if hook is not None and self.cancel_event.is_set():
            try:
                hook()
            except Exception:
                pass

    def request_cancel(self) -> None:
        self.cancel_event.set()
        hook = self._cancel_hook
        if hook is not None:
            try:
                hook()
            except Exception:
                pass


Runner = Callable[[Job], JobResult]


class JobManager:
    """FIFO single-worker queue shared by synchronous OpenAI requests and async CLI jobs."""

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
        self._jobs: dict[str, Job] = {}
        self._pending_order: list[str] = []
        self._running_id: str | None = None
        self._queue: queue.Queue[str | None] = queue.Queue()
        self._stop = threading.Event()
        self._worker_thread = threading.Thread(
            target=self._worker_loop, name="speech-worker", daemon=True
        )
        self._cleanup_thread = threading.Thread(
            target=self._cleanup_loop, name="speech-cleanup", daemon=True
        )

    def start(self) -> None:
        self._worker_thread.start()
        self._cleanup_thread.start()

    def stop(self) -> None:
        self._stop.set()
        self._queue.put(None)
        with self._lock:
            running = self._jobs.get(self._running_id) if self._running_id else None
        if running is not None:
            running.request_cancel()
        self._worker_thread.join(timeout=5)
        self._cleanup_thread.join(timeout=2)

    def create_job_dir(self) -> tuple[str, Path]:
        job_id = uuid.uuid4().hex[:12]
        job_dir = self.work_dir / job_id
        job_dir.mkdir(parents=True, exist_ok=True)
        return job_id, job_dir

    def submit(
        self, job_id: str, kind: str, params: dict[str, Any], job_dir: Path
    ) -> Job:
        job = Job(id=job_id, kind=kind, params=params, job_dir=job_dir)
        with self._lock:
            self._jobs[job_id] = job
            self._pending_order.append(job_id)
        self._queue.put(job_id)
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
            return {
                "queued": len(self._pending_order),
                "running": 1 if self._running_id is not None else 0,
                "total_stored": len(self._jobs),
            }

    def cancel(self, job_id: str) -> Job | None:
        with self._lock:
            job = self._jobs.get(job_id)
            if job is None:
                return None
            if job.status in TERMINAL_STATES:
                return job
            if job.status == "queued":
                job.status = "cancelled"
                job.finished_at = time.time()
                job.error = "cancelled"
                if job_id in self._pending_order:
                    self._pending_order.remove(job_id)
                job.cancel_event.set()
                job.done_event.set()
                return job
        # Job is currently running: signal cancellation outside lock.
        job.request_cancel()
        return job

    def _serialize_locked(self, job: Job) -> dict[str, Any]:
        pos: int | None = None
        if job.status == "queued":
            try:
                pos = self._pending_order.index(job.id) + 1
            except ValueError:
                pos = None
        elif job.status == "running":
            pos = 0
        return {
            "id": job.id,
            "kind": job.kind,
            "status": job.status,
            "queue_position": pos,
            "created_at": round(job.created_at, 3),
            "started_at": round(job.started_at, 3) if job.started_at else None,
            "finished_at": round(job.finished_at, 3) if job.finished_at else None,
            "error": job.error,
            "params": {k: v for k, v in job.params.items() if k != "input_path"},
        }

    def _worker_loop(self) -> None:
        while not self._stop.is_set():
            job_id = self._queue.get()
            if job_id is None:
                return
            with self._lock:
                job = self._jobs.get(job_id)
                if job is None or job.status != "queued" or job.cancel_event.is_set():
                    if job_id in self._pending_order:
                        self._pending_order.remove(job_id)
                    continue
                if job_id in self._pending_order:
                    self._pending_order.remove(job_id)
                job.status = "running"
                job.started_at = time.time()
                self._running_id = job_id

            try:
                result = self._runner(job)
                with self._lock:
                    if job.cancel_event.is_set():
                        job.status = "cancelled"
                        job.error = "cancelled"
                    else:
                        job.result = result
                        job.status = "completed"
            except JobCancelledError:
                with self._lock:
                    job.status = "cancelled"
                    job.error = "cancelled"
            except Exception as exc:
                log.exception("job %s (%s) failed", job.id, job.kind)
                with self._lock:
                    if job.cancel_event.is_set():
                        job.status = "cancelled"
                        job.error = "cancelled"
                    else:
                        job.status = "failed"
                        job.error = str(exc)
            finally:
                job.set_cancel_hook(None)
                with self._lock:
                    job.finished_at = time.time()
                    self._running_id = None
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
