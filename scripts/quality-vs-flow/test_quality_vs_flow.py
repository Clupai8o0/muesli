"""Regression tests for the stdlib-only dictation comparison tools."""

import contextlib
import io
import json
from pathlib import Path
import shutil
import sqlite3
import struct
import subprocess
import sys
import tempfile
import unittest
from unittest import mock
import wave


HERE = Path(__file__).resolve().parent
sys.dont_write_bytecode = True
sys.path.insert(0, str(HERE))

import flow_import  # noqa: E402
import score  # noqa: E402


def wav_blob():
    stream = io.BytesIO()
    with wave.open(stream, "wb") as audio:
        audio.setnchannels(1)
        audio.setsampwidth(2)
        audio.setframerate(16000)
        audio.writeframes(b"\x00\x00" * 160)
    return stream.getvalue()


class ScoringTests(unittest.TestCase):
    def test_normalise_required_examples(self):
        examples = {
            "$60,000": ["60000", "dollars"],
            "9:30": ["9", "30"],
            "Wednesday the 12th.": ["wednesday", "the", "12"],
            "fifty thousand": ["50000"],
            "no one": ["no", "one"],
            "O'Sullivan": ["o'sullivan"],
            "Um, uh er ah hmm mm hello!": ["hello"],
            "- Milk\n* Eggs\n• Bread\n1. Coffee\n2) Tea": [
                "milk",
                "eggs",
                "bread",
                "coffee",
                "tea",
            ],
        }
        for text, expected in examples.items():
            with self.subTest(text=text):
                self.assertEqual(score.normalise(text), expected)

    def test_number_compounds_and_inner_punctuation(self):
        examples = {
            "nine thirty": ["9", "30"],
            "twelfth third thirty-first twenty first": ["12", "3", "31", "21"],
            "one hundred and twenty-three thousand four hundred five": [
                "123405",
            ],
            "twelve hundred and thirty": ["1230"],
            "nineteen hundred": ["1900"],
            "zero nineteen forty ninety-nine": ["0", "19", "40", "99"],
            "any one some one every one each one the one": [
                "any",
                "one",
                "some",
                "one",
                "every",
                "one",
                "each",
                "one",
                "the",
                "one",
            ],
            "node.js re-renders 1,234 p.m. a.m.": [
                "node.js",
                "rerenders",
                "1234",
                "pm",
                "am",
            ],
        }
        for text, expected in examples.items():
            with self.subTest(text=text):
                self.assertEqual(score.normalise(text), expected)

    def test_normalise_drops_inner_hyphens(self):
        self.assertEqual(
            score.normalise("stand-up sign-up re-renders"),
            ["standup", "signup", "rerenders"],
        )

    def test_normalise_splits_glued_time_suffixes(self):
        examples = {
            "4pm": ["4", "pm"],
            "7:30am": ["7", "30", "am"],
            "4PM 7:30a.m.": ["4", "pm", "7", "30", "am"],
        }
        for text, expected in examples.items():
            with self.subTest(text=text):
                self.assertEqual(score.normalise(text), expected)

    def test_normalise_dotted_times_and_other_decimals(self):
        examples = {
            "9.30": ["9", "30"],
            "1.00 12.59.": ["1", "00", "12", "59"],
            "9.30pm": ["9", "30", "pm"],
            "3.5": ["3.5"],
            "9.60 123.45 3.500": ["9.60", "123.45", "3.500"],
        }
        for text, expected in examples.items():
            with self.subTest(text=text):
                self.assertEqual(score.normalise(text), expected)

    def test_merge_compounds_both_ways(self):
        left = ["swift", "ui", "uses", "coreml"]
        right = ["swiftui", "uses", "core", "ml"]
        merged = ["swiftui", "uses", "coreml"]
        self.assertEqual(score.merge_compounds(left, right), (merged, merged))
        self.assertEqual(score.merge_compounds(right, left), (merged, merged))
        self.assertEqual(left, ["swift", "ui", "uses", "coreml"])
        self.assertEqual(right, ["swiftui", "uses", "core", "ml"])

    def test_merge_compounds_leaves_nonmatching_pairs(self):
        left, right = ["swift", "code"], ["swiftui"]
        self.assertEqual(score.merge_compounds(left, right), (left, right))
        self.assertEqual(score.merge_compounds(right, left), (right, left))
        self.assertEqual(score.merge_compounds([], right), ([], right))

    def test_score_row_accepts_compounds_for_every_system_and_asr(self):
        variants = ("swift ui uses coreml", "swiftui uses core ml")
        for system in ("flow", "muesli", "other"):
            for output, expected in (variants, variants[::-1]):
                with self.subTest(system=system, output=output):
                    sample = {
                        "category": "technical",
                        "spoken": expected,
                        "expected": expected,
                    }
                    row = {"system": system, "output": output, "raw_asr": output}
                    result = score.score_row(row, sample)
                    self.assertEqual(result["word_edits"], 0)
                    self.assertEqual(result["asr_wer"], 0)

    def test_word_levenshtein(self):
        self.assertEqual(score.levenshtein([], ["a", "b"]), 2)
        self.assertEqual(score.levenshtein(["a", "b"], ["a", "c"]), 1)
        self.assertEqual(score.levenshtein(["a", "b"], ["b"]), 1)
        self.assertEqual(score.levenshtein(["a"], ["a"]), 0)

    def test_char_edits_collapse_blank_lines_but_preserve_formatting(self):
        self.assertEqual(
            score.char_edits(
                "  - Milk\n\n- Eggs\n- Bread  ", "- Milk\n- Eggs\n- Bread"
            ),
            0,
        )
        self.assertEqual(score.char_edits("a\t  b", "a b"), 0)
        self.assertGreater(score.char_edits("a b", "a\nb"), 0)

    def test_list_ok(self):
        self.assertTrue(score.list_ok("Intro\n- Milk\n2) Eggs\n• Bread"))
        self.assertFalse(score.list_ok("- Milk\n- Eggs\n- "))
        self.assertFalse(score.list_ok("Milk, eggs, bread"))
        self.assertFalse(score.list_ok("- a\n- b\n-\nplain paragraph"))

    def test_failed_rows_score_as_empty_and_preserve_asr_wer(self):
        sample = {
            "id": "a",
            "category": "list",
            "spoken": "one two three",
            "expected": "- One\n- Two\n- Three",
        }
        row = {
            "system": "muesli",
            "config": "test",
            "sample_id": "a",
            "output": sample["expected"],
            "raw_asr": "one three",
            "latency_s": None,
            "error": "failed",
        }
        result = score.score_row(row, sample)
        self.assertEqual(result["output"], "")
        self.assertEqual(result["word_edits"], 3)
        self.assertEqual(result["char_edits"], len(sample["expected"]))
        self.assertAlmostEqual(result["asr_wer"], 1 / 3)
        self.assertFalse(result["list_ok"])
        aggregate = score.aggregate([result])
        self.assertEqual(aggregate["failures"], 1)
        self.assertEqual(aggregate["clean_rate"], 0)
        self.assertIsNone(aggregate["latency"]["p50"])

    def test_aggregate_weighting_categories_and_quantiles(self):
        samples = [
            {
                "id": "a",
                "category": "list",
                "spoken": "a b c",
                "expected": "- a\n- b\n- c",
            },
            {"id": "b", "category": "accent", "spoken": "a", "expected": "a"},
        ]
        rows = [
            {
                "system": "muesli",
                "config": "test",
                "sample_id": "a",
                "output": samples[0]["expected"],
                "latency_s": 1,
                "raw_asr": "a b",
                "error": None,
            },
            {
                "system": "muesli",
                "config": "test",
                "sample_id": "b",
                "output": "b",
                "latency_s": 3,
                "raw_asr": None,
                "error": None,
            },
        ]
        summary, _ = score.summarise(samples, rows)
        group = summary["groups"][0]
        overall = group["overall"]
        self.assertEqual(overall["n"], 2)
        self.assertEqual(overall["effort_per_100w"], 25)
        self.assertEqual(overall["clean_rate"], 0.5)
        self.assertAlmostEqual(overall["asr_wer"], 1 / 3)
        self.assertEqual(overall["latency"], {"p50": 2, "p90": 2.8, "max": 3})
        self.assertEqual(group["categories"]["list"]["list_ok_rate"], 1)
        self.assertEqual(group["categories"]["accent"]["latency"]["p90"], 3)

    def test_parity_inclusive_limits_and_missing_latency(self):
        baseline = {"effort_per_100w": 3, "latency": {"p50": 2}}
        candidate = {"effort_per_100w": 5, "latency": {"p50": 2.6}}
        verdict = score.parity_verdict(candidate, baseline)
        self.assertTrue(verdict["near_flow"])
        self.assertEqual(verdict["effort_delta"], 2)
        self.assertAlmostEqual(verdict["p50_delta"], 0.6)
        candidate["effort_per_100w"] = 5.001
        self.assertFalse(
            score.parity_verdict(candidate, baseline)["near_flow"]
        )
        candidate["effort_per_100w"] = 3
        candidate["latency"]["p50"] = 2.601
        self.assertFalse(
            score.parity_verdict(candidate, baseline)["near_flow"]
        )
        candidate["latency"]["p50"] = None
        self.assertIsNone(
            score.parity_verdict(candidate, baseline)["near_flow"]
        )

    def test_parity_uses_shared_samples_and_preserves_overall(self):
        samples = [
            {
                "id": sample_id,
                "category": "accent",
                "spoken": "hello",
                "expected": "Hello.",
            }
            for sample_id in ("a", "b", "c", "d")
        ]
        rows = [
            {
                "system": "flow",
                "config": "flow",
                "sample_id": sample_id,
                "output": "Hello." if sample_id != "c" else "wrong words",
                "latency_s": 1 if sample_id != "c" else 100,
            }
            for sample_id in ("a", "b", "c")
        ]
        rows += [
            {
                "system": "muesli",
                "config": "test",
                "sample_id": sample_id,
                "output": "wrong" if sample_id == "a" else "Hello.",
                "latency_s": 1.2,
            }
            for sample_id in ("a", "b")
        ]
        summary, scored = score.summarise(samples, rows)
        baseline, candidate = summary["groups"]
        parity = candidate["parity"]
        self.assertEqual(parity["effort_delta"], 50)
        self.assertFalse(parity["near_flow"])
        self.assertAlmostEqual(parity["p50_delta"], 0.2)
        self.assertEqual(parity["shared_n"], 2)
        self.assertEqual(parity["excluded"], ["c"])
        self.assertEqual(baseline["overall"]["n"], 3)
        self.assertEqual(candidate["overall"]["n"], 2)
        self.assertGreater(baseline["overall"]["effort_per_100w"], 50)
        report = score.render_report(summary, scored)
        note = (
            "Parity uses only clips both sides have; excluded: "
            "muesli/test: c"
        )
        self.assertIn(note, report)
        self.assertLess(report.index(note), report.index("### Effort"))

        rows.append(
            {
                "system": "muesli",
                "config": "test",
                "sample_id": "d",
                "output": "Hello.",
                "latency_s": 100,
            }
        )
        summary, _ = score.summarise(samples, rows)
        parity = summary["groups"][1]["parity"]
        self.assertEqual(parity["shared_n"], 2)
        self.assertEqual(parity["excluded"], ["c", "d"])
        self.assertEqual(parity["effort_delta"], 50)
        self.assertAlmostEqual(parity["p50_delta"], 0.2)

    def test_parity_without_shared_samples_is_unknown(self):
        samples = [
            {
                "id": sample_id,
                "category": "accent",
                "spoken": "hello",
                "expected": "Hello.",
            }
            for sample_id in ("a", "b")
        ]
        rows = [
            {
                "system": system,
                "config": "test",
                "sample_id": sample_id,
                "output": "Hello.",
                "latency_s": 1,
            }
            for system, sample_id in (("flow", "a"), ("muesli", "b"))
        ]
        summary, scored = score.summarise(samples, rows)
        parity = summary["groups"][1]["parity"]
        self.assertEqual(parity["shared_n"], 0)
        self.assertEqual(parity["excluded"], ["a", "b"])
        self.assertIsNone(parity["near_flow"])
        self.assertIsNone(parity["effort_delta"])
        self.assertIsNone(parity["p50_delta"])
        self.assertIn("no shared clips", score.render_report(summary, scored))

    def test_score_cli_reports_baseline_failures_and_writes_json(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            samples = {
                "samples": [
                    {
                        "id": "x",
                        "category": "accent",
                        "spoken": "hello",
                        "expected": "Hello.",
                    }
                ]
            }
            (root / "samples.json").write_text(json.dumps(samples))
            rows = [
                {
                    "system": "flow",
                    "config": "flow",
                    "sample_id": "x",
                    "output": "Hello.",
                    "latency_s": 1,
                },
                {
                    "system": "muesli",
                    "config": "lite",
                    "sample_id": "x",
                    "output": "Hello.",
                    "latency_s": 1.2,
                },
                {
                    "system": "muesli",
                    "config": "broken",
                    "sample_id": "x",
                    "output": "Hello.",
                    "latency_s": None,
                    "error": "timeout",
                },
            ]
            for name, records in [
                ("flow.jsonl", rows[:1]),
                ("muesli.jsonl", rows[1:]),
            ]:
                (root / name).write_text(
                    "".join(json.dumps(row) + "\n" for row in records)
                )
            command = [
                sys.executable,
                "-B",
                str(HERE / "score.py"),
                "--samples",
                str(root / "samples.json"),
                str(root / "flow.jsonl"),
                str(root / "muesli.jsonl"),
                "--md",
                str(root / "report.md"),
                "--json",
                str(root / "summary.json"),
            ]
            completed = subprocess.run(command, capture_output=True, text=True)
            self.assertEqual(completed.returncode, 0, completed.stderr)
            report = (root / "report.md").read_text()
            self.assertEqual(completed.stdout, report)
            self.assertIn("muesli/lite", report.splitlines()[0])
            self.assertIn("near Flow", report.splitlines()[0])
            self.assertIn("Worst samples", report)
            self.assertIn("Failures", report)
            self.assertIn("timeout", report)
            summary = json.loads((root / "summary.json").read_text())
            self.assertEqual(len(summary["groups"]), 3)
            summary, scored = score.summarise(samples["samples"], rows[1:2])
            self.assertIn(
                "no Flow baseline yet", score.render_report(summary, scored)
            )


class FlowImportTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.database = self.root / "flow.sqlite"
        fixture = json.loads((HERE / "samples.json").read_text())
        self.sample = next(
            s for s in fixture["samples"] if s["id"] == "fix-01"
        )
        self.samples = self.root / "samples.json"
        self.samples.write_text(json.dumps({"samples": [self.sample]}))
        with sqlite3.connect(self.database) as connection:
            self.addCleanup(connection.close)
            connection.execute(
                "CREATE TABLE History (transcriptEntityId TEXT, asrText TEXT, "
                "formattedText TEXT, editedText TEXT, pastedText TEXT, "
                "timestamp TEXT, audio BLOB, e2eLatency FLOAT, "
                "duration FLOAT, isArchived INTEGER, status TEXT)"
            )
            self.insert_row(
                connection, "match", "2026-12-08 09:41:02.123 +00:00"
            )
            self.insert_row(connection, "archived", "2026-12-09 09:41:02", 1)
        self.out = self.root / "flow.jsonl"
        self.audio_dir = self.root / "audio"
        self.manifest = self.root / "manifest.json"

    def insert_row(
        self, connection, row_id, timestamp, archived=0, asr=None, pasted=None
    ):
        connection.execute(
            "INSERT INTO History VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
            (
                row_id,
                self.sample["spoken"] if asr is None else asr,
                "Formatted fallback",
                "Ignored edit",
                self.sample["expected"] if pasted is None else pasted,
                timestamp,
                wav_blob(),
                850,
                3100,
                archived,
                "done",
            ),
        )

    def arguments(self):
        return [
            "--db",
            str(self.database),
            "--samples",
            str(self.samples),
            "--out",
            str(self.out),
            "--audio-dir",
            str(self.audio_dir),
            "--manifest",
            str(self.manifest),
        ]

    def test_import_without_ffmpeg_keeps_original_wav_read_only(self):
        original = self.database.read_bytes()
        with mock.patch.object(flow_import.shutil, "which", return_value=None):
            with contextlib.redirect_stdout(io.StringIO()) as stdout:
                with contextlib.redirect_stderr(io.StringIO()) as stderr:
                    self.assertEqual(flow_import.main(self.arguments()), 0)
        (row,) = [
            json.loads(line) for line in self.out.read_text().splitlines()
        ]
        self.assertEqual(row["system"], "flow")
        self.assertEqual(row["config"], "flow")
        self.assertEqual(row["sample_id"], "fix-01")
        self.assertEqual(row["output"], self.sample["expected"])
        self.assertEqual(row["raw_asr"], self.sample["spoken"])
        self.assertEqual(row["latency_s"], 0.85)
        self.assertEqual(row["audio_s"], 3.1)
        self.assertIsNone(row["asr_s"])
        self.assertIsNone(row["cleanup_s"])
        self.assertIsNone(row["error"])
        self.assertEqual(original, self.database.read_bytes())
        self.assertIn("ffmpeg", stderr.getvalue())
        self.assertIn("2", stdout.getvalue())
        self.assertTrue((self.audio_dir / "fix-01.wav").exists())
        (manifest,) = json.loads(self.manifest.read_text())
        self.assertEqual(
            manifest,
            {
                **self.sample,
                "audio": str((self.audio_dir / "fix-01.wav").resolve()),
            },
        )

    @unittest.skipUnless(shutil.which("ffmpeg"), "ffmpeg is not installed")
    def test_import_cli_exports_pcm_wav_and_manifest(self):
        probe = subprocess.run(
            [shutil.which("ffmpeg"), "-version"],
            capture_output=True,
            text=True,
        )
        if probe.returncode:
            self.skipTest(
                "Installed ffmpeg cannot start: "
                + probe.stderr.splitlines()[0]
            )
        completed = subprocess.run(
            [
                sys.executable,
                "-B",
                str(HERE / "flow_import.py"),
                *self.arguments(),
                "--since",
                "2026-12-08T09:41:02Z",
            ],
            capture_output=True,
            text=True,
        )
        self.assertEqual(completed.returncode, 0, completed.stderr)
        (row,) = [
            json.loads(line) for line in self.out.read_text().splitlines()
        ]
        self.assertEqual(row["latency_s"], 0.85)
        (entry,) = json.loads(self.manifest.read_text())
        self.assertEqual(entry["id"], "fix-01")
        self.assertTrue(Path(entry["audio"]).is_absolute())
        with wave.open(entry["audio"], "rb") as audio:
            self.assertEqual(audio.getnchannels(), 1)
            self.assertEqual(audio.getframerate(), 16000)
            self.assertEqual(audio.getsampwidth(), 2)

    def test_latest_match_since_filter_and_unmatched_summary(self):
        with sqlite3.connect(self.database) as connection:
            self.addCleanup(connection.close)
            self.insert_row(
                connection,
                "new",
                "2026-12-08 12:00:00 +00:00",
                pasted="Latest paste",
            )
            self.insert_row(connection, "old", "2026-12-07 12:00:00 +00:00")
            self.insert_row(
                connection,
                "unmatched",
                "2026-12-08 12:00:00",
                asr="unrelated text",
            )
        with contextlib.redirect_stdout(io.StringIO()) as stdout:
            with mock.patch.object(
                flow_import.shutil, "which", return_value=None
            ):
                with contextlib.redirect_stderr(io.StringIO()):
                    flow_import.main(
                        self.arguments()
                        + [
                            "--since",
                            "2026-12-08T10:00:00+00:00",
                        ]
                    )
        (row,) = [
            json.loads(line) for line in self.out.read_text().splitlines()
        ]
        self.assertEqual(row["output"], "Latest paste")
        self.assertIn("unrelated text", stdout.getvalue())
        with contextlib.redirect_stdout(io.StringIO()):
            flow_import.main(self.arguments() + ["--since", "2027-01-01"])
        self.assertEqual(self.out.read_text(), "")
        self.assertEqual(json.loads(self.manifest.read_text()), [])

    def test_audio_magic_and_seconds(self):
        for blob, extension in [
            (b"RIFFabcd", "wav"),
            (b"OggS", "ogg"),
            (b"\x1aE\xdf\xa3", "webm"),
            (b"ID3", "mp3"),
            (b"\xff\xfb", "mp3"),
            (b"\x00\x00\x00\x18ftyp", "m4a"),
            (b"fLaC", "flac"),
            (b"\x00\x00", "bin"),
        ]:
            with self.subTest(extension=extension):
                self.assertEqual(flow_import.audio_extension(blob), extension)
        self.assertIsNone(flow_import.seconds(None))
        self.assertEqual(flow_import.seconds(30), 30)
        self.assertEqual(flow_import.seconds(850), 0.85)

    def test_failed_conversion_preserves_usable_wav(self):
        self.audio_dir.mkdir()
        failed = subprocess.CompletedProcess(
            [], 1, "", "converter unavailable"
        )
        with mock.patch.object(
            flow_import.shutil, "which", return_value="ffmpeg"
        ):
            with mock.patch.object(
                flow_import.subprocess, "run", return_value=failed
            ):
                with contextlib.redirect_stderr(io.StringIO()):
                    path = flow_import.export_audio(
                        wav_blob(),
                        "fix-01",
                        self.audio_dir,
                    )
        self.assertEqual(path, (self.audio_dir / "fix-01.wav").resolve())
        self.assertEqual(path.read_bytes(), wav_blob())

    def test_missing_ffmpeg_does_not_manifest_a_malformed_wav(self):
        self.audio_dir.mkdir()
        with mock.patch.object(flow_import.shutil, "which", return_value=None):
            with contextlib.redirect_stderr(io.StringIO()):
                path = flow_import.export_audio(
                    b"RIFFnot-a-wave-file", "bad", self.audio_dir
                )
        self.assertIsNone(path)

    def test_copy_retries_a_checkpoint_during_snapshot(self):
        writer = sqlite3.connect(self.database)
        self.addCleanup(writer.close)
        writer.execute("PRAGMA journal_mode=WAL")
        self.insert_row(
            writer, "wal", "2026-12-08 12:00:00",
            pasted="Committed before copy",
        )
        writer.commit()
        original_copy = shutil.copy2
        checkpointed = False

        def checkpoint_after_database_copy(source, destination):
            nonlocal checkpointed
            result = original_copy(source, destination)
            if Path(source) == self.database and not checkpointed:
                writer.execute("PRAGMA wal_checkpoint(TRUNCATE)")
                checkpointed = True
            return result

        with tempfile.TemporaryDirectory() as directory:
            with mock.patch.object(
                flow_import.shutil,
                "copy2",
                side_effect=checkpoint_after_database_copy,
            ):
                copied = flow_import.copy_history(
                    self.database, Path(directory)
                )
            with contextlib.closing(sqlite3.connect(copied)) as connection:
                count = connection.execute(
                    "SELECT count(*) FROM History "
                    "WHERE transcriptEntityId='wal'"
                ).fetchone()[0]
        self.assertTrue(checkpointed)
        self.assertEqual(count, 1)

    def test_raw_pcm_auto_selects_format_by_duration(self):
        self.audio_dir.mkdir()
        expected = struct.pack("<5h", -32768, -16384, 0, 16384, 32767) * 32
        for pcm_format, blob in (
            ("s16le", expected),
            ("f32le", struct.pack("<5f", -1, -0.5, 0, 0.5, 1) * 32),
        ):
            with self.subTest(pcm_format=pcm_format):
                path = flow_import.export_audio(
                    blob, pcm_format, self.audio_dir, duration=0.01
                )
                self.assertEqual(
                    path, (self.audio_dir / f"{pcm_format}.wav").resolve()
                )
                with wave.open(str(path), "rb") as audio:
                    self.assertEqual(audio.getnchannels(), 1)
                    self.assertEqual(audio.getframerate(), 16000)
                    self.assertEqual(audio.getsampwidth(), 2)
                    self.assertEqual(audio.getnframes(), 160)
                    self.assertEqual(audio.readframes(160), expected)

    def test_raw_pcm_auto_skips_unknown_or_mismatched_duration(self):
        self.audio_dir.mkdir()
        for duration in (None, 0, -1, 0.1):
            with self.subTest(duration=duration):
                with contextlib.redirect_stderr(io.StringIO()) as stderr:
                    path = flow_import.export_audio(
                        b"\x00" * 320, "raw", self.audio_dir,
                        duration=duration,
                    )
                self.assertIsNone(path)
                self.assertIn("Warning", stderr.getvalue())
                self.assertIn("raw", stderr.getvalue())
                self.assertFalse((self.audio_dir / "raw.wav").exists())

    def test_raw_pcm_auto_accepts_only_fifteen_percent_duration_error(self):
        self.audio_dir.mkdir()
        for duration, frames, accepted in (
            (1, 13600, True), (1, 18400, True),
            (1, 13599, False), (1, 18401, False),
            (1.005, 13668, True), (1.005, 18492, True),
            (1.005, 13667, False), (1.005, 18493, False),
        ):
            with self.subTest(duration=duration, frames=frames):
                with contextlib.redirect_stderr(io.StringIO()):
                    path = flow_import.export_audio(
                        b"\x00\x00" * frames, str(frames), self.audio_dir,
                        duration=duration,
                    )
                self.assertEqual(path is not None, accepted)

    def test_raw_pcm_auto_accepts_duration_in_seconds_or_milliseconds(self):
        self.audio_dir.mkdir()
        blob = b"\x00\x00" * 16000 * 45
        for duration in (45, 45000):
            with self.subTest(duration=duration):
                path = flow_import.export_audio(
                    blob, f"long-{duration}", self.audio_dir, duration=duration
                )
                self.assertIsNotNone(path)
                with wave.open(str(path), "rb") as audio:
                    self.assertEqual(audio.getnframes(), 16000 * 45)

    def test_raw_pcm_explicit_format_works_without_duration_or_converters(self):
        self.audio_dir.mkdir()
        for pcm_format, blob in (
            ("s16le", struct.pack("<h", 16384)),
            ("f32le", struct.pack("<f", 0.5)),
        ):
            with self.subTest(pcm_format=pcm_format):
                with mock.patch.object(
                    flow_import.subprocess, "run",
                    side_effect=AssertionError("Raw PCM must not use a converter"),
                ):
                    path = flow_import.export_audio(
                        blob, pcm_format, self.audio_dir, pcm_format=pcm_format
                    )
                with wave.open(str(path), "rb") as audio:
                    self.assertEqual(audio.readframes(1), struct.pack("<h", 16384))

    def test_import_threads_pcm_format_and_duration_to_audio_export(self):
        with mock.patch.object(
            flow_import, "export_audio", return_value=None
        ) as export:
            with contextlib.redirect_stdout(io.StringIO()):
                flow_import.main(self.arguments() + ["--pcm-format", "s16le"])
        export.assert_called_once_with(
            wav_blob(), "fix-01", self.audio_dir,
            duration=3100, pcm_format="s16le",
        )

    def test_fetches_audio_only_for_winning_rows(self):
        queries = []
        real_connect = sqlite3.connect

        def connect(*args, **kwargs):
            connection = real_connect(*args, **kwargs)
            connection.set_trace_callback(queries.append)
            return connection

        with mock.patch.object(
            flow_import.sqlite3, "connect", side_effect=connect
        ):
            with mock.patch.object(
                flow_import, "export_audio", return_value=None
            ):
                with contextlib.redirect_stdout(io.StringIO()):
                    flow_import.main(self.arguments())
        selects = [
            query.lower()
            for query in queries
            if query.lower().startswith("select")
        ]
        self.assertNotIn("audio", selects[0])
        self.assertEqual(sum("select audio " in query for query in selects), 1)

    def test_lock_fallback_copies_database_wal_and_shm_read_only(self):
        writer = sqlite3.connect(self.database)
        self.addCleanup(writer.close)
        writer.execute("PRAGMA journal_mode=WAL")
        self.insert_row(writer, "wal", "2026-12-08 12:00:00", pasted="In WAL")
        writer.commit()
        real_connect = sqlite3.connect
        attempts = []

        def connect(database, **kwargs):
            attempts.append(database)
            self.assertTrue(kwargs["uri"])
            self.assertTrue(database.endswith("?mode=ro"))
            if len(attempts) == 1:
                raise sqlite3.OperationalError("database is locked")
            self.assertNotEqual(attempts[0], database)
            return real_connect(database, **kwargs)

        with mock.patch.object(
            flow_import.sqlite3, "connect", side_effect=connect
        ):
            with mock.patch.object(
                flow_import.shutil, "copy2", wraps=shutil.copy2
            ) as copy:
                with mock.patch.object(
                    flow_import, "export_audio", return_value=None
                ):
                    with contextlib.redirect_stdout(io.StringIO()):
                        with contextlib.redirect_stderr(io.StringIO()):
                            flow_import.main(self.arguments())
        self.assertEqual(len(attempts), 2)
        self.assertEqual(copy.call_count, 3)
        (row,) = [
            json.loads(line) for line in self.out.read_text().splitlines()
        ]
        self.assertEqual(row["output"], "In WAL")

    def test_latest_row_wins_including_subsecond_timestamps(self):
        with sqlite3.connect(self.database) as connection:
            self.addCleanup(connection.close)
            self.insert_row(
                connection,
                "new",
                "2026-12-08 09:41:02.999 +00:00",
                pasted="Latest",
            )
            self.insert_row(
                connection,
                "older",
                "2026-12-08 09:41:02.001 +00:00",
                pasted="Older",
            )
        with mock.patch.object(flow_import.shutil, "which", return_value=None):
            with contextlib.redirect_stdout(io.StringIO()):
                with contextlib.redirect_stderr(io.StringIO()):
                    flow_import.main(self.arguments())
        (row,) = [
            json.loads(line) for line in self.out.read_text().splitlines()
        ]
        self.assertEqual(row["output"], "Latest")

    def test_timestamp_normalisation(self):
        self.assertEqual(
            flow_import.normalise_timestamp("2026-12-08 09:41:02.123 +00:00"),
            "2026-12-08 09:41:02",
        )
        self.assertEqual(
            flow_import.normalise_timestamp("2026-12-08T20:41:02+11:00"),
            "2026-12-08 09:41:02",
        )


if __name__ == "__main__":
    unittest.main()
