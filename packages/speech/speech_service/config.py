"""Configuration, voice catalog, and language helpers for the speech service."""

from __future__ import annotations

import os
from dataclasses import dataclass
from pathlib import Path

SUPPORTED_LANGUAGES = ("en", "it")

# Curated Kokoro v1.0 voices for English and Italian (all present in voices-v1.0.bin).
VOICES: dict[str, dict[str, str]] = {
    # American English
    "af_heart": {
        "lang": "en",
        "espeak_lang": "en-us",
        "gender": "female",
        "accent": "us",
    },
    "af_bella": {
        "lang": "en",
        "espeak_lang": "en-us",
        "gender": "female",
        "accent": "us",
    },
    "af_nova": {
        "lang": "en",
        "espeak_lang": "en-us",
        "gender": "female",
        "accent": "us",
    },
    "af_alloy": {
        "lang": "en",
        "espeak_lang": "en-us",
        "gender": "female",
        "accent": "us",
    },
    "af_sarah": {
        "lang": "en",
        "espeak_lang": "en-us",
        "gender": "female",
        "accent": "us",
    },
    "af_sky": {
        "lang": "en",
        "espeak_lang": "en-us",
        "gender": "female",
        "accent": "us",
    },
    "am_adam": {"lang": "en", "espeak_lang": "en-us", "gender": "male", "accent": "us"},
    "am_echo": {"lang": "en", "espeak_lang": "en-us", "gender": "male", "accent": "us"},
    "am_michael": {
        "lang": "en",
        "espeak_lang": "en-us",
        "gender": "male",
        "accent": "us",
    },
    "am_onyx": {"lang": "en", "espeak_lang": "en-us", "gender": "male", "accent": "us"},
    # British English
    "bf_emma": {
        "lang": "en",
        "espeak_lang": "en-gb",
        "gender": "female",
        "accent": "gb",
    },
    "bf_alice": {
        "lang": "en",
        "espeak_lang": "en-gb",
        "gender": "female",
        "accent": "gb",
    },
    "bm_fable": {
        "lang": "en",
        "espeak_lang": "en-gb",
        "gender": "male",
        "accent": "gb",
    },
    "bm_george": {
        "lang": "en",
        "espeak_lang": "en-gb",
        "gender": "male",
        "accent": "gb",
    },
    # Italian
    "if_sara": {"lang": "it", "espeak_lang": "it", "gender": "female", "accent": "it"},
    "im_nicola": {"lang": "it", "espeak_lang": "it", "gender": "male", "accent": "it"},
}

DEFAULT_VOICE_BY_LANG: dict[str, str] = {
    "en": "af_heart",
    "it": "if_sara",
}

# Map standard OpenAI TTS voice names to Kokoro voices.
OPENAI_VOICE_ALIASES: dict[str, str] = {
    "alloy": "af_alloy",
    "ash": "am_michael",
    "coral": "af_bella",
    "echo": "am_echo",
    "fable": "bm_fable",
    "nova": "af_nova",
    "onyx": "am_onyx",
    "sage": "bf_emma",
    "shimmer": "af_heart",
}

TTS_FORMATS: dict[str, tuple[str, list[str]]] = {
    "mp3": ("audio/mpeg", ["-c:a", "libmp3lame", "-q:a", "2"]),
    "wav": ("audio/wav", []),
    "opus": ("audio/opus", ["-c:a", "libopus", "-b:a", "64k"]),
    "flac": ("audio/flac", ["-c:a", "flac"]),
    "aac": ("audio/aac", ["-c:a", "aac", "-b:a", "128k"]),
    "pcm": (
        "audio/pcm",
        ["-f", "s16le", "-acodec", "pcm_s16le", "-ar", "24000", "-ac", "1"],
    ),
}

STT_FORMATS = ("text", "json", "verbose_json", "srt", "vtt")


def normalize_lang(lang: str | None, *, allow_auto: bool = False) -> str | None:
    if lang is None:
        return None
    cleaned = lang.strip().lower()
    if not cleaned:
        return None
    if cleaned == "auto":
        if allow_auto:
            return "auto"
        raise ValueError("language 'auto' is only supported for STT")
    if cleaned in ("en", "en-us", "en-gb", "en_us", "en_gb", "english"):
        return "en"
    if cleaned in ("it", "it-it", "it_it", "italian", "italiano"):
        return "it"
    raise ValueError(f"unsupported language {lang!r}; supported languages are: en, it")


def resolve_voice(voice: str | None, lang: str | None = None) -> tuple[str, str]:
    """Resolve a requested voice and optional language to (kokoro_voice, espeak_lang)."""
    norm_lang = normalize_lang(lang, allow_auto=False) if lang else None
    if voice:
        v = voice.strip().lower()
        v = OPENAI_VOICE_ALIASES.get(v, v)
        if v not in VOICES:
            raise ValueError(
                f"unknown voice {voice!r}; use /v1/voices to list available English and Italian voices"
            )
        meta = VOICES[v]
        if norm_lang == "it" and meta["lang"] != "it":
            return v, "it"
        return v, meta["espeak_lang"]

    chosen_lang = norm_lang or "en"
    default_voice = DEFAULT_VOICE_BY_LANG[chosen_lang]
    return default_voice, VOICES[default_voice]["espeak_lang"]


@dataclass(frozen=True)
class Settings:
    host: str
    port: int
    work_dir: Path
    whisper_bin: str
    whisper_model: Path
    kokoro_model: Path
    kokoro_voices: Path
    tts_worker_bin: str
    ffmpeg_bin: str
    job_ttl_seconds: int
    max_jobs: int
    max_store_bytes: int
    max_upload_bytes: int
    max_tts_chars: int
    whisper_threads: int

    @classmethod
    def from_env(cls) -> Settings:
        return cls(
            host=os.environ.get("SPEECH_HOST", "0.0.0.0"),
            port=int(os.environ.get("SPEECH_PORT", "8000")),
            work_dir=Path(os.environ.get("SPEECH_WORK_DIR", "/tmp/speech-jobs")),
            whisper_bin=os.environ.get("SPEECH_WHISPER_BIN", "whisper-cli"),
            whisper_model=Path(
                os.environ.get("SPEECH_WHISPER_MODEL", "/models/whisper.bin")
            ),
            kokoro_model=Path(
                os.environ.get("SPEECH_KOKORO_MODEL", "/models/kokoro-v1.0.onnx")
            ),
            kokoro_voices=Path(
                os.environ.get("SPEECH_KOKORO_VOICES", "/models/voices-v1.0.bin")
            ),
            tts_worker_bin=os.environ.get("SPEECH_TTS_WORKER_BIN", "speech-tts-worker"),
            ffmpeg_bin=os.environ.get("SPEECH_FFMPEG_BIN", "ffmpeg"),
            job_ttl_seconds=int(os.environ.get("SPEECH_JOB_TTL_SECONDS", "3600")),
            max_jobs=int(os.environ.get("SPEECH_MAX_JOBS", "64")),
            max_store_bytes=int(
                os.environ.get("SPEECH_MAX_STORE_BYTES", str(300 * 1024 * 1024))
            ),
            max_upload_bytes=int(
                os.environ.get("SPEECH_MAX_UPLOAD_BYTES", str(100 * 1024 * 1024))
            ),
            max_tts_chars=int(os.environ.get("SPEECH_MAX_TTS_CHARS", "20000")),
            whisper_threads=int(os.environ.get("SPEECH_WHISPER_THREADS", "1")),
        )
