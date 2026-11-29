#!/usr/bin/env bash
#
# 夜間ランナー: issue 1 件を srt の中の claude -p (非対話の /dev) で動かす (#559)
#
#   night-run.sh <owner/repo> <issue>
#   night-run.sh --print-srt-settings <owner/repo> <issue>
#
# 流れ: Keychain から資格情報を読む → 実行ディレクトリに CONDITIONS.md と srt の設定を書く →
# srt の中で GitHub から clone して claude -p を 1 回起動する (scripts/lib/night-run-inner.sh) →
# 結果を gh で判定し、PR が無ければ agent-failed を付ける → 消費量を usage.tsv に足す → clone を消す
#
# - srt の外では clone の中で git を打たない。PR の特定は gh --repo で行う
#   (理由は docs/night-runner-isolation.md の「作業場所」)
# - 実行ディレクトリ: 実行中は ~/.local/state/night-run/work/<owner>__<repo>-<issue>-<UTC 時刻>/ で、
#   終了時に runs/ の同じ名前へ移す。CONDITIONS.md / srt-settings.json / stream.jsonl / stderr.log / git/ /
#   transcript/ (この実行の transcript の写し) が残る。srt の中から書けた clone/ / tmp/ / config/
#   (CLAUDE_CONFIG_DIR) は、移した後に消す
# - 上限: NIGHT_MAX_TURNS (既定 200) と NIGHT_ISSUE_TIMEOUT_MIN (既定 120)。時間を超えたら
#   srt のプロセスグループに TERM、猶予の後に KILL を送る
# - --print-srt-settings: 実行ディレクトリと srt の設定だけを作り、設定のパスを出して終える
#   (docs の「実機の確認手順」で同じ設定を使うため)
#
# exit: 0 = PR ができた / 2 = issue に agent-failed が付いた (/dev 自身か、このスクリプト) /
#       1 = 起動できなかった、または判定か印付けができなかった (stderr を見る)
#
# 依存: bash 3.2+ / jq / gh / security (macOS) / claude-night/ に pnpm install した srt

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
DOTFILES_DIR="$(cd "$SCRIPT_DIR/.." && pwd -P)"
INNER="$SCRIPT_DIR/lib/night-run-inner.sh"
TEMPLATE="$DOTFILES_DIR/claude-night/srt-settings.template.json"
NIGHT_DIR="$HOME/.claude-night"
NIGHT_LINKS=(settings.json CLAUDE.md hooks skills rules agents)
STATE_DIR="$HOME/.local/state/night-run"
SRT_BIN="${NIGHT_SRT_BIN:-$DOTFILES_DIR/claude-night/node_modules/.bin/srt}"
KC_CLAUDE="night-run.claude-oauth-token"
KC_GH="night-run.gh-token"
MAX_TURNS="${NIGHT_MAX_TURNS:-200}"
TIMEOUT_MIN="${NIGHT_ISSUE_TIMEOUT_MIN:-120}"
# NIGHT_RUN_TIMEOUT_SEC / NIGHT_RUN_KILL_GRACE_SEC はテストが秒単位で止めるためのもの
TIMEOUT_SEC="${NIGHT_RUN_TIMEOUT_SEC:-}"
KILL_GRACE_SEC="${NIGHT_RUN_KILL_GRACE_SEC:-30}"

die() {
  printf 'night-run: %s\n' "$*" >&2
  exit 1
}

# Why not 素の [[ =~ ]]: 範囲 [A-Za-z] は UTF-8 ロケールで ASCII 以外の文字にも当たりうる
valid_args() {
  local LC_ALL=C
  # repo 名は . 始まり (.github) を許すので、. と .. だけを別に弾く (URL とパスの両方に入るため)
  [[ "$1" =~ ^[A-Za-z0-9-]+/[A-Za-z0-9_.-]+$ && "${1#*/}" != "." && "${1#*/}" != ".." && "$2" =~ ^[0-9]+$ ]]
}

