"""Score dictation JSONL results against the shared synthetic sample set."""

import argparse
import json
from pathlib import Path
import re
import statistics


SMALL = dict(
    zip(
        (
            "zero one two three four five six seven eight nine ten eleven "
            "twelve thirteen fourteen fifteen sixteen seventeen eighteen "
            "nineteen"
        ).split(),
        range(20),
    )
)
TENS = dict(
    zip(
        "twenty thirty forty fifty sixty seventy eighty ninety".split(),
        range(20, 100, 10),
    )
)
ORDINALS = dict(
    zip(
        (
            "first second third fourth fifth sixth seventh eighth ninth tenth "
            "eleventh twelfth thirteenth fourteenth fifteenth sixteenth "
            "seventeenth eighteenth nineteenth twentieth"
        ).split(),
        range(1, 21),
    )
) | {"thirtieth": 30}
NUMBER_WORDS = SMALL | TENS | ORDINALS | {"hundred": 100, "thousand": 1000}
KEEP_ONE_AFTER = {"no", "any", "some", "every", "each", "the"}
FILLERS = {"um", "uh", "er", "ah", "hmm", "mm"}
PUNCTUATION = ".,!?;:\"'()[]{}—–-…"
LIST_MARKER = r"(?:[-*•]|\d+[.)])\s+"


def _under_hundred(tokens, start):
    if start >= len(tokens):
        return None, start
    token = tokens[start]
    if token in SMALL or token in ORDINALS:
        return (SMALL | ORDINALS)[token], start + 1
    if token in TENS:
        value = TENS[token]
        end = start + 1
        if end < len(tokens):
            unit = (SMALL | ORDINALS).get(tokens[end])
            if unit is not None and 1 <= unit <= 9:
                value += unit
                end += 1
        return value, end
    return None, start


def _under_thousand(tokens, start):
    value, end = _under_hundred(tokens, start)
    if start < len(tokens) and tokens[start] == "hundred":
        value, end = 100, start + 1
    elif (
        value is not None
        and 1 <= value <= 99
        and end < len(tokens)
        and tokens[end] == "hundred"
    ):
        value, end = value * 100, end + 1
    else:
        return value, end
    next_start = end + (end < len(tokens) and tokens[end] == "and")
    remainder, next_end = _under_hundred(tokens, next_start)
    if remainder is not None:
        value, end = value + remainder, next_end
    return value, end


def _number(tokens, start):
    value, end = _under_thousand(tokens, start)
    if tokens[start] == "thousand":
        value, end = 1000, start + 1
    elif value is not None and end < len(tokens) and tokens[end] == "thousand":
        value, end = value * 1000, end + 1
    else:
        return value, end
    next_start = end + (end < len(tokens) and tokens[end] == "and")
    remainder, next_end = _under_thousand(tokens, next_start)
    if remainder is not None:
        value, end = value + remainder, next_end
    return value, end


def normalise(text: str) -> list[str]:
    """Return comparable words while retaining meaningful inner punctuation."""
    text = " ".join(
        re.sub(r"^\s*" + LIST_MARKER, "", line)
        for line in text.lower().splitlines()
    )
    text = re.sub(
        r"\$(\d[\d,]*(?:\.\d+)?)",
        lambda match: match[1].replace(",", "") + " dollars",
        text,
    )
    text = re.sub(r"(?<=\d),(?=\d)", "", text)
    text = re.sub(r"(?<=\d):(?=\d)", " ", text)
    text = re.sub(r"\b(\d+)(?:st|nd|rd|th)\b", r"\1", text)
    text = re.sub(r"(?<![a-z])([ap])\.m\.", r"\1m", text)
    text = re.sub(r"(?<=\d)([ap]m)\b", r" \1", text)
    text = re.sub(
        r"(?<![\d.])\b(\d{1,2})\.([0-5]\d)\b(?!\.\d)",
        r"\1 \2",
        text,
    )
    tokens = []
    for word in text.split():
        word = word.strip(PUNCTUATION)
        if not word:
            continue
        parts = word.split("-")
        tokens.extend(
            parts
            if all(p in NUMBER_WORDS for p in parts)
            else [word.replace("-", "")]
        )
    result = []
    index = 0
    while index < len(tokens):
        token = tokens[index]
        if (
            token == "one"
            and index > 0
            and tokens[index - 1] in KEEP_ONE_AFTER
        ):
            result.append(token)
            index += 1
            continue
        value, end = _number(tokens, index)
        if value is None:
            result.append(token)
            index += 1
        else:
            result.append(str(value))
            index = end
    return [token for token in result if token not in FILLERS]


