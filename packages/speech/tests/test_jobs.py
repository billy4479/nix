"""Unit tests for the FIFO JobManager."""

from __future__ import annotations

import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path

from speech_service.jobs import (
    PRIORITY_HIGH,
    PRIORITY_LOW,
    Job,
    JobCancelledError,
    JobManager,
    JobResult,
)
from speech_service.workers import _run_cancellable


class JobManagerTests(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.work_dir = Path(self._tmp.name)

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def test_fifo_order_and_single_concurrency(self) -> None:
        active = 0
        max_active = 0
        order: list[str] = []
        lock = threading.Lock()

        def runner(job: Job) -> JobResult:
            nonlocal active, max_active
            with lock:
                active += 1
                max_active = max(max_active, active)
            time.sleep(0.03)
            with lock:
                order.append(job.params["tag"])
                active -= 1
            return JobResult(
                content_type="text/plain", filename="out.txt", text=job.params["tag"]
            )

        mgr = JobManager(self.work_dir, runner)
        mgr.start()
        try:
            jobs = []
            for tag in ("first", "second", "third", "fourth"):
                jid, jdir = mgr.create_job_dir()
                jobs.append(mgr.submit(jid, "tts", {"tag": tag}, jdir))
            for job in jobs:
                self.assertTrue(job.done_event.wait(timeout=5))
                self.assertEqual(job.status, "completed")
            self.assertEqual(max_active, 1)
            self.assertEqual(order, ["first", "second", "third", "fourth"])
        finally:
            mgr.stop()

    def test_cancel_queued_and_running(self) -> None:
        started = threading.Event()
        release = threading.Event()
        ran: list[str] = []

        def runner(job: Job) -> JobResult:
            ran.append(job.params["tag"])
            if job.params["tag"] == "slow":
                job.set_cancel_hook(release.set)
                started.set()
                release.wait(timeout=5)
                if job.cancel_event.is_set():
                    raise JobCancelledError("cancelled")
            return JobResult(content_type="text/plain", filename="out.txt", text="ok")

        mgr = JobManager(self.work_dir, runner)
        mgr.start()
        try:
            id1, d1 = mgr.create_job_dir()
            j1 = mgr.submit(id1, "stt", {"tag": "slow"}, d1)
            self.assertTrue(started.wait(timeout=2))

            id2, d2 = mgr.create_job_dir()
            j2 = mgr.submit(id2, "stt", {"tag": "queued-cancel"}, d2)
            self.assertEqual(mgr.serialize(j2)["queue_position"], 1)

            id3, d3 = mgr.create_job_dir()
            j3 = mgr.submit(id3, "stt", {"tag": "after"}, d3)

            # Cancel queued job before it ever starts.
            mgr.cancel(id2)
            self.assertEqual(j2.status, "cancelled")

            # Cancel currently running job.
            mgr.cancel(id1)
            self.assertTrue(j1.done_event.wait(timeout=2))
            self.assertEqual(j1.status, "cancelled")

            # Third job should still run and complete.
            self.assertTrue(j3.done_event.wait(timeout=2))
            self.assertEqual(j3.status, "completed")
            self.assertEqual(ran, ["slow", "after"])
        finally:
            mgr.stop()

    def test_ttl_and_max_jobs_cleanup(self) -> None:
        def runner(job: Job) -> JobResult:
            out = job.job_dir / "result.bin"
            out.write_bytes(b"x" * 1024)
            return JobResult(
                content_type="application/octet-stream",
                filename="result.bin",
                output_path=out,
            )

        mgr = JobManager(
            self.work_dir,
            runner,
            ttl_seconds=1,
            max_jobs=2,
            max_store_bytes=10 * 1024 * 1024,
            cleanup_interval=60,
        )
        mgr.start()
        try:
            jobs = []
            for i in range(3):
                jid, jdir = mgr.create_job_dir()
                j = mgr.submit(jid, "tts", {"i": i}, jdir)
                self.assertTrue(j.done_event.wait(timeout=2))
                jobs.append(j)
            # max_jobs=2 should have evicted the oldest completed job.
            self.assertIsNone(mgr.get(jobs[0].id))
            self.assertFalse(jobs[0].job_dir.exists())
            self.assertIsNotNone(mgr.get(jobs[2].id))

            # Simulate TTL expiry on remaining jobs.
            for j in jobs[1:]:
                j.finished_at = time.time() - 10
            mgr.cleanup()
            self.assertEqual(mgr.stats()["total_stored"], 0)
        finally:
            mgr.stop()

    def test_high_priority_suspends_and_resumes_low_priority(self) -> None:
        events: list[str] = []
        low_started = threading.Event()
        low_suspended = threading.Event()
        low_resumed = threading.Event()
        high_gate = threading.Event()

        def runner(job: Job) -> JobResult:
            tag = job.params["tag"]
            events.append(f"start:{tag}")
            if tag == "low1":
                job.set_process_hooks(
                    suspend=low_suspended.set,
                    resume=low_resumed.set,
                )
                low_started.set()
                # Wait until we have been suspended and later resumed.
                self.assertTrue(low_resumed.wait(timeout=5))
            elif tag == "high1":
                self.assertTrue(high_gate.wait(timeout=5))
            events.append(f"end:{tag}")
            return JobResult(content_type="text/plain", filename="out.txt", text=tag)

        mgr = JobManager(self.work_dir, runner)
        mgr.start()
        try:
            id_l1, d_l1 = mgr.create_job_dir()
            l1 = mgr.submit(id_l1, "stt", {"tag": "low1"}, d_l1, priority=PRIORITY_LOW)
            self.assertTrue(low_started.wait(timeout=2))

            # Queue another low-priority job behind low1.
            id_l2, d_l2 = mgr.create_job_dir()
            l2 = mgr.submit(id_l2, "stt", {"tag": "low2"}, d_l2, priority=PRIORITY_LOW)

            # Submit two high-priority jobs; low1 should immediately suspend.
            id_h1, d_h1 = mgr.create_job_dir()
            h1 = mgr.submit(
                id_h1, "tts", {"tag": "high1"}, d_h1, priority=PRIORITY_HIGH
            )
            self.assertTrue(low_suspended.wait(timeout=2))
            self.assertEqual(mgr.serialize(l1)["status"], "suspended")
            self.assertEqual(mgr.stats()["suspended"], 1)

            id_h2, d_h2 = mgr.create_job_dir()
            h2 = mgr.submit(
                id_h2, "tts", {"tag": "high2"}, d_h2, priority=PRIORITY_HIGH
            )
            self.assertEqual(mgr.serialize(h2)["queue_position"], 1)
            # low2 sits behind high2 and suspended low1.
            self.assertEqual(mgr.serialize(l2)["queue_position"], 3)

            # Release high1; both high1 and high2 must finish before low1 resumes.
            high_gate.set()
            self.assertTrue(h1.done_event.wait(timeout=5))
            self.assertTrue(h2.done_event.wait(timeout=5))
            self.assertTrue(l1.done_event.wait(timeout=5))
            self.assertTrue(l2.done_event.wait(timeout=5))

            self.assertEqual(
                events,
                [
                    "start:low1",
                    "start:high1",
                    "end:high1",
                    "start:high2",
                    "end:high2",
                    "end:low1",
                    "start:low2",
                    "end:low2",
                ],
            )
            self.assertEqual(mgr.stats()["suspended"], 0)
        finally:
            mgr.stop()

    def test_real_subprocess_sigstop_and_sigcont_resume(self) -> None:
        """Verify _run_cancellable suspends a real subprocess via SIGSTOP and resumes via SIGCONT."""
        low_ready = threading.Event()
        marker_file = self.work_dir / "low_started"
        progress_file = self.work_dir / "low_progress"

        # Child script writes a marker, then appends 5 lines (one every 0.05s) and prints done.
        low_script = (
            "import pathlib, time\n"
            f"pathlib.Path({str(marker_file)!r}).write_text('ready')\n"
            f"p = pathlib.Path({str(progress_file)!r})\n"
            "for i in range(5):\n"
            "    with p.open('a') as f:\n"
            "        f.write(f'{i}\\n')\n"
            "    time.sleep(0.05)\n"
            "print('low-finished')\n"
        )

        def runner(job: Job) -> JobResult:
            if job.params["tag"] == "low":
                res = _run_cancellable([sys.executable, "-c", low_script], job)
                return JobResult(
                    content_type="text/plain",
                    filename="low.txt",
                    text=res.stdout.strip(),
                )
            res = _run_cancellable(
                [
                    sys.executable,
                    "-c",
                    "import time; time.sleep(0.2); print('high-finished')",
                ],
                job,
            )
            return JobResult(
                content_type="text/plain",
                filename="high.txt",
                text=res.stdout.strip(),
            )

        mgr = JobManager(self.work_dir, runner)
        mgr.start()
        try:
            id_low, d_low = mgr.create_job_dir()
            low_job = mgr.submit(
                id_low, "stt", {"tag": "low"}, d_low, priority=PRIORITY_LOW
            )

            deadline = time.time() + 5.0
            while not marker_file.exists() and time.time() < deadline:
                time.sleep(0.01)
            self.assertTrue(
                marker_file.exists(), "low subprocess did not start in time"
            )
            low_ready.set()

            id_high, d_high = mgr.create_job_dir()
            high_job = mgr.submit(
                id_high, "tts", {"tag": "high"}, d_high, priority=PRIORITY_HIGH
            )

            self.assertEqual(mgr.serialize(low_job)["status"], "suspended")
            self.assertTrue(high_job.done_event.wait(timeout=5))
            self.assertEqual(high_job.status, "completed")
            self.assertEqual(high_job.result.text, "high-finished")

            # Low job must resume from where it paused and complete all 5 iterations.
            self.assertTrue(low_job.done_event.wait(timeout=5))
            self.assertEqual(low_job.status, "completed")
            self.assertEqual(low_job.result.text, "low-finished")
            lines = progress_file.read_text().strip().splitlines()
            self.assertEqual(lines, ["0", "1", "2", "3", "4"])
        finally:
            mgr.stop()

    def test_cancel_suspended_subprocess(self) -> None:
        marker_file = self.work_dir / "cancel_low_started"
        low_script = (
            "import pathlib, time\n"
            f"pathlib.Path({str(marker_file)!r}).write_text('ready')\n"
            "time.sleep(30)\n"
        )
        high_gate = threading.Event()

        def runner(job: Job) -> JobResult:
            if job.params["tag"] == "low":
                _run_cancellable([sys.executable, "-c", low_script], job)
            else:
                high_gate.wait(timeout=5)
            return JobResult(content_type="text/plain", filename="out.txt", text="ok")

        mgr = JobManager(self.work_dir, runner)
        mgr.start()
        try:
            id_low, d_low = mgr.create_job_dir()
            low_job = mgr.submit(
                id_low, "stt", {"tag": "low"}, d_low, priority=PRIORITY_LOW
            )
            deadline = time.time() + 5.0
            while not marker_file.exists() and time.time() < deadline:
                time.sleep(0.01)
            self.assertTrue(marker_file.exists())

            id_high, d_high = mgr.create_job_dir()
            high_job = mgr.submit(
                id_high, "tts", {"tag": "high"}, d_high, priority=PRIORITY_HIGH
            )
            self.assertEqual(mgr.serialize(low_job)["status"], "suspended")

            # Cancel the suspended low job while high is still running.
            mgr.cancel(id_low)
            self.assertTrue(low_job.done_event.wait(timeout=5))
            self.assertEqual(low_job.status, "cancelled")

            high_gate.set()
            self.assertTrue(high_job.done_event.wait(timeout=5))
            self.assertEqual(high_job.status, "completed")
        finally:
            mgr.stop()


if __name__ == "__main__":
    unittest.main()
