#!/usr/bin/env bash
# Why not -e: hook の exit 2 を期待値として受けるため、失敗で止めない
set -uo pipefail

# stop-language-gate.sh のシナリオテスト (#611)。
# Stop の payload を流し、exit code と stderr を見る。
#
# 使い方: run-stop-language-gate-tests.sh
#   環境変数 HOOK_PATH で hook の場所を上書きできる
#
# 依存: bash 3.2+ / jq / git

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd "$SCRIPT_DIR" && git rev-parse --show-toplevel)"
HOOK="${HOOK_PATH:-$REPO_ROOT/claude/hooks/stop-language-gate.sh}"

if [ ! -f "$HOOK" ]; then
  echo "ERROR: hook not found: $HOOK (HOOK_PATH で上書き可)" >&2
  exit 1
fi
command -v jq >/dev/null 2>&1 || { echo "ERROR: jq is required" >&2; exit 1; }

T="$(mktemp -d "${TMPDIR:-/tmp}/stop-language-gate-tests.XXXXXX")" || { echo "ERROR: mktemp failed" >&2; exit 1; }
trap 'rm -rf "$T"' EXIT

pass=0
fail=0
# 独立した定数として持つ (ケース定義から導出しない)
EXPECTED_CASES=24

mkdir -p "$T/ja" "$T/ja-cap" "$T/en" "$T/nolang" "$T/broken" "$T/home/.claude" || exit 1
printf '%s\n' '{"language": "japanese"}' > "$T/ja/settings.json"
printf '%s\n' '{"language": "japanese"}' > "$T/home/.claude/settings.json"
printf '%s\n' '{"language": "Japanese"}' > "$T/ja-cap/settings.json"
printf '%s\n' '{"language": "english"}' > "$T/en/settings.json"
printf '%s\n' '{"model": "x"}' > "$T/nolang/settings.json"
printf '%s\n' '{"language": ' > "$T/broken/settings.json"

EN_REPORT='The review loop is done, with fixes committed through `6596550`. Lint and type checks pass, and nothing is pushed yet. Before I open the PR, please run the tests on your machine.'
JA_REPORT='レビューは 2 周とも終わり、修正は `6596550` までコミットしました。lint と型検査は通っていて、まだ push していません。'
# 英語の PR テンプレートの表を含む日本語の報告
JA_WITH_TABLE='PR を作りました: https://github.com/ymnao/dotfiles/pull/355

| Item | Detail |
|------|--------|
| Branch | `fix/verify-ci-graphql-5xx-not-missing-#353` → `main` |
| Commits | 3 |
| Changed files | 2 files (+40 -3) |
| Risk tier | normal |

merge はしていません。CI は green で、merge 判定は no look merge 可にしています。'
# 日本語の用語を引用した英語の報告 (会話ログにあった形)
EN_WITH_QUOTE='Simplify pass came back with no substantive findings. Both suggestions are optional, so I am leaving them as they are: the test name "反映後も止めたままにする" still describes it. I will not change anything else in this round of the review.'
# URL の直後に空白を挟まず日本語が続く報告 (URL の除去が日本語まで消すと止まる)
JA_AFTER_URL='PR を作りました。https://github.com/example/repo/pull/1を確認してください。CIは通っていて、mergeはまだしていません。レビューが済んだら教えてください。

| Item | Detail |
|------|--------|
| Branch | fix-a → main |
| Commits | 3 |
| Changed files | 2 files |
| Risk tier | normal |
| Review | pending |
| CI | green |'
# バッククォートで囲まないパスの直後に日本語が続く報告 (パスの除去が日本語まで消すと止まる)
JA_AFTER_PATH='設定は~/.claude/settings.jsonに書いてあり、hookはclaude/hooks/stop-language-gate.shにあります。テストはtests/stop-language-gate/run-stop-language-gate-tests.shを使って確かめました。

| Item | Detail |
|------|--------|
| Branch | fix-a → main |
| Commits | 3 |
| Changed files | 2 files |
| Risk tier | normal |
| Review | pending |'
# バッククォートで囲まないパスを並べた日本語の報告 (パスの除去が効かないと止まる)
JA_WITH_PATHS='変更したファイルは次のとおりです。
- claude/hooks/stop-language-gate.sh
- tests/stop-language-gate/run-stop-language-gate-tests.sh
- claude/settings.json
- tests/run-gate.sh
- agents/hooks/stop-verify-gate.sh
- claude/hooks/language-reminder.sh'
# 英文がインラインコードの中にだけある報告
JA_WITH_INLINE='コミットの題は `fix: keep the watcher alive when the linked config directory is removed and created again` にしました。本文は `the watcher now follows the link target and restarts itself after the directory comes back` と `the old handle is closed before a new one is opened so that no events are lost` です。'
# 英単語を含むクエリ付きの URL を並べた日本語の報告 (URL の除去が効かないと止まる)
JA_WITH_URLS='参考にしたページです。
- https://example.com/search?q=how+to+keep+the+watcher+alive+after+the+directory+is+recreated
- https://example.com/search?q=what+happens+when+a+symlink+target+is+removed+and+created+again'
# 英文がコードブロックの中にだけある報告
JA_WITH_CODE='次のコマンドを打ってください。

