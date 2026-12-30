#!/usr/bin/env bash
set -euo pipefail

# scripts/install.sh の macOS 経路の回帰テスト。Homebrew・curl・link.sh・HOME を偽物に
# 差し替え、ネットワークとホストの Homebrew に触れずに走らせる。

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd "$SCRIPT_DIR" && git rev-parse --show-toplevel)"

WORKDIR="$(mktemp -d "${TMPDIR:-/tmp}/install-tests.XXXXXX")"
cleanup() { [ -n "${WORKDIR:-}" ] && rm -rf "$WORKDIR"; }
trap cleanup EXIT

pass=0
fail=0

write_stub() { # path, 本文
  printf '#!/bin/bash\n%s\n' "$2" > "$1"
  chmod +x "$1"
}

# 偽の repo と HOME を $WORKDIR/<name> に作る。brew は none / prefix / path のどこに在るか
setup() { # name, brew の場所, bundle の exit code
  CASE="$WORKDIR/$1"
  mkdir -p "$CASE/repo/scripts/lib" "$CASE/repo/git" "$CASE/home" "$CASE/bin" "$CASE/prefix/bin"
  # /opt/homebrew は絶対パスで参照されるので、偽の prefix に置き換えたコピーを走らせる
  sed "s#/opt/homebrew#$CASE/prefix#g" "$REPO_ROOT/scripts/install.sh" > "$CASE/repo/scripts/install.sh"
  cp "$REPO_ROOT/scripts/lib/log.sh" "$CASE/repo/scripts/lib/"
  cp "$REPO_ROOT/git/config.local.template" "$CASE/repo/git/"
  : > "$CASE/repo/Brewfile"
  echo 'echo LINK_RAN' > "$CASE/repo/scripts/link.sh"

  write_stub "$CASE/brew" "case \"\$1\" in
  shellenv) echo 'export PATH=\"$CASE/prefix/bin:\$PATH\"' ;;
  bundle) echo BUNDLE_RAN; exit $3 ;;
  *) exit 1 ;;
esac"
  write_stub "$CASE/bin/uname" 'echo Darwin'
  write_stub "$CASE/bin/curl" "echo 'echo INSTALLER_RAN; cp \"$CASE/brew\" \"$CASE/prefix/bin/brew\"'"
  case "$2" in
    prefix) cp "$CASE/brew" "$CASE/prefix/bin/brew" ;;
    path) cp "$CASE/brew" "$CASE/bin/brew" ;;
  esac
}

run_install() {
  RC=0
  OUT="$(env -i HOME="$CASE/home" PATH="$CASE/bin:/usr/bin:/bin" \
    /bin/bash "$CASE/repo/scripts/install.sh" 2>&1)" || RC=$?
}

ok() { pass=$((pass + 1)); }
ng() {
  echo "FAIL ${CASE##*/}: $1"
  printf '%s\n' "$OUT" | sed 's/^/    /'
  fail=$((fail + 1))
}
assert_rc() { if [ "$RC" -eq "$1" ]; then ok; else ng "want rc=$1 got rc=$RC"; fi; }
assert_has() { case "$OUT" in *"$1"*) ok ;; *) ng "出力に $1 が無い" ;; esac; }
assert_not() { case "$OUT" in *"$1"*) ng "出力に $1 が有る" ;; *) ok ;; esac; }
assert_config_local() {
  if [ -f "$CASE/home/.config/git/config.local" ]; then ok; else ng "config.local が無い"; fi
}

# 導入直後の Homebrew は PATH に無いが、そのまま bundle まで進む
setup fresh none 0
run_install
assert_rc 0
assert_has INSTALLER_RAN
assert_has BUNDLE_RAN
assert_has 'Installation complete!'

# 導入済みなら、PATH に在っても無くても installer を再実行しない
for where in prefix path; do
  setup "installed-$where" "$where" 0
  run_install
  assert_rc 0
  assert_not INSTALLER_RAN
  assert_has BUNDLE_RAN
done

# パッケージの一部が失敗しても残りを続け、最後に非ゼロで終わる
setup bundle-fails none 1
run_install
assert_rc 1
assert_has LINK_RAN
assert_config_local
assert_not 'Installation complete!'

echo "install tests: $pass passed, $fail failed"
[ "$fail" = 0 ] || exit 1
exit 0
