#!/usr/bin/env bash
#
# scripts/night-run.sh が srt の中で起動する部分。GitHub から clone して claude -p を 1 回動かす
#
# 値はすべて環境変数で受け取る (NR_REPO / NR_CLONE / NR_CLAUDE_BIN / NR_MAX_TURNS / NR_PROMPT)
#
# stdout は claude の stream-json だけにする (呼び側が jq で読む)。git の出力は stderr へ

set -euo pipefail

git clone --quiet "https://github.com/${NR_REPO}.git" "$NR_CLONE" >&2
cd "$NR_CLONE"
exec "$NR_CLAUDE_BIN" -p \
  --permission-mode dontAsk \
  --permission-prompts none \
  --max-turns "$NR_MAX_TURNS" \
  --output-format stream-json \
  --verbose \
  "$NR_PROMPT"
