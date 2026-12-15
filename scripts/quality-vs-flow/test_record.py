"""Tests for record.py (no microphone or real ffmpeg)."""

from __future__ import annotations

import array

import io
import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock
import wave

HERE = Path(__file__).resolve().parent
sys.dont_write_bytecode = True
sys.path.insert(0, str(HERE))

import record  # noqa: E402

FAKE_FFMPEG = "/fake/ffmpeg"


def write_kept(path: Path, seconds: float) -> None:
    """A clip the recorder accepted earlier: audio plus the line it was recorded for."""
    write_wav(path, seconds)
    spoken = next(sample["spoken"] for sample in SAMPLES["samples"] if sample["id"] == path.stem)
    path.with_suffix(".txt").write_text(spoken, encoding="utf-8")


def write_wav(path: Path, seconds: float) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    frames = max(1, int(16000 * seconds))
    with wave.open(str(path), "wb") as audio:
        audio.setnchannels(1)
        audio.setsampwidth(2)
        audio.setframerate(16000)
        audio.writeframes(b"\x00\x00" * frames)


SAMPLES = {
    "samples": [
        {"id": "a-01", "category": "accent", "spoken": "hello one", "expected": "hello one"},
        {"id": "b-02", "category": "names", "spoken": "hello two", "expected": "hello two"},
    ]
}


class BrokenPipeStdin:
    def write(self, data):
        raise BrokenPipeError

    def flush(self):
        raise BrokenPipeError


class FakePopen:
    """Writes a wav to ffmpeg's output path when wait() is called."""

    durations: list[float] = [1.0]
    fail: bool = False
    calls = 0
    broken_pipe_on_quit: bool = False

    def __init__(self, cmd, stdin=None, stderr=subprocess.PIPE, **kwargs):
        self.cmd = cmd
        self.returncode = 0
        self.stderr = io.BytesIO(b"")
        if FakePopen.broken_pipe_on_quit and stdin is subprocess.PIPE:
            self.stdin = BrokenPipeStdin()
        else:
            self.stdin = io.BytesIO() if stdin is not subprocess.PIPE else io.BytesIO()
        self._path = Path(cmd[-1])

    def wait(self, timeout=None):
        idx = FakePopen.calls
        FakePopen.calls += 1
        if FakePopen.fail and idx == 0:
            self.returncode = 1
            self.stderr = io.BytesIO(b"avfoundation: permission denied")
            return 1
        seconds = FakePopen.durations[idx] if idx < len(FakePopen.durations) else 1.0
        if self.returncode == 0:
            write_wav(self._path, seconds)
        return self.returncode

    def terminate(self):
        self.returncode = -9


