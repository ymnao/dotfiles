# shellcheck shell=bash
#
# night-plist.sh — 夜間ランナーの LaunchAgent (launchd/night-run.plist) をマシンごとに展開して置く (macOS のみ)。
# Source-only. scripts/link.sh とテストから使う。
#
#   night_plist_path                                         launchd に渡す PATH を出す。ランナーが引くコマンドが無ければ stderr に出す
#   night_plist_render <template> <dotfiles> <home> <out>    展開した plist を out に書く
#   night_plist_install <template> <dotfiles> <home> <dest>  dest に置く。0 = 置いた・置き換えた / 2 = 同じなので何もしない / 1 = 失敗

NIGHT_PLIST_SYSTEM_PATH="/usr/bin:/bin:/usr/sbin:/sbin"

# 呼び出し元の PATH を順序のまま写す (絶対パスだけ、重複は除く)。
# Why not 必要なコマンドのディレクトリだけを並べる: 順序が入れ替わり、Homebrew の node / claude が nodebrew や
# ~/.local/bin のものより先に解決された。PATH は srt の中の agent にも渡るので、対象 repo の道具も落とさない
night_plist_path() {
  local entry cmd out="" rest="$PATH:$NIGHT_PLIST_SYSTEM_PATH"
  while [[ -n "$rest" ]]; do
    entry="${rest%%:*}"
    if [[ "$rest" == *:* ]]; then rest="${rest#*:}"; else rest=""; fi
    [[ "$entry" == /* ]] || continue
    case ":$out:" in
      *":$entry:"*) ;;
      *) out="${out:+$out:}$entry" ;;
    esac
  done
  # ランナーが PATH から引くコマンド (night-batch.sh・night-run.sh の command -v と gh)
  for cmd in jq gh git node claude; do
    (PATH="$out"; hash -r; command -v "$cmd" >/dev/null 2>&1) || printf 'night-plist: %s が PATH に無い\n' "$cmd" >&2
  done
  printf '%s\n' "$out"
}

night_plist_render() {
  local template="$1" dotfiles="$2" home="$3" out="$4" path log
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
  # Why not mv -f だけ: dest がディレクトリへの symlink だと、その中へ移して成功を返す
  elif chmod 644 "$tmp" && mv -fh "$tmp" "$dest"; then
    return 0
  else
    rc=1
  fi
  rm -f "$tmp"
  return "$rc"
}
