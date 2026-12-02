# shellcheck shell=bash
#
# night-plist.sh — 夜間ランナーの LaunchAgent (launchd/night-run.plist) をマシンごとに展開して置く。
# Source-only. scripts/link.sh (macOS のみ) とテストから使う。
#
#   night_plist_path                                         launchd に渡す PATH を出す
#   night_plist_render <template> <dotfiles> <home> <path>   展開した plist を stdout に出す
#   night_plist_install <template> <dotfiles> <home> <dest>  dest に置く。0 = 置いた・置き換えた / 2 = 同じなので何もしない / 1 = 失敗

# ランナーが PATH から引くコマンド (night-batch.sh・night-run.sh の command -v と gh)。見つからないものは飛ばし、
# 実行時に night-run.sh が「PATH に無い」とログに出す
NIGHT_PLIST_COMMANDS="jq gh git node claude"
NIGHT_PLIST_SYSTEM_PATH="/usr/bin:/bin:/usr/sbin:/sbin"

night_plist_path() {
  local cmd bin dir out=""
  for cmd in $NIGHT_PLIST_COMMANDS; do
    bin="$(command -v "$cmd" 2>/dev/null)" || continue
    [[ "$bin" == /* ]] || continue
    dir="${bin%/*}"
    case ":$out:" in
      *":$dir:"*) ;;
      *) out="${out:+$out:}$dir" ;;
    esac
  done
  printf '%s\n' "${out:+$out:}$NIGHT_PLIST_SYSTEM_PATH"
}

night_plist_render() {
  local template="$1" dotfiles="$2" home="$3" path="$4" v
  [[ -f "$template" ]] || return 1
  for v in "$dotfiles" "$home" "$path"; do
    [[ -n "$v" && "$v" != *$'\n'* ]] || return 1
  done
  # Why not ${line//@HOME@/$v}: bash 5.2 は置換文字列の & を一致した文字列に替え (patsub_replacement)、
  # 引用で止める書き方は bash 3.2 では引用符が値に残る。awk も gsub は & を解釈するので index で置き換える。
  # 値は ENVIRON で渡す (-v はバックスラッシュを解釈する)。& < > はバイト単位で XML の実体参照にする
  NP_DOTFILES="$dotfiles" NP_HOME="$home" NP_PATH="$path" LC_ALL=C awk '
    function esc(s,   o, c, i) {
      o = ""
      for (i = 1; i <= length(s); i++) {
        c = substr(s, i, 1)
        if (c == "&") c = "&amp;"
        else if (c == "<") c = "&lt;"
        else if (c == ">") c = "&gt;"
        o = o c
      }
      return o
    }
    function rep(line, key, val,   out, p) {
      out = ""
      while ((p = index(line, key)) > 0) {
        out = out substr(line, 1, p - 1) val
        line = substr(line, p + length(key))
      }
      return out line
    }
    BEGIN {
      d = esc(ENVIRON["NP_DOTFILES"]); h = esc(ENVIRON["NP_HOME"]); p = esc(ENVIRON["NP_PATH"])
    }
    {
      line = rep(rep(rep($0, "@DOTFILES@", d), "@HOME@", h), "@PATH@", p)
      print line
    }
  ' "$template"
}

night_plist_install() {
  local template="$1" dotfiles="$2" home="$3" dest="$4" tmp
  mkdir -p "${dest%/*}" || return 1
  tmp="$(mktemp "${dest%/*}/.night-run.plist.XXXXXX")" || return 1
  if ! night_plist_render "$template" "$dotfiles" "$home" "$(night_plist_path)" > "$tmp"; then
    rm -f "$tmp"
    return 1
  fi
  if [[ -f "$dest" && ! -L "$dest" ]] && cmp -s "$tmp" "$dest"; then
    rm -f "$tmp"
    return 2
  fi
  chmod 644 "$tmp" && mv -f "$tmp" "$dest" || { rm -f "$tmp"; return 1; }
}
