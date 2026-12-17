#!/usr/bin/env bash
#
# 夜間ランナーの 1 晩分 (#560): 対象 repo を順に回り、agent-ready の issue を選んで scripts/night-run.sh に
# 1 件ずつ直列で渡す。launchd から起動する
#
#   night-batch.sh
#
# 流れ: 時間帯の判定 → ロック → 残った work/ の後始末 → repo ごとに読み取り専用の GitHub App の token を発行し、
# night.conf を GitHub の default branch から読む → 残った処理中の印の始末 → 選定 → 処理中の印を置いて
# night-run.sh → 印を消す
#
# - GitHub には書き込まない (#567)。止めた理由のコメントと agent-failed は pending に登録し、朝に user が
#   scripts/night-publish.sh で公開する。処理中の印 (wip/) と未公開の結果 (pending/) は手元に置く
# - token: repo ごとに発行し、寿命 (1 時間) の前に取り直す
# - 対象 repo: ~/.config/night-run/repos に 1 行 1 つ owner/repo (書式は night-run/repos.example)。
#   .claude/night.conf が default branch に無い repo、App が入っていない repo、個人アカウントの repo でないものは飛ばす
# - 時間帯: NIGHT_WINDOW_START 時から NIGHT_WINDOW_END 時の前まで (ローカル時刻、既定 1〜6)。外なら何もしない。
#   launchd はスリープ中に逃した起動を起床時に 1 回まとめて行う (man launchd.plist) ので、朝の作業中に
#   枠を使わないように止める
# - ログ: ~/.local/state/night-run/nights/<UTC 時刻>.log に 1 晩の判定と結果を書き、latest.log をその symlink にする
# - 印: 着手時に wip/ に印を置き、night-run.sh の後で消す。night-run.sh が結果を pending に登録できなかった
#   (exit 3) 回は印を残して夜を打ち切り、次の晩に「途中で終わった」として pending に登録する。登録できるまで印を
#   残し、その issue は拾わない (拾うと、結果を置けないまま同じ issue を毎晩やり直す)。
#   起動できなかった (exit 1) 回は印を消して夜を打ち切る (issue は agent-ready のままなので、次の晩にまた拾う)。
#   週間枠の上限 (exit 4) の回も印を消すが、失敗にはせずに夜を終える (#561)
# - repo ごとの設定: 対象 repo の .claude/night.conf (書式は night-run/night.conf.example)
#
# 選定 (repo ごと、番号の小さい順):
#   - agent-pr の open PR と pending の PR の候補が合わせて NIGHT_MAX_OPEN_AGENT_PRS 以上なら、その repo は
#     その晩何もしない。変更ファイルが 100 件以上の PR があるときも、重なりを判定できないので何もしない
#   - agent-ready が付き、agent-failed が付いていない。pending に未公開の結果が無い
#   - 本文の作者が書き込み権限を持つ (第三者の issue は agent-ready の後も作者が本文を書き換えられる)。
#     持たない issue と、grill のブロックに触ってよいファイルが無い issue は止めた理由を pending に登録する
#   - 「触ってよいファイル」が、agent-pr の open PR と pending の PR の候補の変更したファイルに当たらない
#   - NIGHT_HOT_FILES に当たる issue は 1 晩 1 件まで
#   - blocked-by に open な issue が無い
#   - grill のブロックの指紋が、書き込み権限のある人の最新の指紋コメントと一致する。一致しなければ着手せず
#     止めた理由を pending に登録する
#
# exit: 0 = 1 晩を終えた (時間帯の外・ロック中・週間枠の上限を含む) / 1 = 起動できなかった、または night-run.sh の
#       exit 1 か 3 で夜を打ち切った
#
# 依存: bash 3.2+ / jq / gh / node / security (macOS) と、night-run.sh の依存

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
LOCK="$STATE_DIR/lock"

die() {
  printf 'night-batch: %s\n' "$*" >&2
  exit 1
}

