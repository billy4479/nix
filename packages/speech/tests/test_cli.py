"""Unit tests for the stdlib-only speech CLI."""

from __future__ import annotations

import io
import json
import tempfile
import threading
import unittest
from contextlib import redirect_stdout
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any

from speech_service import cli


class _MockSpeechHandler(BaseHTTPRequestHandler):
    jobs: dict[str, dict[str, Any]] = {}
    recorded_priorities: list[tuple[str, str | None]] = []

    def log_message(self, format: str, *args: Any) -> None:
        del format, args

    def _send_json(self, code: int, payload: dict[str, Any]) -> None:
        raw = json.dumps(payload).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def do_GET(self) -> None:
        if self.path == "/v1/voices":
            self._send_json(
                200,
                {
                    "defaults": {"en": "af_heart", "it": "if_sara"},
                    "voices": [
                        {
                            "id": "af_heart",
                            "lang": "en",
                            "accent": "us",
                            "gender": "female",
                        },
                        {
                            "id": "if_sara",
                            "lang": "it",
                            "accent": "it",
                            "gender": "female",
                        },
                    ],
                },
            )
            return
        if self.path == "/v1/jobs":
            self._send_json(200, {"jobs": list(self.jobs.values())})
            return
        if self.path.startswith("/v1/jobs/") and self.path.endswith(
            "/result?wait=true"
        ):
            jid = self.path.split("/")[3]
            job = self.jobs[jid]
            if job["kind"] == "stt":
                raw = b"transcribed text\n"
                self.send_response(200)
                self.send_header("Content-Type", "text/plain; charset=utf-8")
                self.send_header("Content-Length", str(len(raw)))
                self.end_headers()
                self.wfile.write(raw)
            else:
                raw = b"FAKE-MP3-DATA"
                self.send_response(200)
                self.send_header("Content-Type", "audio/mpeg")
                self.send_header("Content-Length", str(len(raw)))
                self.end_headers()
                self.wfile.write(raw)
            return
        if self.path.startswith("/v1/jobs/"):
            jid = self.path.split("/")[3]
            self._send_json(200, self.jobs[jid])
            return
        self._send_json(404, {"detail": "not found"})

    def do_POST(self) -> None:
        length = int(self.headers.get("Content-Length", "0"))
        _ = self.rfile.read(length)
        prio = self.headers.get("X-Speech-Priority")
        self.recorded_priorities.append((self.path, prio))
        if self.path == "/v1/jobs/stt":
            job = {
                "id": "jobstt1",
                "kind": "stt",
                "priority": prio or "low",
                "status": "queued",
                "queue_position": 1,
                "created_at": 100.0,
            }
            self.jobs[job["id"]] = job
            self._send_json(202, job)
            return
        if self.path == "/v1/jobs/tts":
            job = {
                "id": "jobtts1",
                "kind": "tts",
                "priority": prio or "low",
                "status": "queued",
                "queue_position": 1,
                "created_at": 100.0,
            }
            self.jobs[job["id"]] = job
            self._send_json(202, job)
            return
        self._send_json(404, {"detail": "not found"})

    def do_DELETE(self) -> None:
        jid = self.path.split("/")[3]
        self.jobs[jid]["status"] = "cancelled"
        self._send_json(200, self.jobs[jid])


class CliTests(unittest.TestCase):
    def setUp(self) -> None:
        _MockSpeechHandler.jobs = {}
        _MockSpeechHandler.recorded_priorities = []
        self.server = ThreadingHTTPServer(("127.0.0.1", 0), _MockSpeechHandler)
        self.port = self.server.server_address[1]
        self.url = f"http://127.0.0.1:{self.port}"
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()
        self._tmp = tempfile.TemporaryDirectory()
        self.tmp_dir = Path(self._tmp.name)

    def tearDown(self) -> None:
        self.server.shutdown()
        self.server.server_close()
        self._tmp.cleanup()

    def _run(self, *args: str) -> tuple[int, str]:
        buf = io.StringIO()
        with redirect_stdout(buf):
            rc = cli.main(["--url", self.url, *args])
        return rc, buf.getvalue()

    def test_cli_async_and_wait_flows(self) -> None:
        audio = self.tmp_dir / "note.ogg"
        audio.write_bytes(b"ogg-bytes")

        # Async STT submit.
        rc, out = self._run("stt", str(audio), "--lang", "it")
        self.assertEqual(rc, 0)
        self.assertIn("jobstt1", out)

        # Wait STT result.
        rc, out = self._run("result", "jobstt1", "--wait")
        self.assertEqual(rc, 0)
        self.assertEqual(out.strip(), "transcribed text")

        # TTS with --wait writing audio file.
        out_mp3 = self.tmp_dir / "out.mp3"
        rc, out = self._run("tts", "Ciao", "--lang", "it", "--wait", "-o", str(out_mp3))
        self.assertEqual(rc, 0)
        self.assertEqual(out_mp3.read_bytes(), b"FAKE-MP3-DATA")

        # List jobs, status, cancel, voices.
        rc, out = self._run("jobs")
        self.assertEqual(rc, 0)
        self.assertIn("jobstt1", out)

        rc, out = self._run("cancel", "jobtts1")
        self.assertEqual(rc, 0)
        self.assertIn("cancelled", out)

        rc, out = self._run("voices")
        self.assertEqual(rc, 0)
        self.assertIn("if_sara", out)

        # Verify CLI marks both STT and TTS submissions as high priority.
        self.assertEqual(
            _MockSpeechHandler.recorded_priorities,
            [("/v1/jobs/stt", "high"), ("/v1/jobs/tts", "high")],
        )


if __name__ == "__main__":
    unittest.main()
