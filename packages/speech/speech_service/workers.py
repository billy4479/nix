"""Subprocess runners for STT (whisper-cli) and TTS (Kokoro ONNX worker)."""

from __future__ import annotations

import json
import os
import signal
import subprocess
from pathlib import Path

from .config import STT_FORMATS, TTS_FORMATS, Settings
from .jobs import Job, JobCancelledError, JobResult


def _run_cancellable(cmd: list[str], job: Job) -> subprocess.CompletedProcess[str]:
    job.wait_if_suspended()
    if job.cancel_event.is_set():
        raise JobCancelledError("cancelled")

    proc = subprocess.Popen(
        cmd,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        start_new_session=True,
    )

    def kill_proc() -> None:
        if proc.poll() is None:
            try:
                os.killpg(proc.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass

    def suspend_proc() -> None:
        if proc.poll() is None:
            try:
                os.killpg(proc.pid, signal.SIGSTOP)
            except ProcessLookupError:
                pass

    def resume_proc() -> None:
        if proc.poll() is None:
            try:
                os.killpg(proc.pid, signal.SIGCONT)
            except ProcessLookupError:
                pass

    job.set_process_hooks(
        cancel=kill_proc,
        suspend=suspend_proc,
        resume=resume_proc,
    )
    try:
        stdout, stderr = proc.communicate()
    finally:
        job.set_process_hooks(cancel=None, suspend=None, resume=None)

    if job.cancel_event.is_set():
        raise JobCancelledError("cancelled")
    if proc.returncode != 0:
        detail = (stderr or stdout or "").strip()
        if len(detail) > 600:
            detail = detail[-600:]
        raise RuntimeError(
            f"command {cmd[0]} failed (exit {proc.returncode}): {detail}"
        )
    return subprocess.CompletedProcess(cmd, proc.returncode, stdout, stderr)


def run_stt(job: Job, settings: Settings) -> JobResult:
    input_path = Path(job.params["input_path"])
    language = job.params.get("language") or "auto"
    response_format = job.params.get("response_format") or "json"
    prompt = job.params.get("prompt")

    if response_format not in STT_FORMATS:
        raise ValueError(f"unsupported response_format {response_format!r}")

    wav_path = job.job_dir / "input_16k.wav"
    _run_cancellable(
        [
            settings.ffmpeg_bin,
            "-nostdin",
            "-y",
            "-i",
            str(input_path),
            "-ar",
            "16000",
            "-ac",
            "1",
            "-c:a",
            "pcm_s16le",
            str(wav_path),
        ],
        job,
    )

    # Remove original uploaded file once converted to keep tmpfs usage low.
    try:
        input_path.unlink(missing_ok=True)
    except OSError:
        pass

    out_prefix = job.job_dir / "transcript"
    cmd = [
        settings.whisper_bin,
        "-m",
        str(settings.whisper_model),
        "-f",
        str(wav_path),
        "-t",
        str(settings.whisper_threads),
        "-l",
        language,
        "-of",
        str(out_prefix),
    ]
    if prompt:
        cmd.extend(["--prompt", str(prompt)])

    if response_format == "srt":
        cmd.append("-osrt")
    elif response_format == "vtt":
        cmd.append("-ovtt")
    elif response_format == "verbose_json":
        cmd.append("-ojf")
    else:
        # Both "text" and "json" use -oj to reliably capture detected language and text.
        cmd.append("-oj")

    _run_cancellable(cmd, job)

    try:
        wav_path.unlink(missing_ok=True)
    except OSError:
        pass

    if response_format == "srt":
        srt_path = out_prefix.with_suffix(".srt")
        text = srt_path.read_text(encoding="utf-8")
        return JobResult(
            content_type="text/plain; charset=utf-8",
            filename="transcript.srt",
            output_path=srt_path,
            text=text,
        )

    if response_format == "vtt":
        vtt_path = out_prefix.with_suffix(".vtt")
        text = vtt_path.read_text(encoding="utf-8")
        return JobResult(
            content_type="text/vtt; charset=utf-8",
            filename="transcript.vtt",
            output_path=vtt_path,
            text=text,
        )

    json_path = out_prefix.with_suffix(".json")
    raw = json.loads(json_path.read_text(encoding="utf-8"))
    segments_raw = raw.get("transcription", [])
    full_text = "".join(seg.get("text", "") for seg in segments_raw).strip()
    detected_lang = raw.get("result", {}).get("language") or language

    if response_format == "text":
        txt_path = out_prefix.with_suffix(".txt")
        txt_path.write_text(full_text + "\n", encoding="utf-8")
        json_path.unlink(missing_ok=True)
        return JobResult(
            content_type="text/plain; charset=utf-8",
            filename="transcript.txt",
            output_path=txt_path,
            text=full_text,
        )

    if response_format == "verbose_json":
        segments = []
        duration = 0.0
        for idx, seg in enumerate(segments_raw):
            offsets = seg.get("offsets", {})
            start_s = offsets.get("from", 0) / 1000.0
            end_s = offsets.get("to", 0) / 1000.0
            duration = max(duration, end_s)
            segments.append(
                {
                    "id": idx,
                    "start": round(start_s, 3),
                    "end": round(end_s, 3),
                    "text": seg.get("text", "").strip(),
                }
            )
        payload = {
            "task": "transcribe",
            "language": detected_lang,
            "duration": round(duration, 3),
            "text": full_text,
            "segments": segments,
        }
        json_path.write_text(
            json.dumps(payload, ensure_ascii=False, indent=2), encoding="utf-8"
        )
        return JobResult(
            content_type="application/json",
            filename="transcript.json",
            output_path=json_path,
            text=full_text,
            json_data=payload,
        )

    payload = {"text": full_text, "language": detected_lang}
    json_path.write_text(json.dumps(payload, ensure_ascii=False), encoding="utf-8")
    return JobResult(
        content_type="application/json",
        filename="transcript.json",
        output_path=json_path,
        text=full_text,
        json_data=payload,
    )


def run_tts(job: Job, settings: Settings) -> JobResult:
    text: str = job.params["text"]
    voice: str = job.params["voice"]
    espeak_lang: str = job.params["espeak_lang"]
    speed: float = float(job.params.get("speed", 1.0))
    response_format: str = job.params.get("response_format", "mp3")

    if response_format not in TTS_FORMATS:
        raise ValueError(f"unsupported response_format {response_format!r}")

    text_path = job.job_dir / "input.txt"
    text_path.write_text(text, encoding="utf-8")
    wav_path = job.job_dir / "speech.wav"

    _run_cancellable(
        [
            settings.tts_worker_bin,
            "--model",
            str(settings.kokoro_model),
            "--voices",
            str(settings.kokoro_voices),
            "--voice",
            voice,
            "--espeak-lang",
            espeak_lang,
            "--speed",
            str(speed),
            "--text-file",
            str(text_path),
            "--output",
            str(wav_path),
        ],
        job,
    )

    try:
        text_path.unlink(missing_ok=True)
    except OSError:
        pass

    content_type, ff_args = TTS_FORMATS[response_format]
    if response_format == "wav":
        return JobResult(
            content_type=content_type,
            filename="speech.wav",
            output_path=wav_path,
        )

    out_path = job.job_dir / f"speech.{response_format}"
    _run_cancellable(
        [
            settings.ffmpeg_bin,
            "-nostdin",
            "-y",
            "-i",
            str(wav_path),
            *ff_args,
            str(out_path),
        ],
        job,
    )
    try:
        wav_path.unlink(missing_ok=True)
    except OSError:
        pass

    return JobResult(
        content_type=content_type,
        filename=f"speech.{response_format}",
        output_path=out_path,
    )


def dispatch_job(job: Job, settings: Settings) -> JobResult:
    if job.kind == "stt":
        return run_stt(job, settings)
    if job.kind == "tts":
        return run_tts(job, settings)
    raise ValueError(f"unknown job kind: {job.kind}")
