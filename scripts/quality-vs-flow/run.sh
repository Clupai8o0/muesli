#!/usr/bin/env bash
# Phase 3 quality run: Muesli vs Wispr Flow on the same clips.
#   run.sh tts [SAMPLES]          synthetic voices only (no Flow baseline); SAMPLES defaults to samples.json
#   run.sh flow [SINCE]           import Flow history (rows after SINCE, e.g. "2026-12-09 15:00:00"),
#                                 replay Flow's own audio through Muesli, score both
#   run.sh rec [SAMPLES]          read SAMPLES (default samples-hard.json) into the mic at normal, fast and slow
#                                 pace, replay through every cleanup model, score overall and per pace
# Env: PIPELINES (default "none,lite,pro-qwen,pro-lfm"), BACKEND (parakeet-unified), DOWNLOAD=1, OUT (/tmp/p3eval)
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
repo="$(cd "$here/../.." && pwd)"
mode="${1:-tts}"
out="${OUT:-/tmp/p3eval}"
pipelines="${PIPELINES:-none,lite,pro-qwen,pro-lfm}"
# One scratch path per worktree; never share it with a concurrent build.
scratch="${MUESLI_SWIFTPM_SCRATCH_PATH:-$HOME/Library/Caches/muesli-spm/worktrees/$(basename "$repo")/test}"
mkdir -p "$out"
# The scripts need Python 3.10+; macOS's /usr/bin/python3 is older.
py="${PYTHON:-}"
if [[ -z "$py" ]]; then
  for candidate in /opt/homebrew/bin/python3 python3.13 python3.12 python3.11 python3.10 python3; do
    if command -v "$candidate" >/dev/null && "$candidate" -c 'import sys; sys.exit(sys.version_info < (3, 10))'; then
      py="$candidate"; break
    fi
  done
fi
[[ -n "$py" ]] || { echo "need Python 3.10+ (set PYTHON=...)" >&2; exit 2; }

metallib="$out/mlx.metallib"
if [[ ! -f "$metallib" ]]; then
  swift package --package-path "$repo/native/MuesliNative" --scratch-path "$scratch" resolve >/dev/null
  bash "$repo/scripts/build_mlx_test_metallib.sh" "$scratch/checkouts/mlx-swift" "$metallib"
fi

abspath() {  # path -> absolute path (swift test runs from the package folder)
  local dir; dir="$(cd "$(dirname "$1")" && pwd)" && echo "$dir/$(basename "$1")"
}

replay() {  # manifest results.jsonl [dictionary]
  local dict_env=() log="$2.log" status=0
  [[ -n "${3:-}" ]] && dict_env=(MUESLI_QUALITY_EVAL_DICTIONARY="$3")
  # Drop old results first so a failed run can never be scored as current.
  rm -f "$2"
  env MUESLI_QUALITY_EVAL_MANIFEST="$1" MUESLI_QUALITY_EVAL_OUT="$2" MUESLI_QUALITY_EVAL_PIPELINES="$pipelines" \
    MUESLI_QUALITY_EVAL_BACKEND="${BACKEND:-parakeet-unified}" MUESLI_QUALITY_EVAL_DOWNLOAD="${DOWNLOAD:-0}" \
    MUESLI_MLX_EVAL_METALLIB="$metallib" ${dict_env[@]+"${dict_env[@]}"} \
    swift test --package-path "$repo/native/MuesliNative" --scratch-path "$scratch" \
      --filter 'DictationQualityEvaluationTests/replayManifestThroughDictationPipeline' >"$log" 2>&1 || status=$?
  grep -E 'QUALITY|error|failed' "$log" || true
  if [[ $status -ne 0 || ! -s "$2" ]]; then
    echo "replay failed (exit $status, results ${2}); full log: $log" >&2
    exit 1
  fi
}

case "$mode" in
  tts)
    samples="$(abspath "${2:-$here/samples.json}")"
    tag="tts"; [[ "$(basename "$samples")" != samples.json ]] && tag="tts-$(basename "$samples" .json)"
    "$py" "$here/make_tts.py" "$out/$tag" --samples "$samples"
    replay "$out/$tag/manifest.json" "$out/muesli-$tag.jsonl"
    replay "$out/$tag/manifest.json" "$out/muesli-$tag-dict.jsonl" "$samples"
    "$py" "$here/score.py" --samples "$samples" "$out/muesli-$tag.jsonl" "$out/muesli-$tag-dict.jsonl" \
      --md "$out/report-$tag.md" --json "$out/report-$tag.json"
    ;;
  flow)
    since=(); [[ -n "${2:-}" ]] && since=(--since "$2")
    "$py" "$here/flow_import.py" "${since[@]}" --samples "$here/samples.json" --out "$out/flow.jsonl" \
      --audio-dir "$out/flow-audio" --manifest "$out/flow-manifest.json"
    replay "$out/flow-manifest.json" "$out/muesli-flow-audio.jsonl"
    replay "$out/flow-manifest.json" "$out/muesli-flow-audio-dict.jsonl" "$here/samples.json"
    "$py" "$here/score.py" --samples "$here/samples.json" "$out/flow.jsonl" "$out/muesli-flow-audio.jsonl" \
      "$out/muesli-flow-audio-dict.jsonl" --baseline flow --md "$out/report-flow.md" --json "$out/report-flow.json"
    ;;
  rec)
    samples="$(abspath "${2:-$here/samples-hard.json}")"
    name="$(basename "$samples" .json)"
    rec_dir="$out/rec-$name"
    rec_status=0
    "$py" "$here/record.py" --samples "$samples" --out "$rec_dir" || rec_status=$?
    [[ $rec_status -eq 3 ]] && exit 0
    [[ $rec_status -eq 0 ]] || exit "$rec_status"
    replay "$rec_dir/manifest.json" "$out/muesli-$name.jsonl"
    replay "$rec_dir/manifest.json" "$out/muesli-$name-dict.jsonl" "$samples"
    # Same rows with the pace folded into the config, so the report compares paces.
    "$py" -c 'import json, sys
for path in sys.argv[2:]:
    for line in open(path):
        if line.strip():
            row = json.loads(line)
            row["config"] += "@" + (row.get("voice") or "unknown")
            print(json.dumps(row))' _ "$out/muesli-$name.jsonl" "$out/muesli-$name-dict.jsonl" >"$out/muesli-$name-by-pace.jsonl"
    "$py" "$here/score.py" --samples "$samples" "$out/muesli-$name.jsonl" "$out/muesli-$name-dict.jsonl" \
      --md "$out/report-$name.md" --json "$out/report-$name.json"
    "$py" "$here/score.py" --samples "$samples" "$out/muesli-$name-by-pace.jsonl" \
      --md "$out/report-$name-by-pace.md" --json "$out/report-$name-by-pace.json" >/dev/null
    echo "Reports: $out/report-$name.md and $out/report-$name-by-pace.md"
    ;;
  *) echo "usage: run.sh tts | flow [SINCE] | rec [SAMPLES]" >&2; exit 2 ;;
esac
