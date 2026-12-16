#!/usr/bin/env bash
#
# scripts/night-run.sh が srt の中で起動する部分。外が作った default branch の bundle から clone して claude -p を
# 1 回動かし、作った commit を git bundle にして外へ渡す
#
# 値はすべて環境変数で受け取る (NR_BUNDLE / NR_CLONE / NR_OUT / NR_DEFAULT_BRANCH /
# NR_CLAUDE_BIN / NR_MAX_TURNS / NR_PROMPT / NR_CLAUDE_SETTINGS)
#
# stdout は claude の stream-json だけにする (呼び側が jq で読む)。git の出力は stderr へ

set -uo pipefail
# Why not set -e: claude が失敗しても、作れた commit は bundle にして外へ渡す (外が止め方を決める)

# Why not GitHub から clone: 中には GitHub の token を渡さず、通信先にも github.com を入れない (private な repo を読めない)
git clone --quiet "$NR_BUNDLE" "$NR_CLONE" >&2 || exit 1
cd "$NR_CLONE" || exit 1

# srt は NO_PROXY に 127.0.0.1 を入れる。そのままだと claude が中継へ直接つなごうとし、Seatbelt が
# srt の proxy 以外の localhost を許さないので届かない。claude だけ proxy を通させる
env NO_PROXY= no_proxy= "$NR_CLAUDE_BIN" -p \
  --permission-mode dontAsk \
  --permission-prompts none \
  --settings "$NR_CLAUDE_SETTINGS" \
  --max-turns "$NR_MAX_TURNS" \
  --output-format stream-json \
  --verbose \
  "$NR_PROMPT"
rc=$?

# default branch から進んだ commit が無ければ bundle は作らない (git bundle は空の bundle を拒む)
if [[ -n "$(git rev-list -n 1 "origin/${NR_DEFAULT_BRANCH}..HEAD" 2>/dev/null)" ]]; then
  git bundle create --quiet "$NR_OUT/head.bundle" HEAD "^origin/${NR_DEFAULT_BRANCH}" >&2 \
    || printf 'night-run-inner: git bundle に失敗した\n' >&2
fi
exit "$rc"
