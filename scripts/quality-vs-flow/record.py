#!/usr/bin/env python3
"""Interactive mic recorder for quality-vs-flow spoken samples."""

from __future__ import annotations

import argparse
import array
import json
import os
import shutil
import subprocess
import sys
import wave
from pathlib import Path

PACE_HINTS = {
    "normal": "your usual speed",
    "fast": "quick, like you're in a hurry",
    "slow": "slow and deliberate, with pauses",
}

KNOWN_PACES = ("normal", "fast", "slow")
MIN_SECONDS = 0.5
QUIT_EARLY = 3  # exit code: user quit before every clip was recorded
BOLD, RESET = "\033[1m", "\033[0m"


def build_ffmpeg_command(device: str, path: str) -> list[str]:
    return [
        "ffmpeg", "-hide_banner", "-loglevel", "error", "-f", "avfoundation", "-i", device,
        "-ac", "1", "-ar", "16000", "-sample_fmt", "s16", "-y", path,
    ]


def wav_seconds(path: str | Path) -> float:
    with wave.open(str(path), "rb") as audio:
        return audio.getnframes() / audio.getframerate()


def recorded_text(wav: Path) -> str | None:
    """The spoken line a kept clip was recorded for, so edited lines get re-recorded."""
    sidecar = wav.with_suffix(".txt")
    return sidecar.read_text(encoding="utf-8") if sidecar.is_file() else None


def wav_is_silent(path: str | Path) -> bool:
    """True when every sample is zero: macOS records zeros when the terminal lacks mic access."""
    with wave.open(str(path), "rb") as audio:
        if audio.getsampwidth() != 2:
            return False
        samples = array.array("h", audio.readframes(audio.getnframes()))
    return len(samples) > 0 and not any(samples)


def discover_paces(out_dir: str | Path) -> list[str]:
    out = Path(out_dir)
    if not out.is_dir():
        return []
    existing = {entry.name for entry in out.iterdir() if entry.is_dir()}
    ordered = [pace for pace in KNOWN_PACES if pace in existing]
    rest = sorted(existing - set(KNOWN_PACES))
    return ordered + rest


def write_manifest(out_dir: str | Path, samples: list[dict]) -> None:
    out = Path(out_dir)
    paces = discover_paces(out)
    entries: list[dict] = []
    for pace in paces:
        for sample in samples:
            wav = out / pace / f"{sample['id']}.wav"
            # Leave out clips recorded for an older version of the line.
            if wav.is_file() and recorded_text(wav) == sample["spoken"]:
                entries.append({
                    "id": sample["id"],
                    "category": sample["category"],
                    "voice": pace,
                    "audio": str(wav.resolve()),
                })
    manifest = out / "manifest.json"
    tmp = out / ".manifest.json.tmp"
    tmp.write_text(json.dumps(entries, indent=2) + "\n", encoding="utf-8")
    os.replace(tmp, manifest)


def _stop_hard(proc) -> None:
    proc.terminate()
    try:
        proc.wait(timeout=2)
    except subprocess.TimeoutExpired:
        proc.kill()
        proc.wait()


def _send_ffmpeg_quit(proc) -> None:
    if proc.stdin is None:
        return
    try:
        proc.stdin.write(b"q")
        proc.stdin.flush()
    except (BrokenPipeError, OSError):
        pass


def _run_ffmpeg(
    device: str,
    dest: Path,
    popen,
    input_fn,
    *,
    first_clip: bool,
) -> Path | _QuitDuringRecording | bool:
    # Hidden name: sample ids never start with a dot, so this cannot clash with a kept clip.
    tmp = dest.with_name(f".{dest.stem}.recording.wav")
    tmp.parent.mkdir(parents=True, exist_ok=True)
    cmd = build_ffmpeg_command(device, str(tmp))
    try:
        proc = popen(
            cmd,
            stdin=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )
    except FileNotFoundError:
        print("ffmpeg not found. Install with: brew install ffmpeg", file=sys.stderr)
        raise SystemExit(2)

    try:
        response = input_fn("Recording... Enter to stop (q = quit)").strip().lower()
    except BaseException:
        # Ctrl-C or Ctrl-D: never leave ffmpeg holding the mic.
        _send_ffmpeg_quit(proc)
        try:
            proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            _stop_hard(proc)
        tmp.unlink(missing_ok=True)
        raise
    if response == "q":
        _send_ffmpeg_quit(proc)
        try:
            proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            _stop_hard(proc)
        if tmp.is_file():
            tmp.unlink()
        return QUIT_DURING_RECORDING

    _send_ffmpeg_quit(proc)
    try:
        proc.wait(timeout=5)
    except subprocess.TimeoutExpired:
        _stop_hard(proc)

    stderr = proc.stderr.read().decode(errors="replace") if proc.stderr else ""
    if proc.returncode != 0:
        if first_clip and stderr.strip():
            print(stderr.strip(), file=sys.stderr)
        if first_clip:
            print(
                "Give your terminal microphone access in "
                "System Settings > Privacy & Security > Microphone",
                file=sys.stderr,
            )
        if tmp.is_file():
            tmp.unlink()
        return False

    if not tmp.is_file():
        return False
    return tmp


