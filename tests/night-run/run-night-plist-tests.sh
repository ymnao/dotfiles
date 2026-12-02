#!/usr/bin/env bash
set -euo pipefail

# scripts/lib/night-plist.sh と launchd/night-run.plist の回帰テスト。
#
# 検証観点:
#   1. PATH: ランナーが引くコマンドのディレクトリを重複なく並べ、システムの PATH で終える。無いコマンドは stderr に出す
#   2. 展開 (plutil があるとき): & < > 空白を含むパスでも値が元のパスと一致する。空の値は拒否する
#   3. 配置 (plutil があるとき): 初回は 0644 で置き、同じ中身なら 2 で何もしない。中身が違えば置き換える。
#      symlink は通常ファイルに置き換える

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd "$SCRIPT_DIR" && git rev-parse --show-toplevel)"
TEMPLATE="$REPO_ROOT/launchd/night-run.plist"
# shellcheck source=scripts/lib/night-plist.sh
. "$REPO_ROOT/scripts/lib/night-plist.sh"

TMP_BASE="${TMPDIR:-/tmp}"
while [ "$TMP_BASE" != "${TMP_BASE%/}" ]; do
  TMP_BASE="${TMP_BASE%/}"
done
WORKDIR="$(mktemp -d "$TMP_BASE/night-plist-tests.XXXXXX")"
cleanup() { [ -z "${WORKDIR:-}" ] || rm -rf "$WORKDIR"; }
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

# ---- 1. PATH
mk_bin() {
  mkdir -p "$1"
  printf '#!/bin/sh\n' > "$1/$2"
  chmod +x "$1/$2"
}
b="$WORKDIR/bins"
mk_bin "$b/one" jq
mk_bin "$b/one" gh
mk_bin "$b/two" git
mk_bin "$b/three" node
mk_bin "$b/four" node
# claude は置かない。node は three と four の両方に置き、元の順で先の three が勝つことを見る
got="$(PATH="$b/three:rel:$b/one:$b/four:$b/three:$b/two:/sys2" NIGHT_PLIST_SYSTEM_PATH=/sys1:/sys2 night_plist_path 2> "$WORKDIR/path.err")"
check "path: 元の順のまま、相対と重複を除き、システムの PATH を足す" test "$got" = "$b/three:$b/one:$b/four:$b/two:/sys2:/sys1"
check "path: 無いコマンドを stderr に出す" test "$(cat "$WORKDIR/path.err")" = "night-plist: claude が PATH に無い"

# 展開と配置は plutil (macOS) で行う。Linux の CI では飛ばす
if [ "$(uname -s)" = Darwin ] && ! command -v plutil >/dev/null; then
  check "macOS なのに plutil が無い" false
elif ! command -v plutil >/dev/null; then
  printf 'SKIP: 展開と配置 (plutil が無い)\n'
else
  get() { plutil -extract "$2" raw -o - "$1"; }

  # ---- 2. 展開
  dot='/a b/x&y<z>'
  home='/h&o me'
  r="$WORKDIR/r.plist"
  night_plist_render "$TEMPLATE" "$dot" "$home" "$r" 2>/dev/null
  check "render: ProgramArguments" test "$(plutil -extract ProgramArguments json -o - "$r")" = '["\/bin\/bash","\/a b\/x&y<z>\/scripts\/night-batch.sh"]'
  check "render: HOME" test "$(get "$r" EnvironmentVariables.HOME)" = "$home"
  check "render: PATH" test "$(get "$r" EnvironmentVariables.PATH)" = "$(night_plist_path 2>/dev/null)"
  check "render: StandardOutPath と StandardErrorPath" test \
    "$(get "$r" StandardOutPath) $(get "$r" StandardErrorPath)" = \
    "$home/.local/state/night-run/launchd.log $home/.local/state/night-run/launchd.log"
  check "plutil -lint: 展開後" plutil -lint -s "$r"
  render_fails() { ! night_plist_render "$@" 2>/dev/null; }
  check "render: 空の値は拒否" render_fails "$TEMPLATE" "" "$home" "$WORKDIR/e.plist"

  # ---- 3. 配置
  dest="$WORKDIR/LaunchAgents/local.dotfiles.night-run.plist"
  install_rc() { local rc=0; night_plist_install "$@" 2>/dev/null || rc=$?; printf '%s' "$rc"; }
  check "install: 初回は 0" test "$(install_rc "$TEMPLATE" "$dot" "$home" "$dest")" = 0
  check "install: 0644" test "$(ls -l "$dest" | cut -c1-10)" = "-rw-r--r--"
  check "install: 同じ中身なら 2" test "$(install_rc "$TEMPLATE" "$dot" "$home" "$dest")" = 2
  check "install: 違えば置き換えて 0" test "$(install_rc "$TEMPLATE" "/other" "$home" "$dest")" = 0
  check "install: 置き換えた中身" test "$(get "$dest" ProgramArguments.1)" = "/other/scripts/night-batch.sh"
  rm -f "$dest"
  ln -s "$r" "$dest"
  check "install: symlink は置き換えて 0" test "$(install_rc "$TEMPLATE" "$dot" "$home" "$dest")" = 0
  check "install: symlink が通常ファイルになる" bash -c '[ -f "$1" ] && [ ! -L "$1" ]' _ "$dest"
  check "install: 一時ファイルを残さない" test "$(find "$WORKDIR/LaunchAgents" -name '.night-run.plist.*' | wc -l | tr -d ' ')" = 0
fi

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" = 0 ]
