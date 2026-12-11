#!/usr/bin/env bash
#
# 夜間ランナーの 1 晩分 (#560): 対象 repo を順に回り、agent-ready の issue を選んで scripts/night-run.sh に
# 1 件ずつ直列で渡す。launchd から起動する
#
#   night-batch.sh
#
# 流れ: 時間帯の判定 → ロック → 残った work/ の後始末 → repo ごとに night.conf を GitHub の default branch から
# 読む → 残った agent-wip の付け替え → 選定 → agent-wip を付けて night-run.sh → agent-wip を外す
#
# - 対象 repo: ~/.config/night-run/repos に 1 行 1 つ owner/repo (書式は night-run/repos.example)。
#   .claude/night.conf が default branch に無い repo と、個人アカウントの repo でないものは飛ばす
# - 時間帯: NIGHT_WINDOW_START 時から NIGHT_WINDOW_END 時の前まで (ローカル時刻、既定 1〜6)。外なら何もしない。
#   launchd はスリープ中に逃した起動を起床時に 1 回まとめて行う (man launchd.plist) ので、朝の作業中に
#   枠を使わないように止める
# - ログ: ~/.local/state/night-run/nights/<UTC 時刻>.log に 1 晩の判定と結果を書き、latest.log をその symlink にする
# - ラベル: 着手時に agent-ready を agent-wip に替え、night-run.sh の後で agent-wip を外す。PR の agent-pr と
#   止めたときの agent-failed は night-run.sh が付ける。night-run.sh が起動できなかった (exit 1) issue は
#   agent-ready に戻し、印を付けられなかった (exit 3) issue にはこちらで agent-failed を付ける。どちらも夜を打ち切る。
#   agent-wip を外し損ねた issue は、閉じる先の agent-pr の open PR が無くなった晩に agent-failed へ付け替える
# - repo ごとの設定: 対象 repo の .claude/night.conf (書式は night-run/night.conf.example)
#
# 選定 (repo ごと、番号の小さい順):
#   - agent-pr の open PR が NIGHT_MAX_OPEN_AGENT_PRS 以上なら、その repo はその晩何もしない。変更ファイルが
#     100 件以上の PR があるときも、重なりを判定できないので何もしない
#   - agent-ready が付き、agent-wip と agent-failed が付いていない
#   - 本文の作者が書き込み権限を持つ (第三者の issue は agent-ready の後も作者が本文を書き換えられる)。
#     持たない issue と、grill のブロックに触ってよいファイルが無い issue は agent-failed を付ける
#   - 「触ってよいファイル」が、agent-pr の open PR の変更したファイルに当たらない
#   - NIGHT_HOT_FILES に当たる issue は 1 晩 1 件まで
#   - blocked-by に open な issue が無い
#   - grill のブロックの指紋が、書き込み権限のある人の最新の指紋コメントと一致する。一致しなければ着手せず
#     agent-failed を付ける
#
# exit: 0 = 1 晩を終えた (時間帯の外・ロック中を含む) / 1 = 起動できなかった、または night-run.sh の
#       exit 1 か 3 で夜を打ち切った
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

