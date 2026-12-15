"""Import comparison dictations from Wispr Flow's read-only history."""

import argparse
from contextlib import contextmanager, ExitStack
from datetime import datetime, timezone
import json
from pathlib import Path
import shutil
import sqlite3
import struct
import subprocess
import sys
import tempfile
import wave


sys.dont_write_bytecode = True
from score import levenshtein, normalise  # noqa: E402


def normalise_timestamp(value):
    """Compare ISO dates in UTC, ignoring fractional seconds."""
    value = value.strip().replace("Z", "+00:00")
    value = value.replace(" +", "+").replace(" -", "-")
    parsed = datetime.fromisoformat(value)
    if parsed.tzinfo is not None:
        parsed = parsed.astimezone(timezone.utc)
    return parsed.strftime("%Y-%m-%d %H:%M:%S")


def _read_history(path):
    connection = sqlite3.connect(
        path.resolve().as_uri() + "?mode=ro", uri=True
    )
    try:
        connection.row_factory = sqlite3.Row
        connection.execute("BEGIN")
        rows = [
            dict(row)
            for row in connection.execute(
                "SELECT rowid AS history_rowid, transcriptEntityId, asrText, "
                "formattedText, editedText, pastedText, timestamp, "
                "e2eLatency, duration, isArchived, status FROM History"
            )
        ]
    except BaseException:
        connection.close()
        raise
    return connection, rows


def copy_history(path, directory):
    """Copy stable DB/WAL/SHM files, retrying commits and checkpoints."""
    sources = [Path(str(path) + suffix) for suffix in ("", "-wal", "-shm")]

    def fingerprints():
        result = []
        for source in sources:
            try:
                info = source.stat()
                result.append((info.st_dev, info.st_ino, info.st_size,
                               info.st_mtime_ns, info.st_ctime_ns))
            except FileNotFoundError:
                result.append(None)
        return result

    for _ in range(3):
        before = fingerprints()
        if before[0] is None:
            raise FileNotFoundError(path)
        try:
            for source, fingerprint in zip(sources, before):
                destination = directory / source.name
                if fingerprint is None:
                    destination.unlink(missing_ok=True)
                else:
                    shutil.copy2(source, destination)
        except FileNotFoundError:
            continue
        if before == fingerprints():
            return directory / path.name
    raise sqlite3.OperationalError(
        "Flow history kept changing while copied; retry when history is idle"
    )


@contextmanager
def read_history(path):
    """Keep a read snapshot open; copy WAL sidecars on access failures."""
    with ExitStack() as stack:
        try:
            connection, rows = _read_history(path)
        except sqlite3.OperationalError as error:
            message = str(error).lower()
            if (
                not any(
                    word in message
                    for word in (
                        "locked",
                        "busy",
                        "readonly",
                        "read-only",
                        "unable to open",
                    )
                )
                or not path.is_file()
            ):
                raise
            print(
                "Warning: WAL/read-only failure; reading a temporary copy.",
                file=sys.stderr,
            )
            directory = stack.enter_context(
                tempfile.TemporaryDirectory(prefix="flow-history-")
            )
            copied = copy_history(path, Path(directory))
            connection, rows = _read_history(copied)
        stack.callback(connection.close)
        yield connection, rows


def seconds(value):
    if value is None:
        return None
    value = float(value)
    return value / 1000 if value > 30 else value


def audio_extension(blob):
    for magic, extension in (
        (b"RIFF", "wav"),
        (b"OggS", "ogg"),
        (b"\x1aE\xdf\xa3", "webm"),
        (b"ID3", "mp3"),
        (b"\xff\xfb", "mp3"),
        (b"fLaC", "flac"),
    ):
        if blob.startswith(magic):
            return extension
    return "m4a" if blob[4:8] == b"ftyp" else "bin"


def _usable_wav(path):
    try:
        with wave.open(str(path), "rb") as audio:
            if (
                audio.getnchannels() == 1
                and audio.getframerate() == 16000
                and audio.getsampwidth() == 2
                and audio.getcomptype() == "NONE"
            ):
                return path.resolve()
    except (OSError, EOFError, wave.Error):
        pass
    return None


def _afconvert(source, destination):
    """macOS fallback when ffmpeg is missing or broken (wav, m4a, mp3, flac)."""
    afconvert = shutil.which("afconvert")
    if afconvert is None or source.suffix == ".bin":
        return None
    temporary = destination.with_suffix(".afconvert.wav")
    completed = subprocess.run(
        [afconvert, "-f", "WAVE", "-d", "LEI16@16000", "-c", "1", str(source), str(temporary)],
        capture_output=True,
        text=True,
    )
    if completed.returncode == 0 and _usable_wav(temporary):
        temporary.replace(destination)
        return destination.resolve()
    temporary.unlink(missing_ok=True)
    return None


