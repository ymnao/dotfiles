#!/usr/bin/env bash
set -euo pipefail

# scripts/night-run.sh の回帰テスト (gh / security / srt / git / claude はスタブ)。
#
# 検証観点:
#   1. --print-srt-settings: ~ を denyRead し、allowRead に ~ と Keychain・.ssh の祖先が無く、
#      allowWrite に dotfiles のチェックアウトが無い
#   2. PR ができた: exit 0、印を付けない、clone を消す、claude と srt に渡す値、usage.tsv の行
#   3. PR が無く /dev が agent-failed を付けた: exit 2、印を付け直さない
#   4. PR が無く印も無い: exit 2、コメントと agent-failed を付ける
#   5. turn の上限: PR を探さずに印を付ける
#   6. 時間の上限: claude のプロセスまで止めて印を付ける
#   7. 引数と Keychain の不備: srt を起動せずに exit 1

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
case "$1 $2" in
  "api user") printf 'night-bot\t1+night-bot@users.noreply.github.com\n' ;;
  "pr list") [ -z "${STUB_PR_URL:-}" ] || printf '%s\n' "$STUB_PR_URL" ;;
  "issue view") printf '%s\n' "${STUB_MARKED:-false}" ;;
  "issue comment")
    while [ $# -gt 0 ]; do
      if [ "$1" = --body-file ]; then cp "$2" "$STUB_LOG/comment.md"; fi
      shift
    done
    ;;
esac
EOF

cat > "$STUB/srt" <<'EOF'
#!/usr/bin/env bash
[ "$1" = --settings ] && [ -f "$2" ] && [ "$3" = -- ] || { echo "srt stub: bad args: $*" >&2; exit 64; }
printf '%s\n' "$2" > "$STUB_LOG/srt-settings-path"
{
  printf 'CLAUDE_CONFIG_DIR=%s\n' "${CLAUDE_CONFIG_DIR:-}"
  printf 'CLAUDE_CODE_OAUTH_TOKEN=%s\n' "${CLAUDE_CODE_OAUTH_TOKEN:-}"
  printf 'GH_TOKEN=%s\n' "${GH_TOKEN:-}"
  printf 'GIT_CONFIG_GLOBAL=%s\n' "${GIT_CONFIG_GLOBAL:-}"
  printf 'XDG_CONFIG_HOME=%s\n' "${XDG_CONFIG_HOME:-}"
  printf 'TMPDIR=%s\n' "${TMPDIR:-}"
  printf 'ANTHROPIC_API_KEY=%s\n' "${ANTHROPIC_API_KEY:-}"
} > "$STUB_LOG/srt-env"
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
printf '{"type":"rate_limit_event","rate_limit_info":{"rate_limit_type":"seven_day","utilization":0.40}}\n'
printf '{"type":"rate_limit_event","rate_limit_info":{"rate_limit_type":"five_hour","utilization":0.10}}\n'
printf '{"type":"rate_limit_event","rate_limit_info":{"rate_limit_type":"seven_day","utilization":0.42}}\n'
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

# ケースごとに fake HOME と stub のログを作り直す。出力は $C/out / $C/err、exit code は $C/rc
run_case() {
  C="$WORKDIR/case-$1"
  shift
  mkdir -p "$C/home" "$C/log"
  local rc=0
  env HOME="$C/home" PATH="$STUB:$PATH" STUB_LOG="$C/log" NIGHT_SRT_BIN="$STUB/srt" \
    NIGHT_CLAUDE_BIN="$STUB/claude" NIGHT_MAX_TURNS=7 ANTHROPIC_API_KEY=leak "$@" \
    bash "$TARGET" "${CASE_REPO:-ymnao/example}" 42 > "$C/out" 2> "$C/err" || rc=$?
  RC="$rc"
  RUN="$(find "$C/home/.local/state/night-run/runs" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | head -n 1 || true)"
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
check "print: denyRead に ~ がある" jq_ok '.filesystem.denyRead | index("~")' "$settings"
# allowRead の各要素を ~ 展開し、Keychain・.ssh・home 自身と同じか祖先なら違反
bad_read="$(jq -r --arg home "$C/home" '.filesystem.allowRead[] | sub("^~"; $home) | sub("/+$"; "")
  | select(. as $p | ([$home, "\($home)/Library/Keychains", "\($home)/.ssh"] | any(. == $p or startswith($p + "/"))))' "$settings")"
check "print: allowRead に ~ と Keychain・.ssh の祖先が無い" eq "$bad_read" ""
check "print: allowRead に dotfiles がある" jq_ok --arg d "$REPO_ROOT" '.filesystem.allowRead | index($d)' "$settings"
check "print: allowRead に実行ディレクトリが 1 つある" \
  jq_ok '.filesystem.allowRead | map(select(test("/night-run/runs/ymnao__example-42-[^/]+$"))) | length == 1' "$settings"
check "print: allowWrite は clone と tmp と ~/.claude-night だけ" \
  eq "$(jq -r '.filesystem.allowWrite | map(sub(".*/runs/[^/]+"; "RUN")) | join(",")' "$settings")" "RUN/clone,RUN/tmp,~/.claude-night"
check "print: 置換されない印が残らない" not grep -qE '\{(RUN|DOTFILES)\}' "$settings"

# --- 2. PR ができた ---
run_case pr STUB_PR_URL=https://github.com/ymnao/example/pull/9
check "pr: exit 0" eq "$RC" 0
check "pr: agent-failed を付けない" not gh_called "issue edit"
check "pr: コメントしない" not gh_called "issue comment"
check "pr: 実行ディレクトリがある" test -n "$RUN"
check "pr: clone を消す (権限の無いディレクトリを含んでも)" absent "$RUN/clone"
check "pr: GitHub から clone する" has_line "clone --quiet https://github.com/ymnao/example.git $RUN/clone" "$C/log/git.log"
check "pr: claude は clone の中で起動する" eq "$(cat "$C/log/claude-cwd")" "$(cd "$RUN" && pwd -P)/clone"
check "pr: claude に dontAsk を渡す" eq "$(arg_after --permission-mode)" dontAsk
check "pr: claude に turn の上限を渡す" eq "$(arg_after --max-turns)" 7
check "pr: プロンプトは CONDITIONS.md と /dev 42 の非対話" \
  eq "$(tail -n 1 "$C/log/claude-args")" "$RUN/CONDITIONS.md を読み、/dev 42 を非対話で実行する"
check "pr: CONDITIONS.md に issue がある" contains "ymnao/example#42" "$RUN/CONDITIONS.md"
check "pr: CONDITIONS.md に非対話がある" contains "非対話" "$RUN/CONDITIONS.md"
check "pr: srt に生成した設定を渡す" eq "$(cat "$C/log/srt-settings-path")" "$RUN/srt-settings.json"
for line in CLAUDE_CODE_OAUTH_TOKEN=claude-tok GH_TOKEN=gh-tok "CLAUDE_CONFIG_DIR=$C/home/.claude-night" \
  ANTHROPIC_API_KEY= "GIT_CONFIG_GLOBAL=$RUN/git/config" "TMPDIR=$RUN/tmp" "XDG_CONFIG_HOME=${XDG_CONFIG_HOME:-}"; do
  check "pr: srt の環境に ${line%%=*}=${line#*=}" has_line "$line" "$C/log/srt-env"
done
check "pr: git の attributes を無いファイルへ向ける" has_line "	attributesFile = $RUN/git/attributes" "$RUN/git/config"
check "pr: git の ignore を無いファイルへ向ける" has_line "	excludesFile = $RUN/git/ignore" "$RUN/git/config"
check "pr: attributes のファイルは作らない" absent "$RUN/git/attributes"
check "pr: commit の名前は PAT の user の noreply" has_line "	email = 1+night-bot@users.noreply.github.com" "$RUN/git/config"
check "pr: 外の gh は api user のほかすべて --repo 付き" \
  eq "$(grep -v -- "--repo ymnao/example" "$C/log/gh.log" | grep -vx "api user --jq .*" || true)" ""
check "pr: 外の gh はすべて PAT を使う" not grep -vqx gh-tok "$C/log/gh-token.log"
for kv in 4=pr 6=success 7=12 8=3456 9=1.25 11=five_hour=0.10,seven_day=0.42 12=https://github.com/ymnao/example/pull/9; do
  check "pr: usage.tsv の ${kv%%=*} 列目が ${kv#*=}" eq "$(col "${kv%%=*}")" "${kv#*=}"
done
check "pr: usage.tsv の見出しは 13 列" \
  eq "$(head -n 1 "$C/home/.local/state/night-run/usage.tsv" | awk -F '\t' '{print NF}')" 13
check "pr: 実行ディレクトリに token を書かない" not grep -rqE 'claude-tok|gh-tok' "$RUN"

# --- 3. /dev 自身が止めた ---
run_case dev-stopped STUB_MARKED=true
check "dev-stopped: exit 2" eq "$RC" 2
check "dev-stopped: 印を付け直さない" not gh_called "issue edit"
check "dev-stopped: コメントしない" not gh_called "issue comment"
check "dev-stopped: usage.tsv の outcome" eq "$(col 4)" dev-stopped

# --- 4. PR も印も無い ---
run_case no-pr STUB_MARKED=false
check "no-pr: exit 2" eq "$RC" 2
check "no-pr: agent-failed を付ける" labeled
check "no-pr: 理由をコメントする" contains "PR が無く" "$C/log/comment.md"
check "no-pr: コメントに実行ディレクトリのパスを書かない" not contains "$C/home" "$C/log/comment.md"
check "no-pr: usage.tsv の outcome" eq "$(col 4)" runner-failed

# --- 5. turn の上限 ---
run_case max-turns STUB_CLAUDE=max_turns STUB_PR_URL=https://github.com/ymnao/example/pull/9
check "max-turns: exit 2" eq "$RC" 2
check "max-turns: PR を探さない" not gh_called "pr list"
check "max-turns: agent-failed を付ける" labeled
check "max-turns: コメントに turn の上限" contains "turn の上限 (7)" "$C/log/comment.md"
check "max-turns: usage.tsv の subtype" eq "$(col 6)" error_max_turns
check "max-turns: usage.tsv の終了コード" eq "$(col 5)" 1

# --- 6. 時間の上限 ---
start=$(date +%s)
run_case timeout STUB_CLAUDE=hang NIGHT_RUN_TIMEOUT_SEC=1 NIGHT_RUN_KILL_GRACE_SEC=1
check "timeout: 上限の後すぐに終える" test $(( $(date +%s) - start )) -lt 20
check "timeout: exit 2" eq "$RC" 2
check "timeout: agent-failed を付ける" labeled
check "timeout: claude のプロセスまで止める" not alive "$(cat "$C/log/claude-pid")"
check "timeout: claude の子プロセスまで止める" not alive "$(cat "$C/log/child-pid")"
check "timeout: 壊れた最終行があっても usage.tsv を書く" eq "$(col 4)" runner-failed
check "timeout: result が無い subtype" eq "$(col 6)" none
check "timeout: result が無くても使用率を書く" eq "$(col 11)" "five_hour=0.10,seven_day=0.42"
check "timeout: clone を消す" absent "$RUN/clone"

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
