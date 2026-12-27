#!/usr/bin/env python3
"""FastAPI server exposing OpenAI-compatible STT/TTS endpoints and an async job queue."""

from __future__ import annotations

import asyncio
import logging
import shutil
from contextlib import asynccontextmanager
from pathlib import Path
from typing import Any

import uvicorn
from fastapi import FastAPI, File, Form, Header, HTTPException, Query, UploadFile
from fastapi.responses import FileResponse, JSONResponse, PlainTextResponse, Response
from pydantic import BaseModel, Field

from .config import (
    DEFAULT_VOICE_BY_LANG,
    OPENAI_VOICE_ALIASES,
    STT_FORMATS,
    SUPPORTED_LANGUAGES,
    TTS_FORMATS,
    VOICES,
    Settings,
    normalize_lang,
    resolve_voice,
)
from .jobs import PRIORITY_LOW, VALID_PRIORITIES, Job, JobManager, Runner
from .workers import dispatch_job

logging.basicConfig(
    level=logging.INFO, format="%(asctime)s %(levelname)s %(name)s: %(message)s"
)


class SpeechRequest(BaseModel):
    model: str = Field(default="kokoro-82m")
    input: str = Field(..., min_length=1)
    voice: str | None = Field(default=None)
    language: str | None = Field(default=None)
    response_format: str = Field(default="mp3")
    speed: float = Field(default=1.0, ge=0.5, le=2.0)


async def _save_upload(upload: UploadFile, dest: Path, max_bytes: int) -> int:
    total = 0
    with dest.open("wb") as fp:
        while True:
            chunk = await upload.read(1024 * 1024)
            if not chunk:
                break
            total += len(chunk)
            if total > max_bytes:
                fp.close()
                dest.unlink(missing_ok=True)
                raise HTTPException(
                    status_code=413,
                    detail=f"uploaded file exceeds limit of {max_bytes // (1024 * 1024)} MB",
                )
            fp.write(chunk)
    if total == 0:
        dest.unlink(missing_ok=True)
        raise HTTPException(status_code=400, detail="uploaded audio file is empty")
    return total


def _result_response(job: Job) -> Response:
    if job.status == "failed":
        raise HTTPException(status_code=500, detail=job.error or "job failed")
    if job.status == "cancelled":
        raise HTTPException(status_code=409, detail="job was cancelled")
    if job.status != "completed" or job.result is None:
        raise HTTPException(
            status_code=409, detail=f"job is {job.status}, not completed"
        )

    res = job.result
    if res.json_data is not None:
        return JSONResponse(content=res.json_data)
    if res.output_path is not None and res.output_path.exists():
        return FileResponse(
            path=res.output_path,
            media_type=res.content_type,
            filename=res.filename,
        )
    if res.text is not None:
        return PlainTextResponse(content=res.text, media_type=res.content_type)
    raise HTTPException(status_code=500, detail="job completed without output")


