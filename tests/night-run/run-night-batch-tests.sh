#!/usr/bin/env bash
set -euo pipefail

# scripts/night-batch.sh と scripts/lib/night-select.sh の回帰テスト (gh / security / night-run.sh はスタブ)。
#
# 検証観点:
#   1. lib: glob の近似 (**/ の 0 段、. の字どおり、広めにしかずれない)、時間帯、night.conf の読み取りと拒否、
#      ブロックの抽出と指紋 (コメントの値との照合)
#   2. 起動の判定: 時間帯の外・ロック中は何もしない。死んだ pid のロックは取り直す。ログと latest.log
#   3. 選定: 作者の権限・blocked-by・agent-pr の PR と pending の PR の候補との重なり・open PR の上限・
#      NIGHT_HOT_FILES・番号順・未公開の結果がある issue を飛ばす
#   4. 指紋: 一致しなければ着手せずに止めた理由を pending に登録し、次の候補へ進む
#   5. 印: GitHub に書き込まない。着手時に wip/ に印を置き、終了後に消す。残った印は、結果が無ければ
#      途中で終わったとして pending に登録する。token は repo ごとに発行し、寿命の前に取り直す
#   6. 後始末: 死んだ回の work/ を runs/ へ移して clone などを消す。生きている回は残す
#   7. night-run.sh が exit 1 なら印を消し、exit 3 なら印を残して、夜を打ち切る。exit 4 (週間枠の上限) なら
#      印を消し、失敗にせずに夜を終える

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd "$SCRIPT_DIR" && git rev-parse --show-toplevel)"
TARGET="$REPO_ROOT/scripts/night-batch.sh"
# shellcheck source=scripts/lib/night-select.sh
. "$REPO_ROOT/scripts/lib/night-select.sh"

TMP_BASE="${TMPDIR:-/tmp}"
while [ "$TMP_BASE" != "${TMP_BASE%/}" ]; do
  TMP_BASE="${TMP_BASE%/}"
done
WORKDIR="$(mktemp -d "$TMP_BASE/night-batch-tests.XXXXXX")"
cleanup() { [ -z "${WORKDIR:-}" ] || { chmod -R u+rwx "$WORKDIR" 2>/dev/null; rm -rf "$WORKDIR"; }; }
trap cleanup EXIT

pass=0
fail=0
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
absent() { [ ! -e "$1" ] && [ ! -L "$1" ]; }
contains() { grep -qF -- "$1" "$2" 2>/dev/null; }

# --- 1. lib ---
# glob_match <glob> <path>: 1 行のパスの一覧に ns_glob_first を掛ける
glob_match() {
  printf '%s\n' "$2" > "$WORKDIR/path1"
  ns_glob_first "$1" "$WORKDIR/path1" > /dev/null
}
check "glob: **/ は 0 段にも当たる" glob_match 'src/**/x.ts' src/x.ts
check "glob: **/ は複数段にも当たる" glob_match 'src/**/x.ts' src/a/b/x.ts
check "glob: 末尾の ** は配下に当たる" glob_match 'scripts/lib/**' scripts/lib/a/b.sh
check "glob: 末尾の ** は兄弟に当たらない" not glob_match 'scripts/lib/**' scripts/night-run.sh
check "glob: * は / をまたぐ (広めの近似)" glob_match '*.md' docs/a.md
check "glob: . は字どおり" not glob_match 'a.b' axb
check "glob: [...] は 1 字" glob_match '[ab].txt' a.txt
check "glob: 先頭の ] は字どおりのクラス" glob_match '[]ab].txt' ].txt
check "glob: \\ の次の字は字どおり" glob_match 'a\*b' 'a*b'
check "glob: 否定の直後の ] は字どおり" glob_match '[!]]x' ax
check "glob: [:alpha:] の ] で閉じない" glob_match '[[:alpha:]]x' ax
check "glob: 先頭の ./ を落とす" glob_match './docs/a.md' docs/a.md
check "overlap: 先頭の ./ を落とす" ns_globs_overlap './pnpm-lock.yaml' 'pnpm-lock.yaml'
check "glob: 字どおりのパス" glob_match 'Makefile' Makefile
check "glob: 前方一致にしない" not glob_match 'Makefile' Makefile.local
check "glob: ディレクトリは配下に当たる" glob_match 'scripts' scripts/a.sh
check "glob: 末尾の / のディレクトリも配下に当たる" glob_match 'scripts/' scripts/a.sh
check "glob: ( や $ を字どおりに扱う" glob_match 'a(b)$.txt' 'a(b)$.txt'
printf 'docs/a.md\nscripts/lib/x.sh\n' > "$WORKDIR/paths"
check "glob-first: 当たる最初のパスを出す" eq "$(ns_glob_first 'scripts/**' "$WORKDIR/paths")" scripts/lib/x.sh
check "glob-first: 当たらなければ 1" not ns_glob_first 'src/**' "$WORKDIR/paths"
check "glob-first: 照合できなければ当たった側" ns_glob_first 'src/**' "$WORKDIR/no-such-file"
check "overlap: 広い glob と具体的な glob" ns_globs_overlap 'src/**' 'src/schema/*.sql'
check "overlap: **/ の 0 段" ns_globs_overlap 'pnpm-lock.yaml' '**/pnpm-lock.yaml'
check "overlap: 両方が glob の配下" ns_globs_overlap 'web/**' '**/pnpm-lock.yaml'
check "overlap: 固定部分が前方一致" ns_globs_overlap 'src/**/*.ts' 'src/db/**'
check "overlap: 同じパス" ns_globs_overlap 'Makefile' 'Makefile'
check "overlap: 別のディレクトリは重ならない" not ns_globs_overlap 'docs/**' 'scripts/*.sh'
check "overlap: 別のファイルは重ならない" not ns_globs_overlap 'pnpm-lock.yaml' 'web/pnpm-lock.yaml'
printf '## 受け入れ条件\n```text\nfrom-acceptance\n```\n## 触ってよいファイル\n```text\ndocs/**\n```\n## 決定事項\n```text\nfrom-decisions\n```\n' \
  > "$WORKDIR/sections.md"
