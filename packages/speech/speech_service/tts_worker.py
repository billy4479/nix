#!/usr/bin/env python3
"""Standalone Kokoro-82M ONNX TTS worker subprocess.

Runs one synthesis job and exits so the OS reclaims all ONNX Runtime memory.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import sys
from pathlib import Path

import numpy as np
import onnxruntime as rt
import phonemizer
import soundfile as sf
from phonemizer.backend.espeak.wrapper import EspeakWrapper

SAMPLE_RATE = 24000
MAX_PHONEME_LENGTH = 510


def load_vocab() -> dict[str, int]:
    vocab_path = Path(__file__).parent / "vocab.json"
    with vocab_path.open(encoding="utf-8") as fp:
        return json.load(fp)["vocab"]


def configure_espeak() -> None:
    lib_path = os.environ.get("PHONEMIZER_ESPEAK_LIBRARY")
    data_path = os.environ.get("ESPEAK_DATA_PATH")
    if data_path:
        EspeakWrapper.set_data_path(data_path)
    if lib_path:
        EspeakWrapper.set_library(lib_path)


def split_phonemes(phonemes: str, max_length: int = MAX_PHONEME_LENGTH) -> list[str]:
    """Split phonemes into chunks <= max_length, preferring punctuation then spaces."""
    if len(phonemes) <= max_length:
        return [phonemes] if phonemes else []

    batches: list[str] = []
    # Split on sentence-ending punctuation while keeping the delimiter.
    sentences = re.split(r"([.!?;:]+)", phonemes)
    current = ""
    for part in sentences:
        if not part:
            continue
        if len(current) + len(part) <= max_length:
            current += part
            continue
        if current.strip():
            batches.append(current.strip())
            current = ""
        if len(part) <= max_length:
            current = part
            continue
        # Sentence itself exceeds max_length: split on spaces.
        words = part.split(" ")
        for word in words:
            if not word:
                continue
            if len(word) > max_length:
                if current.strip():
                    batches.append(current.strip())
                    current = ""
                for i in range(0, len(word), max_length):
                    batches.append(word[i : i + max_length])
                continue
            candidate = f"{current} {word}".strip() if current else word
            if len(candidate) <= max_length:
                current = candidate
            else:
                if current.strip():
                    batches.append(current.strip())
                current = word
    if current.strip():
        batches.append(current.strip())
    return batches


def trim_silence(
    audio: np.ndarray, threshold: float = 1e-3, pad: int = 240
) -> np.ndarray:
    idx = np.where(np.abs(audio) > threshold)[0]
    if idx.size == 0:
        return audio
    start = max(0, int(idx[0]) - pad)
    end = min(len(audio), int(idx[-1]) + pad)
    return audio[start:end]


def synthesize(
    text: str,
    model_path: Path,
    voices_path: Path,
    voice_name: str,
    espeak_lang: str,
    speed: float,
    output_wav: Path,
) -> None:
    if not (0.5 <= speed <= 2.0):
        raise ValueError(f"speed must be between 0.5 and 2.0, got {speed}")

    configure_espeak()
    vocab = load_vocab()

    raw_phonemes = phonemizer.phonemize(
        text.strip(),
        language=espeak_lang,
        backend="espeak",
        preserve_punctuation=True,
        with_stress=True,
    )
    cleaned = " ".join("".join(p for p in raw_phonemes if p in vocab).split())
    batches = split_phonemes(cleaned, MAX_PHONEME_LENGTH)
    if not batches:
        raise ValueError("input text produced no speakable phonemes")

    voices = np.load(voices_path)
    if voice_name not in voices:
        raise ValueError(f"voice {voice_name!r} not found in {voices_path}")
    voice_style = voices[voice_name]

    sess_opts = rt.SessionOptions()
    sess_opts.intra_op_num_threads = 1
    sess_opts.inter_op_num_threads = 1
    sess_opts.graph_optimization_level = rt.GraphOptimizationLevel.ORT_ENABLE_BASIC
    sess = rt.InferenceSession(
        str(model_path), sess_options=sess_opts, providers=["CPUExecutionProvider"]
    )

    input_names = {i.name: i.type for i in sess.get_inputs()}
    tokens_key = "input_ids" if "input_ids" in input_names else "tokens"
    speed_dtype = np.int32 if "int" in input_names.get("speed", "float") else np.float32
    speed_val = max(1, round(speed)) if speed_dtype is np.int32 else float(speed)

    parts: list[np.ndarray] = []
    pause = np.zeros(int(0.18 * SAMPLE_RATE), dtype=np.float32)

    for i, batch in enumerate(batches):
        tokens = [vocab[p] for p in batch if p in vocab]
        if not tokens:
            continue
        style = voice_style[min(len(tokens), len(voice_style)) - 1]
        inputs = {
            tokens_key: np.array([[0, *tokens, 0]], dtype=np.int64),
            "style": np.asarray(style, dtype=np.float32),
            "speed": np.array([speed_val], dtype=speed_dtype),
        }
        outputs = sess.run(None, inputs)
        audio = np.asarray(outputs[0], dtype=np.float32).ravel()
        audio = trim_silence(audio)
        parts.append(audio)
        if i + 1 < len(batches):
            parts.append(pause)

    if not parts:
        raise ValueError("synthesis produced empty audio")

    full_audio = np.concatenate(parts)
    sf.write(str(output_wav), full_audio, SAMPLE_RATE, subtype="PCM_16")


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Kokoro-82M ONNX TTS worker")
    parser.add_argument("--model", required=True, type=Path)
    parser.add_argument("--voices", required=True, type=Path)
    parser.add_argument("--voice", required=True)
    parser.add_argument("--espeak-lang", required=True)
    parser.add_argument("--speed", type=float, default=1.0)
    parser.add_argument("--text-file", required=True, type=Path)
    parser.add_argument("--output", required=True, type=Path)
    args = parser.parse_args(argv)

    text = args.text_file.read_text(encoding="utf-8")
    synthesize(
        text=text,
        model_path=args.model,
        voices_path=args.voices,
        voice_name=args.voice,
        espeak_lang=args.espeak_lang,
        speed=args.speed,
        output_wav=args.output,
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