re_hour='^[0-9]{1,2}$'
[[ "$WINDOW_START" =~ $re_hour && "$WINDOW_END" =~ $re_hour ]] || die "NIGHT_WINDOW_START / NIGHT_WINDOW_END は 0〜23 の整数で渡す"
command -v jq >/dev/null || die "jq が無い"

mkdir -p "$STATE_DIR/nights" "$STATE_DIR/work" "$STATE_DIR/runs"
chmod 700 "$STATE_DIR"
stamp="$(date -u +%Y%m%dT%H%M%SZ)"
LOG="$STATE_DIR/nights/$stamp.log"
: > "$LOG"

log() {
  printf '%s %s\n' "$(date +%H:%M:%S)" "$*" | tee -a "$LOG" >&2
}

in_window() {
  ns_in_window "${NIGHT_NOW_HOUR:-$(date +%H)}" "$WINDOW_START" "$WINDOW_END"
}
if ! in_window; then
  log "時間帯 (${WINDOW_START}〜${WINDOW_END} 時) の外なので何もしない"
  exit 0
fi

tmp="$(mktemp -d "${TMPDIR:-/tmp}/night-batch.XXXXXX")"
locked=0
trap '[[ "$locked" == 0 ]] || rm -rf "$LOCK"; rm -rf "$tmp"' EXIT

# ロック: mkdir で取り、pid とそのプロセスの起動時刻を残す。pid が死んでいるか、起動時刻が違う (再起動の後に
# pid が別のプロセスへ使い回された) なら、前の回の残りとみなして取り直す。
# pid が無いロックと、生きた pid の起動時刻を照合できない (保存した値か今の値が空) ロックは取らない (残ったら手で消す)。
# 起動時刻はロケールで書式が変わるので C にそろえ、書くときと比べるときの両方を read で前後の空白を落とす
started_of() {
  local v=""
  read -r v < <(LC_ALL=C ps -o lstart= -p "$1" 2>/dev/null) || true
  printf '%s' "$v"
}
take_lock() {
  local pid started now
  if ! mkdir "$LOCK" 2>/dev/null; then
    pid=""
    started=""
    { read -r pid && read -r started; } 2>/dev/null < "$LOCK/pid" || true
    [[ "$pid" =~ ^[0-9]+$ ]] || return 1
    if kill -0 "$pid" 2>/dev/null; then
      now="$(started_of "$pid")"
      [[ -n "$now" && -n "$started" && "$now" != "$started" ]] || return 1
    fi
    rm -rf "$LOCK"
    mkdir "$LOCK" 2>/dev/null || return 1
  fi
  locked=1
  printf '%s\n%s\n' "$$" "$(started_of "$$")" > "$LOCK/pid"
}
if ! take_lock; then
  log "ロック中なので何もしない (${LOCK}。前の回が動いていないなら消す)"
  exit 0
fi
# 何もしなかった起動が、その夜のログを隠さないよう、ロックを取ってから張り替える
ln -sfn "nights/$stamp.log" "$STATE_DIR/latest.log"

gh_token=""
token_repo=""
token_at=0
# use_token <repo>: その repo だけを読める token を発行する。失敗の理由は $tmp/token.err
use_token() {
  local issued
  issued="$(nc_issue_token "$1" 2> "$tmp/token.err")" || return 1
  # Why not read <<<: here-string は一時ファイルを経由する (nc_issue_token と同じ)
  gh_token="${issued%%$'\t'*}"
  token_repo="$1"
  token_at="$(date +%s)"
}
ghb() {
  # token の寿命は 1 時間で、night-run.sh を待つ間 (最大 NIGHT_ISSUE_TIMEOUT_MIN) に切れるので、50 分で取り直す
  if [[ -n "$token_repo" && "$(( $(date +%s) - token_at ))" -ge 3000 ]]; then
    # 呼び側は gh の stderr を理由として読むので、取り直しの失敗の理由もそこへ出す
    use_token "$token_repo" || { tail -n 1 "$tmp/token.err" >&2; return 1; }
  fi
  GH_TOKEN="$gh_token" gh "$@"
}
# ghb_list <API のパス> <出力>: --paginate のページを 1 つの配列にまとめる。失敗したら gh の 1 行目を $gh_error に入れて 1
gh_error=""
ghb_list() {
  if ! ghb api "$1" --paginate > "$tmp/page.json" 2> "$tmp/gh.err"; then
    gh_error="$(head -n 1 "$tmp/gh.err")"
    return 1
  fi
  jq -s 'add // []' "$tmp/page.json" > "$2"
}

