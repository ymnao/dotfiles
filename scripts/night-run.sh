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
# - 実行ディレクトリ: ~/.local/state/night-run/runs/<owner>__<repo>-<issue>-<UTC 時刻>/
#   (CONDITIONS.md / srt-settings.json / stream.jsonl / stderr.log / tmp/。clone/ は終了時に消す)
# - 上限: NIGHT_MAX_TURNS (既定 200) と NIGHT_ISSUE_TIMEOUT_MIN (既定 120)。時間を超えたら
#   srt のプロセスグループに TERM、猶予の後に KILL を送る
# - --print-srt-settings: 実行ディレクトリと srt の設定だけを作り、設定のパスを出して終える
#   (docs の「実機の確認手順」で同じ設定を使うため)
#
# exit: 0 = PR ができた / 2 = issue に agent-failed が付いた (/dev 自身か、このスクリプト) /
#       1 = 判定か印付けができなかった (stderr を見る)
#
# 依存: bash 3.2+ / jq / gh / security (macOS) / claude-night/ に pnpm install した srt

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
DOTFILES_DIR="$(cd "$SCRIPT_DIR/.." && pwd -P)"
INNER="$SCRIPT_DIR/lib/night-run-inner.sh"
TEMPLATE="$DOTFILES_DIR/claude-night/srt-settings.template.json"
NIGHT_DIR="$HOME/.claude-night"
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

print_only=0
if [[ "${1:-}" == "--print-srt-settings" ]]; then
  print_only=1
  shift
