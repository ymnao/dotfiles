#!/bin/sh
# commit-msg: 題 (1 行目) が HEAD の題と同じ commit を止める (issue #586)。
# git/config の [hook "same-subject"] から呼ばれ、$1 はメッセージのファイル。
# amend は hook の環境から見分けられない (2026-12-13 実測) ので、amend も止まる。
set -eu

git rev-parse --verify --quiet HEAD >/dev/null || exit 0

subject=$(git stripspace --strip-comments < "$1" | sed -n 1p)
case $subject in
	'fixup! '* | 'squash! '* | 'amend! '*) exit 0 ;;
esac

head_subject=$(git log -1 --format=%B HEAD | sed -n 1p)
[ "$subject" = "$head_subject" ] || exit 0
[ -f "$(git rev-parse --git-path MERGE_HEAD)" ] && exit 0

cat >&2 <<EOF
commit-msg: 題が直前の commit (HEAD) と同じなので止めた: $subject
メッセージのファイルが前の commit のまま残っていないかを確かめる。
同じ題で続けるとき (amend を含む) は、この hook だけを外して打ち直す:
  git -c hook.same-subject.enabled=false commit ...
EOF
exit 1
