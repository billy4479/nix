"""Unit tests for the FIFO JobManager."""

from __future__ import annotations

import tempfile
import threading
import time
import unittest
from pathlib import Path

from speech_service.jobs import Job, JobCancelledError, JobManager, JobResult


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


if __name__ == "__main__":
    unittest.main()
