#!/usr/bin/env bash
set -euo pipefail

# scripts/night-publish.sh の回帰テスト (gh はスタブ。git は本物で、GitHub の代わりに手元の bare repo を
# NIGHT_GITHUB_URL で渡す)。
#
# 検証観点:
#   1. PR の候補: y で night/<issue>-<時刻> へ push し、照合済みの題と本文で PR を作り、agent-pr を付けて
#      agent-ready を外す。n は何もしない、d は pending から消すだけ。打ち直しは同じブランチに push する
#   2. .github/ を変える候補は y でも push しない
#   3. 止めた理由: y でコメントして agent-failed に付け替える。コメントに失敗したら pending に残す
#   4. 夜に作られた文字列: 端末に制御文字を出さない。形の違う・材料の欠けた pending は gh を打たず、d で捨てられる
#   5. 途中で失敗したら pending に残し、打ち直すと PR とコメントを二重に作らない。途中まで公開したものを d で
#      捨てるときは、agent-ready を手で外すよう知らせる

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd "$SCRIPT_DIR" && git rev-parse --show-toplevel)"
TARGET="$REPO_ROOT/scripts/night-publish.sh"

TMP_BASE="${TMPDIR:-/tmp}"
while [ "$TMP_BASE" != "${TMP_BASE%/}" ]; do
  TMP_BASE="${TMP_BASE%/}"
done
WORKDIR="$(mktemp -d "$TMP_BASE/night-publish-tests.XXXXXX")"
trap 'rm -rf "$WORKDIR"' EXIT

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