check "allowed: UTF-8 のロケールでも別の節を拾わない" \
  eq "$(LC_ALL=en_US.UTF-8 ns_allowed_files "$WORKDIR/sections.md")" 'docs/**'
check "window: 範囲の中" ns_in_window 03 1 6
check "window: 終わりの時刻は外" not ns_in_window 6 1 6
check "window: 日をまたぐ範囲" ns_in_window 23 22 5
check "window: 日をまたぐ範囲の外" not ns_in_window 12 22 5

conf_out() {
  printf '%b' "$1" > "$WORKDIR/conf"
  ns_parse_conf "$WORKDIR/conf" 2>/dev/null
}
check "conf: 既定値" eq "$(conf_out '# c\n\n')" '1|1|||'
check "conf: 値と CRLF" eq "$(conf_out 'NIGHT_MAX_ISSUES=3\r\nNIGHT_MAX_TURNS=050\nNIGHT_HOT_FILES=pnpm-lock.yaml **/schema.sql\n')" \
  '1|3|50||pnpm-lock.yaml **/schema.sql'
check "conf: 知らない KEY は拒否" not conf_out 'NIGHT_FOO=1\n'
check "conf: 整数でない値は拒否" not conf_out 'NIGHT_MAX_ISSUES=a[1]\n'
check "conf: KEY=VALUE でない行は拒否" not conf_out 'export NIGHT_MAX_ISSUES=1\n'
check "conf: HOT_FILES のコマンド置換は拒否" not conf_out 'NIGHT_HOT_FILES=$(id)\n'
check "conf: HOT_FILES の | は拒否" not conf_out 'NIGHT_HOT_FILES=a|b\n'

# issue の JSON を作る。$3 は「触ってよいファイル」の行 (改行区切り)
issue_json() {
  local body
  body="$(printf '本文\r\n\r\n<!-- grill-issue:begin -->\r\n## 受け入れ条件\r\n- `true` → exit 0\r\n\r\n## 触ってよいファイル\r\n```text\r\n%s\r\n```\r\n\r\n## 確認コマンド\r\n```sh\r\ntrue\r\n```\r\n<!-- grill-issue:end -->\r\n' "$3")"
  jq -n --argjson n "$1" --arg a "$2" --arg body "$body" \
    '{number: $n, author_association: $a, body: $body, labels: [{name: "agent-ready"}]}'
}
fp_comment() {
  jq -n --arg a "$2" --arg f "$1" '{author_association: $a, body: "<!-- grill-issue:fingerprint \($f) -->"}'
}
issue_json 1 OWNER 'docs/**' > "$WORKDIR/i1.json"
fp1="$(ns_block_fingerprint "$WORKDIR/i1.json")"
check "block: 指紋の形" eq "$(printf '%s' "$fp1" | grep -cE '^\[[0-9]+,[0-9]+\]$')" 1
ns_block "$WORKDIR/i1.json" > "$WORKDIR/b1.md"
check "block: 触ってよいファイルを取る (CRLF を落とす)" eq "$(ns_allowed_files "$WORKDIR/b1.md")" 'docs/**'
jq -s '.' <(fp_comment '[1,2]' OWNER) <(fp_comment "$fp1" OWNER) <(fp_comment '[3,4]' NONE) > "$WORKDIR/c1.json"
check "comment: 権限のある人の最新の指紋" eq "$(ns_comment_fingerprint "$WORKDIR/c1.json")" "$fp1"
jq '.body |= sub("docs"; "src")' "$WORKDIR/i1.json" > "$WORKDIR/i1x.json"
check "block: ブロックを書き換えると指紋が変わる" not eq "$(ns_block_fingerprint "$WORKDIR/i1x.json")" "$fp1"
jq '.body |= sub("本文"; "本文を足した")' "$WORKDIR/i1.json" > "$WORKDIR/i1y.json"
check "block: ブロックの外の書き換えでは変わらない" eq "$(ns_block_fingerprint "$WORKDIR/i1y.json")" "$fp1"
jq '.body += "\n<!-- grill-issue:begin -->"' "$WORKDIR/i1.json" > "$WORKDIR/i1z.json"
check "block: マーカーが 1 組でなければ何も出さない" eq "$(ns_block_fingerprint "$WORKDIR/i1z.json")" ""

# --- スタブ ---
STUB="$WORKDIR/stub"
mkdir -p "$STUB"
cat > "$STUB/security" <<'EOF'
#!/usr/bin/env bash
case "$*" in *night-run.github-app-key*) printf 'app-key-base64\n' ;; *) exit 44 ;; esac
EOF

