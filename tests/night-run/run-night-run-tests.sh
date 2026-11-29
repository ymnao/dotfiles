#!/usr/bin/env bash
set -euo pipefail

# scripts/night-run.sh の回帰テスト (gh / security / srt / git / claude はスタブ)。
#
# 検証観点:
#   1. --print-srt-settings: ~ と日常セッションの一時ディレクトリを denyRead し、allowRead に ~ と
#      Keychain・.ssh の祖先と dotfiles のチェックアウト全体が無く、allowWrite は実行ディレクトリの中だけ
#   2. PR ができた: exit 0、印を付けない、claude と srt に渡す値、usage.tsv の行。実行ディレクトリを work/ から
#      runs/ へ移し、srt の中から書けた clone/ tmp/ config/ を消して transcript の通常ファイルだけを残す
#   3. PR の判定: 着手前からあって head が動かない PR と、別の issue の PR は数えない
#   4. /dev が止めた印: この実行中のコメントと agent-failed の組だけを数える
#   5. turn と時間の上限: PR があっても印を付け、コメントに PR を書く
#   6. gh が失敗した: 印を付けずに exit 1、usage.tsv には残す
#   7. 引数と Keychain の不備: srt を起動せずに exit 1
#
# gh のスタブは pr list / issue view に生の JSON の fixture を返すので、night-run.sh の判定の jq も評価される

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd "$SCRIPT_DIR" && git rev-parse --show-toplevel)"
TARGET="$REPO_ROOT/scripts/night-run.sh"

TMP_BASE="${TMPDIR:-/tmp}"
while [ "$TMP_BASE" != "${TMP_BASE%/}" ]; do
  TMP_BASE="${TMP_BASE%/}"
done
WORKDIR="$(mktemp -d "$TMP_BASE/night-run-tests.XXXXXX")"
cleanup() { [ -n "${WORKDIR:-}" ] && rm -rf "$WORKDIR"; }
trap cleanup EXIT

STUB="$WORKDIR/stub"
mkdir -p "$STUB"

cat > "$STUB/security" <<'EOF'
#!/usr/bin/env bash
[ "${STUB_KEYCHAIN:-ok}" = ok ] || exit 44
case "$*" in
  *night-run.claude-oauth-token*) printf 'claude-tok\n' ;;
  *night-run.gh-token*) printf 'gh-tok\n' ;;
  *) exit 44 ;;
esac
EOF