@mock.patch.object(record.shutil, "which", return_value=FAKE_FFMPEG)
class RecordTests(unittest.TestCase):
    def setUp(self):
        FakePopen.calls = 0
        FakePopen.fail = False
        FakePopen.durations = [1.0]
        FakePopen.broken_pipe_on_quit = False

    def test_build_ffmpeg_command(self, _which):
        cmd = record.build_ffmpeg_command(":0", "/tmp/x.wav")
        self.assertEqual(
            cmd,
            [
                "ffmpeg",
                "-hide_banner",
                "-loglevel",
                "error",
                "-f",
                "avfoundation",
                "-i",
                ":0",
                "-ac",
                "1",
                "-ar",
                "16000",
                "-sample_fmt",
                "s16",
                "-y",
                "/tmp/x.wav",
            ],
        )

    def test_discover_paces_order(self, _which):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for name in ("zebra", "slow", "normal", "fast", "other"):
                (root / name).mkdir()
            self.assertEqual(
                record.discover_paces(root),
                ["normal", "fast", "slow", "other", "zebra"],
            )

    def test_write_manifest_lists_all_samples_and_paces(self, _which):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            write_kept(root / "normal" / "a-01.wav", 1.0)
            write_kept(root / "fast" / "b-02.wav", 1.0)
            record.write_manifest(root, SAMPLES["samples"])
            raw = (root / "manifest.json").read_text(encoding="utf-8")
            data = json.loads(raw)
            self.assertEqual(len(data), 2)
            self.assertEqual([e["id"] for e in data], ["a-01", "b-02"])
            self.assertEqual([e["voice"] for e in data], ["normal", "fast"])
            self.assertTrue(all(Path(e["audio"]).is_file() for e in data))

    def test_manifest_not_shrunk_by_only_and_paces(self, _which):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            samples_path = root / "samples.json"
            samples_path.write_text(json.dumps(SAMPLES), encoding="utf-8")
            write_kept(root / "normal" / "a-01.wav", 1.0)
            write_kept(root / "normal" / "b-02.wav", 1.0)
            write_kept(root / "fast" / "a-01.wav", 1.0)

            def boom(_):
                raise AssertionError("should not prompt when clips exist")

            rc = record.main(
                [
                    "--samples",
                    str(samples_path),
                    "--out",
                    str(root),
                    "--paces",
                    "normal",
                    "--only",
                    "a-01",
                ],
                input_fn=boom,
                popen=FakePopen,
            )
            self.assertEqual(rc, 0)
            manifest = json.loads((root / "manifest.json").read_text(encoding="utf-8"))
            self.assertEqual(len(manifest), 3)
            ids = [e["id"] for e in manifest]
            self.assertEqual(ids, ["a-01", "b-02", "a-01"])
            voices = [e["voice"] for e in manifest]
            self.assertEqual(voices, ["normal", "normal", "fast"])

    def test_skip_existing_without_redo(self, _which):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            samples_path = root / "samples.json"
            samples_path.write_text(json.dumps(SAMPLES), encoding="utf-8")
            write_kept(root / "normal" / "a-01.wav", 1.0)
            write_kept(root / "normal" / "b-02.wav", 1.0)

            def boom(_):
                raise AssertionError("should not prompt when clips exist")

            rc = record.main(
                ["--samples", str(samples_path), "--out", str(root), "--paces", "normal"],
                input_fn=boom,
                popen=FakePopen,
            )
            self.assertEqual(rc, 0)
            self.assertEqual(FakePopen.calls, 0)

    def test_too_short_reprompts_and_never_touches_accepted_wav(self, _which):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            samples_path = root / "samples.json"
            samples_path.write_text(
                json.dumps({"samples": [SAMPLES["samples"][0]]}),
                encoding="utf-8",
            )
            existing = root / "normal" / "a-01.wav"
            write_wav(existing, 0.2)
            FakePopen.durations = [0.1, 1.0]
            inputs = iter(["", "", "", "", "", ""])

            rc = record.main(
                [
                    "--samples",
                    str(samples_path),
                    "--out",
                    str(root),
                    "--paces",
                    "normal",
                    "--redo",
                ],
                input_fn=lambda _prompt="": next(inputs),
                popen=FakePopen,
            )
            self.assertEqual(rc, 0)
            self.assertEqual(FakePopen.calls, 2)
            self.assertTrue(existing.is_file())
            self.assertGreaterEqual(record.wav_seconds(existing), 1.0)
            manifest = json.loads((root / "manifest.json").read_text(encoding="utf-8"))
            self.assertEqual(len(manifest), 1)

    def test_redo_rejected_short_keeps_previous_wav(self, _which):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            samples_path = root / "samples.json"
            samples_path.write_text(
                json.dumps({"samples": [SAMPLES["samples"][0]]}),
                encoding="utf-8",
            )
            dest = root / "normal" / "a-01.wav"
            write_wav(dest, 1.0)
            original = dest.read_bytes()
            FakePopen.durations = [0.1]
            inputs = iter(["", "", "q"])

            rc = record.main(
                [
                    "--samples",
                    str(samples_path),
                    "--out",
                    str(root),
                    "--paces",
                    "normal",
                    "--redo",
                    "--only",
                    "a-01",
                ],
                input_fn=lambda _prompt="": next(inputs),
                popen=FakePopen,
            )
            self.assertEqual(rc, record.QUIT_EARLY)
            self.assertEqual(dest.read_bytes(), original)

    def test_quit_at_header_keeps_manifest(self, _which):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            samples_path = root / "samples.json"
            samples_path.write_text(json.dumps(SAMPLES), encoding="utf-8")
            inputs = iter(["", "", "", "q"])

            rc = record.main(
                ["--samples", str(samples_path), "--out", str(root), "--paces", "normal"],
                input_fn=lambda _prompt="": next(inputs),
                popen=FakePopen,
            )
            self.assertEqual(rc, record.QUIT_EARLY)
            self.assertTrue((root / "normal" / "a-01.wav").is_file())
            self.assertFalse((root / "normal" / "b-02.wav").exists())
            manifest = json.loads((root / "manifest.json").read_text(encoding="utf-8"))
            self.assertEqual([e["id"] for e in manifest], ["a-01"])

    def test_quit_during_recording_discards_take(self, _which):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            samples_path = root / "samples.json"
            samples_path.write_text(
                json.dumps({"samples": [SAMPLES["samples"][0]]}),
                encoding="utf-8",
            )
            inputs = iter(["", "q"])

            rc = record.main(
                ["--samples", str(samples_path), "--out", str(root), "--paces", "normal"],
                input_fn=lambda _prompt="": next(inputs),
                popen=FakePopen,
            )
            self.assertEqual(rc, record.QUIT_EARLY)
            self.assertFalse((root / "normal" / "a-01.wav").exists())
            self.assertFalse((root / "normal" / "a-01.recording.wav").exists())

    def test_quit_at_keep_prompt_discards_pending_take(self, _which):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            samples_path = root / "samples.json"
            samples_path.write_text(
                json.dumps({"samples": [SAMPLES["samples"][0]]}),
                encoding="utf-8",
            )
            inputs = iter(["", "", "q"])

            rc = record.main(
                ["--samples", str(samples_path), "--out", str(root), "--paces", "normal"],
                input_fn=lambda _prompt="": next(inputs),
                popen=FakePopen,
            )
            self.assertEqual(rc, record.QUIT_EARLY)
            self.assertFalse((root / "normal" / "a-01.wav").exists())

    def test_unknown_keep_input_reprompts(self, _which):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            samples_path = root / "samples.json"
            samples_path.write_text(
                json.dumps({"samples": [SAMPLES["samples"][0]]}),
                encoding="utf-8",
            )
            inputs = iter(["", "", "maybe", "", ""])

            rc = record.main(
                ["--samples", str(samples_path), "--out", str(root), "--paces", "normal"],
                input_fn=lambda _prompt="": next(inputs),
                popen=FakePopen,
            )
            self.assertEqual(rc, 0)
            self.assertTrue((root / "normal" / "a-01.wav").is_file())

    def test_broken_pipe_on_ffmpeg_quit_still_collects_diagnostics(self, _which):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            samples_path = root / "samples.json"
            samples_path.write_text(
                json.dumps({"samples": [SAMPLES["samples"][0]]}),
                encoding="utf-8",
            )
            FakePopen.fail = True
            FakePopen.broken_pipe_on_quit = True
            inputs = iter(["", ""])

            rc = record.main(
                ["--samples", str(samples_path), "--out", str(root), "--paces", "normal"],
                input_fn=lambda _prompt="": next(inputs),
                popen=FakePopen,
            )
            self.assertEqual(rc, 1)