def export_audio(blob, sample_id, directory, duration=None, pcm_format="auto"):
    extension = audio_extension(blob)
    destination = directory / f"{sample_id}.wav"
    if extension == "bin":
        if pcm_format == "auto":
            # Allow float rounding at the inclusive 15% boundaries.
            # Flow's duration unit is not documented, so accept seconds or
            # milliseconds; the two are 1000x apart, the formats only 2x.
            spans = (
                [float(duration), float(duration) / 1000]
                if duration is not None and float(duration) > 0
                else []
            )
            formats = sorted({
                fmt
                for span in spans
                for fmt, byte_rate in (("f32le", 64000), ("s16le", 32000))
                if abs(len(blob) / (span * byte_rate) - 1) <= 0.15 + 1e-12
            })
            if len(formats) != 1:
                print(
                    f"Warning: cannot determine PCM format for {sample_id} "
                    f"from duration {duration!r}; skipping audio.",
                    file=sys.stderr,
                )
                return None
            pcm_format = formats[0]
        width = 4 if pcm_format == "f32le" else 2
        if len(blob) % width:
            print(
                f"Warning: incomplete {pcm_format} sample for {sample_id}; "
                "skipping audio.",
                file=sys.stderr,
            )
            return None
        if pcm_format == "f32le":
            try:
                pcm = bytearray(len(blob) // 2)
                samples = struct.iter_unpack("<f", blob)
                for index, (value,) in enumerate(samples):
                    struct.pack_into(
                        "<h",
                        pcm,
                        index * 2,
                        max(-32768, min(32767, round(value * 32768))),
                    )
                blob = pcm
            except (ValueError, OverflowError):
                print(
                    f"Warning: invalid f32le samples for {sample_id}; "
                    "skipping audio.",
                    file=sys.stderr,
                )
                return None
        with wave.open(str(destination), "wb") as audio:
            audio.setnchannels(1)
            audio.setsampwidth(2)
            audio.setframerate(16000)
            audio.writeframes(blob)
        return destination.resolve()
    source = directory / f"{sample_id}.{extension}"
    source.write_bytes(blob)
    ffmpeg = shutil.which("ffmpeg")
    if ffmpeg is None:
        print(
            f"Warning: ffmpeg missing; trying afconvert for {sample_id}.",
            file=sys.stderr,
        )
        return _afconvert(source, destination) or (_usable_wav(source) if extension == "wav" else None)
    with tempfile.TemporaryDirectory(
        prefix="convert-", dir=directory
    ) as temporary:
        converted = Path(temporary) / "converted.wav"
        completed = subprocess.run(
            [
                ffmpeg,
                "-y",
                "-loglevel",
                "error",
                "-i",
                str(source),
                "-ac",
                "1",
                "-ar",
                "16000",
                "-sample_fmt",
                "s16",
                str(converted),
            ],
            capture_output=True,
            text=True,
        )
        if completed.returncode == 0 and converted.is_file():
            converted.replace(destination)
            return destination.resolve()
        print(
            f"Warning: audio conversion failed for {sample_id}: "
            f"{completed.stderr.strip()[:200]}; trying afconvert",
            file=sys.stderr,
        )
    return _afconvert(source, destination) or (_usable_wav(source) if extension == "wav" else None)


def match_history(rows, samples, since=None):
    sample_words = [
        (sample, normalise(sample["spoken"])) for sample in samples
    ]
    latest = {}
    unmatched = []
    matched = 0
    for row in rows:
        if row["isArchived"] == 1:
            continue
        asr = row["asrText"] or ""
        formatted = row["formattedText"] or ""
        if not asr.strip() and not formatted.strip():
            continue
        try:
            timestamp = normalise_timestamp(row["timestamp"])
        except (ValueError, TypeError, AttributeError):
            print(
                f"Warning: invalid timestamp for {row['transcriptEntityId']}.",
                file=sys.stderr,
            )
            continue
        if since is not None and timestamp < since:
            continue
        words = normalise(asr)
        best, best_similarity = None, -1.0
        for sample, spoken in sample_words:
            denominator = max(len(words), len(spoken))
            similarity = (
                1 - levenshtein(words, spoken) / denominator
                if denominator
                else 0.0
            )
            if similarity > best_similarity:
                best, best_similarity = sample, similarity
        if best is None or best_similarity < 0.5:
            unmatched.append(asr[:60].replace("\n", " "))
            continue
        matched += 1
        # Fractions break ties within the same normalised second.
        precise = datetime.fromisoformat(
            row["timestamp"]
            .strip()
            .replace("Z", "+00:00")
            .replace(" +", "+")
            .replace(" -", "-")
        )
        if precise.tzinfo is None:
            precise = precise.replace(tzinfo=timezone.utc)
        key = precise.astimezone(timezone.utc)
        if best["id"] not in latest or key > latest[best["id"]][0]:
            latest[best["id"]] = (key, row)
    return (
        {sample_id: row for sample_id, (_, row) in latest.items()},
        matched,
        unmatched,
    )


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--db",
        type=Path,
        default=Path(
            "~/Library/Application Support/Wispr Flow/flow.sqlite"
        ).expanduser(),
    )
    parser.add_argument("--since")
    parser.add_argument(
        "--samples",
        type=Path,
        default=Path(__file__).with_name("samples.json"),
    )
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--audio-dir", type=Path, required=True)
    parser.add_argument("--manifest", type=Path, required=True)
    parser.add_argument(
        "--pcm-format", choices=("f32le", "s16le", "auto"), default="auto"
    )
    args = parser.parse_args(argv)
    try:
        database = args.db.expanduser().resolve()
        protected = {
            database,
            Path(str(database) + "-wal"),
            Path(str(database) + "-shm"),
        }
        if (
            args.out.resolve() in protected
            or args.manifest.resolve() in protected
        ):
            raise ValueError(
                "Output paths must not overwrite the Flow database or sidecars"
            )
        since = normalise_timestamp(args.since) if args.since else None
        samples = json.loads(args.samples.read_text(encoding="utf-8"))[
            "samples"
        ]
        for sample in samples:
            sample_id = sample["id"]
            if (
                not sample_id
                or Path(sample_id).name != sample_id
                or sample_id in {".", ".."}
            ):
                raise ValueError(f"Unsafe sample id: {sample_id!r}")
        args.audio_dir.mkdir(parents=True, exist_ok=True)
        results, manifest = [], []
        with read_history(database) as (connection, rows):
            latest, matched, unmatched = match_history(rows, samples, since)
            for sample in samples:
                row = latest.get(sample["id"])
                if row is None:
                    continue
                results.append(
                    {
                        "system": "flow",
                        "config": "flow",
                        "sample_id": sample["id"],
                        "output": row["pastedText"]
                        or row["formattedText"]
                        or row["asrText"],
                        "raw_asr": row["asrText"],
                        "latency_s": seconds(row["e2eLatency"]),
                        "audio_s": seconds(row["duration"]),
                        "asr_s": None,
                        "cleanup_s": None,
                        "error": None,
                    }
                )
                blob = connection.execute(
                    "SELECT audio FROM History WHERE rowid = ?",
                    (row["history_rowid"],),
                ).fetchone()[0]
                if blob:
                    wav = export_audio(
                        blob,
                        sample["id"],
                        args.audio_dir,
                        duration=row["duration"],
                        pcm_format=args.pcm_format,
                    )
                    if wav is not None:
                        manifest.append(
                            {
                                "id": sample["id"],
                                "category": sample["category"],
                                "expected": sample["expected"],
                                "spoken": sample["spoken"],
                                "audio": str(wav),
                            }
                        )
        args.out.parent.mkdir(parents=True, exist_ok=True)
        args.manifest.parent.mkdir(parents=True, exist_ok=True)
        args.out.write_text(
            "".join(
                json.dumps(row, ensure_ascii=False) + "\n" for row in results
            ),
            encoding="utf-8",
        )
        args.manifest.write_text(
            json.dumps(manifest, indent=2, ensure_ascii=False) + "\n",
            encoding="utf-8",
        )
    except (OSError, sqlite3.Error, ValueError, TypeError, KeyError) as error:
        parser.exit(1, f"flow_import: {error}\n")
    print(
        f"Rows read: {len(rows)}; matched: {matched} ({len(latest)} samples); "
        f"unmatched: {len(unmatched)}."
    )
    for text in unmatched:
        print(f"  Unmatched: {text}")
    missing = [
        sample["id"] for sample in samples if sample["id"] not in latest
    ]
    print("Samples with no Flow row: " + (", ".join(missing) or "none"))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