def merge_compounds(left, right):
    """Join adjacent pairs when the other side contains their compound."""
    def merge(words, compounds):
        merged = []
        index = 0
        while index < len(words):
            if (
                index + 1 < len(words)
                and words[index] + words[index + 1] in compounds
            ):
                merged.append(words[index] + words[index + 1])
                index += 2
            else:
                merged.append(words[index])
                index += 1
        return merged

    return merge(left, set(right)), merge(right, set(left))


def levenshtein(left, right):
    """Edit distance for words or strings, with linear working space."""
    if len(left) < len(right):
        left, right = right, left
    previous = list(range(len(right) + 1))
    for i, item in enumerate(left, 1):
        current = [i]
        for j, other in enumerate(right, 1):
            current.append(
                min(
                    current[-1] + 1,
                    previous[j] + 1,
                    previous[j - 1] + (item != other),
                )
            )
        previous = current
    return previous[-1]


def char_edits(output, expected):
    def collapse(text):
        return re.sub(r"\n{2,}", "\n", re.sub(r"[ \t]+", " ", text)).strip()

    return levenshtein(collapse(output), collapse(expected))


def list_ok(output):
    return (
        sum(
            bool(re.match(r"^\s*" + LIST_MARKER + r"\S", line))
            for line in output.splitlines()
        )
        >= 3
    )


def score_row(row, sample):
    failed = row.get("error") is not None
    output = "" if failed else (row.get("output") or "")
    expected = sample["expected"]
    expected_words = normalise(expected)
    spoken_words = normalise(sample["spoken"])
    raw_asr = row.get("raw_asr")
    return {
        **row,
        "output": output,
        "expected": expected,
        "category": sample["category"],
        "word_edits": levenshtein(
            *merge_compounds(normalise(output), expected_words)
        ),
        "char_edits": char_edits(output, expected),
        "expected_words": len(expected_words),
        "expected_chars": len(expected),
        "asr_wer": (
            (
                levenshtein(
                    *merge_compounds(normalise(raw_asr), spoken_words)
                )
                / max(1, len(spoken_words))
            )
            if raw_asr is not None
            else None
        ),
        "list_ok": list_ok(output) if sample["category"] == "list" else None,
        "failed": failed,
    }


def aggregate(rows):
    n = len(rows)
    words = sum(row["expected_words"] for row in rows)
    chars = sum(row["expected_chars"] for row in rows)
    latencies = [
        row["latency_s"] for row in rows if row.get("latency_s") is not None
    ]
    asr = [row["asr_wer"] for row in rows if row["asr_wer"] is not None]
    lists = [row["list_ok"] for row in rows if row["list_ok"] is not None]
    return {
        "n": n,
        "failures": sum(row["failed"] for row in rows),
        "effort_per_100w": (
            (100 * sum(row["word_edits"] for row in rows) / words)
            if words
            else 0.0
        ),
        "fmt_per_100c": (
            (100 * sum(row["char_edits"] for row in rows) / chars)
            if chars
            else 0.0
        ),
        "clean_rate": (
            sum(row["word_edits"] == 0 for row in rows) / n if n else 0
        ),
        "asr_wer": statistics.mean(asr) if asr else None,
        "list_ok_rate": statistics.mean(lists) if lists else None,
        "latency": {
            "p50": statistics.median(latencies) if latencies else None,
            "p90": (
                statistics.quantiles(latencies, n=10, method="inclusive")[8]
                if len(latencies) > 1
                else latencies[0] if latencies else None
            ),
            "max": max(latencies) if latencies else None,
        },
    }


