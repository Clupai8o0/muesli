#!/usr/bin/env python3
"""Synthesise the Phase 3 sample set with macOS `say` and write a runner manifest.

Usage: make_tts.py OUT_DIR [--voices Rishi,Tara,Samantha]

Writes OUT_DIR/<voice>/<id>.wav (16 kHz mono PCM) and OUT_DIR/manifest.json.
Synthetic voices stand in for accents until real recordings exist.
"""
from __future__ import annotations

import argparse
import json
import os
import pathlib
import re
import subprocess
import sys
import tempfile

HERE = pathlib.Path(__file__).resolve().parent


def run_say(voice: str, wav_path: pathlib.Path, spoken: str) -> None:
    subprocess.run(
        [
            "say",
            "-v",
            voice,
            "--data-format=LEI16@16000",
            "-o",
            str(wav_path),
            spoken,
        ],
        check=True,
    )


def spoken_sidecar_path(wav: pathlib.Path) -> pathlib.Path:
    return wav.with_suffix(".txt")


def clip_is_current(wav: pathlib.Path, spoken: str) -> bool:
    sidecar = spoken_sidecar_path(wav)
    return wav.is_file() and sidecar.is_file() and sidecar.read_text(encoding="utf-8") == spoken


def write_spoken_sidecar(wav: pathlib.Path, spoken: str) -> None:
    sidecar = spoken_sidecar_path(wav)
    pending = sidecar.with_name("." + sidecar.name + ".tmp")
    pending.write_text(spoken, encoding="utf-8")
    os.replace(pending, sidecar)


def voice_folder(voice: str) -> str:
    """macOS voice names may hold spaces or brackets; keep only a safe folder name."""
    folder = re.sub(r"[^a-z0-9]+", "-", voice.lower()).strip("-")
    if not folder:
        raise SystemExit(f"Unusable voice name: {voice!r}")
    return folder


def safe_name(value: str, what: str) -> str:
    """Sample ids and voices become file names; refuse anything that could leave the output folder."""
    if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_.-]*", value) or ".." in value:
        raise SystemExit(f"Unsafe {what} for a file name: {value!r}")
    return value


def synthesise_clips(
    out: pathlib.Path,
    samples: list[dict],
    voices: list[str],
    *,
    say_fn=run_say,
) -> list[dict]:
    manifest: list[dict] = []
    for voice in voices:
        folder = out / voice_folder(voice)
        folder.mkdir(parents=True, exist_ok=True)
        for sample in samples:
            wav = folder / f"{safe_name(sample['id'], 'sample id')}.wav"
            spoken = sample["spoken"]
            cache_key = f"voice: {voice}\n{spoken}"
            if not clip_is_current(wav, cache_key):
                # Synthesise beside the old clip and swap only on success, so a failure keeps it.
                # Hidden temp name: sample ids must start with a letter or digit, so no clash.
                handle, name = tempfile.mkstemp(prefix=".", suffix=".wav", dir=folder)
                os.close(handle)
                pending = pathlib.Path(name)
                try:
                    say_fn(voice, pending, spoken)
                except BaseException:
                    pending.unlink(missing_ok=True)
                    raise
                # Drop the old text first, so a failure below can never pair new audio with old text.
                spoken_sidecar_path(wav).unlink(missing_ok=True)
                os.replace(pending, wav)
                write_spoken_sidecar(wav, cache_key)
            manifest.append({
                "id": sample["id"],
                "category": sample["category"],
                "voice": voice.lower(),
                "spoken": spoken,
                "expected": sample["expected"],
                "audio": str(wav),
            })
    return manifest


def main(argv: list[str] | None = None, *, say_fn=run_say) -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("out")
    parser.add_argument("--voices", default="Rishi,Tara,Samantha")
    parser.add_argument("--samples", default=str(HERE / "samples.json"))
    args = parser.parse_args(argv)
    out = pathlib.Path(args.out).resolve()
    samples = json.loads(pathlib.Path(args.samples).read_text(encoding="utf-8"))["samples"]
    voices = [v.strip() for v in args.voices.split(",") if v.strip()]
    manifest = synthesise_clips(out, samples, voices, say_fn=say_fn)
    (out / "manifest.json").write_text(json.dumps(manifest, indent=1))
    print(f"{len(manifest)} clips -> {out / 'manifest.json'}", file=sys.stderr)


if __name__ == "__main__":
    main()