# Why not readlink -f: GNU 拡張 (REVIEW.md)。symlink を 1 段ずつ辿る
resolve_link() {
  local p="$1" t hops=0
  while [[ -L "$p" ]]; do
    hops=$((hops + 1))
    [[ "$hops" -le 40 ]] || die "symlink が循環している: $1"
    t="$(readlink "$p")"
    case "$t" in
      /*) p="$t" ;;
      *) p="$(dirname "$p")/$t" ;;
    esac
  done
  printf '%s\n' "$p"
}

print_only=0
if [[ "${1:-}" == "--print-srt-settings" ]]; then
  print_only=1
  shift
fi
[[ $# -eq 2 ]] || die "usage: night-run.sh [--print-srt-settings] <owner/repo> <issue>"
repo="$1"
issue="$2"
valid_args "$repo" "$issue" || die "owner/name と issue 番号の形で渡す: $repo $issue"
# Why not 検査の前に $((TIMEOUT_MIN * 60)): 算術式は a[$(cmd)] の形の値でコマンドを実行する
[[ "$MAX_TURNS" =~ ^[0-9]+$ && "$TIMEOUT_MIN" =~ ^[0-9]+$ && "$KILL_GRACE_SEC" =~ ^[0-9]+$ ]] \
  || die "NIGHT_MAX_TURNS / NIGHT_ISSUE_TIMEOUT_MIN は整数で渡す"
TIMEOUT_SEC="${TIMEOUT_SEC:-$((10#$TIMEOUT_MIN * 60))}"
[[ "$TIMEOUT_SEC" =~ ^[0-9]+$ ]] || die "NIGHT_RUN_TIMEOUT_SEC は整数で渡す"
command -v jq >/dev/null || die "jq が無い"

run_id="${repo/\//__}-${issue}-$(date -u +%Y%m%dT%H%M%SZ)"
run="$STATE_DIR/work/$run_id"
final="$STATE_DIR/runs/$run_id"
mkdir -p "$STATE_DIR/work" "$STATE_DIR/runs"
chmod 700 "$STATE_DIR"
mkdir "$run"
work="$run"
mkdir -p "$run/tmp" "$run/git" "$run/config" "$run/cwd"

# denyWrite は config/ に張る symlink (NIGHT_LINKS) から作る。張り替えられると、その実行の設定や hook が差し替わる
jq --arg run "$run" --arg dotfiles "$DOTFILES_DIR" --arg uid "$(id -u)" --arg links "${NIGHT_LINKS[*]}" \
  'walk(if type == "string" then gsub("\\{RUN\\}"; $run) | gsub("\\{DOTFILES\\}"; $dotfiles) | gsub("\\{UID\\}"; $uid) else . end)
   | .filesystem.denyWrite += ($links | split(" ") | map("\($run)/config/\(.)"))' \
  "$TEMPLATE" > "$run/srt-settings.json" || die "srt の設定を作れない: $TEMPLATE"

if [[ "$print_only" == 1 ]]; then
  mkdir "$run/clone"
  printf '%s\n' "$run/srt-settings.json"
  exit 0
fi

[[ -x "$SRT_BIN" ]] || die "srt が無い: $SRT_BIN (claude-night/ で pnpm install --frozen-lockfile)"
[[ -e "$NIGHT_DIR/settings.json" ]] || die "$NIGHT_DIR/settings.json が無い (make link)"
claude_bin="${NIGHT_CLAUDE_BIN:-$(command -v claude || true)}"
[[ -n "$claude_bin" ]] || die "claude が PATH に無い"
# Why not PATH 上のパスのまま: ~/.local/bin の symlink は denyRead の ~ の下にあり、srt の中から辿れない
claude_bin="$(resolve_link "$claude_bin")"

claude_token="$(security find-generic-password -s "$KC_CLAUDE" -w)" \
  || die "Keychain に $KC_CLAUDE が無い"
gh_token="$(security find-generic-password -s "$KC_GH" -w)" \
  || die "Keychain に $KC_GH が無い"

# srt と外の gh は、何も書かれない空の cwd/ で動かす。
# Why not clone の祖先や tmp/: srt は cwd の配下の **/.git/config と **/.git/hooks/** を必ず書き込み禁止にする
# (srt 0.0.83 の macGetMandatoryDenyEntries) ので、clone もテストの git init も完走しない。
# また agent が書ける場所を srt の外のランナーの cwd にしない
cd "$run/cwd"

identity="$(GH_TOKEN="$gh_token" gh api user --jq '"\(.login)\t\(.id)+\(.login)@users.noreply.github.com"')" \
  || die "GH_TOKEN で gh api user が通らない"
IFS=$'\t' read -r gh_login gh_email <<EOF
$identity
EOF

# 着手前の PR の head を控え、終了後に新しい PR か head が動いた PR だけをこの実行の成果とみなす
prs_closing() {
  GH_TOKEN="$gh_token" gh pr list --repo "$repo" --state open --limit 100 --json url,headRefOid,closingIssuesReferences
}
prs_before="$(prs_closing)" || die "gh pr list が失敗した"

# git は srt の中で ~/.gitconfig と ~/.config/git/{attributes,ignore} を読めず警告を出す。global の設定を
# この実行ディレクトリへ向け、attributes と ignore の既定 (XDG の下) を無いファイルへ差し替える。
# 空の helper で credential.helper の継承を切る
cat > "$run/git/config" <<EOF
[user]
	name = $gh_login
	email = $gh_email
[core]
	attributesFile = $run/git/attributes
	excludesFile = $run/git/ignore
[credential "https://github.com"]
	helper =
	helper = !gh auth git-credential
EOF

# CLAUDE_CONFIG_DIR は実行ごとに作る。~/.claude-night は srt の中から読むだけにし、ある実行が置いた
# 設定・memory・MCP の定義が次の実行に残らないようにする
for name in "${NIGHT_LINKS[@]}"; do
  ln -s "$NIGHT_DIR/$name" "$run/config/$name"
done

cat > "$run/CONDITIONS.md" <<EOF
# 夜間ランナーの実行条件

- issue: ${repo}#${issue}
- 実行: \`/dev ${issue}\` を非対話で実行する (夜間ランナー、user は応答しない)
- turn の上限: ${MAX_TURNS}
- 時間の上限: ${TIMEOUT_MIN} 分
- run: ${run_id}
EOF

prompt="$run/CONDITIONS.md を読み、/dev ${issue} を非対話で実行する"
started_at="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
start_epoch="$(date +%s)"

# srt の中から書けた clone/ tmp/ config/ には、agent が git の設定や filter を仕込める。残すと、user が後で
# cd したときにプロンプトの git がそれを srt の外で実行する。先に実行ディレクトリを allowWrite に無い runs/ へ
# 移し、transcript の通常ファイルだけを写してから 3 つを消す。
# Why not その場で消すだけ: srt のプロセスグループから setsid などで抜けたプロセスは KILL が届かず、
# 消した後に同じパスを作り直せる。移した後のパスには srt の規則で書けない (推定。docs の「実機の確認手順」)
finalize() {
  [[ "$run" == "$work" ]] || return 0
  if mv "$work" "$final"; then
    run="$final"
  else
    printf 'night-run: 実行ディレクトリを移せなかった。その場で消す: %s\n' "$work" >&2
  fi
  local f rel d
  if [[ -d "$run/config/projects" && ! -L "$run/config/projects" ]]; then
    while IFS= read -r -d '' f; do
      rel="${f#"$run/config/projects/"}"
      mkdir -p "$run/transcript/$(dirname "$rel")" && cp "$f" "$run/transcript/$rel" \
        || printf 'night-run: transcript を写せなかった: %s\n' "$rel" >&2
    done < <(find "$run/config/projects" -type f -name '*.jsonl' -print0)
  fi
  for d in clone tmp config; do
    [[ -e "$run/$d" || -L "$run/$d" ]] || continue
    [[ -L "$run/$d" ]] || chmod -R u+rwx "$run/$d" 2>/dev/null || true
    rm -rf "${run:?}/$d" || printf 'night-run: %s を消せなかった: %s\n' "$d" "$run/$d" >&2
  done
}
trap finalize EXIT

# Why not 前景で実行して timeout(1) で止める: macOS に timeout が無く、claude の子プロセスまで止めたい。
# set -m で srt を独立したプロセスグループに入れ、グループごとシグナルを送る。
# set -m の背景ジョブは stdin を /dev/null に付け替えないので、明示する (claude -p が stdin を読む)
set -m
(
  unset ANTHROPIC_API_KEY SSH_AUTH_SOCK
  export CLAUDE_CONFIG_DIR="$run/config"
  export CLAUDE_CODE_TMPDIR="$run/tmp"
  export TMPDIR="$run/tmp"
  export CLAUDE_CODE_OAUTH_TOKEN="$claude_token"
  export GH_TOKEN="$gh_token"
  export GH_CONFIG_DIR="$run/tmp/gh"
  export GIT_CONFIG_GLOBAL="$run/git/config"
  export GIT_TERMINAL_PROMPT=0
  export NR_REPO="$repo" NR_CLONE="$run/clone" NR_CLAUDE_BIN="$claude_bin" NR_MAX_TURNS="$MAX_TURNS" NR_PROMPT="$prompt"
  exec "$SRT_BIN" --settings "$run/srt-settings.json" -- bash "$INNER"
) < /dev/null > "$run/stream.jsonl" 2> "$run/stderr.log" &
srt_pid=$!
(
  sleep "$TIMEOUT_SEC"
  : > "$run/timed-out"
  kill -TERM -- "-$srt_pid" 2>/dev/null || exit 0
  sleep "$KILL_GRACE_SEC"
  kill -KILL -- "-$srt_pid" 2>/dev/null || true
) &
watch_pid=$!
on_signal() {
  set +e
  kill -TERM -- "-$srt_pid" 2>/dev/null
  sleep "$KILL_GRACE_SEC"
  kill -KILL -- "-$srt_pid" 2>/dev/null
  kill -- "-$watch_pid" 2>/dev/null
  exit 1
}
trap on_signal INT TERM
rc=0
wait "$srt_pid" || rc=$?
kill -- "-$watch_pid" 2>/dev/null || true
wait "$watch_pid" 2>/dev/null || true
# srt が先に終わっても、グループに残ったプロセスが clone に書き続けないようにする
kill -KILL -- "-$srt_pid" 2>/dev/null || true
trap - INT TERM
set +m
finalize
duration_sec=$(( $(date +%s) - start_epoch ))

# 途中で止めた最終行は JSON として壊れていることがあるので、行ごとに fromjson? で読む。
# 最後の result に、rate_limit_event の種類ごとの最後の使用率を .rate_limits として足した 1 行にする
result="$(jq -Rcn '[inputs | fromjson? | objects | select(.type == "result" or .type == "rate_limit_event")]
  | (map(select(.type == "result")) | last // {})
    + {rate_limits: (map(select(.type == "rate_limit_event") | .rate_limit_info | objects) | group_by(.rateLimitType)
      | map(last | "\(.rateLimitType // "?")=\(.utilization // "?")") | join(","))}' "$run/stream.jsonl")" \
  || result='{"rate_limits": ""}'
subtype="$(jq -r '.subtype // "none" | tostring' <<<"$result")"

status=0
pr_url=""
if prs_after="$(prs_closing)"; then
  pr_url="$(jq -r --argjson n "$issue" --argjson before "$prs_before" \
    'def pick: [.[] | select(any(.closingIssuesReferences[]?; .number == $n)) | {url, headRefOid}];
     pick - ($before | pick) | .[0].url // empty' <<<"$prs_after")" \
    || { printf 'night-run: gh pr list の出力を読めなかった\n' >&2; pr_url=""; status=1; }
else
  printf 'night-run: gh pr list が失敗した\n' >&2
  status=1
fi

reason=""
outcome="unknown"
if [[ -e "$run/timed-out" ]]; then
  reason="時間の上限 (${TIMEOUT_MIN} 分) を超えたので止めた"
elif [[ "$subtype" == "error_max_turns" ]]; then
  reason="turn の上限 (${MAX_TURNS}) に達した"
elif [[ -n "$pr_url" ]]; then
  outcome="pr"
elif [[ "$status" == 0 ]]; then
  # /dev の止め方はコメントと agent-failed の組なので、この実行中に PAT の user が書いたコメントがあり、
  # 印が付いていれば /dev が止めたとみなす (前の実行の印だけが残った issue と区別する)
  if issue_json="$(GH_TOKEN="$gh_token" gh issue view "$issue" --repo "$repo" --json labels,comments)" \
    && marked="$(jq -r --arg since "$started_at" --arg me "$gh_login" \
      '(any(.labels[]; .name == "agent-failed")) and (any(.comments[]; .createdAt >= $since and .author.login == $me))' <<<"$issue_json")"; then
    if [[ "$marked" == "true" ]]; then
      outcome="dev-stopped"
    else
      reason="PR が無く、/dev も止めた印 (agent-failed とコメント) を残さずに終わった (終了コード ${rc}、result の subtype ${subtype})"
    fi
  else
    printf 'night-run: gh issue view が失敗したか、出力を読めなかった\n' >&2
    status=1
  fi
fi

if [[ -n "$reason" ]]; then
  outcome="runner-failed"
  {
    printf '夜間ランナーがこの issue を止めました。\n\n- 理由: %s\n' "$reason"
    [[ -z "$pr_url" ]] || printf -- '- この実行が作った・更新した PR: %s\n' "$pr_url"
    printf -- '- run: `%s`\n' "$run_id"
  } > "$run/failure-comment.md"
  GH_TOKEN="$gh_token" gh issue comment "$issue" --repo "$repo" --body-file "$run/failure-comment.md" >/dev/null \
    || { printf 'night-run: issue へのコメントに失敗した\n' >&2; status=1; }
  GH_TOKEN="$gh_token" gh issue edit "$issue" --repo "$repo" --add-label agent-failed >/dev/null \
    || { printf 'night-run: agent-failed の付与に失敗した\n' >&2; status=1; }
fi

usage="$STATE_DIR/usage.tsv"
if [[ ! -e "$usage" ]]; then
  printf 'started_at\trepo\tissue\toutcome\texit_code\tsubtype\tnum_turns\tduration_ms\ttotal_cost_usd\twall_sec\trate_limits\tpr_url\trun_id\n' > "$usage"
fi
jq -r --arg started "$started_at" --arg repo "$repo" --arg issue "$issue" --arg outcome "$outcome" \
  --arg rc "$rc" --arg subtype "$subtype" --arg wall "$duration_sec" --arg pr "$pr_url" --arg run "$run_id" \
  '[$started, $repo, $issue, $outcome, $rc, $subtype, (.num_turns // ""), (.duration_ms // ""), (.total_cost_usd // ""), $wall, .rate_limits, $pr, $run] | map(tostring) | @tsv' \
  <<<"$result" >> "$usage"

printf 'night-run: %s#%s → %s%s (run: %s)\n' "$repo" "$issue" "$outcome" "${pr_url:+ $pr_url}" "$run_id"
[[ "$status" == 0 ]] || exit 1
[[ "$outcome" == "pr" ]] || exit 2