gh_token="$(security find-generic-password -s "$KC_GH" -w)" || die "Keychain に $KC_GH が無い"
ghb() {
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

# release_failed <repo> <issue> <理由>: 理由をコメントし、agent-ready / agent-wip を agent-failed に付け替える
release_failed() {
  printf '夜間ランナーはこの issue に着手しませんでした。\n\n- 理由: %s\n- night: `%s`\n' "$3" "$stamp" > "$tmp/comment.md"
  ghb issue comment "$2" --repo "$1" --body-file "$tmp/comment.md" >/dev/null \
    || log "$1#$2 にコメントできなかった"
  ghb issue edit "$2" --repo "$1" --add-label agent-failed --remove-label agent-wip,agent-ready >/dev/null \
    || log "$1#$2 のラベルを付け替えられなかった"
}

# reject_issue <repo> <issue> <理由>: release_failed し、今夜はもう扱わない
reject_issue() {
  log "$1#$2: $3"
  release_failed "$1" "$2" "$3"
  done_list="$done_list $2"
}

# has_closing_pr <issue>: $tmp/prs.json に、その issue を閉じる PR があれば 0、無ければ 1、読めなければそれ以外
has_closing_pr() {
  jq -e --argjson n "$1" 'any(.[].closingIssuesReferences[]?; .number == $n)' "$tmp/prs.json" >/dev/null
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
# 指紋の不一致で付け替えに失敗した issue に、次の周でもう一度コメントする
pick_issue() {
  local repo="$1" cand="$tmp/cand.json" json n a g hit big blocked fp_body fp_comment hot
  picked=""
  picked_hot=0
  # gh pr list の files は PR ごとに 100 件で切れうる (推定)。切れた PR があれば、どの issue とも重なりうるとみなす
  if ! jq -r '.[].files[]?.path' "$tmp/prs.json" > "$tmp/pr-files.txt" \
    || ! big="$(jq -r '[.[] | select((.files | length) >= 100) | "#\(.number)"] | join(" ")' "$tmp/prs.json")" \
    || ! jq -c '[.[] | select(.pull_request == null)
      | select([.labels[].name] | (index("agent-wip") or index("agent-failed")) | not)]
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
      log "$repo#$n: agent-pr の open PR が変えた $hit に触りうるので飛ばす"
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

# 返り値: 0 = この repo を終えた / 2 = night-run.sh の exit 1 か 3 で夜を打ち切る / 3 = 時間帯を過ぎたので夜を終える
process_repo() {
  local repo="$1" n rc count stale processed=0 owner_type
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
  # agent-pr は night-run.sh が PR を作った後に付ける。ラベルが無いと付かず、PR を数え損ねる
  if ! ghb label list --repo "$repo" --limit 200 --json name --jq '.[].name' > "$tmp/labels.txt"; then
    log "$repo: ラベルの一覧を取れないので飛ばす"
    return 0
  fi
  if ! grep -qxF agent-pr "$tmp/labels.txt"; then
    ghb label create agent-pr --repo "$repo" --color 5319e7 --description "夜間ランナーが作った PR" >/dev/null \
      || { log "$repo: agent-pr のラベルを作れないので飛ばす"; return 0; }
  fi

  fetch_prs() {
    ghb pr list --repo "$repo" --label agent-pr --state open --limit 100 \
      --json number,files,closingIssuesReferences > "$tmp/prs.json"
  }
  if ! fetch_prs; then
    log "$repo: agent-pr の PR を取れないので飛ばす"
    return 0
  fi
  # 残った agent-wip: 前の晩が途中で終わったか、外し損ねた issue。閉じる先の agent-pr の open PR が無ければ
  # agent-failed に付け替える (ロックを持っているので、実行中の issue ではない)
  if ! ghb issue list --repo "$repo" --label agent-wip --state open --limit 100 --json number --jq '.[].number' \
    > "$tmp/wip.txt"; then
    log "$repo: agent-wip の issue を取れないので飛ばす"
    return 0
  fi
  while IFS= read -r stale; do
    [[ "$stale" =~ ^[0-9]+$ ]] || continue
    rc=0
    has_closing_pr "$stale" || rc=$?
    # 読めないときは付け替えない
    [[ "$rc" == 1 ]] || continue
    log "$repo#$stale: agent-wip のまま閉じる先の PR が無いので agent-failed に付け替える"
    release_failed "$repo" "$stale" "前の夜間ランナーが途中で終わり、agent-wip が残っていた (閉じる先の PR は無い)"
  done < "$tmp/wip.txt"

  done_list=""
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
    count="$(jq 'length' "$tmp/prs.json")" || count=""
    if [[ ! "$count" =~ ^[0-9]+$ ]]; then
      log "$repo: agent-pr の PR の一覧を読めないので今夜は終える"
      return 0
    fi
    if [[ "$count" -ge "$CONF_MAX_OPEN_AGENT_PRS" ]]; then
      log "$repo: agent-pr の open PR が ${count} 件 (上限 ${CONF_MAX_OPEN_AGENT_PRS}) なので今夜は終える"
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
    # agent-wip を付けてから agent-ready を外す。1 回の edit で片方だけ通ると両方無い (人間が実装する) 状態になり、
    # 後始末にも選定にも出なくなる。この順なら途中で失敗しても両方付いた側に倒れ、次の晩の後始末で拾われる
    if ! ghb issue edit "$n" --repo "$repo" --add-label agent-wip >/dev/null; then
      log "$repo#$n: agent-wip を付けられないので今夜は終える"
      return 0
    fi
    if ! ghb issue edit "$n" --repo "$repo" --remove-label agent-ready >/dev/null; then
      log "$repo#$n: agent-ready を外せないので今夜は終える"
      ghb issue edit "$n" --repo "$repo" --remove-label agent-wip >/dev/null \
        || log "$repo#$n: agent-wip も外せなかった (次の晩に agent-failed へ付け替わる)"
      return 0
    fi
    log "$repo#$n: 着手する"
    rc=0
    # 空の値は night-run.sh の既定になる。stdin は repos の一覧なので渡さない
    NIGHT_MAX_TURNS="$CONF_MAX_TURNS" NIGHT_ISSUE_TIMEOUT_MIN="$CONF_ISSUE_TIMEOUT_MIN" \
      bash "$NIGHT_RUN" "$repo" "$n" < /dev/null >> "$LOG" 2>&1 || rc=$?
    case "$rc" in
      0 | 2)
        # 0 は PR ができた、2 は night-run.sh が agent-failed を付けた
        ghb issue edit "$n" --repo "$repo" --remove-label agent-wip >/dev/null \
          || log "$repo#$n: agent-wip を外せなかった"
        log "$repo#$n: night-run.sh exit $rc"
        ;;
      3)
        # 走った後に、コメントか agent-failed の付与が通らなかった。戻すと同じ issue をもう一度走らせるので
        # agent-failed を付ける。GitHub への書き込みが通らない夜なので打ち切る
        log "$repo#$n: night-run.sh exit 3 (走ったが印を付けられなかった)。今夜は打ち切る"
        ghb issue edit "$n" --repo "$repo" --add-label agent-failed --remove-label agent-wip >/dev/null \
          || log "$repo#$n: agent-failed を付けられなかった (agent-wip は次の晩に付け替える)"
        return 2
        ;;
      *)
        # exit 1 は起動前の不備 (依存・Keychain・GitHub への接続) か、signal で止められた回。issue の問題では
        # ないので agent-ready に戻し、同じ不備で次の issue まで落とさないよう夜を打ち切る
        # PR を作った後に止められた回は、戻すと同じ issue をもう一度拾うので agent-wip を外すだけにする
        log "$repo#$n: night-run.sh exit $rc (起動できなかった)。今夜は打ち切る"
        rc=0
        if fetch_prs; then has_closing_pr "$n" || rc=$?; else rc=3; fi
        if [[ "$rc" == 0 ]]; then
          ghb issue edit "$n" --repo "$repo" --remove-label agent-wip >/dev/null \
            || log "$repo#$n: agent-wip を外せなかった"
        elif [[ "$rc" != 1 ]]; then
          log "$repo#$n: PR の有無を確かめられないので agent-wip のまま残す (次の晩に付け替える)"
        elif ghb issue edit "$n" --repo "$repo" --add-label agent-ready >/dev/null \
          && ghb issue edit "$n" --repo "$repo" --remove-label agent-wip >/dev/null; then
          log "$repo#$n: agent-ready に戻した"
        else
          log "$repo#$n: agent-ready に戻せなかった (agent-wip は次の晩に付け替える)"
        fi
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