# token の発行のスタブ: 呼ばれた repo を 1 行ずつ控える
cat > "$STUB/issue-token" <<'EOF'
#!/usr/bin/env bash
cat > /dev/null
printf '%s\n' "$2" >> "$FIX/token.log"
[ -z "${STUB_TOKEN_FAIL:-}" ] || { echo "night-run-gh-token: GET /repos/$2/installation: 404" >&2; exit 1; }
# STUB_TOKEN_FAIL_AFTER=N: N 回目より後の発行を失敗させる (取り直しの失敗)
if [ -n "${STUB_TOKEN_FAIL_AFTER:-}" ] && [ "$(wc -l < "$FIX/token.log")" -gt "$STUB_TOKEN_FAIL_AFTER" ]; then
  echo "night-run-gh-token: POST /app/installations/1/access_tokens: 502" >&2
  exit 1
fi
printf 'ghs_batch0123456789abcdef\nnight-bot[bot]\t1+night-bot[bot]@users.noreply.github.com\n'
EOF
printf 'Iv23test\n' > "$WORKDIR/client-id"

# gh のスタブ。$FIX の下のファイルを返す。読み取りのほかは来ないはずなので、来たら控えて失敗する
cat > "$STUB/gh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FIX/gh.log"
[ "${GH_TOKEN:-}" = ghs_batch0123456789abcdef ] || { echo "no token" >&2; exit 4; }
path=""
for a in "$@"; do case "$a" in repos/*) path="$a" ;; esac; done
case "$1 $2" in
  "pr list")
    case "$*" in *"--label agent-pr "*) ;; *) echo "gh stub: pr list without --label agent-pr" >&2; exit 9 ;; esac
    cat "$FIX/state/prs.json"
    ;;
  api\ *)
    case "$*" in *" -X "* | *" --method "* | *" -f "* | *" -F "*) printf '%s\n' "$*" >> "$FIX/gh-write.log"; exit 1 ;; esac
    case "$path" in
      */contents/.claude/night.conf)
        [ -f "$FIX/night.conf" ] || { echo "gh: Not Found (HTTP 404)" >&2; exit 1; }
        cat "$FIX/night.conf"
        ;;
      */dependencies/blocked_by) n="${path%/dependencies/*}"; cat "$FIX/blocked-${n##*/}.json" 2>/dev/null || echo '[]' ;;
      */comments) n="${path%/comments}"; cat "$FIX/comments-${n##*/}.json" 2>/dev/null || echo '[]' ;;
      *"/issues?"*labels=agent-ready*) cat "$FIX/issues.json" ;;
      *)
        # repos/<owner>/<repo> そのもの (repo の情報)
        rest="${path#repos/*/}"
        if [ "$rest" = "${rest#*/}" ] && [ "$rest" != "$path" ]; then
          case "$*" in *"--jq .owner.type"*) ;; *) echo "gh stub: repo without --jq" >&2; exit 9 ;; esac
          printf '%s\n' "${STUB_OWNER_TYPE:-User}"
        else
          echo "gh stub: unknown api $path" >&2
          exit 9
        fi
        ;;
    esac
    ;;
  *) printf '%s\n' "$*" >> "$FIX/gh-write.log"; echo "gh stub: unknown $*" >&2; exit 9 ;;
esac
EOF
# date のスタブ: $FIX/hour があれば +%H にその値を返す。ほかは本物へ渡す (PATH の先頭はスタブの置き場)
cat > "$STUB/date" <<'EOF'
#!/usr/bin/env bash
if [ "$*" = +%H ] && [ -f "$FIX/hour" ]; then
  cat "$FIX/hour"
  exit 0
fi
# $FIX/epoch-step があれば、+%s を呼ぶたびにその秒数だけ進める
if [ "$*" = +%s ] && [ -f "$FIX/epoch-step" ]; then
  e="$(cat "$FIX/epoch" 2>/dev/null || echo 1000000)"
  e=$((e + $(cat "$FIX/epoch-step")))
  printf '%s\n' "$e" > "$FIX/epoch"
  printf '%s\n' "$e"
  exit 0
fi
PATH="${PATH#*:}" exec date "$@"
EOF
# night-run.sh のスタブ: 引数と上限の環境変数と、処理中の印があったかを残し、stdin を読み切る。
# rc 0 なら PR の候補 (変えたファイルは pr/<N>.txt)、rc 2 なら止めた理由を pending に登録する。
# STUB_RUN_HOUR があれば、終わった後の時刻をそれにする
cat > "$WORKDIR/night-run-stub.sh" <<'EOF'
cat > /dev/null
printf '%s %s turns=%s timeout=%s\n' "$1" "$2" "${NIGHT_MAX_TURNS:-}" "${NIGHT_ISSUE_TIMEOUT_MIN:-}" >> "$FIX/runs.log"
key="${1/\//__}-$2"
st="$HOME/.local/state/night-run"
[ ! -f "$st/wip/$key" ] || printf '%s\n' "$2" >> "$FIX/wip-seen"
rc="${STUB_RUN_RC:-0}"
[ -z "${STUB_RUN_HOUR:-}" ] || printf '%s\n' "$STUB_RUN_HOUR" > "$FIX/hour"
if [ "$rc" = 0 ] || [ "$rc" = 2 ]; then
  if mkdir -p "$st/pending/$key" 2>/dev/null; then
    printf '%s\n' "$1" > "$st/pending/$key/repo"
    printf '%s\n' "$2" > "$st/pending/$key/issue"
    if [ "$rc" = 0 ]; then
      printf 'pr\n' > "$st/pending/$key/kind"
      printf 'pr/%s.txt\n' "$2" > "$st/pending/$key/files.txt"
    else
      printf 'failed\n' > "$st/pending/$key/kind"
      printf 'night-run stub stopped\n' > "$st/pending/$key/comment.md"
    fi
  fi
