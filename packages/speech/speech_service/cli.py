#!/usr/bin/env python3
"""Minimal stdlib-only CLI for the polpetta speech (STT/TTS) service."""

from __future__ import annotations

import argparse
import json
import mimetypes
import os
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid
from pathlib import Path
from typing import Any

DEFAULT_URL = "http://10.0.1.38:8000"


def resolve_url(explicit: str | None = None) -> str:
    url = explicit or os.environ.get("SPEECH_URL") or DEFAULT_URL
    return url.rstrip("/")


def _request(
    method: str,
    url: str,
    *,
    data: bytes | None = None,
    headers: dict[str, str] | None = None,
    timeout: float = 600.0,
) -> tuple[int, dict[str, str], bytes]:
    req = urllib.request.Request(url, data=data, method=method, headers=headers or {})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            resp_headers = {k.lower(): v for k, v in resp.headers.items()}
            return resp.status, resp_headers, resp.read()
    except urllib.error.HTTPError as exc:
        body = exc.read().decode("utf-8", errors="replace")
        detail = body
        try:
            parsed = json.loads(body)
            if isinstance(parsed, dict) and "detail" in parsed:
                detail = str(parsed["detail"])
        except json.JSONDecodeError:
            pass
        raise RuntimeError(f"HTTP {exc.code}: {detail}") from exc
    except urllib.error.URLError as exc:
        raise RuntimeError(f"request failed ({url}): {exc.reason}") from exc


def _encode_multipart(
    fields: dict[str, str],
    file_field: str,
    file_path: Path,
) -> tuple[bytes, str]:
    boundary = f"----speechcli{uuid.uuid4().hex}"
    chunks: list[bytes] = []

    for name, value in fields.items():
        chunks.append(f"--{boundary}\r\n".encode())
        chunks.append(f'Content-Disposition: form-data; name="{name}"\r\n\r\n'.encode())
        chunks.append(value.encode("utf-8"))
        chunks.append(b"\r\n")

    ctype = mimetypes.guess_type(file_path.name)[0] or "application/octet-stream"
    chunks.append(f"--{boundary}\r\n".encode())
    chunks.append(
        f'Content-Disposition: form-data; name="{file_field}"; filename="{file_path.name}"\r\n'.encode()
    )
    chunks.append(f"Content-Type: {ctype}\r\n\r\n".encode())
    chunks.append(file_path.read_bytes())
    chunks.append(b"\r\n")
    chunks.append(f"--{boundary}--\r\n".encode())

    return b"".join(chunks), f"multipart/form-data; boundary={boundary}"


def _write_result(payload: bytes, content_type: str, out: str | None) -> None:
    if out == "-":
        sys.stdout.buffer.write(payload)
        sys.stdout.buffer.flush()
        return
    if out:
        dest = Path(out)
        dest.parent.mkdir(parents=True, exist_ok=True)
        dest.write_bytes(payload)
        print(str(dest))
        return
    if content_type.startswith("text/") or "json" in content_type:
        text = payload.decode("utf-8", errors="replace")
        sys.stdout.write(text)
        if text and not text.endswith("\n"):
            sys.stdout.write("\n")
        return
    raise RuntimeError("binary audio result requires -o <path> (or -o - for stdout)")


def _wait_and_fetch(base_url: str, job_id: str, out: str | None) -> int:
    _, headers, payload = _request(
        "GET", f"{base_url}/v1/jobs/{job_id}/result?wait=true"
    )
    _write_result(payload, headers.get("content-type", ""), out)
    return 0


def _print_job(job: dict[str, Any], as_json: bool) -> None:
    if as_json:
        print(json.dumps(job, ensure_ascii=False))
        return
    prio = job.get("priority")
    prio_str = f" priority={prio}" if prio else ""
    pos = job.get("queue_position")
    pos_str = f" queue={pos}" if pos is not None else ""
    err_str = f" error={job['error']}" if job.get("error") else ""
    print(f"{job['id']}  {job['kind']}  {job['status']}{prio_str}{pos_str}{err_str}")