def parity_verdict(candidate, baseline):
    effort_delta = candidate["effort_per_100w"] - baseline["effort_per_100w"]
    p50, base_p50 = candidate["latency"]["p50"], baseline["latency"]["p50"]
    return {
        "near_flow": (
            (
                candidate["effort_per_100w"]
                <= baseline["effort_per_100w"] + 2.0
                and p50 <= base_p50 * 1.25 + 0.1
            )
            if p50 is not None and base_p50 is not None
            else None
        ),
        "effort_delta": effort_delta,
        "p50_delta": (
            p50 - base_p50
            if p50 is not None and base_p50 is not None
            else None
        ),
    }


def _rank(group):
    latency = group["overall"]["latency"]["p50"]
    return (
        group["overall"]["effort_per_100w"],
        latency if latency is not None else float("inf"),
        group["system"],
        group["config"],
    )


def summarise(samples, results, baseline="flow"):
    by_id = {sample["id"]: sample for sample in samples}
    scored = []
    grouped = {}
    for row in results:
        if row["sample_id"] not in by_id:
            raise ValueError(f"Unknown sample_id: {row['sample_id']}")
        scored_row = score_row(row, by_id[row["sample_id"]])
        scored.append(scored_row)
        grouped.setdefault((row["system"], row["config"]), []).append(
            scored_row
        )
    groups = []
    for (system, config), rows in sorted(grouped.items()):
        groups.append(
            {
                "system": system,
                "config": config,
                "overall": aggregate(rows),
                "categories": {
                    category: aggregate(
                        [row for row in rows if row["category"] == category]
                    )
                    for category in sorted({row["category"] for row in rows})
                },
            }
        )
    baselines = [group for group in groups if group["system"] == baseline]
    base = min(baselines, key=_rank) if baselines else None
    for group in groups:
        group["parity"] = None
        if base and group["system"] != baseline:
            rows = grouped[(group["system"], group["config"])]
            base_rows = grouped[(base["system"], base["config"])]
            sample_ids = {row["sample_id"] for row in rows}
            base_ids = {row["sample_id"] for row in base_rows}
            shared = sample_ids & base_ids
            group["parity"] = {
                **parity_verdict(
                    aggregate(
                        [row for row in rows if row["sample_id"] in shared]
                    ),
                    aggregate(
                        [row for row in base_rows if row["sample_id"] in shared]
                    ),
                ),
                "shared_n": len(shared),
                "excluded": sorted(sample_ids ^ base_ids),
            }
            if not shared:
                group["parity"]["effort_delta"] = None
    return {
        "baseline": baseline,
        "baseline_config": base["config"] if base else None,
        "groups": groups,
    }, scored


def _label(group):
    return f"{group['system']}/{group['config']}"


def _plain(value):
    return (
        str(value).replace("\n", " / ").replace("\r", " ").replace("|", "\\|")
    )


def _format(value, percent=False):
    return "—" if value is None else f"{value * (100 if percent else 1):.2f}"


def _verdict(group, summary, deltas=False):
    if summary["baseline_config"] is None:
        return "no Flow baseline yet"
    if group["system"] == summary["baseline"]:
        return "baseline"
    parity = group["parity"]
    if parity["shared_n"] == 0:
        return "unknown (no shared clips)"
    verdict = (
        "unknown (latency missing)"
        if parity["near_flow"] is None
        else "near Flow" if parity["near_flow"] else "not near Flow"
    )
    if deltas:
        latency = parity["p50_delta"]
        delta = f"{latency:+.2f}s" if latency is not None else "—s"
        verdict += f" (Δ {parity['effort_delta']:+.2f} edits/100w, {delta})"
    return verdict