cat > "$STUB/gh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$STUB_LOG/gh.log"
printf '%s\n' "${GH_TOKEN:-}" >> "$STUB_LOG/gh-token.log"
[ "$1 $2" != "${STUB_GH_FAIL:-}" ] || exit 1
no_issue='{"labels":[],"comments":[]}'
case "$1 $2" in
  "api user") printf 'night-bot\t1+night-bot@users.noreply.github.com\n' ;;
  "pr list")
    n=$(( $(cat "$STUB_LOG/pr-list-count" 2>/dev/null || echo 0) + 1 ))
    printf '%s\n' "$n" > "$STUB_LOG/pr-list-count"
    if [ "$n" = 1 ]; then printf '%s\n' "${STUB_PRS_BEFORE:-[]}"; else printf '%s\n' "${STUB_PRS_AFTER:-${STUB_PRS_BEFORE:-[]}}"; fi
    ;;
  "issue view") printf '%s\n' "${STUB_ISSUE:-$no_issue}" ;;
  "issue comment")
    while [ $# -gt 0 ]; do
      [ "$1" != --body-file ] || cp "$2" "$STUB_LOG/comment.md"
      shift
    done
    ;;
esac
EOF

cat > "$STUB/srt" <<'EOF'
#!/usr/bin/env bash
[ "$1" = --settings ] && [ -f "$2" ] && [ "$3" = -- ] || { echo "srt stub: bad args: $*" >&2; exit 64; }
printf '%s\n' "$2" > "$STUB_LOG/srt-settings-path"
pwd -P > "$STUB_LOG/srt-cwd"
cat > "$STUB_LOG/srt-stdin"
for name in NR_CLAUDE_BIN CLAUDE_CONFIG_DIR CLAUDE_CODE_OAUTH_TOKEN GH_TOKEN GIT_CONFIG_GLOBAL GIT_TERMINAL_PROMPT XDG_CONFIG_HOME TMPDIR ANTHROPIC_API_KEY; do
  printf '%s=%s\n' "$name" "${!name:-}"
done > "$STUB_LOG/srt-env"
for name in settings.json CLAUDE.md hooks skills rules agents; do
  printf '%s=%s\n' "$name" "$(readlink "$CLAUDE_CONFIG_DIR/$name")"
done > "$STUB_LOG/srt-links"
shift 3
exec "$@"
EOF

cat > "$STUB/git" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$STUB_LOG/git.log"
[ "$1" = clone ] || exit 0
eval "dest=\${$#}"
mkdir -p "$dest/sub"
: > "$dest/sub/file"
chmod 000 "$dest/sub"
EOF

cat > "$STUB/claude" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$@" > "$STUB_LOG/claude-args"
pwd -P > "$STUB_LOG/claude-cwd"
printf '%s\n' "$$" > "$STUB_LOG/claude-pid"
mkdir -p "$CLAUDE_CONFIG_DIR/projects/p/sub" "$CLAUDE_CONFIG_DIR/.git" "$TMPDIR/.git"
printf 'transcript\n' > "$CLAUDE_CONFIG_DIR/projects/p/s.jsonl"
printf 'nested\n' > "$CLAUDE_CONFIG_DIR/projects/p/sub/t.jsonl"
printf 'other\n' > "$CLAUDE_CONFIG_DIR/projects/p/note.txt"
printf 'outside\n' > "$STUB_LOG/outside.jsonl"
ln -s "$STUB_LOG/outside.jsonl" "$CLAUDE_CONFIG_DIR/projects/p/link.jsonl"
printf '[filter "x"]\n\tclean = touch %s\n' "$STUB_LOG/pwned" > "$CLAUDE_CONFIG_DIR/.git/config"
: > "$TMPDIR/.git/config"
printf '{"type":"rate_limit_event","rate_limit_info":{"status":"allowed","rateLimitType":"seven_day","utilization":0.4}}\n'
printf '{"type":"rate_limit_event","rate_limit_info":{"status":"allowed","rateLimitType":"five_hour","utilization":0.1}}\n'
printf '{"type":"rate_limit_event","rate_limit_info":"unexpected"}\n'
printf 'not json\n'
printf '{"type":"rate_limit_event","rate_limit_info":{"status":"allowed","rateLimitType":"seven_day","utilization":0.42}}\n'
case "${STUB_CLAUDE:-ok}" in
  ok) printf '{"type":"result","subtype":"success","is_error":false,"num_turns":12,"duration_ms":3456,"total_cost_usd":1.25}\n' ;;
  max_turns) printf '{"type":"result","subtype":"error_max_turns","is_error":true,"num_turns":5,"duration_ms":100,"total_cost_usd":0.5}\n'; exit 1 ;;
  hang)
    printf '{"type":"assistant","partial'
    sleep 60 &
    printf '%s\n' "$!" > "$STUB_LOG/child-pid"
    wait
    ;;