def cmd_stt(args: argparse.Namespace, base_url: str) -> int:
    file_path = Path(args.file)
    if not file_path.is_file():
        raise RuntimeError(f"audio file not found: {file_path}")
    fields = {"language": args.lang, "response_format": args.format}
    if args.prompt:
        fields["prompt"] = args.prompt
    body, content_type = _encode_multipart(fields, "file", file_path)
    _, _, resp_body = _request(
        "POST",
        f"{base_url}/v1/jobs/stt",
        data=body,
        headers={
            "Content-Type": content_type,
            "X-Speech-Priority": "high",
        },
    )
    job = json.loads(resp_body.decode("utf-8"))
    if args.wait:
        return _wait_and_fetch(base_url, job["id"], args.output)
    _print_job(job, args.json)
    return 0


def cmd_tts(args: argparse.Namespace, base_url: str) -> int:
    if args.text == "-":
        text = sys.stdin.read()
    else:
        text = args.text
    if not text.strip():
        raise RuntimeError("text must not be empty")

    req_body: dict[str, Any] = {
        "input": text,
        "response_format": args.format,
        "speed": args.speed,
    }
    if args.voice:
        req_body["voice"] = args.voice
    if args.lang:
        req_body["language"] = args.lang

    _, _, resp_body = _request(
        "POST",
        f"{base_url}/v1/jobs/tts",
        data=json.dumps(req_body).encode("utf-8"),
        headers={
            "Content-Type": "application/json",
            "X-Speech-Priority": "high",
        },
    )
    job = json.loads(resp_body.decode("utf-8"))
    if args.wait:
        return _wait_and_fetch(base_url, job["id"], args.output)
    _print_job(job, args.json)
    return 0


def cmd_jobs(args: argparse.Namespace, base_url: str) -> int:
    _, _, resp_body = _request("GET", f"{base_url}/v1/jobs", timeout=30.0)
    data = json.loads(resp_body.decode("utf-8"))
    if args.json:
        print(json.dumps(data, ensure_ascii=False, indent=2))
        return 0
    jobs = data.get("jobs", [])
    if not jobs:
        print("no jobs")
        return 0
    now = time.time()
    for job in jobs:
        age = max(0, int(now - job.get("created_at", now)))
        prio = job.get("priority", "")
        prio_str = f"  {prio:<4}" if prio else ""
        pos = job.get("queue_position")
        pos_str = f" pos={pos}" if pos is not None else ""
        err = f" err={job['error']}" if job.get("error") else ""
        print(
            f"{job['id']}  {job['kind']:<3}  {job['status']:<9}{prio_str}  {age:>4}s{pos_str}{err}"
        )
    return 0


def cmd_status(args: argparse.Namespace, base_url: str) -> int:
    _, _, resp_body = _request("GET", f"{base_url}/v1/jobs/{args.job_id}", timeout=30.0)
    job = json.loads(resp_body.decode("utf-8"))
    _print_job(job, args.json)
    return 0


def cmd_result(args: argparse.Namespace, base_url: str) -> int:
    query = "?wait=true" if args.wait else ""
    _, headers, payload = _request(
        "GET", f"{base_url}/v1/jobs/{args.job_id}/result{query}"
    )
    _write_result(payload, headers.get("content-type", ""), args.output)
    return 0


def cmd_cancel(args: argparse.Namespace, base_url: str) -> int:
    _, _, resp_body = _request(
        "DELETE", f"{base_url}/v1/jobs/{args.job_id}", timeout=30.0
    )
    job = json.loads(resp_body.decode("utf-8"))
    _print_job(job, args.json)
    return 0


