#!/usr/bin/env bash
set -euo pipefail

# git/config の [hook "same-subject"] と git/hooks/same-subject-commit-msg.sh を、
# 実際に git commit を打って確かめる (issue #586)。hook の定義は git/config から読むので、
# 配線の書き方 (引用符・未配置のときの扱い) も一緒に測る。

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd "$SCRIPT_DIR" && git rev-parse --show-toplevel)"

WORKDIR="$(mktemp -d "${TMPDIR:-/tmp}/same-subject-hook.XXXXXX")"
cleanup() { [ -n "${WORKDIR:-}" ] && rm -rf "$WORKDIR"; }
trap cleanup EXIT

pass=0
fail=0

check() {
  local label="$1" want="$2" got="$3"
  if [ "$want" = "$got" ]; then
    pass=$((pass + 1))
  else
    fail=$((fail + 1))
    echo "FAIL: $label (want $want, got $got)" >&2
  fi
}

# user の global / system の設定を読ませず、hook の定義だけを repo の git/config から写す
event="$(git config -f "$REPO_ROOT/git/config" --get hook.same-subject.event)"
command="$(git config -f "$REPO_ROOT/git/config" --get hook.same-subject.command)"
cat > "$WORKDIR/gitconfig" <<EOF
[user]
	name = test
	email = test@example.invalid
[init]
	defaultBranch = main
[hook "same-subject"]
	event = $event
EOF
git config -f "$WORKDIR/gitconfig" hook.same-subject.command "$command"

export GIT_CONFIG_GLOBAL="$WORKDIR/gitconfig" GIT_CONFIG_NOSYSTEM=1
unset XDG_CONFIG_HOME GIT_AUTHOR_DATE
export HOME="$WORKDIR/home"
mkdir -p "$HOME/.config/git"
ln -s "$REPO_ROOT/git/hooks" "$HOME/.config/git/hooks"

repo="$WORKDIR/repo"
git init -q "$repo"
cd "$repo"
git config gc.auto 0
git config maintenance.auto false

# 毎回ファイルを変えて、メッセージ以外の理由で commit が失敗しないようにする。
# $(...) の中で呼ぶので、回数はシェル変数ではなくファイルに追記して数える
stage() {
  echo x >> f
  git add f
}

run_rc() {
  local rc=0
  "$@" > "$WORKDIR/out" 2> "$WORKDIR/err" || rc=$?
  echo "$rc"
}
# hook は GIT_AUTHOR_DATE が HEAD の author date と同じ commit を amend として通すので、
# 同じ秒に続けて打つテストでは commit ごとに別の日付を渡す (f の行数を時計に使う)
commit_rc() { stage; run_rc env GIT_AUTHOR_DATE="@$((1500000000 + $(wc -l < f))) +0900" git "$@"; }
# amend は git が HEAD の日付を渡すので、日付を渡さずに打つ
amend_rc() { stage; run_rc git "$@"; }

check 'initial commit' 0 "$(commit_rc commit -q -m 'feat: 最初')"
check 'initial commit: hook prints no git error' 0 "$(grep -c 'fatal' "$WORKDIR/err" || true)"

printf 'feat: 最初\n\n- 本文は違う\n' > "$WORKDIR/msg"
check 'same subject via -F (stale message file)' 1 "$(commit_rc commit -q -F "$WORKDIR/msg")"
check 'block message names the escape' 1 "$(grep -c 'hook.same-subject.enabled=false' "$WORKDIR/err")"

check 'different subject' 0 "$(commit_rc commit -q -m 'feat: 二つ目')"

printf '\n\nfeat: 二つ目\n' > "$WORKDIR/msg"
check 'same subject after leading blank lines' 1 "$(commit_rc commit -q -F "$WORKDIR/msg")"

check 'escape with -c enabled=false' 0 "$(commit_rc -c hook.same-subject.enabled=false commit -q -m 'feat: 二つ目')"

check 'amend --no-edit passes' 0 "$(amend_rc commit -q --amend --no-edit)"
check 'amend -m with same subject passes' 0 "$(amend_rc commit -q --amend -m 'feat: 二つ目')"
check 'same subject after amend is blocked' 1 "$(commit_rc commit -q -m 'feat: 二つ目')"

check 'first fixup' 0 "$(commit_rc commit -q -m 'fixup! feat: 二つ目')"
check 'second fixup with same subject' 0 "$(commit_rc commit -q -m 'fixup! feat: 二つ目')"

