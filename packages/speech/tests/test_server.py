"""Unit tests for the FastAPI speech server (OpenAI + async job endpoints)."""

from __future__ import annotations

import tempfile
import unittest
from pathlib import Path

from fastapi.testclient import TestClient
from speech_service.config import Settings
from speech_service.jobs import Job, JobResult
from speech_service.server import create_app


def _fake_runner(job: Job) -> JobResult:
    if job.kind == "stt":
        fmt = job.params["response_format"]
        lang = job.params["language"]
        text = f"hello ({lang})"
        if fmt == "text":
            return JobResult(
                content_type="text/plain; charset=utf-8",
                filename="transcript.txt",
                text=text,
            )
        return JobResult(
            content_type="application/json",
            filename="transcript.json",
            text=text,
            json_data={"text": text, "language": lang},
        )
    if job.kind == "tts":
        out = job.job_dir / f"speech.{job.params['response_format']}"
        out.write_bytes(
            f"AUDIO:{job.params['voice']}:{job.params['espeak_lang']}:{job.params['text']}".encode()
        )
        return JobResult(
            content_type="audio/mpeg",
            filename=out.name,
            output_path=out,
        )
    raise ValueError(job.kind)


class ServerTests(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.settings = Settings(
            host="127.0.0.1",
            port=8000,
            work_dir=Path(self._tmp.name),
            whisper_bin="whisper-cli",
            whisper_model=Path("/nonexistent/whisper.bin"),
            kokoro_model=Path("/nonexistent/kokoro.onnx"),
            kokoro_voices=Path("/nonexistent/voices.bin"),
            tts_worker_bin="speech-tts-worker",
            ffmpeg_bin="ffmpeg",
            job_ttl_seconds=3600,
            max_jobs=32,
            max_store_bytes=10 * 1024 * 1024,
            max_upload_bytes=1024 * 1024,
            max_tts_chars=1000,
            whisper_threads=1,
        )
        self.app = create_app(self.settings, runner=_fake_runner)
        self._client_cm = TestClient(self.app)
        self.client = self._client_cm.__enter__()

    def tearDown(self) -> None:
        self._client_cm.__exit__(None, None, None)
        self._tmp.cleanup()

    def test_health_models_and_voices(self) -> None:
        r = self.client.get("/health")
        self.assertEqual(r.status_code, 200)
        self.assertEqual(r.json()["status"], "ok")

        r = self.client.get("/v1/models")
        self.assertEqual(r.status_code, 200)
        ids = {m["id"] for m in r.json()["data"]}
        self.assertIn("whisper-1", ids)
        self.assertIn("tts-1", ids)

        r = self.client.get("/v1/voices")
        self.assertEqual(r.status_code, 200)
        body = r.json()
        self.assertEqual(body["languages"], ["en", "it"])
        self.assertEqual(body["defaults"], {"en": "af_heart", "it": "if_sara"})

    def test_openai_transcriptions(self) -> None:
        r = self.client.post(
            "/v1/audio/transcriptions",
            headers={"Authorization": "Bearer dummy-key"},
            files={"file": ("sample.ogg", b"fake-ogg-bytes", "audio/ogg")},
            data={"model": "whisper-1", "language": "it", "response_format": "json"},
        )
        self.assertEqual(r.status_code, 200)
        self.assertEqual(r.json(), {"text": "hello (it)", "language": "it"})

        # Unsupported language returns 400.
        r_bad = self.client.post(
            "/v1/audio/transcriptions",
            files={"file": ("sample.ogg", b"abc", "audio/ogg")},
            data={"language": "de"},
        )
        self.assertEqual(r_bad.status_code, 400)

    def test_openai_speech(self) -> None:
        # OpenAI alias "nova" -> af_nova (en-us).
        r = self.client.post(
            "/v1/audio/speech",
            headers={"Authorization": "Bearer dummy"},
            json={"model": "tts-1", "input": "Hello world", "voice": "nova"},
        )
        self.assertEqual(r.status_code, 200)
        self.assertEqual(r.content, b"AUDIO:af_nova:en-us:Hello world")

        # Italian language without voice -> default Italian voice if_sara.
        r_it = self.client.post(
            "/v1/audio/speech",
            json={"model": "kokoro-82m", "input": "Ciao mondo", "language": "it"},
        )
        self.assertEqual(r_it.status_code, 200)
        self.assertEqual(r_it.content, b"AUDIO:if_sara:it:Ciao mondo")

        # Unknown voice -> 400.
        r_bad = self.client.post(
            "/v1/audio/speech",
            json={"input": "test", "voice": "nonexistent_voice"},
        )
        self.assertEqual(r_bad.status_code, 400)

    def test_async_jobs_flow(self) -> None:
        r = self.client.post(
            "/v1/jobs/tts",
            json={
                "input": "Buongiorno",
                "voice": "im_nicola",
                "response_format": "mp3",
            },
        )
        self.assertEqual(r.status_code, 202)
        job_id = r.json()["id"]

        r_res = self.client.get(f"/v1/jobs/{job_id}/result?wait=true")
        self.assertEqual(r_res.status_code, 200)
        self.assertEqual(r_res.content, b"AUDIO:im_nicola:it:Buongiorno")

        r_list = self.client.get("/v1/jobs")
        self.assertEqual(r_list.status_code, 200)
        self.assertTrue(any(j["id"] == job_id for j in r_list.json()["jobs"]))

        r_status = self.client.get(f"/v1/jobs/{job_id}")
        self.assertEqual(r_status.status_code, 200)
        self.assertEqual(r_status.json()["status"], "completed")
        self.assertEqual(r_status.json()["priority"], "low")

    def test_priority_header_validation_and_assignment(self) -> None:
        r_high = self.client.post(
            "/v1/jobs/tts",
            headers={"X-Speech-Priority": "high"},
            json={"input": "Priority test", "response_format": "mp3"},
        )
        self.assertEqual(r_high.status_code, 202)
        self.assertEqual(r_high.json()["priority"], "high")

        r_bad = self.client.post(
            "/v1/jobs/tts",
            headers={"X-Speech-Priority": "urgent"},
            json={"input": "Priority test", "response_format": "mp3"},
        )
        self.assertEqual(r_bad.status_code, 400)

        r_bad_api = self.client.post(
            "/v1/audio/speech",
            headers={"X-Speech-Priority": "invalid"},
            json={"input": "Priority test"},
        )
        self.assertEqual(r_bad_api.status_code, 400)


if __name__ == "__main__":
    unittest.main()