STUB="$WORKDIR/stub"
mkdir -p "$STUB"
cat > "$STUB/gh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$STUB_LOG/gh.log"
[ "$1 $2" != "${STUB_GH_FAIL:-}" ] || exit 1
case "$1 $2" in
  "pr create")
    printf '%s\n' "$@" > "$STUB_LOG/pr-create-args"
    while [ $# -gt 0 ]; do [ "$1" != --body-file ] || cp "$2" "$STUB_LOG/pr-body.md"; shift; done
    printf 'https://github.com/ymnao/example/pull/9\n' | tee "$STUB_LOG/pr-created"
    exit "${STUB_PR_CREATE_RC:-0}"
    ;;
  "pr list")
    cat "$STUB_LOG/pr-created" 2>/dev/null || printf '\n'
    ;;
  "issue comment")
    while [ $# -gt 0 ]; do [ "$1" != --body-file ] || cp "$2" "$STUB_LOG/comment.md"; shift; done
    ;;
esac
EOF
chmod +x "$STUB/gh"

g() { git -c user.name=t -c user.email=t@example.com "$@"; }

# GitHub の代わりの bare repo (main に commit 1 つ)
seed="$WORKDIR/seed"
git init -q -b main "$seed"
git -C "$seed" config gc.auto 0
git -C "$seed" config maintenance.auto false
printf 'base\n' > "$seed/README"
git -C "$seed" add README
g -C "$seed" commit -q -m base
REMOTE="$WORKDIR/remote/ymnao/example.git"
mkdir -p "$WORKDIR/remote/ymnao"
git clone -q --bare "$seed" "$REMOTE"
git -C "$REMOTE" config gc.auto 0

STAMP=20261212T010203Z
RUN_ID="ymnao__example-42-$STAMP"

# new_case <名前>: fake HOME を作り直す
new_case() {
  C="$WORKDIR/case-$1"
  mkdir -p "$C/home" "$C/log"
  ST="$C/home/.local/state/night-run"
  PEND="$ST/pending/ymnao__example-42"
  git -C "$REMOTE" for-each-ref --format='%(refname)' refs/heads/night | while read -r ref; do
    git -C "$REMOTE" update-ref -d "$ref"
  done
}
# add_pr <変えるファイル> [題]: night-run.sh が作るのと同じ形の PR の候補を pending に置く
add_pr() {
  local rdir="$ST/runs/$RUN_ID" w="$C/work"
  mkdir -p "$rdir/scan" "$PEND"
  git clone -q "$REMOTE" "$w"
  mkdir -p "$w/$(dirname "$1")"
  printf 'change\n' > "$w/$1"
  git -C "$w" add "$1"
  g -C "$w" commit -q -m "feat: change"
  git init -q --bare "$rdir/publish.git"
  git -C "$rdir/publish.git" fetch -q "$REMOTE" "refs/heads/main:refs/remotes/origin/base"
  git -C "$rdir/publish.git" fetch -q "$w" "HEAD:refs/heads/candidate"
  printf '%s\n' "${2:-feat: 変更する}" > "$rdir/scan/title.txt"
  printf '## Summary\n本文\n\nCloses #42\n' > "$rdir/pr-body.md"
  printf 'ymnao/example\n' > "$PEND/repo"
  printf '42\n' > "$PEND/issue"
  printf 'pr\n' > "$PEND/kind"
  printf '%s\n' "$RUN_ID" > "$PEND/run"
  printf 'main\n' > "$PEND/base"
  CAND="$(git -C "$rdir/publish.git" rev-parse refs/heads/candidate)"
}
add_failed() {
  mkdir -p "$PEND"
  printf 'ymnao/example\n42\nfailed\n' | {
    read -r r && printf '%s\n' "$r" > "$PEND/repo"
    read -r i && printf '%s\n' "$i" > "$PEND/issue"
    read -r k && printf '%s\n' "$k" > "$PEND/kind"
  }
  printf '%b' "${1:-夜間ランナーがこの issue を止めました。\n}" > "$PEND/comment.md"
}
# run_publish <stdin の答え> [環境変数...]
run_publish() {
  local ans="$1"
  shift
  RC=0
  printf '%b' "$ans" | env HOME="$C/home" PATH="$STUB:$PATH" STUB_LOG="$C/log" \
    NIGHT_GITHUB_URL="file://$WORKDIR/remote" "$@" bash "$TARGET" > "$C/out" 2> "$C/err" || RC=$?
}
gh_called() { contains "$1" "$C/log/gh.log"; }
gh_count() { grep -cF -- "$1" "$C/log/gh.log" 2>/dev/null || true; }
arg_after() { grep -A1 -xF -- "$1" "$2" | tail -n 1; }
night_ref() { git -C "$REMOTE" rev-parse -q --verify "refs/heads/night/42-$STAMP" 2>/dev/null || true; }

# --- 1. PR の候補 ---
new_case pr-y
add_pr docs/a.md
run_publish 'y\n'
check "pr-y: exit 0" eq "$RC" 0
check "pr-y: night/<issue>-<時刻> へ候補の commit を push する" eq "$(night_ref)" "$CAND"
check "pr-y: main は動かさない" eq "$(git -C "$REMOTE" log -1 --format=%s main)" base
check "pr-y: PR の head は push したブランチ" eq "$(arg_after --head "$C/log/pr-create-args")" "night/42-$STAMP"
check "pr-y: PR の base は default branch" eq "$(arg_after --base "$C/log/pr-create-args")" main
check "pr-y: PR の repo" eq "$(arg_after --repo "$C/log/pr-create-args")" ymnao/example
check "pr-y: PR の題は照合済みの title.txt" eq "$(arg_after --title "$C/log/pr-create-args")" "feat: 変更する"
check "pr-y: PR の本文は照合済みの pr-body.md" contains "Closes #42" "$C/log/pr-body.md"
check "pr-y: PR の作成にはラベルを付けない" not grep -qxF -- --label "$C/log/pr-create-args"
check "pr-y: agent-pr のラベルを用意する" gh_called "label create agent-pr --repo ymnao/example"
check "pr-y: 既存のラベルの色と説明を上書きしない" not gh_called "--force"
check "pr-y: 既存の PR を push したブランチで探す" gh_called "pr list --repo ymnao/example --head night/42-$STAMP --state all"
check "pr-y: 既存の PR は fork のものを除き、候補と同じ commit のものだけを採る" \
  gh_called "select((.isCrossRepository | not) and .headRefOid == \"$CAND\")"
check "pr-y: 初めての公開では途中で失敗したと出さない" not contains "途中で失敗した" "$C/out"
check "pr-y: PR に agent-pr を付ける" gh_called "pr edit https://github.com/ymnao/example/pull/9 --repo ymnao/example --add-label agent-pr"
check "pr-y: issue の agent-ready を外す" gh_called "issue edit 42 --repo ymnao/example --remove-label agent-ready"
check "pr-y: pending から消す" absent "$PEND"
check "pr-y: PR の URL を出す" contains "https://github.com/ymnao/example/pull/9" "$C/out"
check "pr-y: 変更の stat を出す" contains "docs/a.md" "$C/out"

new_case pr-n
add_pr docs/a.md
run_publish 'n\n'
check "pr-n: exit 0" eq "$RC" 0
check "pr-n: push しない" eq "$(night_ref)" ""
check "pr-n: gh を打たない" absent "$C/log/gh.log"
check "pr-n: pending に残す" test -d "$PEND"

new_case pr-eof
add_pr docs/a.md
run_publish ''
check "pr-eof: 答えが無ければ見送る" test -d "$PEND"
check "pr-eof: push しない" eq "$(night_ref)" ""

new_case pr-d
add_pr docs/a.md
run_publish 'd\n'
check "pr-d: exit 0" eq "$RC" 0
check "pr-d: push しない" eq "$(night_ref)" ""
check "pr-d: gh を打たない" absent "$C/log/gh.log"
check "pr-d: pending から消す" absent "$PEND"

new_case pr-label-exists
add_pr docs/a.md
run_publish 'y\n' STUB_GH_FAIL="label create"
check "pr-label-exists: ラベルが既にあっても exit 0" eq "$RC" 0
check "pr-label-exists: PR に agent-pr を付ける" gh_called "pr edit https://github.com/ymnao/example/pull/9 --repo ymnao/example --add-label agent-pr"
check "pr-label-exists: pending から消す" absent "$PEND"

new_case pr-create-fail
add_pr docs/a.md
run_publish 'y\n' STUB_GH_FAIL="pr create"
check "pr-create-fail: exit 1" eq "$RC" 1
check "pr-create-fail: pending に残す" test -d "$PEND"
check "pr-create-fail: push 済みと出す" contains "push 済み" "$C/out"
run_publish 'y\n'
check "pr-create-fail: 打ち直すと同じブランチのまま PR を作る" eq "$RC" 0
check "pr-create-fail: 打ち直した後のブランチは候補の commit" eq "$(night_ref)" "$CAND"
check "pr-create-fail: 打ち直した後は pending から消す" absent "$PEND"

# PR はできたのに gh pr create が失敗を返した回
new_case pr-created-fail
add_pr docs/a.md
run_publish 'y\n' STUB_PR_CREATE_RC=1
check "pr-created-fail: exit 1" eq "$RC" 1
check "pr-created-fail: pending に残す" test -d "$PEND"
run_publish 'y\n'
check "pr-created-fail: 打ち直しは exit 0" eq "$RC" 0
check "pr-created-fail: PR を作り直さない" eq "$(gh_count "pr create")" 1
check "pr-created-fail: 見つけた PR に agent-pr を付ける" gh_called "pr edit https://github.com/ymnao/example/pull/9 --repo ymnao/example --add-label agent-pr"
check "pr-created-fail: 打ち直した後は pending から消す" absent "$PEND"

new_case pr-label-fail
add_pr docs/a.md
run_publish 'y\n' STUB_GH_FAIL="pr edit"
check "pr-label-fail: exit 1" eq "$RC" 1
check "pr-label-fail: pending に残す (次の晩にこの issue を拾わない)" test -d "$PEND"
run_publish 'y\n'
check "pr-label-fail: 打ち直しは exit 0" eq "$RC" 0
check "pr-label-fail: 前に途中で失敗したと出す" contains "途中で失敗した" "$C/out"
check "pr-label-fail: PR を作り直さない" eq "$(gh_count "pr create")" 1
check "pr-label-fail: 打ち直しで agent-pr を付ける" eq "$(gh_count "pr edit https://github.com/ymnao/example/pull/9")" 2
check "pr-label-fail: 打ち直した後は pending から消す" absent "$PEND"

new_case pr-tried-d
add_pr docs/a.md
run_publish 'y\n' STUB_GH_FAIL="issue edit"
run_publish 'd\n'
check "pr-tried-d: 途中まで公開したものを捨てるときは agent-ready を手で外すよう知らせる" contains "agent-ready を手で外す" "$C/out"
check "pr-tried-d: 捨てる" absent "$PEND"

new_case pr-untried-d
add_pr docs/a.md
run_publish 'd\n'
check "pr-untried-d: 捨てる" absent "$PEND"
check "pr-untried-d: 公開を試みていなければ知らせない" not contains "手で外す" "$C/out"

new_case pr-list-fail
add_pr docs/a.md
run_publish 'y\n' STUB_GH_FAIL="pr list"
check "pr-list-fail: exit 1" eq "$RC" 1
check "pr-list-fail: PR があるかを確かめられなければ push しない" eq "$(night_ref)" ""
check "pr-list-fail: PR を作らない" not gh_called "pr create"
check "pr-list-fail: pending に残す" test -d "$PEND"

new_case pr-ready-fail
add_pr docs/a.md
run_publish 'y\n' STUB_GH_FAIL="issue edit"
check "pr-ready-fail: exit 1" eq "$RC" 1
check "pr-ready-fail: pending に残す (次の晩にこの issue を拾わない)" test -d "$PEND"
run_publish 'y\n'
check "pr-ready-fail: 打ち直しは exit 0" eq "$RC" 0
check "pr-ready-fail: 打ち直しで agent-ready を外す" eq "$(gh_count "issue edit 42")" 2
check "pr-ready-fail: 打ち直した後は pending から消す" absent "$PEND"

new_case pr-base-moved
add_pr docs/a.md
w2="$C/work2"
git clone -q "$REMOTE" "$w2"
printf 'more\n' >> "$w2/README"
g -C "$w2" commit -qam "moved"
git -C "$w2" push -q origin HEAD:main
run_publish 'y\n'
check "pr-base-moved: default branch が進んでいれば知らせる" contains "進んでいる" "$C/out"
check "pr-base-moved: それでも公開する" eq "$(night_ref)" "$CAND"
git -C "$REMOTE" update-ref refs/heads/main "$(git -C "$REMOTE" rev-parse main~1)"

# --- 2. .github/ ---
new_case pr-github
add_pr .github/workflows/x.yml
run_publish 'y\n'
check "pr-github: .github/ を変える候補は push しない" eq "$(night_ref)" ""
check "pr-github: PR を作らない" not gh_called "pr create"
check "pr-github: pending に残す" test -d "$PEND"
check "pr-github: 理由を出す" contains ".github/ が今の main と違う" "$C/out"

new_case pr-github-nonascii
add_pr '.github/workflows/あ.yml'
run_publish 'y\n'
check "pr-github-nonascii: 非 ASCII の名前でも .github/ を変える候補は push しない" eq "$(night_ref)" ""
check "pr-github-nonascii: pending に残す" test -d "$PEND"
check "pr-github-nonascii: 理由を出す" contains ".github/ が今の main と違う" "$C/out"

# default branch が .github/ を直した後でも、古い base の上に積んだ候補は古い版の workflow を持ち込む
new_case pr-github-oldbase
add_pr docs/a.md
w3="$C/work3"
git clone -q "$REMOTE" "$w3"
mkdir -p "$w3/.github"
printf 'fixed\n' > "$w3/.github/ci.yml"
git -C "$w3" add .github/ci.yml
g -C "$w3" commit -q -m "ci"
git -C "$w3" push -q origin HEAD:main
git -C "$ST/runs/$RUN_ID/publish.git" fetch -q "$REMOTE" "refs/heads/main:refs/remotes/origin/base"
run_publish 'y\n'
check "pr-github-oldbase: base と .github/ が違う候補は push しない" eq "$(night_ref)" ""
check "pr-github-oldbase: pending に残す" test -d "$PEND"
check "pr-github-oldbase: 理由を出す" contains ".github/ が今の main と違う" "$C/out"
git -C "$REMOTE" update-ref refs/heads/main "$(git -C "$REMOTE" rev-parse main~1)"

# 夜の後で default branch が .github/ を変えたら、候補は今の版と違う (古い workflow を持ち込む)
new_case pr-github-moved-after
add_pr docs/a.md
w4="$C/work4"
git clone -q "$REMOTE" "$w4"
mkdir -p "$w4/.github"
printf 'fixed\n' > "$w4/.github/ci.yml"
git -C "$w4" add .github/ci.yml
g -C "$w4" commit -q -m "ci"
git -C "$w4" push -q origin HEAD:main
run_publish 'y\n'
check "pr-github-moved-after: 夜の後で default branch の .github/ が変わった候補は push しない" eq "$(night_ref)" ""
check "pr-github-moved-after: PR を作らない" not gh_called "pr create"
check "pr-github-moved-after: pending に残す" test -d "$PEND"
check "pr-github-moved-after: 理由を出す" contains ".github/ が今の main と違う" "$C/out"
git -C "$REMOTE" update-ref refs/heads/main "$(git -C "$REMOTE" rev-parse main~1)"

# --- 3. 止めた理由 ---
new_case failed-y
add_failed '止めた理由\n'
run_publish 'y\n'
check "failed-y: exit 0" eq "$RC" 0
check "failed-y: issue にコメントする" eq "$(cat "$C/log/comment.md")" "止めた理由"
check "failed-y: agent-failed に付け替える" \
  gh_called "issue edit 42 --repo ymnao/example --add-label agent-failed --remove-label agent-ready"
check "failed-y: pending から消す" absent "$PEND"
check "failed-y: agent-failed のラベルを用意する" gh_called "label create agent-failed --repo ymnao/example"
check "failed-y: 初めての公開ではコメントを書いたと出さない" not contains "コメントは書いた" "$C/out"

new_case failed-comment-fail
add_failed
run_publish 'y\n' STUB_GH_FAIL="issue comment"
check "failed-comment-fail: exit 1" eq "$RC" 1
check "failed-comment-fail: pending に残す" test -d "$PEND"
check "failed-comment-fail: ラベルを付けない" not gh_called "issue edit"

new_case failed-label-fail
add_failed
run_publish 'y\n' STUB_GH_FAIL="issue edit"
check "failed-label-fail: exit 1" eq "$RC" 1
check "failed-label-fail: pending に残す (次の晩にこの issue を拾わない)" test -d "$PEND"
run_publish 'y\n'
check "failed-label-fail: 打ち直しは exit 0" eq "$RC" 0
check "failed-label-fail: 打ち直しでコメントを二重に書かない" eq "$(gh_count "issue comment")" 1
check "failed-label-fail: 前に書いたと出す" contains "コメントは書いた" "$C/out"
check "failed-label-fail: 打ち直しで agent-failed に付け替える" eq "$(gh_count "issue edit 42")" 2
check "failed-label-fail: 打ち直した後は pending から消す" absent "$PEND"

# --- 4. 夜に作られた文字列 ---
new_case escape
add_failed 'a\033]0;pwned\007b\n'
run_publish 'n\n'
check "escape: 端末に ESC を出さない" not grep -q "$(printf '\033')" "$C/out"
check "escape: 端末に BEL を出さない" not grep -q "$(printf '\007')" "$C/out"
check "escape: 文字は残す" contains "a]0;pwnedb" "$C/out"

new_case bad-utf8
add_failed 'a\343b\n'
run_publish 'd\n' LC_ALL=en_US.UTF-8
check "bad-utf8: 不正なバイトがあっても落ちない" eq "$RC" 0
check "bad-utf8: 捨てられる" absent "$PEND"

new_case bad-entry
add_failed
printf 'ymnao/x;id\n' > "$PEND/repo"
run_publish 'y\n'
check "bad-entry: exit 1" eq "$RC" 1
check "bad-entry: gh を打たない" absent "$C/log/gh.log"
check "bad-entry: pending に残す" test -d "$PEND"
run_publish 'd\n'
check "bad-entry: 読めない結果も d で捨てられる" absent "$PEND"

new_case missing-run
add_pr docs/a.md
rm -rf "$ST/runs"
run_publish 'd\n'
check "missing-run: 材料が無い候補も d で捨てられる" absent "$PEND"
check "missing-run: gh を打たない" absent "$C/log/gh.log"

new_case missing-ref
add_pr docs/a.md
git -C "$ST/runs/$RUN_ID/publish.git" update-ref -d refs/heads/candidate
run_publish 'd\n'
check "missing-ref: 変更を読めない候補でも落ちない" eq "$RC" 0
check "missing-ref: d で捨てられる" absent "$PEND"

new_case bad-run
add_pr docs/a.md
printf '../../etc\n' > "$PEND/run"
run_publish 'y\n'
check "bad-run: run の id が形の違うものなら飛ばす" eq "$RC" 1
check "bad-run: gh を打たない" absent "$C/log/gh.log"

new_case empty
run_publish ''
check "empty: exit 0" eq "$RC" 0
check "empty: 無いと出す" contains "未公開の結果は無い" "$C/out"

printf '\nnight-publish tests: %d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