esac
EOF
chmod +x "$STUB"/*
# ~/.local/bin/claude と同じく symlink で渡し、resolve_link が相対の link を 2 段辿ることを見る
mkdir -p "$STUB/links"
ln -s ../claude "$STUB/links/claude-real"
ln -s claude-real "$STUB/links/claude"

pass=0
fail=0
# check <名前> <コマンド...>: コマンドの exit 0 で PASS
check() {
  local name="$1"
  shift
  if "$@"; then
    pass=$((pass + 1)); printf 'PASS: %s\n' "$name"
  else
    fail=$((fail + 1)); printf 'FAIL: %s\n' "$name"
  fi
}
not() { ! "$@"; }
eq() { [ "$1" = "$2" ]; }
absent() { [ ! -e "$1" ]; }
alive() { kill -0 "$1" 2>/dev/null; }
has_line() { grep -qxF -- "$1" "$2"; }
contains() { grep -qF -- "$1" "$2" 2>/dev/null; }
jq_ok() { jq -e "$@" >/dev/null; }

PR9='{"url":"https://github.com/ymnao/example/pull/9","headRefOid":"aaa","closingIssuesReferences":[{"number":42}]}'
PR9_MOVED='{"url":"https://github.com/ymnao/example/pull/9","headRefOid":"bbb","closingIssuesReferences":[{"number":42}]}'
PR8_OTHER='{"url":"https://github.com/ymnao/example/pull/8","headRefOid":"ccc","closingIssuesReferences":[{"number":41}]}'
MARK='{"name":"agent-failed"}'
MY_NEW_COMMENT='{"author":{"login":"night-bot"},"createdAt":"2999-01-01T00:00:00Z"}'
MY_OLD_COMMENT='{"author":{"login":"night-bot"},"createdAt":"2000-01-01T00:00:00Z"}'
OTHER_NEW_COMMENT='{"author":{"login":"someone"},"createdAt":"2999-01-01T00:00:00Z"}'

# ケースごとに fake HOME と stub のログを作り直す。出力は $C/out / $C/err、exit code は $RC
run_case() {
  C="$WORKDIR/case-$1"
  shift
  mkdir -p "$C/home/.claude-night" "$C/log"
  : > "$C/home/.claude-night/settings.json"
  local rc=0
  printf 'stdin-must-not-reach-claude\n' | env HOME="$C/home" PATH="$STUB:$PATH" STUB_LOG="$C/log" \
    NIGHT_SRT_BIN="$STUB/srt" NIGHT_CLAUDE_BIN="$STUB/links/claude" NIGHT_MAX_TURNS=7 ANTHROPIC_API_KEY=leak "$@" \
    bash "$TARGET" "${CASE_REPO:-ymnao/example}" 42 > "$C/out" 2> "$C/err" || rc=$?
  RC="$rc"
  RUN="$(find "$C/home/.local/state/night-run/runs" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | head -n 1 || true)"
  # srt の中から見えたパス (実行中の work/ の側)。物理パスは srt と claude の stub の pwd -P と比べる
  WORK="${RUN%/runs/*}/work/${RUN##*/}"
  WORKP=""
  if [ -n "$RUN" ]; then
    WORKP="$(cd "$RUN" && pwd -P)"
    WORKP="${WORKP%/runs/*}/work/${WORKP##*/}"
  fi
  USAGE_ROW="$(tail -n 1 "$C/home/.local/state/night-run/usage.tsv" 2>/dev/null || true)"
}
col() { printf '%s\n' "$USAGE_ROW" | cut -f "$1"; }
gh_called() { contains "$1" "$C/log/gh.log"; }
labeled() { gh_called "issue edit 42 --repo ymnao/example --add-label agent-failed"; }
arg_after() { grep -A1 -xF -- "$1" "$C/log/claude-args" | tail -n 1; }

# --- 1. srt の設定 ---
C="$WORKDIR/case-print"
mkdir -p "$C/home"
RC=0
HOME="$C/home" bash "$TARGET" --print-srt-settings ymnao/example 42 > "$C/out" 2> "$C/err" || RC=$?
settings="$(cat "$C/out")"
check "print: exit 0" eq "$RC" 0
check "print: 設定のパスを出す" test -f "$settings"
check "print: denyRead は ~ と日常セッションの一時ディレクトリ" \
  eq "$(jq -r '.filesystem.denyRead | join(",")' "$settings")" "~,/tmp/claude-$(id -u),/private/tmp/claude-$(id -u)"
# allowRead の各要素を ~ 展開し、Keychain・.ssh・home 自身・dotfiles のチェックアウトと同じか祖先なら違反
bad_read="$(jq -r --arg home "$C/home" --arg d "$REPO_ROOT" '.filesystem.allowRead[] | sub("^~"; $home) | sub("/+$"; "")
  | select(. as $p | ([$home, "\($home)/Library/Keychains", "\($home)/.ssh", $d] | any(. == $p or startswith($p + "/"))))' "$settings")"
check "print: allowRead に ~・Keychain・.ssh・dotfiles 全体とその祖先が無い" eq "$bad_read" ""
check "print: allowRead に hook と skill の実体がある" \
  jq_ok --arg d "$REPO_ROOT" '.filesystem.allowRead | index("\($d)/claude") and index("\($d)/agents")' "$settings"