def create_app(
    settings: Settings | None = None,
    *,
    runner: Runner | None = None,
) -> FastAPI:
    cfg = settings or Settings.from_env()
    job_runner = runner or (lambda job: dispatch_job(job, cfg))
    manager = JobManager(
        work_dir=cfg.work_dir,
        runner=job_runner,
        ttl_seconds=cfg.job_ttl_seconds,
        max_jobs=cfg.max_jobs,
        max_store_bytes=cfg.max_store_bytes,
    )

    @asynccontextmanager
    async def lifespan(_app: FastAPI):
        manager.start()
        try:
            yield
        finally:
            manager.stop()

    app = FastAPI(title="polpetta-speech", version="0.1.0", lifespan=lifespan)
    app.state.settings = cfg
    app.state.manager = manager

    @app.get("/health")
    async def health() -> dict[str, Any]:
        return {"status": "ok", "queue": manager.stats()}

    @app.get("/v1/models")
    async def list_models() -> dict[str, Any]:
        return {
            "object": "list",
            "data": [
                {"id": "whisper-1", "object": "model", "owned_by": "whisper.cpp"},
                {
                    "id": "whisper-large-v3-turbo",
                    "object": "model",
                    "owned_by": "whisper.cpp",
                },
                {"id": "tts-1", "object": "model", "owned_by": "kokoro-82m"},
                {"id": "kokoro-82m", "object": "model", "owned_by": "kokoro-82m"},
            ],
        }

    @app.get("/v1/voices")
    async def list_voices() -> dict[str, Any]:
        return {
            "languages": list(SUPPORTED_LANGUAGES),
            "defaults": DEFAULT_VOICE_BY_LANG,
            "openai_aliases": OPENAI_VOICE_ALIASES,
            "voices": [{"id": k, **v} for k, v in VOICES.items()],
        }

    def _validate_tts(req: SpeechRequest) -> dict[str, Any]:
        text = req.input.strip()
        if not text:
            raise HTTPException(status_code=400, detail="input text must not be empty")
        if len(text) > cfg.max_tts_chars:
            raise HTTPException(
                status_code=400,
                detail=f"input text exceeds {cfg.max_tts_chars} character limit",
            )
        fmt = req.response_format.strip().lower()
        if fmt not in TTS_FORMATS:
            raise HTTPException(
                status_code=400,
                detail=f"unsupported response_format {fmt!r}; supported: {', '.join(TTS_FORMATS)}",
            )
        try:
            voice_id, espeak_lang = resolve_voice(req.voice, req.language)
        except ValueError as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from exc
        return {
            "text": text,
            "voice": voice_id,
            "espeak_lang": espeak_lang,
            "speed": req.speed,
            "response_format": fmt,
        }

    def _parse_priority(raw: str | None) -> str:
        if raw is None or not raw.strip():
            return PRIORITY_LOW
        val = raw.strip().lower()
        if val not in VALID_PRIORITIES:
            raise HTTPException(
                status_code=400,
                detail=f"unsupported priority {raw!r}; supported: {', '.join(VALID_PRIORITIES)}",
            )
        return val

    async def _submit_stt(
        file: UploadFile,
        language: str | None,
        response_format: str,
        prompt: str | None,
        *,
        priority: str = PRIORITY_LOW,
    ) -> Job:
        fmt = response_format.strip().lower()
        if fmt not in STT_FORMATS:
            raise HTTPException(
                status_code=400,
                detail=f"unsupported response_format {fmt!r}; supported: {', '.join(STT_FORMATS)}",
            )
        try:
            norm_lang = normalize_lang(language, allow_auto=True) or "auto"
        except ValueError as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from exc

        job_id, job_dir = manager.create_job_dir()
        suffix = Path(file.filename or "audio.bin").suffix or ".bin"
        input_path = job_dir / f"upload{suffix}"
        try:
            await _save_upload(file, input_path, cfg.max_upload_bytes)
        except Exception:
            shutil.rmtree(job_dir, ignore_errors=True)
            raise

        params = {
            "input_path": str(input_path),
            "filename": file.filename or "audio",
            "language": norm_lang,
            "response_format": fmt,
            "prompt": prompt,
        }
        return manager.submit(job_id, "stt", params, job_dir, priority=priority)

    # --- OpenAI-compatible synchronous endpoints (default low priority) ---

    @app.post("/v1/audio/transcriptions")
    async def openai_transcriptions(
        file: UploadFile = File(...),
        model: str = Form("whisper-1"),
        language: str | None = Form(None),
        prompt: str | None = Form(None),
        response_format: str = Form("json"),
        x_speech_priority: str | None = Header(default=None, alias="X-Speech-Priority"),
    ) -> Response:
        del model
        priority = _parse_priority(x_speech_priority)
        job = await _submit_stt(
            file, language, response_format, prompt, priority=priority
        )
        await asyncio.to_thread(job.done_event.wait)
        return _result_response(job)

    @app.post("/v1/audio/speech")
    async def openai_speech(
        req: SpeechRequest,
        x_speech_priority: str | None = Header(default=None, alias="X-Speech-Priority"),
    ) -> Response:
        priority = _parse_priority(x_speech_priority)
        params = _validate_tts(req)
        job_id, job_dir = manager.create_job_dir()
        job = manager.submit(job_id, "tts", params, job_dir, priority=priority)
        await asyncio.to_thread(job.done_event.wait)
        return _result_response(job)

    # --- Async job endpoints ---

    @app.post("/v1/jobs/stt", status_code=202)
    async def create_stt_job(
        file: UploadFile = File(...),
        language: str | None = Form(None),
        prompt: str | None = Form(None),
        response_format: str = Form("text"),
        x_speech_priority: str | None = Header(default=None, alias="X-Speech-Priority"),
    ) -> dict[str, Any]:
        priority = _parse_priority(x_speech_priority)
        job = await _submit_stt(
            file, language, response_format, prompt, priority=priority
        )
        return manager.serialize(job)

    @app.post("/v1/jobs/tts", status_code=202)
    async def create_tts_job(
        req: SpeechRequest,
        x_speech_priority: str | None = Header(default=None, alias="X-Speech-Priority"),
    ) -> dict[str, Any]:
        priority = _parse_priority(x_speech_priority)
        params = _validate_tts(req)
        job_id, job_dir = manager.create_job_dir()
        job = manager.submit(job_id, "tts", params, job_dir, priority=priority)
        return manager.serialize(job)

    @app.get("/v1/jobs")
    async def list_jobs() -> dict[str, Any]:
        return {"jobs": manager.list_jobs(), "queue": manager.stats()}

    @app.get("/v1/jobs/{job_id}")
    async def get_job(job_id: str) -> dict[str, Any]:
        job = manager.get(job_id)
        if job is None:
            raise HTTPException(status_code=404, detail="job not found")
        return manager.serialize(job)

    @app.get("/v1/jobs/{job_id}/result")
    async def get_job_result(job_id: str, wait: bool = Query(False)) -> Response:
        job = manager.get(job_id)
        if job is None:
            raise HTTPException(status_code=404, detail="job not found")
        if wait and not job.done_event.is_set():
            await asyncio.to_thread(job.done_event.wait)
        return _result_response(job)

    @app.delete("/v1/jobs/{job_id}")
    async def cancel_job(job_id: str) -> dict[str, Any]:
        job = manager.cancel(job_id)
        if job is None:
            raise HTTPException(status_code=404, detail="job not found")
        return manager.serialize(job)

    return app


def main() -> None:
    cfg = Settings.from_env()
    app = create_app(cfg)
    uvicorn.run(app, host=cfg.host, port=cfg.port, log_level="info")


if __name__ == "__main__":
    main()
