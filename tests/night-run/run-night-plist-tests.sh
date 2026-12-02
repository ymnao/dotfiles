#!/usr/bin/env bash
set -euo pipefail

# scripts/lib/night-plist.sh と launchd/night-run.plist の回帰テスト。
#
# 検証観点:
#   1. 展開: & < > 空白を含むパスでも plist として読め、値が元のパスと一致する。プレースホルダが残らない
#   2. 展開の拒否: 空の値と改行を含む値
#   3. PATH: ランナーが引くコマンドのディレクトリを重複なく並べ、システムの PATH で終える。無いコマンドは飛ばす
#   4. 配置: 初回は 0644 で置き、同じ中身なら 2 で何もしない。中身が違えば置き換える。symlink は置き換える
#   5. 置いただけでは動かない (Disabled)。Label がファイル名と一致する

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

command -v python3 >/dev/null || { echo "FAIL: python3 が無い (plist の読み取りに使う)"; exit 1; }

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

# plist_get <file> <python の式>: plistlib で読んだ d に式を当てて出す
plist_get() {
  python3 -I -c 'import plistlib, sys
d = plistlib.load(open(sys.argv[1], "rb"))
print(eval(sys.argv[2]))' "$1" "$2"
}

# ---- 1. 展開
dot='/a b/x&y<z>'
home='/h&o me'
path='/p&q:/usr/bin'
night_plist_render "$TEMPLATE" "$dot" "$home" "$path" > "$WORKDIR/r.plist"
check "render: ProgramArguments" test "$(plist_get "$WORKDIR/r.plist" 'd["ProgramArguments"]')" = "['/bin/bash', '$dot/scripts/night-batch.sh']"
check "render: HOME" test "$(plist_get "$WORKDIR/r.plist" 'd["EnvironmentVariables"]["HOME"]')" = "$home"
check "render: PATH" test "$(plist_get "$WORKDIR/r.plist" 'd["EnvironmentVariables"]["PATH"]')" = "$path"
check "render: StandardOutPath" test "$(plist_get "$WORKDIR/r.plist" 'd["StandardOutPath"]')" = "$home/.local/state/night-run/launchd.log"
check "render: StandardErrorPath" test "$(plist_get "$WORKDIR/r.plist" 'd["StandardErrorPath"]')" = "$home/.local/state/night-run/launchd.log"
check "render: プレースホルダが残らない" bash -c '! grep -q "@[A-Z]*@" "$1"' _ "$WORKDIR/r.plist"
if command -v plutil >/dev/null; then
  check "plutil -lint: テンプレート" plutil -lint "$TEMPLATE"
  check "plutil -lint: 展開後" plutil -lint "$WORKDIR/r.plist"
fi

# ---- 2. 展開の拒否
render_fails() { ! night_plist_render "$@" >/dev/null; }
check "render: 空の値は拒否" render_fails "$TEMPLATE" "" "$home" "$path"
check "render: 改行を含む値は拒否" render_fails "$TEMPLATE" "$dot" $'/h\nx' "$path"

# ---- 3. PATH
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
# claude は置かない
got="$(PATH="$b/three:$b/one:$b/two" NIGHT_PLIST_SYSTEM_PATH=/sys1:/sys2 night_plist_path)"
check "path: 重複なく並べ、システムの PATH で終える" test "$got" = "$b/one:$b/two:$b/three:/sys1:/sys2"

# ---- 4. 配置
dest="$WORKDIR/LaunchAgents/local.dotfiles.night-run.plist"
rc=0; night_plist_install "$TEMPLATE" "$dot" "$home" "$dest" || rc=$?
check "install: 初回は 0" test "$rc" = 0
check "install: 0644" test "$(ls -l "$dest" | cut -c1-10)" = "-rw-r--r--"
rc=0; night_plist_install "$TEMPLATE" "$dot" "$home" "$dest" || rc=$?
check "install: 同じ中身なら 2" test "$rc" = 2
rc=0; night_plist_install "$TEMPLATE" "/other" "$home" "$dest" || rc=$?
check "install: 違えば置き換えて 0" test "$rc" = 0
check "install: 置き換えた中身" test "$(plist_get "$dest" 'd["ProgramArguments"][1]')" = "/other/scripts/night-batch.sh"
rm -f "$dest"
ln -s "$WORKDIR/r.plist" "$dest"
rc=0; night_plist_install "$TEMPLATE" "$dot" "$home" "$dest" || rc=$?
check "install: symlink は通常ファイルに置き換える" bash -c '[ "$1" = 0 ] && [ -f "$2" ] && [ ! -L "$2" ]' _ "$rc" "$dest"
check "install: 一時ファイルを残さない" test "$(find "$WORKDIR/LaunchAgents" -name '.night-run.plist.*' | wc -l | tr -d ' ')" = 0

# ---- 5. Disabled と Label
check "Disabled が true" test "$(plist_get "$WORKDIR/r.plist" 'd["Disabled"]')" = True
check "Label がファイル名と一致" test "$(plist_get "$WORKDIR/r.plist" 'd["Label"]')" = "local.dotfiles.night-run"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" = 0 ]