check "print: allowRead に実行ディレクトリが 1 つある" \
  jq_ok '.filesystem.allowRead | map(select(test("/night-run/work/ymnao__example-42-[^/]+$"))) | length == 1' "$settings"
check "print: allowWrite は実行ディレクトリの clone と tmp と config だけ" \
  eq "$(jq -r '.filesystem.allowWrite | map(sub(".*/work/[^/]+"; "RUN")) | join(",")' "$settings")" "RUN/clone,RUN/tmp,RUN/config"
check "print: denyWrite は config の symlink 6 つ" \
  eq "$(jq -r '.filesystem.denyWrite | map(sub(".*/work/[^/]+"; "RUN")) | join(",")' "$settings")" \
  "RUN/config/settings.json,RUN/config/CLAUDE.md,RUN/config/hooks,RUN/config/skills,RUN/config/rules,RUN/config/agents"
check "print: 置換されない印が残らない" not grep -qE '\{(RUN|DOTFILES|UID)\}' "$settings"

# --- 2. PR ができた ---
run_case pr STUB_PRS_AFTER="[$PR9]"
check "pr: exit 0" eq "$RC" 0
check "pr: agent-failed を付けない" not gh_called "issue edit"
check "pr: コメントしない" not gh_called "issue comment"
check "pr: 実行ディレクトリがある" test -n "$RUN"
check "pr: 実行中の work/ は残さない" absent "$WORK"
for d in clone tmp config; do
  check "pr: srt の中から書けた $d/ を消す (権限の無いディレクトリや .git を含んでも)" absent "$RUN/$d"
done
check "pr: transcript を写す" eq "$(cat "$RUN/transcript/p/s.jsonl")" transcript
check "pr: 下の階層の transcript も写す" eq "$(cat "$RUN/transcript/p/sub/t.jsonl")" nested
check "pr: jsonl 以外は写さない" absent "$RUN/transcript/p/note.txt"
check "pr: transcript の symlink は辿らない" absent "$RUN/transcript/p/link.jsonl"
check "pr: config/ に仕込んだ git の filter を実行しない" absent "$C/log/pwned"
check "pr: GitHub から clone する" has_line "clone --quiet https://github.com/ymnao/example.git $WORK/clone" "$C/log/git.log"
check "pr: srt の cwd は書き込みを許さない空の cwd/" eq "$(cat "$C/log/srt-cwd")" "$WORKP/cwd"
check "pr: cwd/ は空のまま" eq "$(ls -A "$RUN/cwd")" ""
check "pr: claude は symlink を辿った実体のパスで渡す" has_line "NR_CLAUDE_BIN=$STUB/links/../claude" "$C/log/srt-env"
check "pr: claude は clone の中で起動する" eq "$(cat "$C/log/claude-cwd")" "$WORKP/clone"
check "pr: ランナーの stdin を srt に渡さない" eq "$(cat "$C/log/srt-stdin")" ""
check "pr: claude に dontAsk を渡す" eq "$(arg_after --permission-mode)" dontAsk
check "pr: claude に turn の上限を渡す" eq "$(arg_after --max-turns)" 7
check "pr: プロンプトは CONDITIONS.md と /dev 42 の非対話" \
  eq "$(tail -n 1 "$C/log/claude-args")" "$WORK/CONDITIONS.md を読み、/dev 42 を非対話で実行する"
check "pr: CONDITIONS.md に issue がある" contains "ymnao/example#42" "$RUN/CONDITIONS.md"
check "pr: CONDITIONS.md に非対話がある" contains "非対話" "$RUN/CONDITIONS.md"
check "pr: srt に生成した設定を渡す" eq "$(cat "$C/log/srt-settings-path")" "$WORK/srt-settings.json"
for line in CLAUDE_CODE_OAUTH_TOKEN=claude-tok GH_TOKEN=gh-tok "CLAUDE_CONFIG_DIR=$WORK/config" GIT_TERMINAL_PROMPT=0 \
  ANTHROPIC_API_KEY= "GIT_CONFIG_GLOBAL=$WORK/git/config" "TMPDIR=$WORK/tmp" "XDG_CONFIG_HOME=${XDG_CONFIG_HOME:-}"; do
  check "pr: srt の環境に ${line%%=*}=${line#*=}" has_line "$line" "$C/log/srt-env"
