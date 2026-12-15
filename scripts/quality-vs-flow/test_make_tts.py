"""Tests for make_tts.py (no real `say`)."""

from __future__ import annotations

import json
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

HERE = Path(__file__).resolve().parent
sys.dont_write_bytecode = True
sys.path.insert(0, str(HERE))

import make_tts  # noqa: E402

SAMPLES = {
    "samples": [
        {
            "id": "x-01",
            "category": "accent",
            "spoken": "hello world",
            "expected": "Hello world.",
        }
    ]
}


class MakeTtsTests(unittest.TestCase):
    def test_unchanged_spoken_reuses_clip(self):
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp)
            calls: list[tuple[str, Path, str]] = []

            def fake_say(voice, wav_path, spoken):
                calls.append((voice, wav_path, spoken))
                wav_path.write_bytes(b"RIFFwav")

            make_tts.synthesise_clips(out, SAMPLES["samples"], ["Rishi"], say_fn=fake_say)
            self.assertEqual(len(calls), 1)

            make_tts.synthesise_clips(out, SAMPLES["samples"], ["Rishi"], say_fn=fake_say)
            self.assertEqual(len(calls), 1)

    def test_changed_spoken_regenerates_clip(self):
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp)
            calls: list[tuple[str, Path, str]] = []

            def fake_say(voice, wav_path, spoken):
                calls.append((voice, wav_path, spoken))
                wav_path.write_bytes(b"RIFF" + spoken.encode()[:8].ljust(8, b"\x00"))

            make_tts.synthesise_clips(out, SAMPLES["samples"], ["Rishi"], say_fn=fake_say)
            self.assertEqual(len(calls), 1)
            wav = out / "rishi" / "x-01.wav"
            first_bytes = wav.read_bytes()

            updated = {
                "samples": [
                    {**SAMPLES["samples"][0], "spoken": "goodbye world"},
                ]
            }
            make_tts.synthesise_clips(out, updated["samples"], ["Rishi"], say_fn=fake_say)
            self.assertEqual(len(calls), 2)
            self.assertNotEqual(wav.read_bytes(), first_bytes)
            sidecar = make_tts.spoken_sidecar_path(wav)
            self.assertEqual(sidecar.read_text(encoding="utf-8"), "voice: Rishi\ngoodbye world")

    def test_main_manifest_format_unchanged(self):
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp)
            samples_path = Path(tmp) / "samples.json"
            samples_path.write_text(json.dumps(SAMPLES), encoding="utf-8")

            def fake_say(voice, wav_path, spoken):
                wav_path.write_bytes(b"RIFFwav")

            make_tts.main([str(out), "--samples", str(samples_path), "--voices", "Tara"], say_fn=fake_say)

            manifest = json.loads((out / "manifest.json").read_text(encoding="utf-8"))
            self.assertEqual(len(manifest), 1)
            entry = manifest[0]
            self.assertEqual(
                set(entry.keys()),
                {"id", "category", "voice", "spoken", "expected", "audio"},
            )
            self.assertEqual(entry["id"], "x-01")
            self.assertEqual(entry["voice"], "tara")
            self.assertEqual(entry["spoken"], "hello world")


if __name__ == "__main__":
    unittest.main()