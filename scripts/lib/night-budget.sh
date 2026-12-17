# shellcheck shell=bash
#
# 夜間ランナーの週間枠の判定 (#561)。scripts/night-run.sh が、着手前の probe の後と実行中の見張りで使う。
#
# 週間枠で使ってよい上限 (0〜1) = 1 − R × (リセットまでの残り / 7 日)
#   R は日中用に残す割合。リセットまで 7 日あれば 1 − R までしか使わず、リセットに近づくほど上限が 1 に近づくので、
#   リセット直前の夜は余りを使い切る。残りは 0〜7 日に丸める (過ぎたリセット時刻は 0 日として扱う)
# 値の元は中継が書く JSON 1 行 ({"utilization": <0〜1>, "reset": <unix 秒>}。scripts/lib/night-run-relay.mjs)

# nb_parse_budget <file>: 予算の設定を読み、日中用に残す割合と 1 件の見込みの消費を百分率の整数で
# "<reserve> <margin>" の 1 行に出す。ファイルが無ければ既定 (50 と 5)。不正な行があれば理由を stderr に出して 1。
# 書式は night-run/budget.example
nb_parse_budget() {
  local LC_ALL=C line key val n=0 reserve=50 margin=5
  local re_skip='^[[:blank:]]*(#.*)?$' re_kv='^([A-Z_]+)=(.*)$' re_pct='^(100|[1-9]?[0-9])$'
  if [[ ! -e "$1" ]]; then
    printf '%s %s\n' "$reserve" "$margin"
    return 0
  fi
  [[ -f "$1" && -r "$1" ]] || { printf 'budget: 読めない: %s\n' "$1" >&2; return 1; }
  while IFS= read -r line || [[ -n "$line" ]]; do
    n=$((n + 1))
    line="${line%$'\r'}"
    [[ "$line" =~ $re_skip ]] && continue
    if [[ ! "$line" =~ $re_kv ]]; then
      printf 'budget %d 行目: KEY=VALUE の形でない\n' "$n" >&2
      return 1
    fi
    key="${BASH_REMATCH[1]}"
    val="${BASH_REMATCH[2]}"
    case "$key" in
      NIGHT_DAY_RESERVE_PCT | NIGHT_ISSUE_MARGIN_PCT)
        if [[ ! "$val" =~ $re_pct ]]; then
          printf 'budget %d 行目: %s は 0〜100 の整数で書く\n' "$n" "$key" >&2
          return 1
        fi
        if [[ "$key" == NIGHT_DAY_RESERVE_PCT ]]; then reserve="$val"; else margin="$val"; fi
        ;;
      *)
        printf 'budget %d 行目: 知らない KEY: %s\n' "$n" "$key" >&2
        return 1
        ;;
    esac
  done < "$1"
  printf '%s %s\n' "$reserve" "$margin"
}

# nb_check <limits の JSON> <今の unix 秒> <reserve> <margin>: 使用率に margin を足しても上限を下回るなら 0、
# 届くなら 1、JSON を読めなければ 2。0 と 1 では "使用率 <n>% / 上限 <n>%" を stdout に 1 行出す
nb_check() {
  local out
  out="$(jq -er --argjson now "$2" --argjson r "$3" --argjson m "$4" '
    if (.utilization | type) == "number" and (.reset | type) == "number" then
      ((.reset - $now) | if . < 0 then 0 elif . > 604800 then 604800 else . end) as $left
      | (1 - ($r / 100) * $left / 604800) as $cap
      | "\(if .utilization + $m / 100 < $cap then "ok" else "over" end)\t使用率 \(.utilization * 100 | floor)% / 上限 \($cap * 100 | floor)%"
    else error("limits の形が違う") end' "$1" 2>/dev/null)" || return 2
  printf '%s\n' "${out#*$'\t'}"
  [[ "${out%%$'\t'*}" == ok ]]
}