def render_report(summary, scored):
    groups = summary["groups"]
    if not groups:
        return "No results; no Flow baseline yet.\n"
    candidates = [
        g for g in groups if g["system"] != summary["baseline"]
    ] or groups
    best = min(candidates, key=_rank)
    lines = [
        f"Best: {_plain(_label(best))} — {_verdict(best, summary)}.",
        "",
        "| Config | n | Effort/100w | Fmt/100c | Clean % | ASR WER % | "
        "List ok | p50 s | p90 s | Verdict |",
        "| --- | ---: | ---: | ---: | ---: | ---: | "
        "---: | ---: | ---: | --- |",
    ]
    for group in sorted(groups, key=_rank):
        overall = group["overall"]
        cells = [
            _plain(_label(group)),
            str(overall["n"]),
            _format(overall["effort_per_100w"]),
            _format(overall["fmt_per_100c"]),
            _format(overall["clean_rate"], True),
            _format(overall["asr_wer"], True),
            _format(overall["list_ok_rate"], True),
            _format(overall["latency"]["p50"]),
            _format(overall["latency"]["p90"]),
            _verdict(group, summary, deltas=True),
        ]
        lines.append("| " + " | ".join(cells) + " |")
    for group in groups:
        if group["parity"] and group["parity"]["excluded"]:
            lines += [
                "",
                "Parity uses only clips both sides have; excluded: "
                f"{_plain(_label(group))}: "
                + ", ".join(
                    _plain(sample_id) for sample_id in group["parity"]["excluded"]
                ),
            ]
    lines += [
        "",
        "### Effort/100w by category",
        "",
        "| Category | " + " | ".join(_plain(_label(g)) for g in groups) + " |",
        "| --- | " + " | ".join("---:" for _ in groups) + " |",
    ]
    for category in sorted({row["category"] for row in scored}):
        values = [
            _format(g["categories"].get(category, {}).get("effort_per_100w"))
            for g in groups
        ]
        lines.append(
            "| " + _plain(category) + " | " + " | ".join(values) + " |"
        )
    lines += ["", "### Worst samples", ""]
    for row in sorted(scored, key=lambda row: row["word_edits"], reverse=True)[
        :8
    ]:
        lines.append(
            f"- {_plain(_label(row))}, {_plain(row['sample_id'])}: "
            f"{row['word_edits']} edits; expected: {_plain(row['expected'])}; "
            f"output: {_plain(row['output']) or '(empty)'}"
        )
    lines += ["", "### Failures", ""]
    failures = [row for row in scored if row["failed"]]
    lines.extend(
        f"- {_plain(_label(row))}, {_plain(row['sample_id'])}: "
        f"{_plain(row['error'])}"
        for row in failures
    )
    if not failures:
        lines.append("None.")
    return "\n".join(lines) + "\n"


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--samples",
        type=Path,
        default=Path(__file__).with_name("samples.json"),
    )
    parser.add_argument("results", nargs="+", type=Path)
    parser.add_argument("--md", type=Path)
    parser.add_argument("--json", dest="json_path", type=Path)
    parser.add_argument("--baseline", default="flow")
    args = parser.parse_args(argv)
    try:
        samples = json.loads(args.samples.read_text(encoding="utf-8"))[
            "samples"
        ]
        rows = []
        for path in args.results:
            with path.open(encoding="utf-8") as source:
                rows.extend(
                    json.loads(line) for line in source if line.strip()
                )
        summary, scored = summarise(samples, rows, args.baseline)
        report = render_report(summary, scored)
        if args.md:
            args.md.write_text(report, encoding="utf-8")
        if args.json_path:
            args.json_path.write_text(
                json.dumps(summary, indent=2) + "\n", encoding="utf-8"
            )
    except (OSError, ValueError, KeyError, TypeError) as error:
        parser.exit(1, f"score: {error}\n")
    print(report, end="")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