# 残った work/: night-run.sh が KILL などで finalize を通らずに終わった回。runs/ へ移す。
# その後で、runs/ のうち srt の中から書けたディレクトリが残っている回 (移した後に KILL された回を含む) を消す
# (night-run.sh の終了時と同じ)。実行中の回と、開けなくしてある回は触らない
cleanup_work() {
  local d id
  for d in "$STATE_DIR"/work/*; do
    [[ -d "$d" && ! -L "$d" ]] || continue
    id="${d##*/}"
    if nc_run_alive "$d"; then
      log "work/${id} は実行中なので残す"
      continue
    fi
    if [[ -e "$STATE_DIR/runs/$id" ]]; then
      log "work/${id} を移せない (runs/${id} がある)"
      continue
    fi
    mv "$d" "$STATE_DIR/runs/$id" || { log "work/${id} を移せなかった"; continue; }
    log "途中で終わった実行を runs/${id} へ移した"
  done
  for d in "$STATE_DIR"/runs/*; do
    [[ -d "$d" && ! -L "$d" && -r "$d" && -x "$d" && -n "$(nc_unscrubbed "$d")" ]] || continue
    ! nc_run_alive "$d" || continue
    { nc_scrub_run_dir "$d" || nc_seal_run_dir "$d"; } 2>&1 | tee -a "$LOG" >&2
  done
}

# release_failed <repo> <issue> <理由>: 理由のコメントを pending に登録する。朝に night-publish.sh がコメントし、
# agent-failed を付ける
release_failed() {
  { printf '夜間ランナーはこの issue に着手しませんでした。\n\n- 理由: %s\n- night: `%s`\n' "$3" "$stamp" \
    > "$tmp/failed-comment.md" && nc_add_failed "$1" "$2" "$tmp/failed-comment.md"; } \
    || { log "$1#$2 の理由を pending に登録できなかった"; return 1; }
}

# scan_pending <repo>: その repo の pending の PR の候補を数えて $pending_prs に入れ、変えたファイルを
# $tmp/pending-files.txt に並べる
scan_pending() {
  local d
  pending_prs=0
  : > "$tmp/pending-files.txt"
  for d in "$STATE_DIR/pending/$(nc_key "$1" "")"*; do
    # キーの前方一致は別の repo (owner/name-x) にも当たるので、中の repo で確かめる
    [[ -d "$d" && "$(cat "$d/repo" 2>/dev/null)" == "$1" && "$(cat "$d/kind" 2>/dev/null)" == pr ]] || continue
    pending_prs=$((pending_prs + 1))
    cat "$d/files.txt" >> "$tmp/pending-files.txt" 2>/dev/null || true
  done
}

# reject_issue <repo> <issue> <理由>: release_failed し、今夜はもう扱わない
reject_issue() {
  log "$1#$2: $3"
  release_failed "$1" "$2" "$3" || true
  done_list="$done_list $2"
}

# is_hot <allowed.txt>: 触ってよいファイルのどれかが NIGHT_HOT_FILES のどれかと重なりうるか
is_hot() {
  local g h hots=()
  read -r -a hots <<<"$CONF_HOT_FILES"
  [[ "${#hots[@]}" -gt 0 ]] || return 1
  while IFS= read -r g; do
    for h in "${hots[@]}"; do
      ! ns_globs_overlap "$g" "$h" || return 0
    done
  done < "$1"
  return 1
}

# 1 件を選んで issue 番号を $picked に入れる (選べなければ空)。$picked_hot はその issue が NIGHT_HOT_FILES に
# 当たるか。$done_list は今夜扱った番号。
# この関数は process_repo の || の中で呼ばれ、errexit が効かない。jq や gh の失敗は 1 つずつ見て、飛ばす側に倒す。
# Why not 番号を出力してコマンド置換で受ける: 中で $done_list に足した番号がサブシェルごと消え、
# pending への登録に失敗した issue を、次の周でもう一度選んで登録し直す
pick_issue() {
  local repo="$1" cand="$tmp/cand.json" json n a g hit big blocked fp_body fp_comment hot
  picked=""
  picked_hot=0
  # gh pr list の files は PR ごとに 100 件で切れうる (推定)。切れた PR があれば、どの issue とも重なりうるとみなす
  if ! { jq -r '.[].files[]?.path' "$tmp/prs.json" && cat "$tmp/pending-files.txt"; } > "$tmp/pr-files.txt" \
    || ! big="$(jq -r '[.[] | select((.files | length) >= 100) | "#\(.number)"] | join(" ")' "$tmp/prs.json")" \
    || ! jq -c '[.[] | select(.pull_request == null)
      | select([.labels[].name] | index("agent-failed") | not)]
      | sort_by(.number) | .[]' "$tmp/issues.json" > "$tmp/cands.jsonl"; then
    log "$repo: PR か issue の一覧を読めないので飛ばす"
    return 0
  fi
  if [[ -n "$big" ]]; then
    log "$repo: agent-pr の open PR (${big}) の変更ファイルが 100 件以上あり、重なりを判定できないので飛ばす"
    return 0
  fi
  while IFS= read -r json; do
    printf '%s\n' "$json" > "$cand"
    n="$(jq -r .number "$cand")" || continue
    [[ "$n" =~ ^[0-9]+$ ]] || continue
    case " $done_list " in *" $n "*) continue ;; esac
    # 朝に公開されるまで、GitHub の上では agent-ready のまま残る
    if nc_has_pending "$repo" "$n"; then
      log "$repo#$n: 未公開の結果があるので飛ばす (night-publish で公開か破棄をする)"
      continue
    fi
    a="$(jq -r .author_association "$cand")" || continue
    if ! nc_is_privileged "$a"; then
      reject_issue "$repo" "$n" "本文の作者に書き込み権限が無い (${a})。夜間ランナーは書き込み権限のある人が作った issue だけを扱う"
      continue
    fi
    if ! ns_block "$cand" > "$tmp/block.md" || ! ns_allowed_files "$tmp/block.md" > "$tmp/allowed.txt" \
      || [[ ! -s "$tmp/allowed.txt" ]]; then
      reject_issue "$repo" "$n" "grill のブロック (触ってよいファイル) が無い。/grill-issue で詰めてから agent-ready にする"
      continue
    fi
    hit=""
    while IFS= read -r g; do
      ! hit="$(ns_glob_first "$g" "$tmp/pr-files.txt")" || break
    done < "$tmp/allowed.txt"
    if [[ -n "$hit" ]]; then
      log "$repo#$n: agent-pr の open PR か未公開の PR の候補が変えた $hit に触りうるので飛ばす"
      continue
    fi
    hot=0
    ! is_hot "$tmp/allowed.txt" || hot=1
    if [[ "$hot" == 1 && "$hot_used" == 1 ]]; then
      log "$repo#$n: NIGHT_HOT_FILES に当たる issue は今夜もう扱ったので飛ばす"
      continue
    fi
    if ! ghb_list "repos/$repo/issues/$n/dependencies/blocked_by" "$tmp/blocked.json"; then
      log "$repo#$n: blocked-by を取れないので飛ばす (${gh_error})"
      continue
    fi
    if ! blocked="$(jq -r 'map(select(.state == "open") | "#\(.number)") | join(" ")' "$tmp/blocked.json")"; then
      log "$repo#$n: blocked-by を読めないので飛ばす"
      continue
    fi
    if [[ -n "$blocked" ]]; then
      log "$repo#$n: open な blocked-by (${blocked}) があるので飛ばす"
      continue
    fi
    if ! ghb_list "repos/$repo/issues/$n/comments" "$tmp/comments.json"; then
      log "$repo#$n: コメントを取れないので飛ばす (${gh_error})"
      continue
    fi
    fp_body="$(ns_block_fingerprint "$cand")" || fp_body=""
    fp_comment="$(ns_comment_fingerprint "$tmp/comments.json")" || fp_comment=""
    if [[ -z "$fp_body" || "$fp_body" != "$fp_comment" ]]; then
      reject_issue "$repo" "$n" "grill のブロックの指紋が一致しない (本文 ${fp_body:-なし} / コメント ${fp_comment:-なし})。/grill-issue が指紋を残した時点から変わっているか、指紋のコメントが無いので、/grill-issue でやり直す"
      continue
    fi
    picked="$n"
    picked_hot="$hot"
    return 0
  done < "$tmp/cands.jsonl"
}

# 返り値: 0 = この repo を終えた / 2 = night-run.sh の exit 1 か 3 で夜を打ち切る / 3 = 時間帯を過ぎたか、
# 週間枠の上限 (night-run.sh の exit 4) なので夜を終える
process_repo() {
  local repo="$1" n rc count processed=0 owner_type w wrepo wissue wip
  if ! use_token "$repo"; then
    log "$repo: GitHub App の token を発行できないので飛ばす (App がこの repo に入っていないなど。$(tail -n 1 "$tmp/token.err"))"
    return 0
  fi
  # author_association の MEMBER / COLLABORATOR は、organization の repo では読み取りだけの人にも付く。
  # 個人アカウントの repo なら、COLLABORATOR は書き込みができ MEMBER は付かないので、権限の目印に使える
  if ! owner_type="$(ghb api "repos/$repo" --jq .owner.type 2> "$tmp/gh.err")"; then
    log "$repo: repo の情報を取れないので飛ばす ($(tail -n 1 "$tmp/gh.err"))"
    return 0
  fi
  if [[ "$owner_type" != User ]]; then
    log "$repo: 個人アカウントの repo でない (${owner_type}) ので飛ばす (書き込み権限を author_association で判定できない)"
    return 0
  fi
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

  fetch_prs() {
    ghb pr list --repo "$repo" --label agent-pr --state open --limit 100 \
      --json number,files > "$tmp/prs.json"
  }
  if ! fetch_prs; then
    log "$repo: agent-pr の PR を取れないので飛ばす"
    return 0
  fi
  done_list=""
  # 残った処理中の印: 前の晩が途中で終わった回 (ロックを持っているので、実行中の issue ではない)。
  # 結果を登録できていなければ、途中で終わったことを pending に登録する
  for w in "$STATE_DIR/wip/$(nc_key "$repo" "")"*; do
    [[ -f "$w" ]] || continue
    { read -r wrepo && read -r wissue; } < "$w" || continue
    [[ "$wrepo" == "$repo" && "$wissue" =~ ^[0-9]+$ ]] || continue
    if ! nc_has_pending "$repo" "$wissue"; then
      log "$repo#$wissue: 前の夜間ランナーが途中で終わっていた"
      if ! release_failed "$repo" "$wissue" "前の夜間ランナーが途中で終わった。何も公開していない"; then
        log "$repo#$wissue: 印を残し、今夜はこの issue を拾わない"
        done_list="$done_list $wissue"
        continue
      fi
    fi
    rm -f "$w"
  done

  hot_used=0
  while [[ "$processed" -lt "$CONF_MAX_ISSUES" ]]; do
    # 1 件に最大 NIGHT_ISSUE_TIMEOUT_MIN かかるので、前の repo や前の周の後は朝にかかりうる
    if ! in_window; then
      log "$repo: 時間帯を過ぎたので今夜は終える"
      return 3
    fi
    if [[ "$processed" -gt 0 ]] && ! fetch_prs; then
      log "$repo: agent-pr の PR を取れないので今夜は終える"
      return 0
    fi
    scan_pending "$repo"
    count="$(jq 'length' "$tmp/prs.json")" || count=""
    if [[ ! "$count" =~ ^[0-9]+$ ]]; then
      log "$repo: agent-pr の PR の一覧を読めないので今夜は終える"
      return 0
    fi
    count=$((count + pending_prs))
    if [[ "$count" -ge "$CONF_MAX_OPEN_AGENT_PRS" ]]; then
      log "$repo: agent-pr の open PR と未公開の PR の候補が ${count} 件 (上限 ${CONF_MAX_OPEN_AGENT_PRS}) なので今夜は終える"
      return 0
    fi
    if ! ghb_list "repos/$repo/issues?state=open&labels=agent-ready&per_page=100" "$tmp/issues.json"; then
      log "$repo: agent-ready の issue を取れないので飛ばす (${gh_error})"
      return 0
    fi
    pick_issue "$repo"
    n="$picked"
    if [[ -z "$n" ]]; then
      log "$repo: 着手できる issue が無い"
      return 0
    fi
    done_list="$done_list $n"
    processed=$((processed + 1))
    [[ "$picked_hot" == 0 ]] || hot_used=1
    wip="$(nc_wip_path "$repo" "$n")"
    if ! { mkdir -p "$STATE_DIR/wip" && printf '%s\n%s\n' "$repo" "$n" > "$wip"; }; then
      log "$repo#$n: 処理中の印を置けないので今夜は終える"
      return 0
    fi
    log "$repo#$n: 着手する"
    rc=0
    # 空の値は night-run.sh の既定になる。stdin は repos の一覧なので渡さない
    NIGHT_MAX_TURNS="$CONF_MAX_TURNS" NIGHT_ISSUE_TIMEOUT_MIN="$CONF_ISSUE_TIMEOUT_MIN" \
      bash "$NIGHT_RUN" "$repo" "$n" < /dev/null >> "$LOG" 2>&1 || rc=$?
    case "$rc" in
      0 | 2)
        # 0 は PR の候補、2 は止めた理由を night-run.sh が pending に登録した
        rm -f "$wip"
        log "$repo#$n: night-run.sh exit $rc"
        ;;
      4)
        # 週間枠の上限 (#561)。枠は repo をまたいで共有なので、印を消して夜を終える (issue は次の夜にまた拾う)
        rm -f "$wip"
        log "$repo#$n: night-run.sh exit 4 (週間枠の上限で、着手しなかったか途中で止めた)。今夜は終える"
        return 3
        ;;
      3)
        # 走った後に pending へ登録できなかった。印を残し、次の晩に途中で終わった回として登録する。
        # 手元に書けない夜なので打ち切る
        log "$repo#$n: night-run.sh exit 3 (走ったが結果を登録できなかった)。今夜は打ち切る"
        return 2
        ;;
      *)
        # exit 1 は起動前の不備 (依存・Keychain・GitHub への接続) か、signal で止められた回。issue の問題では
        # ないので印を消して次の晩にまた拾い、同じ不備で次の issue まで落とさないよう夜を打ち切る
        rm -f "$wip"
        log "$repo#$n: night-run.sh exit $rc (起動できなかった)。今夜は打ち切る"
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
  if ! nc_valid_repo "$repo"; then
    log "owner/repo の形でない行を飛ばす: $repo"
    continue
  fi
  if ! in_window; then
    log "時間帯を過ぎたので ${repo} から先は今夜は回らない"
    break
  fi
  rc=0
  process_repo "$repo" || rc=$?
  case "$rc" in
    2)
      status=1
      break
      ;;
    3) break ;;
  esac
done < "$REPOS_FILE"
log "今夜の処理を終えた"
exit "$status"