class RecordFfmpegCheckTests(unittest.TestCase):
    @mock.patch.object(record.shutil, "which", return_value=None)
    def test_missing_ffmpeg_exits_2(self, _which):
        rc = record.main(["--samples", "x.json", "--out", "/tmp/out"], popen=FakePopen)
        self.assertEqual(rc, 2)



class SilenceTests(unittest.TestCase):
    def _wav(self, directory, frames):
        path = Path(directory) / "clip.wav"
        with wave.open(str(path), "wb") as audio:
            audio.setnchannels(1)
            audio.setsampwidth(2)
            audio.setframerate(16000)
            audio.writeframes(array.array("h", frames).tobytes())
        return path

    def test_all_zero_take_is_silent(self):
        with tempfile.TemporaryDirectory() as directory:
            self.assertTrue(record.wav_is_silent(self._wav(directory, [0] * 1600)))

    def test_take_with_signal_is_not_silent(self):
        with tempfile.TemporaryDirectory() as directory:
            self.assertFalse(record.wav_is_silent(self._wav(directory, [0, 3, -2] * 500)))



class RecordedTextTests(unittest.TestCase):
    def test_edited_line_is_recorded_again(self):
        with tempfile.TemporaryDirectory() as directory:
            wav = Path(directory) / "a-01.wav"
            write_kept(wav, 1.0)
            self.assertEqual(record.recorded_text(wav), SAMPLES["samples"][0]["spoken"])
            wav.with_suffix(".txt").write_text("an older line", encoding="utf-8")
            self.assertNotEqual(record.recorded_text(wav), SAMPLES["samples"][0]["spoken"])

    def test_manifest_leaves_out_clips_for_an_older_line(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            write_kept(root / "normal" / "a-01.wav", 1.0)
            write_kept(root / "normal" / "b-02.wav", 1.0)
            (root / "normal" / "b-02.txt").write_text("an older line", encoding="utf-8")
            record.write_manifest(root, SAMPLES["samples"])
            data = json.loads((root / "manifest.json").read_text(encoding="utf-8"))
            self.assertEqual([e["id"] for e in data], ["a-01"])


if __name__ == "__main__":
    unittest.main()