fi
printf 'night-run stub %s\n' "$2"
exit "$rc"
EOF

for f in security gh date issue-token; do chmod +x "$STUB/$f"; done

# ケースの準備: new_case <名前> で $FIX を作り直す。issue は add_issue <N> <作者> <触ってよいファイル> [指紋を壊す]
new_case() {
  C="$WORKDIR/case-$1"
  FIX="$C/fix"
  mkdir -p "$C/home/.config/night-run" "$FIX/state"
  printf 'ymnao/example\n' > "$C/home/.config/night-run/repos"
  printf 'NIGHT_MAX_ISSUES=1\n' > "$FIX/night.conf"
  echo '[]' > "$FIX/state/prs.json"
  ST="$C/home/.local/state/night-run"
  echo '[]' > "$FIX/issues.json"
}
add_issue() {
  local n="$1" fp
  issue_json "$n" "$2" "$3" > "$FIX/i.json"
  fp="$(ns_block_fingerprint "$FIX/i.json")"
  [ "${4:-}" != broken ] || fp='[1,1]'
  fp_comment "$fp" OWNER | jq -s '.' > "$FIX/comments-$n.json"
  jq --slurpfile i "$FIX/i.json" '. + $i' "$FIX/issues.json" > "$FIX/x.json" && mv "$FIX/x.json" "$FIX/issues.json"
}
run_batch() {
  RC=0
  env HOME="$C/home" PATH="$STUB:$PATH" FIX="$FIX" NIGHT_RUN_BIN="$WORKDIR/night-run-stub.sh" \
    NIGHT_GH_TOKEN_BIN="$STUB/issue-token" NIGHT_APP_CLIENT_ID_FILE="$WORKDIR/client-id" \
    NIGHT_NOW_HOUR="${HOUR-2}" "$@" bash "$TARGET" > "$C/out" 2> "$C/err" || RC=$?
  LOGF="$C/home/.local/state/night-run/latest.log"
}
# pending_kind <issue>: その issue の pending の種類 (無ければ空)
pending_kind() { cat "$ST/pending/ymnao__example-$1/kind" 2>/dev/null || true; }
pending_comment() { printf '%s\n' "$ST/pending/ymnao__example-$1/comment.md"; }
# add_pending <issue> <kind> [変えたファイル]: 前の晩の未公開の結果を置く
add_pending() {
  local d="$ST/pending/ymnao__example-$1"
  mkdir -p "$d"
  printf 'ymnao/example\n' > "$d/repo"
  printf '%s\n' "$1" > "$d/issue"
  printf '%s\n' "$2" > "$d/kind"
  [ -z "${3:-}" ] || printf '%s\n' "$3" > "$d/files.txt"
}
add_wip() {
  mkdir -p "$ST/wip"
  printf 'ymnao/example\n%s\n' "$1" > "$ST/wip/ymnao__example-$1"
}
wrote_nothing() { absent "$FIX/gh-write.log"; }
ran() { [ "$(cut -d' ' -f2 < "$FIX/runs.log" 2>/dev/null | tr '\n' ' ')" = "$1" ]; }
# 終わったプロセスの pid (死んだ回のロックと runner.pid に使う)
dead_pid() {
  local p
  sleep 0 &
  p=$!
  wait "$p"
  printf '%s\n' "$p"
}
gh_called() { contains "$1" "$FIX/gh.log"; }

# --- 2. 起動の判定 ---
new_case window
add_issue 5 OWNER 'docs/**'
HOUR=12 run_batch
check "window: exit 0" eq "$RC" 0
check "window: gh を呼ばない" absent "$FIX/gh.log"
check "window: 何もしない起動は latest.log を張り替えない" absent "$LOGF"
check "window: その回のログに理由" contains "時間帯" "$(ls "$C"/home/.local/state/night-run/nights/*.log)"

new_case window-recheck
printf 'NIGHT_MAX_ISSUES=2\nNIGHT_MAX_OPEN_AGENT_PRS=5\n' > "$FIX/night.conf"
add_issue 5 OWNER 'docs/**'
add_issue 6 OWNER 'src/**'
echo 02 > "$FIX/hour"
HOUR="" run_batch STUB_RUN_HOUR=09
check "window-recheck: 2 件目の前に時間帯を見直す" ran "5 "
check "window-recheck: 理由をログに" contains "時間帯を過ぎた" "$LOGF"
check "window-recheck: 時間帯を過ぎて終えるのは exit 0" eq "$RC" 0
check "window-recheck: latest.log は nights/ の symlink" eq "$(readlink "$LOGF" | cut -d/ -f1)" nights

new_case window-next-repo
printf 'ymnao/example\nymnao/second\n' > "$C/home/.config/night-run/repos"
add_issue 5 OWNER 'docs/**'
add_issue 6 OWNER 'src/**'
echo 02 > "$FIX/hour"
HOUR="" run_batch STUB_RUN_HOUR=09
check "window-next-repo: 前の repo の後に時間帯を過ぎたら次の repo に着手しない" ran "5 "
check "window-next-repo: 次の repo の gh を呼ばない" not gh_called "ymnao/second"

