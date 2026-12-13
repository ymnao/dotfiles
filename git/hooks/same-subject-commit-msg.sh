#!/bin/sh
# commit-msg: 題 (1 行目) が HEAD の題と同じ commit を止める (issue #586)。
# git/config の [hook "same-subject"] から呼ばれ、$1 はメッセージのファイル。
# pipefail にしないのは、git の失敗で全 commit を止めるより、比較を外して通す方を選ぶため
set -eu

git rev-parse --verify --quiet HEAD >/dev/null || exit 0

# --strip-comments を付けないのは、-m / -F の既定の cleanup (whitespace) が # 行を題として残すため
subject=$(git stripspace < "$1" | sed -n 1p)
case $subject in
	'fixup! '* | 'squash! '* | 'amend! '*) exit 0 ;;
esac

head_subject=$(git log -1 --no-show-signature --format=%B HEAD -- | sed -n 1p)
[ "$subject" = "$head_subject" ] || exit 0

# amend (と -C HEAD) は git が HEAD の author date を GIT_AUTHOR_DATE に入れて hook を呼ぶので、それで見分けて止めない
# (2026-12-13 実測)。author date を変える amend (--reset-author / --date) は見分けられずに止まる。
# HEAD と同じ秒に打った通常の commit も素通りするが、狙う事故は後の tool 呼び出しで起きるので許す
[ "${GIT_AUTHOR_DATE:-}" = "@$(git log -1 --no-show-signature --format=%ad --date=raw HEAD --)" ] && exit 0

# merge・cherry-pick・revert・rebase の途中は、前の commit の題を引き継ぐのが普通なので止めない
for state in MERGE_HEAD CHERRY_PICK_HEAD REVERT_HEAD rebase-merge rebase-apply; do
	[ -e "$(git rev-parse --git-path "$state")" ] && exit 0
done

cat >&2 <<EOF
commit-msg: 題が直前の commit (HEAD) と同じなので止めた: $subject
メッセージのファイルが前の commit のまま残っていないかを確かめる。
同じ題で続けるときは、この hook だけを外して打ち直す:
  git -c hook.same-subject.enabled=false commit ...
EOF
exit 1
