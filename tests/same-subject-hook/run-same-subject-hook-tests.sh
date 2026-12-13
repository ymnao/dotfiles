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
unset XDG_CONFIG_HOME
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
commit_rc() {
  echo x >> f
  git add f
  local rc=0
  git "$@" > "$WORKDIR/out" 2> "$WORKDIR/err" || rc=$?
  echo "$rc"
}

check 'initial commit' 0 "$(commit_rc commit -q -m 'feat: 最初')"
check 'initial commit: no stderr' 0 "$(wc -c < "$WORKDIR/err" | tr -d ' ')"

printf 'feat: 最初\n\n- 本文は違う\n' > "$WORKDIR/msg"
check 'same subject via -F (stale message file)' 1 "$(commit_rc commit -q -F "$WORKDIR/msg")"
check 'block message names the escape' 1 "$(grep -c 'hook.same-subject.enabled=false' "$WORKDIR/err")"

check 'different subject' 0 "$(commit_rc commit -q -m 'feat: 二つ目')"

printf '\n# comment\nfeat: 二つ目\n' > "$WORKDIR/msg"
check 'same subject after leading blank and comment' 1 "$(commit_rc commit -q --cleanup=strip -F "$WORKDIR/msg")"

check 'escape with -c enabled=false' 0 "$(commit_rc -c hook.same-subject.enabled=false commit -q -m 'feat: 二つ目')"

# amend は hook から見分けられないので止まる (issue #586 の決定)
check 'amend --no-edit is blocked' 1 "$(commit_rc commit -q --amend --no-edit)"
check 'amend with escape' 0 "$(commit_rc -c hook.same-subject.enabled=false commit -q --amend --no-edit)"

check 'first fixup' 0 "$(commit_rc commit -q -m 'fixup! feat: 二つ目')"
check 'second fixup with same subject' 0 "$(commit_rc commit -q -m 'fixup! feat: 二つ目')"

# merge の題が HEAD と一致しても止めない (Merge branch 'main' が続く形)
git switch -q -c topic
commit_rc commit -q -m 'feat: topic' > /dev/null
git switch -q main
commit_rc commit -q -m 'feat: main 側' > /dev/null
merge_rc=0
git merge -q --no-ff -m 'feat: main 側' topic > /dev/null 2>&1 || merge_rc=$?
check 'merge with same subject as HEAD' 0 "$merge_rc"

# 各 repo の .git/hooks/commit-msg も並んで走る (core.hooksPath で上書きしていない)
printf '#!/bin/sh\ntouch "%s"\n' "$WORKDIR/legacy-ran" > .git/hooks/commit-msg
chmod +x .git/hooks/commit-msg
commit_rc commit -q -m 'feat: legacy' > /dev/null
check 'repo .git/hooks/commit-msg still runs' yes "$([ -f "$WORKDIR/legacy-ran" ] && echo yes || echo no)"
rm .git/hooks/commit-msg

# スクリプトが未配置 (make link の前) なら、警告だけ出して通す
rm "$HOME/.config/git/hooks"
check 'missing script: same subject passes' 0 "$(commit_rc commit -q -m 'feat: legacy')"
check 'missing script: warns' 1 "$(grep -c 'make link' "$WORKDIR/err")"

echo "same-subject hook: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