# ps が起動時刻を返さない環境 (agent の sandbox など) では、起動時刻の照合を測れない
LSTART="$(LC_ALL=C ps -o lstart= -p "$$" 2>/dev/null || true)"
new_case lock-busy
add_issue 5 OWNER 'docs/**'
mkdir -p "$C/home/.local/state/night-run/lock"
# 書く側と同じく前後の空白を付けたまま残す (読み手が両辺をそろえる)
printf '%s\n %s \n' "$$" "$LSTART" > "$C/home/.local/state/night-run/lock/pid"
run_batch
check "lock-busy: exit 0" eq "$RC" 0
check "lock-busy: gh を呼ばない" absent "$FIX/gh.log"
check "lock-busy: 他の回のロックを消さない" eq "$(sed -n 1p "$C/home/.local/state/night-run/lock/pid")" "$$"

new_case lock-unknown
add_issue 5 OWNER 'docs/**'
mkdir -p "$C/home/.local/state/night-run/lock"
# 起動時刻を取れなかった回のロック (pid は生きている)
printf '%s\n\n' "$$" > "$C/home/.local/state/night-run/lock/pid"
run_batch
check "lock-unknown: 起動時刻が分からなければ取らない" absent "$FIX/gh.log"

if [ -n "$LSTART" ]; then
  new_case lock-reused
  add_issue 5 OWNER 'docs/**'
  mkdir -p "$C/home/.local/state/night-run/lock"
  # 生きている pid が、ロックを書いた回とは別のプロセスへ使い回された形
  printf '%s\nThu Jan  1 00:00:00 1970\n' "$$" > "$C/home/.local/state/night-run/lock/pid"
  run_batch
  check "lock-reused: 起動時刻が違えば取り直す" ran "5 "
else
  printf 'SKIP: lock-busy の起動時刻の照合と lock-reused (ps が起動時刻を返さない)\n'
fi

new_case lock-stale
add_issue 5 OWNER 'docs/**'
mkdir -p "$C/home/.local/state/night-run/lock"
dead_pid > "$C/home/.local/state/night-run/lock/pid"
run_batch
check "lock-stale: 取り直して着手する" ran "5 "
check "lock-stale: 終わったらロックを消す" absent "$C/home/.local/state/night-run/lock"

# --- 3. 選定とラベル ---
new_case pr
printf 'NIGHT_MAX_ISSUES=1\nNIGHT_MAX_TURNS=30\nNIGHT_ISSUE_TIMEOUT_MIN=45\n' > "$FIX/night.conf"
add_issue 7 OWNER 'docs/**'
add_issue 5 OWNER 'scripts/**'
add_issue 3 OWNER 'docs/**'
add_issue 4 OWNER 'docs/**'
# 3 は agent-failed も付いたまま、4 は PR (issues API は PR も返す)
jq 'map(if .number == 3 then .labels += [{name: "agent-failed"}] elif .number == 4 then .pull_request = {} else . end)' \
  "$FIX/issues.json" > "$FIX/x.json" && mv "$FIX/x.json" "$FIX/issues.json"
run_batch
check "pr: exit 0" eq "$RC" 0
check "pr: 番号の小さい順に 1 件だけ" ran "5 "
check "pr: conf の上限を night-run.sh に渡す" contains "ymnao/example 5 turns=30 timeout=45" "$FIX/runs.log"
check "pr: GitHub に何も書かない" wrote_nothing
check "pr: night-run.sh の間は処理中の印を置く" eq "$(cat "$FIX/wip-seen" 2>/dev/null)" 5
check "pr: 終了後に処理中の印を消す" absent "$ST/wip/ymnao__example-5"
check "pr: token はこの repo に発行する" eq "$(cat "$FIX/token.log")" ymnao/example
check "pr: night-run.sh の出力をログに残す" contains "night-run stub 5" "$LOGF"
check "pr: night.conf は default branch から読む" gh_called "repos/ymnao/example/contents/.claude/night.conf"

new_case author
add_issue 5 NONE 'docs/**'
add_issue 6 CONTRIBUTOR 'docs/**'
add_issue 7 COLLABORATOR 'docs/**'
run_batch
check "author: 書き込み権限の無い作者の issue を飛ばす" ran "7 "
check "author: 飛ばした issue の理由を pending に登録する" eq "$(pending_kind 5)" failed
check "author: 理由をコメントの材料にする" contains "書き込み権限が無い" "$(pending_comment 6)"
check "author: GitHub に何も書かない" wrote_nothing

new_case org-repo
add_issue 5 OWNER 'docs/**'
run_batch STUB_OWNER_TYPE=Organization
check "org-repo: 個人アカウントの repo でなければ着手しない" not test -e "$FIX/runs.log"
check "org-repo: night.conf も読まない" not gh_called "contents/.claude/night.conf"
check "org-repo: 理由をログに" contains "個人アカウントの repo でない" "$LOGF"

new_case no-block
add_issue 5 OWNER ''
add_issue 6 OWNER 'docs/**'
run_batch
check "no-block: 触ってよいファイルの無い issue に着手しない" ran "6 "
check "no-block: 理由を pending に登録する" eq "$(pending_kind 5)" failed

