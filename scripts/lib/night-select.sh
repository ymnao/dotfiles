# shellcheck shell=bash
#
# night-batch.sh が issue を選ぶときの判定 (tests/night-run/run-night-batch-tests.sh も source する)。
# issue と PR の JSON は GitHub の REST API の形 (author_association など snake_case) を受け取る

# shellcheck source=scripts/lib/night-common.sh
. "$(dirname "${BASH_SOURCE[0]}")/night-common.sh"

# ns_parse_conf <file>: .claude/night.conf を読み、NIGHT_MAX_OPEN_AGENT_PRS / NIGHT_MAX_ISSUES / NIGHT_MAX_TURNS /
# NIGHT_ISSUE_TIMEOUT_MIN / NIGHT_HOT_FILES の値をこの順に | 区切りの 1 行で出す (書いていない値は既定、
# turn と時間は空 = night-run.sh の既定)。不正な行があれば理由を stderr に出して 1。
# Why not source: conf は対象 repo の中身で、merge された commit なら誰のものでも読むことになる
ns_parse_conf() {
  local LC_ALL=C line key val n=0
  local re_skip='^[[:blank:]]*(#.*)?$' re_kv='^([A-Z_]+)=(.*)$' re_int='^[0-9]{1,6}$'
  # NIGHT_HOT_FILES は glob の字と空白だけを許す (| 区切りの出力と、空白で分ける読み手を壊さないため)
  local re_globs='^[A-Za-z0-9_./*? -]*$'
  local max_open=1 max_issues=1 max_turns="" timeout_min="" hot_files=""
  while IFS= read -r line || [[ -n "$line" ]]; do
    n=$((n + 1))
    line="${line%$'\r'}"
    [[ "$line" =~ $re_skip ]] && continue
    if [[ ! "$line" =~ $re_kv ]]; then
      printf 'night.conf %d 行目: KEY=VALUE の形でない\n' "$n" >&2
      return 1
    fi
    key="${BASH_REMATCH[1]}"
    val="${BASH_REMATCH[2]}"
    case "$key" in
      NIGHT_MAX_OPEN_AGENT_PRS | NIGHT_MAX_ISSUES | NIGHT_MAX_TURNS | NIGHT_ISSUE_TIMEOUT_MIN)
        if [[ ! "$val" =~ $re_int ]]; then
          printf 'night.conf %d 行目: %s は整数で書く\n' "$n" "$key" >&2
          return 1
        fi
        val="$((10#$val))"
        case "$key" in
          NIGHT_MAX_OPEN_AGENT_PRS) max_open="$val" ;;
          NIGHT_MAX_ISSUES) max_issues="$val" ;;
          NIGHT_MAX_TURNS) max_turns="$val" ;;
          *) timeout_min="$val" ;;
        esac
        ;;
      NIGHT_HOT_FILES)
        if [[ ! "$val" =~ $re_globs ]]; then
          printf 'night.conf %d 行目: NIGHT_HOT_FILES に使えない字がある (引用符は書かない)\n' "$n" >&2
          return 1
        fi
        hot_files="$val"
        ;;
      *)
        printf 'night.conf %d 行目: 知らない KEY: %s\n' "$n" "$key" >&2
        return 1
        ;;
    esac
  done < "$1"
  printf '%s|%s|%s|%s|%s\n' "$max_open" "$max_issues" "$max_turns" "$timeout_min" "$hot_files"
}

