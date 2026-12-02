# shellcheck shell=bash
#
# night-plist.sh — 夜間ランナーの LaunchAgent (launchd/night-run.plist) をマシンごとに展開して置く (macOS のみ)。
# Source-only. scripts/link.sh とテストから使う。
#
#   night_plist_path                                         launchd に渡す PATH を出す。見つからないコマンドは stderr に出す
#   night_plist_render <template> <dotfiles> <home> <out>    展開した plist を out に書く
#   night_plist_install <template> <dotfiles> <home> <dest>  dest に置く。0 = 置いた・置き換えた / 2 = 同じなので何もしない / 1 = 失敗

# ランナーが PATH から引くコマンド (night-batch.sh・night-run.sh の command -v と gh)
NIGHT_PLIST_COMMANDS="jq gh git node claude"
NIGHT_PLIST_SYSTEM_PATH="/usr/bin:/bin:/usr/sbin:/sbin"

night_plist_path() {
  local cmd bin dir out=""
  for cmd in $NIGHT_PLIST_COMMANDS; do
    if ! bin="$(command -v "$cmd" 2>/dev/null)"; then
      printf 'night-plist: %s が PATH に無い\n' "$cmd" >&2
      continue
    fi
    dir="${bin%/*}"
    case ":$out:" in
      *":$dir:"*) ;;
      *) out="${out:+$out:}$dir" ;;
    esac
  done
  printf '%s\n' "${out:+$out:}$NIGHT_PLIST_SYSTEM_PATH"
}

night_plist_render() {
  local template="$1" dotfiles="$2" home="$3" out="$4" path log
  [[ -n "$dotfiles" && -n "$home" ]] || return 1
  path="$(night_plist_path)"
  log="$home/.local/state/night-run/launchd.log"
  cp "$template" "$out" \
    && plutil -insert ProgramArguments -string "$dotfiles/scripts/night-batch.sh" -append "$out" \
    && plutil -replace EnvironmentVariables.HOME -string "$home" "$out" \
    && plutil -replace EnvironmentVariables.PATH -string "$path" "$out" \
    && plutil -replace StandardOutPath -string "$log" "$out" \
    && plutil -replace StandardErrorPath -string "$log" "$out"
}

night_plist_install() {
  local template="$1" dotfiles="$2" home="$3" dest="$4" tmp rc=0
  mkdir -p "${dest%/*}" || return 1
  tmp="$(mktemp "${dest%/*}/.night-run.plist.XXXXXX")" || return 1
  if ! night_plist_render "$template" "$dotfiles" "$home" "$tmp"; then
    rc=1
  elif [[ -f "$dest" && ! -L "$dest" ]] && cmp -s "$tmp" "$dest"; then
    rc=2
  elif chmod 644 "$tmp" && mv -f "$tmp" "$dest"; then
    return 0
  else
    rc=1
  fi
  rm -f "$tmp"
  return "$rc"
}