```bash
# Show the five most recent commits so that we can see what was pushed to the remote branch.
# This prints one line per commit with the short hash and the subject written by the author.
# If the branch has not been pushed yet, the remote tracking branch will be missing from the list.
# In that case nothing is wrong with the repository, and you can push it later when you are ready.
git log --oneline -5
```

成功すると直近 5 件が表示されます。'

# check <name> <expect: pass|block> <payload> [config-dir|@home]
#   config-dir に @home を渡すと CLAUDE_CONFIG_DIR を外し、HOME の .claude を読ませる (live の hook が通る経路)
#   payload は harness と同じくパイプで渡す
check() {
  local name="$1" expect="$2" payload="$3" cfg="${4-$T/ja}"
  local rc err got
  if [ "$cfg" = "@home" ]; then
    err=$(printf '%s' "$payload" | env -u CLAUDE_CONFIG_DIR HOME="$T/home" bash "$HOOK" 2>&1 >/dev/null)
  else
    err=$(printf '%s' "$payload" | CLAUDE_CONFIG_DIR="$cfg" bash "$HOOK" 2>&1 >/dev/null)
  fi
  rc=$?
  case "$rc" in
    0) got=pass ;;
    2) got=block ;;
    *) got="exit$rc" ;;
  esac
  # block のときは、止めた理由 (書き直しの指示) が stderr に出ていることまで見る
  [ "$expect" = block ] && case "$err" in *'日本語で書き直して'*) ;; *) got="$got-without-message" ;; esac
  if [ "$got" = "$expect" ]; then
    pass=$((pass + 1))
  else
    echo "FAIL $name: expected=$expect got=$got stderr=$err"
    fail=$((fail + 1))
  fi
}

# run <name> <expect: pass|block> <message|-> [config-dir|@home] [stop_hook_active] [event]
#   message に - を渡すと last_assistant_message を payload に入れない
run() {
  local name="$1" expect="$2" msg="$3" cfg="${4-$T/ja}" active="${5-false}" event="${6-Stop}"
  local payload
  if [ "$msg" = "-" ]; then
    payload=$(jq -cn --arg e "$event" --argjson a "$active" '{hook_event_name:$e, stop_hook_active:$a}')
  else
    payload=$(jq -cn --arg e "$event" --argjson a "$active" --arg m "$msg" '{hook_event_name:$e, stop_hook_active:$a, last_assistant_message:$m}')
  fi
  check "$name" "$expect" "$payload" "$cfg"
}

run "英語の報告は止める" block "$EN_REPORT"
run "日本語の用語を引用した英語の報告は止める" block "$EN_WITH_QUOTE"
run "日本語の報告は通す" pass "$JA_REPORT"
run "英語の表を含む日本語の報告は通す" pass "$JA_WITH_TABLE"
run "英文がコードブロックの中だけなら通す" pass "$JA_WITH_CODE"
run "英文がインラインコードの中だけなら通す" pass "$JA_WITH_INLINE"
run "英単語を含むクエリ付きの URL は数えない" pass "$JA_WITH_URLS"
run "URL の直後に続く日本語は消さずに数える" pass "$JA_AFTER_URL"
run "パスの直後に続く日本語は消さずに数える" pass "$JA_AFTER_PATH"
run "バッククォートで囲まないパスは数えない" pass "$JA_WITH_PATHS"
run "CLAUDE_CONFIG_DIR が無ければ HOME の .claude を読んで止める" block "$EN_REPORT" "@home"
run "英単語 3 語の短文は通す" pass "No response requested."
run "英単語 7 語は通す (下限の手前)" pass "Four agents are running in the background."
run "英単語 8 語は止める (下限ちょうど)" block "The four agents are running in the background."
run "stop_hook_active が true なら通す" pass "$EN_REPORT" "$T/ja" true
run "last_assistant_message が無ければ通す" pass "-"
run "last_assistant_message が空なら通す" pass ""
run "language が Japanese (大文字始まり) でも止める" block "$EN_REPORT" "$T/ja-cap"
run "language が english なら通す" pass "$EN_REPORT" "$T/en"
run "language が無ければ通す" pass "$EN_REPORT" "$T/nolang"
run "settings が壊れていれば通す" pass "$EN_REPORT" "$T/broken"
run "Stop 以外のイベントは通す" pass "$EN_REPORT" "$T/ja" false SubagentStop

check "壊れた payload は通す" pass '{"hook_event_name": "Stop", '
check "last_assistant_message が文字列でなければ通す" pass '{"hook_event_name":"Stop","stop_hook_active":false,"last_assistant_message":["The review loop is done and nothing is pushed yet at all."]}'

total=$((pass + fail))
echo "stop-language-gate: $pass passed, $fail failed ($total run)"
if [ "$total" -ne "$EXPECTED_CASES" ]; then
  echo "FAIL 実行数が想定と違う: $total (想定 $EXPECTED_CASES)"
  exit 1
fi
[ "$fail" -eq 0 ]