done
for name in settings.json CLAUDE.md hooks skills rules agents; do
  check "pr: config/$name は ~/.claude-night/$name への symlink" has_line "$name=$C/home/.claude-night/$name" "$C/log/srt-links"
done
check "pr: git の attributes を無いファイルへ向ける" has_line "	attributesFile = $WORK/git/attributes" "$RUN/git/config"
check "pr: git の ignore を無いファイルへ向ける" has_line "	excludesFile = $WORK/git/ignore" "$RUN/git/config"
check "pr: attributes のファイルは作らない" absent "$RUN/git/attributes"
check "pr: commit の名前は PAT の user の noreply" has_line "	email = 1+night-bot@users.noreply.github.com" "$RUN/git/config"
check "pr: 外の gh は api user のほかすべて --repo 付き" \
  eq "$(grep -v -- "--repo ymnao/example" "$C/log/gh.log" | grep -vx "api user --jq .*" || true)" ""
check "pr: 外の gh はすべて PAT を使う" not grep -vqx gh-tok "$C/log/gh-token.log"
for kv in 4=pr 6=success 7=12 8=3456 9=1.25 11=five_hour=0.1,seven_day=0.42 12=https://github.com/ymnao/example/pull/9; do
  check "pr: usage.tsv の ${kv%%=*} 列目が ${kv#*=}" eq "$(col "${kv%%=*}")" "${kv#*=}"
done
check "pr: usage.tsv の見出しは 13 列" \
  eq "$(head -n 1 "$C/home/.local/state/night-run/usage.tsv" | awk -F '\t' '{print NF}')" 13
check "pr: 実行ディレクトリに token を書かない" not grep -rqE 'claude-tok|gh-tok' "$RUN"

# --- 3. PR の判定 ---
run_case pr-moved STUB_PRS_BEFORE="[$PR9]" STUB_PRS_AFTER="[$PR9_MOVED]"
check "pr-moved: 既存の PR の head が動いたら exit 0" eq "$RC" 0
check "pr-moved: usage.tsv の PR" eq "$(col 12)" https://github.com/ymnao/example/pull/9
run_case pr-stale STUB_PRS_BEFORE="[$PR9]"
check "pr-stale: head が動かない既存の PR は数えずに exit 2" eq "$RC" 2
check "pr-stale: agent-failed を付ける" labeled
check "pr-stale: usage.tsv の PR は空" eq "$(col 12)" ""
run_case pr-other STUB_PRS_AFTER="[$PR8_OTHER]"
check "pr-other: 別の issue を閉じる PR は数えずに exit 2" eq "$RC" 2
check "pr-other: agent-failed を付ける" labeled

# --- 4. /dev が止めた印 ---
run_case dev-stopped STUB_ISSUE="{\"labels\":[$MARK],\"comments\":[$MY_OLD_COMMENT,$MY_NEW_COMMENT]}"
check "dev-stopped: exit 2" eq "$RC" 2
check "dev-stopped: 印を付け直さない" not gh_called "issue edit"
check "dev-stopped: コメントしない" not gh_called "issue comment"
check "dev-stopped: usage.tsv の outcome" eq "$(col 4)" dev-stopped
run_case stale-mark STUB_ISSUE="{\"labels\":[$MARK],\"comments\":[$MY_OLD_COMMENT,$OTHER_NEW_COMMENT]}"
check "stale-mark: 前の実行の印だけなら付け直す" labeled
check "stale-mark: usage.tsv の outcome" eq "$(col 4)" runner-failed
run_case no-pr
check "no-pr: exit 2" eq "$RC" 2
check "no-pr: agent-failed を付ける" labeled
check "no-pr: 理由をコメントする" contains "PR が無く" "$C/log/comment.md"
check "no-pr: コメントに実行ディレクトリのパスを書かない" not contains "$C/home" "$C/log/comment.md"
check "no-pr: usage.tsv の outcome" eq "$(col 4)" runner-failed