class _QuitDuringRecording:
    """Sentinel: user typed q while ffmpeg was recording."""


QUIT_DURING_RECORDING = _QuitDuringRecording()


def _show_clip_header(pace_i: int, pace_n: int, sample_i: int, sample_n: int, sample: dict, pace: str) -> None:
    print(f"\n[pace {pace_i}/{pace_n}] [{sample_i}/{sample_n}] {sample['id']} ({sample['category']})")
    print(f"  Pace: {PACE_HINTS.get(pace, pace)}")
    print(f"  {BOLD}{sample['spoken']}{RESET}")
    print("Enter = start, s = skip, q = quit")


def main(
    argv: list[str] | None = None,
    *,
    input_fn=input,
    popen=subprocess.Popen,
) -> int | None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--samples", required=True, help="JSON samples file")
    parser.add_argument("--out", required=True, help="Output directory for wav clips")
    parser.add_argument("--paces", default="normal,fast,slow", help="Comma-separated paces")
    parser.add_argument("--only", default="", help="Comma-separated sample ids")
    parser.add_argument("--device", default=":0", help="avfoundation device (default :0)")
    parser.add_argument("--redo", action="store_true", help="Re-record existing clips")
    args = parser.parse_args(argv)

    if shutil.which("ffmpeg") is None:
        print("ffmpeg not found. Install with: brew install ffmpeg", file=sys.stderr)
        return 2

    data = json.loads(Path(args.samples).read_text(encoding="utf-8"))
    all_samples: list[dict] = data["samples"]
    only = {part.strip() for part in args.only.split(",") if part.strip()}
    samples = all_samples
    if only:
        samples = [s for s in all_samples if s["id"] in only]
    paces = [p.strip() for p in args.paces.split(",") if p.strip()]
    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)

    first_recording = True
    pace_n = len(paces)
    sample_n = len(samples)

    for pace_i, pace in enumerate(paces, start=1):
        for sample_i, sample in enumerate(samples, start=1):
            dest = out / pace / f"{sample['id']}.wav"
            if dest.is_file() and not args.redo and recorded_text(dest) == sample["spoken"]:
                continue

            kept = False
            while not kept:
                _show_clip_header(pace_i, pace_n, sample_i, sample_n, sample, pace)
                choice = input_fn("> ").strip().lower()
                if choice == "q":
                    print("Stopped early; run again to continue where you left off.")
                    write_manifest(out, all_samples)
                    return QUIT_EARLY
                if choice == "s":
                    break

                recorded = _run_ffmpeg(args.device, dest, popen, input_fn, first_clip=first_recording)
                if recorded is QUIT_DURING_RECORDING:
                    print("Stopped early; run again to continue where you left off.")
                    write_manifest(out, all_samples)
                    return QUIT_EARLY
                if recorded is False:
                    if first_recording:
                        return 1
                    print("Recording failed; try again.")
                    continue
                first_recording = False
                tmp = recorded

                duration = wav_seconds(tmp)
                print(f"Duration: {duration:.2f} s")
                if wav_is_silent(tmp):
                    print(
                        "Warning: this take is pure silence. Give your terminal microphone access in "
                        "System Settings > Privacy & Security > Microphone, restart it, and redo (r)."
                    )
                if duration < MIN_SECONDS:
                    print(f"Clip is under {MIN_SECONDS} s; please record again.")
                    tmp.unlink(missing_ok=True)
                    continue

                while True:
                    keep = input_fn("Enter = keep, r = redo, q = quit: ").strip().lower()
                    if keep == "q":
                        tmp.unlink(missing_ok=True)
                        print("Stopped early; run again to continue where you left off.")
                        write_manifest(out, all_samples)
                        return QUIT_EARLY
                    if keep == "r":
                        tmp.unlink(missing_ok=True)
                        break
                    if keep == "":
                        dest.with_suffix(".txt").unlink(missing_ok=True)
                        os.replace(tmp, dest)
                        dest.with_suffix(".txt").write_text(sample["spoken"], encoding="utf-8")
                        write_manifest(out, all_samples)
                        kept = True
                        break
    write_manifest(out, all_samples)
    return 0


if __name__ == "__main__":
    raise SystemExit(main() or 0)