# ns_in_window <hour> <start> <end>: 時刻 (0〜23) が [start, end) にあれば 0。start > end なら日をまたぐ
ns_in_window() {
  local h=$((10#$1)) s=$((10#$2)) e=$((10#$3))
  if [[ "$s" -lt "$e" ]]; then
    [[ "$h" -ge "$s" && "$h" -lt "$e" ]]
  elif [[ "$s" -gt "$e" ]]; then
    [[ "$h" -ge "$s" || "$h" -lt "$e" ]]
  else
    return 1
  fi
}

# ns_block <issue.json>: grill のブロック (begin から end まで) を出す。マーカーがちょうど 1 組でなければ何も出さない
# ns_block_fingerprint <issue.json>: ブロックの指紋 [文字数,ハッシュ] を出す。式は /grill-issue の指紋コマンドと同じ
# Why not 空白を \s で: gh 内蔵の jq とローカルの jq で \s の範囲が違う (/grill-issue step 3)。[\s\S] は全部の字に当たるので差が出ない
NS_JQ_BLOCK='(.body // "" | gsub("\r\n"; "\n")) as $b
  | if ([$b | scan("<!-- grill-issue:begin -->")] | length) == 1 and ([$b | scan("<!-- grill-issue:end -->")] | length) == 1
    then [$b | scan("<!-- grill-issue:begin -->[\\s\\S]*<!-- grill-issue:end -->")] | .[0] // empty
    else empty end'
ns_block() {
  jq -r "$NS_JQ_BLOCK" "$1"
}
ns_block_fingerprint() {
  jq -r "$NS_JQ_BLOCK"' | [length, (reduce explode[] as $c (0; (. * 31 + $c) % 1000000007))] | tojson' "$1"
}

# ns_comment_fingerprint <comments.json>: 書き込み権限のある人の最新の指紋コメントの値を出す
ns_comment_fingerprint() {
  jq -r --argjson priv "$(nc_privileged_json)" '[.[] | select(.author_association as $a | $priv | index($a))
    | .body // "" | capture("<!-- grill-issue:fingerprint (?<f>\\[[0-9]+,[0-9]+\\]) -->") | .f] | last // empty' "$1"
}

# ns_allowed_files <block のファイル>: 「触ってよいファイル」の text fence の中身を 1 行ずつ出す。
# Why not ロケールのまま: BSD awk は en_US.UTF-8 で日本語の見出しどうしの == を真にする (別の節を拾う)
ns_allowed_files() {
  LC_ALL=C awk '
    /^## / { sec = ($0 == "## 触ってよいファイル") ; infence = 0; next }
    sec && !infence && /^```text[[:blank:]]*$/ { infence = 1; next }
    sec && infence && /^```[[:blank:]]*$/ { sec = 0; infence = 0; next }
    sec && infence && NF { sub(/[[:blank:]]+$/, ""); print }
  ' "$1"
}

# ns_glob_norm <glob>: 先頭の ./ を落とす (PR のファイル一覧のパスは ./ を付けない)
ns_glob_norm() {
  local g="$1"
  while [[ "$g" == ./* ]]; do
    g="${g#./}"
  done
  printf '%s' "$g"
}

# ns_glob_regex <glob>: git の :(glob) の glob を、広めに当たる ERE に変える。
# * と **/ は / もまたぐ .*、? は .、[...] は 1 字の . にし、末尾にディレクトリの配下 (/...) も足す
# (git の pathspec はディレクトリを書くと配下に当たる)。本来より多く当たる側にしかずれないので、
# 重なりと判定して見送るだけで済む。
# Why not git ls-files: 対象 repo のチェックアウトを持たない (night.conf も GitHub から読む)
ns_glob_regex() {
  local LC_ALL=C g out="" c d rest i=0 j
  g="$(ns_glob_norm "$1")"
  # 末尾の / (ディレクトリの書き方) は、足す (/.*)? が受け持つ
  while [[ "$g" == ?*/ ]]; do
    g="${g%/}"
  done
  while [[ "$i" -lt "${#g}" ]]; do
    c="${g:i:1}"
    case "$c" in
      '*')
        out+='.*'
        # **/ は 0 段以上のディレクトリ。/ ごと .* に含める
        if [[ "${g:i:3}" == '**/' ]]; then
          i=$((i + 2))
        fi
        ;;
      '?') out+='.' ;;
      '[')
        # 否定の ! / ^ の直後と先頭の ] は字どおり、[:alpha:] などは中の ] で閉じない (POSIX)。
        # 閉じが無ければ [ を字どおりに扱う
        j=$((i + 1))
        case "${g:j:1}" in '!' | '^') j=$((j + 1)) ;; esac
        [[ "${g:j:1}" != ']' ]] || j=$((j + 1))
        while [[ "$j" -lt "${#g}" && "${g:j:1}" != ']' ]]; do
          d="${g:j+1:1}"
          rest="${g:j+2}"
          if [[ "${g:j:1}" == '[' && ( "$d" == : || "$d" == . || "$d" == = ) && "$rest" == *"$d]"* ]]; then
            rest="${rest%%"$d]"*}"
            j=$((j + ${#rest} + 4))
          else
            j=$((j + 1))
          fi
        done
        if [[ "$j" -lt "${#g}" ]]; then
          i="$j"
          out+='.'
        else
          out+='\['
        fi
        ;;
      '\')
        # 次の字を字どおりに扱う
        i=$((i + 1))
        c="${g:i:1}"
        case "$c" in
          [A-Za-z0-9/_-]) out+="$c" ;;
          '') out+='\\' ;;
          *) out+="\\$c" ;;
        esac
        ;;
      . | ']' | '(' | ')' | '+' | '{' | '}' | '|' | '^' | '$') out+="\\$c" ;;
      *) out+="$c" ;;
    esac
    i=$((i + 1))
  done
  printf '^%s(/.*)?$\n' "$out"
}

# ns_glob_first <glob> <パスの一覧のファイル>: glob に当たる最初のパスを出す。無ければ 1。
# 照合できなかったとき (grep の exit 2) は当たった側に倒す
ns_glob_first() {
  local re rc=0
  re="$(ns_glob_regex "$1")"
  LC_ALL=C grep -E -m 1 -e "$re" -- "$2" || rc=$?
  case "$rc" in
    0) return 0 ;;
    1) return 1 ;;
  esac
  printf '(%s を照合できなかった)\n' "$1"
}

# ns_globs_overlap <glob> <glob>: 2 つの glob が同じファイルに当たりうるか。最初のワイルドカード (* ? [ \) より前の
# 固定部分の一方が他方の前方一致なら重なりうるとする。ワイルドカードの後ろを見ないので、広めにしかずれない
# (先頭がワイルドカードの glob は、どの glob とも重なる)
ns_globs_overlap() {
  local a b
  a="$(ns_glob_norm "$1")"
  b="$(ns_glob_norm "$2")"
  a="${a%%[*?[\\]*}"
  b="${b%%[*?[\\]*}"
  [[ -z "$a" || -z "$b" || "${a#"$b"}" != "$a" || "${b#"$a"}" != "$b" ]]
}