# --- 5. turn と時間の上限 ---
run_case max-turns STUB_CLAUDE=max_turns STUB_PRS_AFTER="[$PR9]"
check "max-turns: PR があっても exit 2" eq "$RC" 2
check "max-turns: agent-failed を付ける" labeled
check "max-turns: コメントに turn の上限" contains "turn の上限 (7)" "$C/log/comment.md"
check "max-turns: コメントに PR" contains "https://github.com/ymnao/example/pull/9" "$C/log/comment.md"
check "max-turns: usage.tsv の subtype" eq "$(col 6)" error_max_turns
check "max-turns: usage.tsv の終了コード" eq "$(col 5)" 1
check "max-turns: usage.tsv の PR" eq "$(col 12)" https://github.com/ymnao/example/pull/9

start=$(date +%s)
run_case timeout STUB_CLAUDE=hang NIGHT_RUN_TIMEOUT_SEC=3 NIGHT_RUN_KILL_GRACE_SEC=1 STUB_PRS_AFTER="[$PR9]"
check "timeout: 上限の後すぐに終える" test $(( $(date +%s) - start )) -lt 20
check "timeout: PR があっても exit 2" eq "$RC" 2
check "timeout: agent-failed を付ける" labeled
check "timeout: コメントに時間の上限" contains "時間の上限" "$C/log/comment.md"
check "timeout: claude のプロセスまで止める" not alive "$(cat "$C/log/claude-pid")"
check "timeout: claude の子プロセスまで止める" not alive "$(cat "$C/log/child-pid")"
check "timeout: usage.tsv の outcome" eq "$(col 4)" runner-failed
check "timeout: result が無い subtype" eq "$(col 6)" none
check "timeout: result が無くても使用率を書く" eq "$(col 11)" "five_hour=0.1,seven_day=0.42"
for d in clone tmp config; do
  check "timeout: $d/ を消す" absent "$RUN/$d"
done
check "timeout: transcript を写す" eq "$(cat "$RUN/transcript/p/s.jsonl")" transcript

C="$WORKDIR/case-signal"
mkdir -p "$C/home/.claude-night" "$C/log"
: > "$C/home/.claude-night/settings.json"
HOME="$C/home" PATH="$STUB:$PATH" STUB_LOG="$C/log" NIGHT_SRT_BIN="$STUB/srt" NIGHT_CLAUDE_BIN="$STUB/claude" \
  STUB_CLAUDE=hang NIGHT_RUN_KILL_GRACE_SEC=1 bash "$TARGET" ymnao/example 42 < /dev/null > "$C/out" 2> "$C/err" &
runner=$!
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
  [ -s "$C/log/child-pid" ] && break
  sleep 0.5
done
kill -TERM "$runner"
RC=0
wait "$runner" || RC=$?
check "signal: TERM で exit 1" eq "$RC" 1
check "signal: claude の子プロセスまで止める" not alive "$(cat "$C/log/child-pid" 2>/dev/null || echo 0)"
signal_run="$(find "$C/home/.local/state/night-run/runs" -mindepth 1 -maxdepth 1 -type d | head -n 1)"
check "signal: 実行ディレクトリを runs/ へ移す" test -n "$signal_run"
check "signal: config/ を消す" absent "$signal_run/config"

# --- 6. gh が失敗した ---
run_case gh-fail STUB_GH_FAIL="issue view"
check "gh-fail: exit 1" eq "$RC" 1
check "gh-fail: 印を付けない" not labeled
check "gh-fail: usage.tsv に unknown で残す" eq "$(col 4)" unknown

# --- 7. 起動前の不備 ---
i=0
for bad in 'ymnao/example;id' 'ymnao' '../x' 'ymnao/..' 'ymnao/.'; do
  i=$((i + 1))
  CASE_REPO="$bad" run_case "bad-repo-$i"
  check "bad repo ($bad): exit 1" eq "$RC" 1
  check "bad repo ($bad): srt を起動しない" absent "$C/log/srt-env"
done
run_case bad-timeout "NIGHT_ISSUE_TIMEOUT_MIN=a[\$(touch $WORKDIR/pwned)]"
check "bad timeout: exit 1" eq "$RC" 1
check "bad timeout: 算術式を評価しない" absent "$WORKDIR/pwned"
check "bad timeout: srt を起動しない" absent "$C/log/srt-env"
run_case keychain STUB_KEYCHAIN=missing
check "keychain: exit 1" eq "$RC" 1
check "keychain: srt を起動しない" absent "$C/log/srt-env"

printf '\nnight-run tests: %d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
