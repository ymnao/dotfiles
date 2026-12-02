#!/usr/bin/env bash
#
# 夜間ランナーの 1 晩分 (#560): 対象 repo を順に回り、agent-ready の issue を選んで scripts/night-run.sh に
# 1 件ずつ直列で渡す。launchd から起動する
#
#   night-batch.sh
#
# 流れ: 時間帯の判定 → ロック → 残った work/ の後始末 → repo ごとに night.conf を GitHub の default branch から
# 読む → 残った agent-wip の付け替え → 選定 → agent-wip を付けて night-run.sh → ラベルの後始末
#
# - 対象 repo: ~/.config/night-run/repos に 1 行 1 つ owner/repo (書式は night-run/repos.example)。
#   .claude/night.conf が default branch に無い repo は飛ばす
# - 時間帯: NIGHT_WINDOW_START 時から NIGHT_WINDOW_END 時の前まで (ローカル時刻、既定 1〜6)。外なら何もしない。
#   launchd はスリープ中に逃した起動を起床時に 1 回まとめて行う (man launchd.plist) ので、朝の作業中に
#   枠を使わないように止める
# - ログ: ~/.local/state/night-run/nights/<UTC 時刻>.log に 1 晩の判定と結果を書き、latest.log をその symlink にする
#
# 選定 (repo ごと、番号の小さい順):
#   - agent-pr の open PR が NIGHT_MAX_OPEN_AGENT_PRS 以上なら、その repo はその晩何もしない
#   - agent-ready が付き、agent-wip と agent-failed が付いていない
#   - 本文の作者が書き込み権限を持つ (第三者の issue は agent-ready の後も作者が本文を書き換えられる)
#   - blocked-by に open な issue が無い
#   - 「触ってよいファイル」が、agent-pr の open PR の変更したファイルに当たらない
#   - NIGHT_HOT_FILES に当たる issue は 1 晩 1 件まで
#   - grill のブロックの指紋が、書き込み権限のある人の最新の指紋コメントと一致する。一致しなければ着手せず
#     agent-failed を付ける
#
# exit: 0 = 1 晩を終えた (時間帯の外・ロック中を含む) / 1 = 起動できなかった、または night-run.sh が
#       起動できずに夜を打ち切った
#
# 依存: bash 3.2+ / jq / gh / security (macOS) と、night-run.sh の依存

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
# shellcheck source=scripts/lib/night-select.sh
. "$SCRIPT_DIR/lib/night-select.sh"

STATE_DIR="$HOME/.local/state/night-run"
REPOS_FILE="${NIGHT_REPOS_FILE:-$HOME/.config/night-run/repos}"
# NIGHT_RUN_BIN / NIGHT_NOW_HOUR はテストが night-run.sh と時刻を差し替えるためのもの
NIGHT_RUN="${NIGHT_RUN_BIN:-$SCRIPT_DIR/night-run.sh}"
WINDOW_START="${NIGHT_WINDOW_START:-1}"
WINDOW_END="${NIGHT_WINDOW_END:-6}"
KC_GH="night-run.gh-token"
LOCK="$STATE_DIR/lock"

die() {
  printf 'night-batch: %s\n' "$*" >&2
  exit 1
}

valid_repo() {
  local LC_ALL=C
  [[ "$1" =~ ^[A-Za-z0-9-]+/[A-Za-z0-9_.-]+$ && "${1#*/}" != "." && "${1#*/}" != ".." ]]
}

re_hour='^[0-9]{1,2}$'
[[ "$WINDOW_START" =~ $re_hour && "$WINDOW_END" =~ $re_hour ]] || die "NIGHT_WINDOW_START / NIGHT_WINDOW_END は 0〜23 の整数で渡す"
command -v jq >/dev/null || die "jq が無い"

mkdir -p "$STATE_DIR/nights" "$STATE_DIR/work" "$STATE_DIR/runs"
chmod 700 "$STATE_DIR"
stamp="$(date -u +%Y%m%dT%H%M%SZ)"
LOG="$STATE_DIR/nights/$stamp.log"
: > "$LOG"
ln -sfn "nights/$stamp.log" "$STATE_DIR/latest.log"

log() {
  printf '%s %s\n' "$(date +%H:%M:%S)" "$*" | tee -a "$LOG" >&2
}

hour="${NIGHT_NOW_HOUR:-$(date +%H)}"
if ! ns_in_window "$hour" "$WINDOW_START" "$WINDOW_END"; then
  log "時間帯 (${WINDOW_START}〜${WINDOW_END} 時) の外 (${hour} 時) なので何もしない"
  exit 0
fi