new_case blocked
add_issue 5 OWNER 'docs/**'
add_issue 6 OWNER 'docs/**'
add_issue 7 OWNER 'docs/**'
echo '[{"number": 3, "state": "open"}]' > "$FIX/blocked-5.json"
echo '[{"number": 4, "state": "closed"}]' > "$FIX/blocked-6.json"
run_batch
check "blocked: open な blocked-by があれば飛ばし、closed なら着手する" ran "6 "
check "blocked: 飛ばした理由をログに" contains "#3" "$LOGF"

new_case overlap
printf 'NIGHT_MAX_OPEN_AGENT_PRS=2\n' > "$FIX/night.conf"
echo '[{"number": 90, "files": [{"path": "scripts/a.sh"}], "closingIssuesReferences": [{"number": 1}]}]' > "$FIX/state/prs.json"
add_issue 5 OWNER 'scripts/**'
add_issue 6 OWNER 'docs/**'
run_batch
check "overlap: agent-pr の PR が変えたファイルに触る issue を飛ばす" ran "6 "

new_case overlap-pending
printf 'NIGHT_MAX_OPEN_AGENT_PRS=2\n' > "$FIX/night.conf"
add_pending 1 pr scripts/a.sh
add_issue 5 OWNER 'scripts/**'
add_issue 6 OWNER 'docs/**'
run_batch
check "overlap-pending: pending の PR の候補が変えたファイルに触る issue も飛ばす" ran "6 "

new_case pending-skip
printf 'NIGHT_MAX_OPEN_AGENT_PRS=5\n' > "$FIX/night.conf"
add_pending 5 failed
add_issue 5 OWNER 'docs/**'
add_issue 6 OWNER 'src/**'
run_batch
check "pending-skip: 未公開の結果がある issue は拾わない" ran "6 "
check "pending-skip: 未公開の結果を上書きしない" absent "$(pending_comment 5)"

new_case pending-other-repo
printf 'NIGHT_MAX_OPEN_AGENT_PRS=1\n' > "$FIX/night.conf"
# 名前が前方一致する別の repo (ymnao/example-x) の PR の候補は数えない
mkdir -p "$ST/pending/ymnao__example-x-1"
printf 'ymnao/example-x\n' > "$ST/pending/ymnao__example-x-1/repo"
printf 'pr\n' > "$ST/pending/ymnao__example-x-1/kind"
add_issue 5 OWNER 'docs/**'
run_batch
check "pending-other-repo: 別の repo の PR の候補を上限に数えない" ran "5 "

new_case big-pr
printf 'NIGHT_MAX_OPEN_AGENT_PRS=2\n' > "$FIX/night.conf"
jq -n '[{number: 90, files: [range(100) | {path: "x/\(.).txt"}], closingIssuesReferences: []}]' > "$FIX/state/prs.json"
add_issue 5 OWNER 'docs/**'
run_batch
check "big-pr: 変更ファイルが 100 件の PR があれば着手しない" not test -e "$FIX/runs.log"

new_case max-open
echo '[{"number": 90, "files": [], "closingIssuesReferences": []}]' > "$FIX/state/prs.json"
add_issue 5 OWNER 'docs/**'
run_batch
check "max-open: 上限に達していれば着手しない" not test -e "$FIX/runs.log"
check "max-open: 処理中の印を置かない" absent "$ST/wip"

new_case max-open-pending
add_pending 1 pr docs/x.md
add_issue 5 OWNER 'src/**'
run_batch
check "max-open-pending: pending の PR の候補も上限に数える" not test -e "$FIX/runs.log"

new_case max-open-tonight
printf 'NIGHT_MAX_ISSUES=3\n' > "$FIX/night.conf"
add_issue 5 OWNER 'docs/**'
add_issue 6 OWNER 'src/**'
run_batch
check "max-open-tonight: 今夜作った PR も数える" ran "5 "

new_case two
printf 'NIGHT_MAX_ISSUES=2\nNIGHT_MAX_OPEN_AGENT_PRS=5\n' > "$FIX/night.conf"
add_issue 5 OWNER 'docs/**'
add_issue 6 OWNER 'src/**'
add_issue 7 OWNER 'lib/**'
run_batch
check "two: NIGHT_MAX_ISSUES で打ち切る" ran "5 6 "

new_case hot
printf 'NIGHT_MAX_ISSUES=3\nNIGHT_MAX_OPEN_AGENT_PRS=5\nNIGHT_HOT_FILES=pnpm-lock.yaml schema.sql\n' > "$FIX/night.conf"
add_issue 5 OWNER 'pnpm-lock.yaml'
add_issue 6 OWNER 'src/**'
add_issue 7 OWNER 'schema.sql'
run_batch
check "hot: 当たる issue は 1 晩 1 件まで" ran "5 6 "
check "hot: 飛ばした理由をログに" contains "#7: NIGHT_HOT_FILES" "$LOGF"

# --- 4. 指紋 ---
new_case fingerprint
add_issue 5 OWNER 'docs/**' broken
add_issue 6 OWNER 'docs/**'
run_batch
check "fingerprint: 一致しない issue に着手せず、次へ進む" ran "6 "
check "fingerprint: 理由を pending に登録する" eq "$(pending_kind 5)" failed
check "fingerprint: 理由をコメントの材料にする" contains "指紋が一致しない" "$(pending_comment 5)"