fi
[[ $# -eq 2 ]] || die "usage: night-run.sh [--print-srt-settings] <owner/repo> <issue>"
repo="$1"
issue="$2"
# repo 名は . 始まり (.github) を許すので、. と .. だけを別に弾く (URL とパスの両方に入るため)
[[ "$repo" =~ ^[A-Za-z0-9-]+/[A-Za-z0-9_.-]+$ && "${repo#*/}" != "." && "${repo#*/}" != ".." ]] \
  || die "repo は owner/name の形で渡す: $repo"
[[ "$issue" =~ ^[0-9]+$ ]] || die "issue 番号が数字でない: $issue"
# Why not 検査の前に $((TIMEOUT_MIN * 60)): 算術式は a[$(cmd)] の形の値でコマンドを実行する
[[ "$MAX_TURNS" =~ ^[0-9]+$ && "$TIMEOUT_MIN" =~ ^[0-9]+$ && "$KILL_GRACE_SEC" =~ ^[0-9]+$ ]] \
  || die "NIGHT_MAX_TURNS / NIGHT_ISSUE_TIMEOUT_MIN は整数で渡す"
TIMEOUT_SEC="${TIMEOUT_SEC:-$((10#$TIMEOUT_MIN * 60))}"
[[ "$TIMEOUT_SEC" =~ ^[0-9]+$ ]] || die "NIGHT_RUN_TIMEOUT_SEC は整数で渡す"
command -v jq >/dev/null || die "jq が無い"

run_id="${repo/\//__}-${issue}-$(date -u +%Y%m%dT%H%M%SZ)"
run="$STATE_DIR/runs/$run_id"
mkdir -p "$STATE_DIR/runs"
chmod 700 "$STATE_DIR"
mkdir "$run"
mkdir -p "$run/tmp" "$run/git"

jq --arg run "$run" --arg dotfiles "$DOTFILES_DIR" \
  'walk(if type == "string" then gsub("\\{RUN\\}"; $run) | gsub("\\{DOTFILES\\}"; $dotfiles) else . end)' \
  "$TEMPLATE" > "$run/srt-settings.json"

if [[ "$print_only" == 1 ]]; then
  mkdir "$run/clone"
  printf '%s\n' "$run/srt-settings.json"
  exit 0
fi

[[ -x "$SRT_BIN" ]] || die "srt が無い: $SRT_BIN (claude-night/ で pnpm install --frozen-lockfile)"
claude_bin="${NIGHT_CLAUDE_BIN:-$(command -v claude || true)}"
[[ -n "$claude_bin" ]] || die "claude が PATH に無い"
# Why not PATH 上のパスのまま: ~/.local/bin の symlink は denyRead の ~ の下にあり、srt の中から辿れない
claude_bin="$(readlink -f "$claude_bin")"

claude_token="$(security find-generic-password -s "$KC_CLAUDE" -w)" \
  || die "Keychain に $KC_CLAUDE が無い"
gh_token="$(security find-generic-password -s "$KC_GH" -w)" \
  || die "Keychain に $KC_GH が無い"

cd "$run"

identity="$(GH_TOKEN="$gh_token" gh api user --jq '"\(.login)\t\(.id)+\(.login)@users.noreply.github.com"')" \
  || die "GH_TOKEN で gh api user が通らない"
IFS=$'\t' read -r gh_login gh_email <<EOF
$identity
EOF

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

cleanup() {
  if [[ -d "$run/clone" ]]; then
    chmod -R u+rwx "$run/clone" 2>/dev/null || true
    rm -rf "$run/clone"
  fi
}
trap cleanup EXIT

# Why not 前景で実行して timeout(1) で止める: macOS に timeout が無く、claude の子プロセスまで止めたい。
# set -m で srt を独立したプロセスグループに入れ、グループごとシグナルを送る
set -m
(
  unset ANTHROPIC_API_KEY SSH_AUTH_SOCK
  export CLAUDE_CONFIG_DIR="$NIGHT_DIR"
  export CLAUDE_CODE_TMPDIR="$run/tmp"
  export TMPDIR="$run/tmp"
  export CLAUDE_CODE_OAUTH_TOKEN="$claude_token"
  export GH_TOKEN="$gh_token"
  export GH_CONFIG_DIR="$run/tmp/gh"
  export GIT_CONFIG_GLOBAL="$run/git/config"
  export NR_REPO="$repo" NR_CLONE="$run/clone" NR_CLAUDE_BIN="$claude_bin" NR_MAX_TURNS="$MAX_TURNS" NR_PROMPT="$prompt"
  exec "$SRT_BIN" --settings "$run/srt-settings.json" -- bash "$INNER"
) > "$run/stream.jsonl" 2> "$run/stderr.log" &
srt_pid=$!
(
  sleep "$TIMEOUT_SEC"
  : > "$run/timed-out"
  kill -TERM -- "-$srt_pid" 2>/dev/null || exit 0
  sleep "$KILL_GRACE_SEC"
  kill -KILL -- "-$srt_pid" 2>/dev/null || true
) &
watch_pid=$!
trap 'kill -TERM -- "-$srt_pid" 2>/dev/null; exit 1' INT TERM
rc=0
wait "$srt_pid" || rc=$?
kill -- "-$watch_pid" 2>/dev/null || true
wait "$watch_pid" 2>/dev/null || true
trap - INT TERM
set +m
duration_sec=$(( $(date +%s) - start_epoch ))

# 途中で止めた最終行は JSON として壊れていることがあるので、行ごとに fromjson? で読む。
# 最後の result に、rate_limit_event の種類ごとの最後の使用率を .rate_limits として足した 1 行にする
result="$(jq -Rcn '[inputs | fromjson? | select(.type? == "result" or .type? == "rate_limit_event")]
  | (map(select(.type == "result")) | last // {})
    + {rate_limits: (map(select(.type == "rate_limit_event") | .rate_limit_info // {}) | group_by(.rate_limit_type)
      | map(last | "\(.rate_limit_type // "?")=\(.utilization // "?")") | join(","))}' "$run/stream.jsonl")"
subtype="$(jq -r '.subtype // "none"' <<<"$result")"

reason=""
if [[ -e "$run/timed-out" ]]; then
  reason="時間の上限 (${TIMEOUT_MIN} 分) を超えたので止めた"
elif [[ "$subtype" == "error_max_turns" ]]; then
  reason="turn の上限 (${MAX_TURNS}) に達した"
fi

outcome=""
pr_url=""
if [[ -z "$reason" ]]; then
  # この実行の後に更新された open PR のうち、この issue を閉じるものを PR とみなす
  # (/dev が既存の PR へ push して終えた場合も updatedAt で拾う)
  pr_url="$(GH_TOKEN="$gh_token" gh pr list --repo "$repo" --state open --limit 100 \
    --json url,updatedAt,closingIssuesReferences \
    --jq "[.[] | select(.updatedAt >= \"$started_at\") | select(any(.closingIssuesReferences[]; .number == $issue)) | .url] | first // empty")" \
    || die "gh pr list が失敗した (run: $run_id)"
  if [[ -n "$pr_url" ]]; then
    outcome="pr"
  else
    marked="$(GH_TOKEN="$gh_token" gh issue view "$issue" --repo "$repo" --json labels \
      --jq '[.labels[].name] | index("agent-failed") != null')" \
      || die "gh issue view が失敗した (run: $run_id)"
    if [[ "$marked" == "true" ]]; then
      outcome="dev-stopped"
    else
      reason="PR が無く、/dev も止めた印 (agent-failed) を付けずに終わった (終了コード ${rc}、result の subtype ${subtype})"
    fi
  fi
fi

status=0
if [[ -n "$reason" ]]; then
  outcome="runner-failed"
  cat > "$run/failure-comment.md" <<EOF
夜間ランナーがこの issue を止めました。

- 理由: ${reason}
- run: \`${run_id}\`
EOF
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