# ロック: mkdir で取り、pid を残す。pid が死んでいれば前の回の残りとみなして取り直す。
# pid が無いロックは書き込みの途中かもしれないので取らない (残ったら手で消す)
take_lock() {
  local pid
  if mkdir "$LOCK" 2>/dev/null; then
    printf '%s\n' "$$" > "$LOCK/pid"
    return 0
  fi
  pid="$(cat "$LOCK/pid" 2>/dev/null || true)"
  [[ "$pid" =~ ^[0-9]+$ ]] || return 1
  ! kill -0 "$pid" 2>/dev/null || return 1
  rm -rf "$LOCK"
  mkdir "$LOCK" 2>/dev/null || return 1
  printf '%s\n' "$$" > "$LOCK/pid"
}
if ! take_lock; then
  log "ロック中なので何もしない (${LOCK}。前の回が動いていないなら消す)"
  exit 0
fi
trap 'rm -rf "$LOCK"' EXIT

gh_token="$(security find-generic-password -s "$KC_GH" -w)" || die "Keychain に $KC_GH が無い"
ghb() {
  GH_TOKEN="$gh_token" gh "$@"
}

# 残った work/: night-run.sh が KILL などで finalize を通らずに終わった回。srt の中から書けたディレクトリを残すと、
# 後で cd したときにプロンプトの git が中で仕込まれた設定を実行しうる (night-run.sh の finalize と同じ理由)。
# runs/ へ移してから消す。runner.pid が生きている回は実行中なので触らない
cleanup_work() {
  local d id pid sub
  for d in "$STATE_DIR"/work/*; do
    [[ -d "$d" && ! -L "$d" ]] || continue
    id="${d##*/}"
    pid="$(cat "$d/runner.pid" 2>/dev/null || true)"
    if [[ "$pid" =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null; then
      log "work/$id は実行中 (pid $pid) なので残す"
      continue
    fi
    if [[ -e "$STATE_DIR/runs/$id" ]]; then
      log "work/$id を移せない (runs/$id がある)"
      continue
    fi
    mv "$d" "$STATE_DIR/runs/$id" || { log "work/$id を移せなかった"; continue; }
    for sub in clone tmp config out; do
      d="$STATE_DIR/runs/$id/$sub"
      [[ -e "$d" || -L "$d" ]] || continue
      [[ -L "$d" ]] || chmod -R u+rwx "$d" 2>/dev/null || true
      rm -rf "$d" || log "runs/$id/$sub を消せなかった"
    done
    log "途中で終わった実行を runs/$id へ移した"
  done
}

tmp="$(mktemp -d "${TMPDIR:-/tmp}/night-batch.XXXXXX")"
trap 'rm -rf "$LOCK" "$tmp"' EXIT

# mark_failed <repo> <issue> <理由>: 理由をコメントし、agent-failed に付け替える
mark_failed() {
  printf '夜間ランナーはこの issue に着手しませんでした。\n\n- 理由: %s\n- night: `%s`\n' "$3" "$stamp" > "$tmp/comment.md"
  ghb issue comment "$2" --repo "$1" --body-file "$tmp/comment.md" >/dev/null \
    || log "$1#$2 にコメントできなかった"
  ghb issue edit "$2" --repo "$1" --add-label agent-failed --remove-label agent-wip,agent-ready >/dev/null \
    || log "$1#$2 のラベルを付け替えられなかった"
}

# 1 件を選んで issue 番号を $picked に入れる (選べなければ空)。$done_list は今夜扱った番号。
# Why not 番号を出力してコマンド置換で受ける: 中で $done_list に足した番号がサブシェルごと消え、
# 指紋の不一致で付け替えに失敗した issue に、次の周でもう一度コメントする
pick_issue() {
  local repo="$1" n a f g hit blocked fp_body fp_comment
  local prs="$tmp/prs.json" issues="$tmp/issues.json" cand="$tmp/cand.json"
  picked=""
  jq -r '[.[] | select(.pull_request == null)
      | select([.labels[].name] | (index("agent-wip") or index("agent-failed")) | not)]
    | sort_by(.number) | .[] | "\(.number)\t\(.author_association)"' "$issues" > "$tmp/cands.tsv"
  while IFS=$'\t' read -r n a; do
    case " $done_list " in *" $n "*) continue ;; esac
    jq --argjson n "$n" '.[] | select(.number == $n)' "$issues" > "$cand"
    case "$a" in
      OWNER | MEMBER | COLLABORATOR) ;;
      *)
        log "$repo#$n: 本文の作者に書き込み権限が無い ($a) ので飛ばす"
        continue
        ;;
    esac
    if ! ghb api "repos/$repo/issues/$n/dependencies/blocked_by" --paginate > "$tmp/blocked.json" 2> "$tmp/gh.err"; then
      log "$repo#$n: blocked-by を取れないので飛ばす ($(head -n 1 "$tmp/gh.err"))"
      continue
    fi
    blocked="$(jq -s -r 'add // [] | map(select(.state == "open") | "#\(.number)") | join(" ")' "$tmp/blocked.json")"
    if [[ -n "$blocked" ]]; then
      log "$repo#$n: open な blocked-by ($blocked) があるので飛ばす"
      continue
    fi
    ns_block "$cand" > "$tmp/block.md"
    ns_allowed_files "$tmp/block.md" > "$tmp/allowed.txt"
    if [[ ! -s "$tmp/allowed.txt" ]]; then
      log "$repo#$n: grill のブロックに触ってよいファイルが無いので飛ばす"
      continue
    fi
    hit=""
    while IFS= read -r g; do
      while IFS= read -r f; do
        if ns_glob_match "$g" "$f"; then
          hit="$f"
          break 2
        fi
      done < <(jq -r '.[].files[]?.path' "$prs")
    done < "$tmp/allowed.txt"
    if [[ -n "$hit" ]]; then
      log "$repo#$n: agent-pr の open PR が変えた $hit に触りうるので飛ばす"
      continue
    fi
    if [[ "$hot_used" == 1 ]] && is_hot "$tmp/allowed.txt"; then
      log "$repo#$n: NIGHT_HOT_FILES に当たる issue は今夜もう扱ったので飛ばす"
      continue
    fi
    if ! ghb api "repos/$repo/issues/$n/comments" --paginate > "$tmp/comments-raw.json" 2> "$tmp/gh.err"; then
      log "$repo#$n: コメントを取れないので飛ばす ($(head -n 1 "$tmp/gh.err"))"
      continue
    fi
    jq -s 'add // []' "$tmp/comments-raw.json" > "$tmp/comments.json"
    fp_body="$(ns_block_fingerprint "$cand")"
    fp_comment="$(ns_comment_fingerprint "$tmp/comments.json")"
    if [[ -z "$fp_body" || "$fp_body" != "$fp_comment" ]]; then
      log "$repo#$n: grill のブロックの指紋が一致しない (本文 ${fp_body:-なし} / コメント ${fp_comment:-なし})"
      mark_failed "$repo" "$n" "grill のブロックが、/grill-issue が指紋を残した時点から変わっている (または指紋のコメントが無い)。/grill-issue でやり直す"
      done_list="$done_list $n"
      continue
    fi
    picked="$n"
    return 0
  done < "$tmp/cands.tsv"
}