new_case fingerprint-release-fails
printf 'NIGHT_MAX_ISSUES=2\nNIGHT_MAX_OPEN_AGENT_PRS=5\n' > "$FIX/night.conf"
add_issue 5 OWNER 'docs/**' broken
add_issue 6 OWNER 'docs/**'
add_issue 7 OWNER 'src/**'
# pending の置き場をファイルで塞ぎ、登録を失敗させる
mkdir -p "$ST"
: > "$ST/pending"
run_batch
check "fingerprint-release-fails: 登録に失敗しても次の周で同じ issue を登録し直さない" \
  eq "$(grep -c '#5 の理由を pending に登録できなかった' "$LOGF")" 1
check "fingerprint-release-fails: 残りの候補へ進む" ran "6 7 "

new_case fingerprint-third
add_issue 5 OWNER 'docs/**'
# 権限の無い人が後から正しくない指紋を書いても、権限のある人の最新を使う。権限の無い人の指紋だけなら一致しない
jq '. + [{author_association: "NONE", body: "<!-- grill-issue:fingerprint [1,1] -->"}]' "$FIX/comments-5.json" > "$FIX/x.json"
mv "$FIX/x.json" "$FIX/comments-5.json"
add_issue 6 OWNER 'docs/**'
jq 'map(.author_association = "NONE")' "$FIX/comments-6.json" > "$FIX/x.json"
mv "$FIX/x.json" "$FIX/comments-6.json"
printf 'NIGHT_MAX_ISSUES=2\nNIGHT_MAX_OPEN_AGENT_PRS=5\n' > "$FIX/night.conf"
run_batch
check "fingerprint-third: 権限の無い人の指紋は使わない" ran "5 "
check "fingerprint-third: 権限の無い人の指紋だけなら着手しない" eq "$(pending_kind 6)" failed

# --- 5. 残った処理中の印と token ---
new_case stale-wip
add_wip 3
add_wip 4
add_pending 4 pr docs/x.md
printf 'NIGHT_MAX_OPEN_AGENT_PRS=5\n' > "$FIX/night.conf"
run_batch
check "stale-wip: 結果が無ければ途中で終わったと pending に登録する" contains "途中で終わった" "$(pending_comment 3)"
check "stale-wip: 結果があれば上書きしない" eq "$(pending_kind 4)" pr
check "stale-wip: 印を消す" absent "$ST/wip/ymnao__example-3"
check "stale-wip: 結果のある回の印も消す" absent "$ST/wip/ymnao__example-4"

new_case stale-wip-unregistered
add_wip 3
add_issue 3 OWNER 'docs/**'
mkdir -p "$ST"
printf 'x\n' > "$ST/pending"
run_batch
check "stale-wip-unregistered: 登録できなければ印を残す" test -f "$ST/wip/ymnao__example-3"
check "stale-wip-unregistered: 印の残る issue には着手しない" not test -e "$FIX/runs.log"
check "stale-wip-unregistered: 理由をログに" contains "印を残し、今夜はこの issue を拾わない" "$LOGF"

new_case token-fail
printf 'ymnao/example\nymnao/second\n' > "$C/home/.config/night-run/repos"
add_issue 5 OWNER 'docs/**'
run_batch STUB_TOKEN_FAIL=1
check "token-fail: token を発行できない repo には着手しない" not test -e "$FIX/runs.log"
check "token-fail: 理由をログに" contains "GitHub App の token を発行できない" "$LOGF"
check "token-fail: 次の repo へ進む" eq "$(tr '\n' ' ' < "$FIX/token.log")" "ymnao/example ymnao/second "
check "token-fail: gh を呼ばない" absent "$FIX/gh.log"

new_case token-refresh
add_issue 5 OWNER 'docs/**'
# date +%s が呼ばれるたびに 1000 秒進む (night-run.sh を待つ間に 50 分を過ぎた形)
echo 1000 > "$FIX/epoch-step"
run_batch
check "token-refresh: 50 分を過ぎたら token を取り直す" test "$(grep -c '^ymnao/example$' "$FIX/token.log")" -ge 2
check "token-refresh: 取り直しても着手する" ran "5 "

new_case token-refresh-fail
add_issue 5 OWNER 'docs/**'
echo 1000 > "$FIX/epoch-step"
run_batch STUB_TOKEN_FAIL_AFTER=1
# gh のエラーと同じく、詳細は stderr (launchd.log) に出る
check "token-refresh-fail: 取り直しに失敗した理由を stderr に" contains "access_tokens: 502" "$C/err"
check "token-refresh-fail: その repo を飛ばしたことをログに" contains "PR を取れないので飛ばす" "$LOGF"

# --- 6. 後始末 ---
new_case leftover
add_issue 5 OWNER 'docs/**'
W="$C/home/.local/state/night-run/work"
mkdir -p "$W/dead/clone/.git" "$W/dead/out" "$W/live/clone"
printf 'keep\n' > "$W/dead/CONDITIONS.md"
chmod 000 "$W/dead/clone/.git"
R="$C/home/.local/state/night-run/runs"
mkdir -p "$R/killed/clone" "$R/publishing/clone"
dead_pid > "$R/killed/runner.pid"
printf '%s\n' "$$" > "$R/publishing/runner.pid"
dead_pid > "$W/dead/runner.pid"
printf '%s\n' "$$" > "$W/live/runner.pid"
run_batch
check "leftover: runs/ に移した後に死んだ回も消す" absent "$R/killed/clone"
check "leftover: runs/ の生きている回 (公開の処理中) は残す" test -d "$R/publishing/clone"
check "leftover: 死んだ回を runs/ へ移す" contains keep "$R/dead/CONDITIONS.md"
check "leftover: clone/ を消す" absent "$R/dead/clone"
check "leftover: out/ を消す" absent "$R/dead/out"
check "leftover: 生きている回は残す" test -d "$W/live/clone"
check "leftover: 消しきれた回は開けるまま" test -x "$R/dead"