def cmd_voices(args: argparse.Namespace, base_url: str) -> int:
    _, _, resp_body = _request("GET", f"{base_url}/v1/voices", timeout=30.0)
    data = json.loads(resp_body.decode("utf-8"))
    if args.json:
        print(json.dumps(data, ensure_ascii=False, indent=2))
        return 0
    defaults = set(data.get("defaults", {}).values())
    for v in data.get("voices", []):
        star = " (default)" if v["id"] in defaults else ""
        print(f"{v['id']:<12}  {v['lang']}  {v['accent']:<2}  {v['gender']:<6}{star}")
    return 0


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="speech",
        description="CLI for the polpetta STT/TTS service (defaults to async jobs).",
    )
    parser.add_argument(
        "--url",
        help="Override service URL (default: $SPEECH_URL or http://10.0.1.38:8000)",
    )
    parser.add_argument(
        "--json",
        action="store_true",
        help="Print JSON output for job metadata/listings",
    )
    sub = parser.add_subparsers(dest="command", required=True)

    p_stt = sub.add_parser(
        "stt", help="Transcribe an audio file (returns job ID unless --wait)"
    )
    p_stt.add_argument(
        "file", help="Path to audio file (mp3, wav, ogg, opus, m4a, webm, flac, ...)"
    )
    p_stt.add_argument(
        "--lang",
        default="auto",
        choices=["auto", "en", "it"],
        help="Language (default: auto)",
    )
    p_stt.add_argument(
        "--format",
        default="text",
        choices=["text", "json", "verbose_json", "srt", "vtt"],
    )
    p_stt.add_argument("--prompt", help="Optional initial prompt hint for Whisper")
    p_stt.add_argument(
        "--wait",
        action="store_true",
        help="Wait for job completion and output transcript",
    )
    p_stt.add_argument(
        "-o", "--output", help="Write transcript to file when used with --wait"
    )
    p_stt.set_defaults(func=cmd_stt)

    p_tts = sub.add_parser(
        "tts", help="Synthesize speech from text (returns job ID unless --wait)"
    )
    p_tts.add_argument("text", help="Text to speak, or '-' to read from stdin")
    p_tts.add_argument(
        "-v", "--voice", help="Voice ID (e.g. af_heart, if_sara, im_nicola)"
    )
    p_tts.add_argument(
        "--lang",
        choices=["en", "it"],
        help="Language (selects default voice if -v omitted)",
    )
    p_tts.add_argument(
        "--speed", type=float, default=1.0, help="Speech speed 0.5..2.0 (default: 1.0)"
    )
    p_tts.add_argument(
        "--format", default="mp3", choices=["mp3", "wav", "opus", "flac", "aac", "pcm"]
    )
    p_tts.add_argument(
        "--wait", action="store_true", help="Wait for job completion and write audio"
    )
    p_tts.add_argument(
        "-o",
        "--output",
        help="Output file path (required for binary audio with --wait; '-' for stdout)",
    )
    p_tts.set_defaults(func=cmd_tts)

    p_jobs = sub.add_parser("jobs", help="List queued, running, and recent jobs")
    p_jobs.set_defaults(func=cmd_jobs)

    p_status = sub.add_parser("status", help="Show status and queue position of a job")
    p_status.add_argument("job_id")
    p_status.set_defaults(func=cmd_status)

    p_res = sub.add_parser("result", help="Fetch result of a completed job")
    p_res.add_argument("job_id")
    p_res.add_argument(
        "--wait", action="store_true", help="Wait if job is still queued or running"
    )
    p_res.add_argument("-o", "--output", help="Output file path ('-' for stdout)")
    p_res.set_defaults(func=cmd_result)

    p_cancel = sub.add_parser("cancel", help="Cancel a queued or running job")
    p_cancel.add_argument("job_id")
    p_cancel.set_defaults(func=cmd_cancel)

    p_voices = sub.add_parser(
        "voices", help="List available English and Italian TTS voices"
    )
    p_voices.set_defaults(func=cmd_voices)

    return parser


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    base_url = resolve_url(args.url)
    try:
        return args.func(args, base_url)
    except RuntimeError as exc:
        print(f"speech: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