# is_hot <allowed.txt>: 触ってよいファイルのどれかが NIGHT_HOT_FILES のどれかと重なりうるか
is_hot() {
  local g h hots=()
  [[ -n "$CONF_HOT_FILES" ]] || return 1
  read -r -a hots <<<"$CONF_HOT_FILES"
  while IFS= read -r g; do
    for h in "${hots[@]}"; do
      ! ns_globs_overlap "$g" "$h" || return 0
    done
  done < "$1"
  return 1
}

# 返り値: 0 = この repo を終えた / 2 = night-run.sh が起動できなかったので夜を打ち切る
process_repo() {
  local repo="$1" n rc count stale processed=0
  if ! ghb api -H "Accept: application/vnd.github.raw" "repos/$repo/contents/.claude/night.conf" \
    > "$tmp/night.conf" 2> "$tmp/gh.err"; then
    log "$repo: .claude/night.conf を読めないので飛ばす ($(tail -n 1 "$tmp/gh.err"))"
    return 0
  fi
  if ! ns_parse_conf "$tmp/night.conf" > "$tmp/conf.txt" 2> "$tmp/conf.err"; then
    log "$repo: $(cat "$tmp/conf.err")。飛ばす"
    return 0
  fi
  IFS='|' read -r CONF_MAX_OPEN_AGENT_PRS CONF_MAX_ISSUES CONF_MAX_TURNS CONF_ISSUE_TIMEOUT_MIN CONF_HOT_FILES \
    < "$tmp/conf.txt"
  # agent-pr は night-run.sh の gh pr create が付ける。無いと push の後で PR の作成ごと落ちる
  if ! ghb label list --repo "$repo" --limit 200 --json name --jq '.[].name' > "$tmp/labels.txt"; then
    log "$repo: ラベルの一覧を取れないので飛ばす"
    return 0
  fi
  if ! grep -qxF agent-pr "$tmp/labels.txt"; then
    ghb label create agent-pr --repo "$repo" --color 5319e7 --description "夜間ランナーが作った PR" >/dev/null \
      || { log "$repo: agent-pr のラベルを作れないので飛ばす"; return 0; }
  fi

  done_list=""
  hot_used=0
  while [[ "$processed" -lt "$CONF_MAX_ISSUES" ]]; do
    if ! ghb pr list --repo "$repo" --label agent-pr --state open --limit 100 \
      --json number,files,closingIssuesReferences > "$tmp/prs.json"; then
      log "$repo: agent-pr の PR を取れないので飛ばす"
      return 0
    fi
    # 残った agent-wip: 前の晩が途中で終わった issue。PR が閉じる先になっていなければ agent-failed に付け替える
    # (ロックを持っているので、実行中の issue ではない)
    if ! ghb issue list --repo "$repo" --label agent-wip --state open --limit 100 --json number --jq '.[].number' \
      > "$tmp/wip.txt"; then
      log "$repo: agent-wip の issue を取れないので飛ばす"
      return 0
    fi
    while IFS= read -r stale; do
      [[ -n "$stale" ]] || continue
      if jq -e --argjson n "$stale" 'any(.[].closingIssuesReferences[]?; .number == $n)' "$tmp/prs.json" >/dev/null; then
        continue
      fi
      log "$repo#$stale: agent-wip のまま PR が無いので agent-failed に付け替える"
      mark_failed "$repo" "$stale" "前の夜間ランナーが途中で終わり、agent-wip が残っていた (PR は無い)"
    done < "$tmp/wip.txt"

    count="$(jq 'length' "$tmp/prs.json")"
    if [[ "$count" -ge "$CONF_MAX_OPEN_AGENT_PRS" ]]; then
      log "$repo: agent-pr の open PR が ${count} 件 (上限 ${CONF_MAX_OPEN_AGENT_PRS}) なので今夜は終える"
      return 0
    fi
    if ! ghb api "repos/$repo/issues?state=open&labels=agent-ready&per_page=100" --paginate \
      > "$tmp/issues-raw.json" 2> "$tmp/gh.err"; then
      log "$repo: agent-ready の issue を取れないので飛ばす ($(head -n 1 "$tmp/gh.err"))"
      return 0
    fi
    jq -s 'add // []' "$tmp/issues-raw.json" > "$tmp/issues.json"
    pick_issue "$repo"
    n="$picked"
    if [[ -z "$n" ]]; then
      log "$repo: 着手できる issue が無い"
      return 0
    fi
    done_list="$done_list $n"
    processed=$((processed + 1))
    is_hot "$tmp/allowed.txt" && hot_used=1
    if ! ghb issue edit "$n" --repo "$repo" --add-label agent-wip >/dev/null; then
      log "$repo#$n: agent-wip を付けられないので今夜は終える"
      return 0
    fi
    log "$repo#$n: 着手する"
    rc=0
    envs=()
    [[ -z "$CONF_MAX_TURNS" ]] || envs+=("NIGHT_MAX_TURNS=$CONF_MAX_TURNS")
    [[ -z "$CONF_ISSUE_TIMEOUT_MIN" ]] || envs+=("NIGHT_ISSUE_TIMEOUT_MIN=$CONF_ISSUE_TIMEOUT_MIN")
    env ${envs[@]+"${envs[@]}"} bash "$NIGHT_RUN" "$repo" "$n" >> "$LOG" 2>&1 || rc=$?
    case "$rc" in
      0 | 2)
        # 0 は PR ができた、2 は night-run.sh が agent-failed を付けた
        ghb issue edit "$n" --repo "$repo" --remove-label agent-wip,agent-ready >/dev/null \
          || log "$repo#$n: agent-wip を外せなかった (次の晩に付け替える)"
        log "$repo#$n: night-run.sh exit $rc"
        ;;
      *)
        log "$repo#$n: night-run.sh exit $rc (起動できなかったか、印を付けられなかった)。今夜は打ち切る"
        mark_failed "$repo" "$n" "night-run.sh が exit ${rc} で終わった (ログは夜間ランナーのマシンの night \`${stamp}\`)"
        return 2
        ;;
    esac
  done
}

cleanup_work
[[ -f "$REPOS_FILE" ]] || { log "対象 repo の一覧が無い: $REPOS_FILE"; exit 0; }
status=0
while IFS= read -r repo || [[ -n "$repo" ]]; do
  repo="${repo%$'\r'}"
  case "$repo" in '' | '#'*) continue ;; esac
  if ! valid_repo "$repo"; then
    log "owner/repo の形でない行を飛ばす: $repo"
    continue
  fi
  rc=0
  process_repo "$repo" || rc=$?
  if [[ "$rc" == 2 ]]; then
    status=1
    break
  fi
done < "$REPOS_FILE"
log "今夜の処理を終えた"
exit "$status"