# 消せない属性は macOS だけのもの
if [ "$(uname)" = Darwin ]; then
  new_case leftover-undeletable
  W="$C/home/.local/state/night-run/work"
  mkdir -p "$W/dead/clone"
  dead_pid > "$W/dead/runner.pid"
  : > "$W/dead/clone/f"
  chflags uchg "$W/dead/clone/f"
  run_batch
  R="$C/home/.local/state/night-run/runs"
  check "leftover-undeletable: 残った回は cd できない" not bash -c 'cd "$1" 2>/dev/null' _ "$R/dead"
  check "leftover-undeletable: 残ったものをログに出す" contains "消せなかった: clone" "$LOGF"
  check "leftover-undeletable: 開けなくしたことをログに出す" contains "開けなくした: $R/dead" "$LOGF"
  check "leftover-undeletable: 夜の処理は続ける" contains "今夜の処理を終えた" "$LOGF"
  chmod 700 "$R/dead" || true
  check "leftover-undeletable: 消せないものが残っている (前提)" chflags nouchg "$R/dead/clone/f"
fi

# --- 7. 不備と打ち切り ---
new_case no-conf
rm -f "$FIX/night.conf"
add_issue 5 OWNER 'docs/**'
run_batch
check "no-conf: night.conf が無い repo は飛ばす" not test -e "$FIX/runs.log"
check "no-conf: 理由をログに" contains "night.conf を読めない" "$LOGF"

new_case bad-conf
printf 'NIGHT_HOT_FILES=$(touch %s/pwned)\n' "$WORKDIR" > "$FIX/night.conf"
add_issue 5 OWNER 'docs/**'
run_batch
check "bad-conf: 不正な night.conf の repo は飛ばす" not test -e "$FIX/runs.log"
check "bad-conf: 値を実行しない" absent "$WORKDIR/pwned"

new_case run-fail
printf 'ymnao/example\nymnao/second\n' > "$C/home/.config/night-run/repos"
add_issue 5 OWNER 'docs/**'
run_batch STUB_RUN_RC=1
check "run-fail: exit 1" eq "$RC" 1
check "run-fail: 印を消す (次の晩にまた拾う)" absent "$ST/wip/ymnao__example-5"
check "run-fail: 止めた理由を登録しない" eq "$(pending_kind 5)" ""
check "run-fail: 次の repo へ進まない" not gh_called "ymnao/second"

new_case run-mark-fail
printf 'ymnao/example\nymnao/second\n' > "$C/home/.config/night-run/repos"
add_issue 5 OWNER 'docs/**'
run_batch STUB_RUN_RC=3
check "run-mark-fail: exit 1" eq "$RC" 1
check "run-mark-fail: 印を残す (次の晩に途中で終わった回として登録する)" test -f "$ST/wip/ymnao__example-5"
check "run-mark-fail: 次の repo へ進まない" not gh_called "ymnao/second"

new_case run-budget
printf 'ymnao/example\nymnao/second\n' > "$C/home/.config/night-run/repos"
add_issue 5 OWNER 'docs/**'
run_batch STUB_RUN_RC=4
check "run-budget: exit 0 (週間枠の上限は失敗ではない)" eq "$RC" 0
check "run-budget: 印を消す (次の晩にまた拾う)" absent "$ST/wip/ymnao__example-5"
check "run-budget: 止めた理由を登録しない" eq "$(pending_kind 5)" ""
check "run-budget: 枠は共有なので次の repo へ進まない" not gh_called "ymnao/second"
check "run-budget: ログに週間枠と書く" contains "週間枠の上限" "$LOGF"

new_case stdin
printf 'ymnao/example\nymnao/second\n' > "$C/home/.config/night-run/repos"
add_issue 5 OWNER 'docs/**'
run_batch
check "stdin: night-run.sh が stdin を読んでも次の repo へ進む" gh_called "repos/ymnao/second/contents/.claude/night.conf"

new_case run-stopped
add_issue 5 OWNER 'docs/**'
run_batch STUB_RUN_RC=2
check "run-stopped: exit 0" eq "$RC" 0
check "run-stopped: 印を消す" absent "$ST/wip/ymnao__example-5"
check "run-stopped: night-run.sh が登録した理由を書き換えない" contains "night-run stub stopped" "$(pending_comment 5)"
check "run-stopped: GitHub に何も書かない" wrote_nothing

new_case bad-repo
printf 'ymnao/x;id\n# comment\n\nymnao/example\n' > "$C/home/.config/night-run/repos"
add_issue 5 OWNER 'docs/**'
run_batch
check "bad-repo: 形の違う行を飛ばして次へ進む" ran "5 "
check "bad-repo: 形の違う repo で gh を呼ばない" not gh_called "x;id"

printf '\nnight-batch tests: %d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