# -F の既定の cleanup は # 行を題として残すので、# で始まる題も比べる
printf '#586 の対応\n' > "$WORKDIR/msg"
commit_rc commit -q -F "$WORKDIR/msg" > /dev/null
check 'same subject starting with #' 1 "$(commit_rc commit -q -F "$WORKDIR/msg")"

# worktree に HEAD という名前のファイルがあっても比べる
echo x > HEAD
check 'same subject with a file named HEAD' 1 "$(commit_rc commit -q -F "$WORKDIR/msg")"
rm HEAD

# rebase の reword で題を変えないときは、HEAD と同じ題と日付で commit し直すので止めない
printf '#!/bin/sh\nperl -pi -e "s/^pick/reword/ if \\$. == 1" "$1"\n' > "$WORKDIR/seq-editor"
chmod +x "$WORKDIR/seq-editor"
stage; git commit -q -m 'feat: reword 対象'
reword_rc=0
GIT_SEQUENCE_EDITOR="$WORKDIR/seq-editor" GIT_EDITOR=true git rebase -q -i HEAD~1 > "$WORKDIR/rebase.log" 2>&1 || { reword_rc=$?; cat "$WORKDIR/rebase.log" >&2; }
check 'rebase reword keeping the subject' 0 "$reword_rc"

# merge の題が HEAD と一致しても止めない (Merge branch 'main' が続く形)
git switch -q -c topic
stage; git commit -q -m 'feat: topic'
git switch -q main
# HEAD を過去の日付にして、amend として通る経路と区別する
stage; GIT_AUTHOR_DATE='@1400000400 +0900' git commit -q -m 'feat: main 側'
merge_rc=0
git merge -q --no-ff -m 'feat: main 側' topic > /dev/null 2>&1 || merge_rc=$?
check 'merge with same subject as HEAD' 0 "$merge_rc"

# cherry-pick の衝突を解いて --continue するときは、取り込む commit の題を引き継ぐので止めない。
# 取り込む側と HEAD を別の日付にして、amend として通る経路と区別する
git switch -q -c pick-src
echo src > g; git add g; GIT_AUTHOR_DATE='@1400000000 +0900' git commit -q -m 'feat: 同じ題'
git switch -q main
echo main > g; git add g; GIT_AUTHOR_DATE='@1400000100 +0900' git commit -q -m 'feat: 同じ題'
git cherry-pick pick-src > /dev/null 2>&1 || true
echo resolved > g; git add g
pick_rc=0
GIT_EDITOR=true git cherry-pick --continue > "$WORKDIR/pick.log" 2>&1 || { pick_rc=$?; cat "$WORKDIR/pick.log" >&2; }
check 'cherry-pick --continue with same subject as HEAD' 0 "$pick_rc"

# rebase が衝突で止まった後に素の git commit で解くときも止めない。reword と違って日付が HEAD と
# 別になるので、rebase の途中であることでしか見分けられない
git switch -q -c rebase-src HEAD~2
echo src > h; git add h; GIT_AUTHOR_DATE='@1400000200 +0900' git commit -q -m 'feat: rebase の題'
git switch -q main
echo main > h; git add h; GIT_AUTHOR_DATE='@1400000300 +0900' git commit -q -m 'feat: rebase の題'
git switch -q rebase-src
git rebase main > /dev/null 2>&1 || true
echo resolved > h; git add h
rebase_rc=0
git commit -q --no-edit > "$WORKDIR/rebase-commit.log" 2>&1 || { rebase_rc=$?; cat "$WORKDIR/rebase-commit.log" >&2; }
check 'commit during a stopped rebase with same subject as HEAD' 0 "$rebase_rc"
GIT_EDITOR=true git rebase --continue > /dev/null 2>&1 || true
git switch -q main

# 各 repo の .git/hooks/commit-msg も並んで走る (core.hooksPath で上書きしていない)
printf '#!/bin/sh\ntouch "%s"\n' "$WORKDIR/legacy-ran" > .git/hooks/commit-msg
chmod +x .git/hooks/commit-msg
stage; git commit -q -m 'feat: legacy'
check 'repo .git/hooks/commit-msg still runs' yes "$([ -f "$WORKDIR/legacy-ran" ] && echo yes || echo no)"
rm .git/hooks/commit-msg

# スクリプトが未配置 (make link の前) なら、警告だけ出して通す
rm "$HOME/.config/git/hooks"
check 'missing script: same subject passes' 0 "$(commit_rc commit -q -m 'feat: legacy')"
check 'missing script: warns' 1 "$(grep -c 'make link' "$WORKDIR/err")"

echo "same-subject hook: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
