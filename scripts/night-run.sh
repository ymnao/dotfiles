#!/usr/bin/env bash
#
# 夜間ランナー: issue 1 件を srt の中の claude -p (非対話の /dev) で動かす (#559)
#
#   night-run.sh <owner/repo> <issue>
#   night-run.sh --print-srt-settings <owner/repo> <issue>
#
# 流れ: Keychain から資格情報を読み、読み取り専用の GitHub App の token をこの repo だけに発行する →
# issue を取って実行ディレクトリに書く → 外で default branch を取って検査し、bundle にする →
# Claude の認証の中継を起動する → srt の中でその bundle から clone して claude -p を 1 回起動する
# (scripts/lib/night-run-inner.sh) →
# 中が書いた結果 (commit の bundle と PR の題と本文、または止めた理由) を秘密と照合してから、PR の候補か
# issue へのコメントの材料として pending に登録する → 消費量を usage.tsv に足す
#
# - GitHub には書き込まない (書き込める資格情報を持たない)。push・PR の作成・issue へのコメントとラベルは、
#   朝に user が scripts/night-publish.sh で pending から行う (#567)
# - srt の中には秘密を渡さない。claude には偽の token だけを渡し、中継 (scripts/lib/night-run-relay.mjs) が
#   ヘッダーだけを本物に差し替える。GitHub の token も渡さず、srt の通信先にも GitHub を入れない
#   (理由は docs/night-runner-isolation.md の「資格情報」)
# - srt の外では clone の中で git を打たない。GitHub からの取得も中の bundle の取り込みも、ここで作った bare repo で行う
# - submodule と LFS を使う repo は扱わない (中から取りに行けない)。srt を起動せずに止めた理由を登録する
# - 実行ディレクトリ: 実行中は ~/.local/state/night-run/work/<owner>__<repo>-<issue>-<UTC 時刻>/ で、
#   終了時に runs/ の同じ名前へ移す。runner.pid / CONDITIONS.md / issue/ / srt-settings.json / stream.jsonl / stderr.log /
#   relay.log / relay-port / git/ / cwd/ / transcript/ (この実行の transcript の写し) / result/ (中が書いた結果の写し) /
#   publish.git (srt の後で作る) / base.bundle (中に渡した default branch) / pre/ (srt の前に止めた回だけ。default branch の検査) /
#   scan/ (照合したもの) / pr-body.md / secretlint.log /
#   failure-comment.md か dev-comment.md が残る。
#   PR の候補は、朝に night-publish.sh が publish.git・scan/title.txt・pr-body.md を読んで公開する。srt の中から書けた clone/ / tmp/ / config/ / out/ は、移した後に消す
#   (消せないものが残ったら、最後に実行ディレクトリを chmod 000 にする)
# - 上限: NIGHT_MAX_TURNS (既定 200) と NIGHT_ISSUE_TIMEOUT_MIN (既定 120)。時間を超えたら
#   srt のプロセスグループに TERM、猶予の後に KILL を送る。上限で止めた回は何も公開しない
# - 週間枠 (#561): 着手の前に中継の probe で週間の使用率を読み、使用率と 1 件の見込みの消費の和が上限
#   (scripts/lib/night-budget.sh) に届けば何もせずに exit 4、読めなければ何もせずに exit 1。実行中も中継が書く最新の使用率を
#   見張り、上限に届いたら srt を止めて exit 4 (srt が先に自分で終わっていれば、その結果を採る)。どちらも pending に登録しない (issue の問題ではないので、
#   agent-failed を付けずに次の夜にまた拾う)。割合の設定は ~/.config/night-run/budget (書式は night-run/budget.example)
# - --print-srt-settings: 実行ディレクトリと srt の設定だけを作り、設定のパスを出して終える
#   (docs の「実機の確認手順」で同じ設定を使うため。中継は起動しないので、通信先は無い)
#
# exit: 0 = PR の候補を pending に登録した / 2 = 止めた理由を pending に登録した / 1 = 起動できなかった (stderr を見る) /
#       3 = 走ったが、pending に登録できなかった / 4 = 週間枠の上限で、着手しなかったか途中で止めた (何も登録しない)
#
# 依存: bash 3.2+ / jq / gh / git / node / security (macOS) / claude-night/ に pnpm install した srt /
#       dotfiles に pnpm install した secretlint

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
DOTFILES_DIR="$(cd "$SCRIPT_DIR/.." && pwd -P)"
INNER="$SCRIPT_DIR/lib/night-run-inner.sh"
RELAY="$SCRIPT_DIR/lib/night-run-relay.mjs"
TEMPLATE="$DOTFILES_DIR/claude-night/srt-settings.template.json"
NIGHT_DIR="$HOME/.claude-night"
NIGHT_LINKS=(settings.json CLAUDE.md hooks skills rules agents)
STATE_DIR="$HOME/.local/state/night-run"
SRT_BIN="${NIGHT_SRT_BIN:-$DOTFILES_DIR/claude-night/node_modules/.bin/srt}"
SECRETLINT_BIN="${NIGHT_SECRETLINT_BIN:-$DOTFILES_DIR/node_modules/.bin/secretlint}"
# NIGHT_GITHUB_URL はテストが手元の bare repo を GitHub の代わりにするためのもの
GITHUB_URL="${NIGHT_GITHUB_URL:-https://github.com}"
KC_CLAUDE="night-run.claude-oauth-token"
MAX_TURNS="${NIGHT_MAX_TURNS:-200}"
TIMEOUT_MIN="${NIGHT_ISSUE_TIMEOUT_MIN:-120}"
# NIGHT_RUN_TIMEOUT_SEC / NIGHT_RUN_KILL_GRACE_SEC はテストが秒単位で止めるためのもの
TIMEOUT_SEC="${NIGHT_RUN_TIMEOUT_SEC:-}"
KILL_GRACE_SEC="${NIGHT_RUN_KILL_GRACE_SEC:-30}"
BUDGET_FILE="${NIGHT_BUDGET_FILE:-$HOME/.config/night-run/budget}"
# 実行中に週間枠を見る間隔 (秒)。NIGHT_RUN_BUDGET_POLL_SEC はテストが短くするためのもの
BUDGET_POLL_SEC="${NIGHT_RUN_BUDGET_POLL_SEC:-30}"

die() {
  printf 'night-run: %s\n' "$*" >&2
  exit 1
}

# shellcheck source=scripts/lib/night-common.sh
. "$SCRIPT_DIR/lib/night-common.sh"
# shellcheck source=scripts/lib/night-budget.sh
. "$SCRIPT_DIR/lib/night-budget.sh"

valid_args() {
  local LC_ALL=C
  nc_valid_repo "$1" && [[ "$2" =~ ^[0-9]+$ ]]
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

# srt に読ませない user の一時ディレクトリとキャッシュ (/var/folders/<..>/<..>/ の T・C・0 の親)。
# macOS 以外では空にして、雛形から項目ごと外す
user_var_dir() {
  local d
  d="$(getconf DARWIN_USER_DIR 2>/dev/null)" || return 0
  d="${d%/}"
  d="${d%/*}"
  [[ -d "$d" ]] && (cd "$d" && pwd -P)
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
[[ "$MAX_TURNS" =~ ^[0-9]+$ && "$TIMEOUT_MIN" =~ ^[0-9]+$ && "$KILL_GRACE_SEC" =~ ^[0-9]+$ \
  && "$BUDGET_POLL_SEC" =~ ^[1-9][0-9]*$ ]] \
  || die "NIGHT_MAX_TURNS / NIGHT_ISSUE_TIMEOUT_MIN は整数で、NIGHT_RUN_BUDGET_POLL_SEC は 1 以上の整数で渡す"
TIMEOUT_SEC="${TIMEOUT_SEC:-$((10#$TIMEOUT_MIN * 60))}"
[[ "$TIMEOUT_SEC" =~ ^[0-9]+$ ]] || die "NIGHT_RUN_TIMEOUT_SEC は整数で渡す"
command -v jq >/dev/null || die "jq が無い"
budget="$(nb_parse_budget "$BUDGET_FILE")" || die "週間枠の設定を読めない: $BUDGET_FILE"
reserve_pct="${budget% *}"
margin_pct="${budget#* }"

stamp="$(date -u +%Y%m%dT%H%M%SZ)"
run_id="${repo/\//__}-${issue}-${stamp}"
run="$STATE_DIR/work/$run_id"
final="$STATE_DIR/runs/$run_id"
mkdir -p "$STATE_DIR/work" "$STATE_DIR/runs"
chmod 700 "$STATE_DIR"
# 同じ秒に同じ issue を走らせると、前の回の runs/<id> の中へ入れ子で移し、前の結果を読み直すことになる
[[ ! -e "$final" ]] || die "同じ run の id の結果が既にある: $final"
mkdir "$run"
# night-batch.sh の後始末は、この pid が生きている work/ を実行中として残す
printf '%s\n' "$$" > "$run/runner.pid"
work="$run"
mkdir -p "$run/tmp" "$run/git" "$run/config" "$run/cwd" "$run/out" "$run/issue"

# srt の設定を書く。$1 は中継の host:port (空なら通信先から外す)。
# denyWrite は config/ に張る symlink (NIGHT_LINKS) から作る。張り替えられると、その実行の設定や hook が差し替わる
write_srt_settings() {
  jq --arg run "$run" --arg dotfiles "$DOTFILES_DIR" --arg uid "$(id -u)" --arg links "${NIGHT_LINKS[*]}" \
    --arg relay "$1" --arg uvar "$(user_var_dir)" \
    'walk(if type == "string" then gsub("\\{RUN\\}"; $run) | gsub("\\{DOTFILES\\}"; $dotfiles) | gsub("\\{UID\\}"; $uid)
       | gsub("\\{RELAY\\}"; $relay) | gsub("\\{USER_VAR_DIR\\}"; $uvar) else . end)
     | .network.allowedDomains -= [""] | .filesystem.denyRead -= [""]
     | .filesystem.denyWrite += ($links | split(" ") | map("\($run)/config/\(.)"))' \
    "$TEMPLATE" > "$run/srt-settings.json" || die "srt の設定を作れない: $TEMPLATE"
}

if [[ "$print_only" == 1 ]]; then
  write_srt_settings ""
  mkdir "$run/clone"
  printf '%s\n' "$run/srt-settings.json"
  exit 0
fi

[[ -x "$SRT_BIN" ]] || die "srt が無い: $SRT_BIN (claude-night/ で pnpm install --frozen-lockfile)"
[[ -x "$SECRETLINT_BIN" ]] || die "secretlint が無い: $SECRETLINT_BIN (dotfiles で pnpm install)"
[[ -e "$NIGHT_DIR/settings.json" ]] || die "$NIGHT_DIR/settings.json が無い (make link)"
command -v git >/dev/null || die "git が無い"
node_bin="${NIGHT_NODE_BIN:-$(command -v node || true)}"
[[ -n "$node_bin" ]] || die "node が PATH に無い"
claude_bin="${NIGHT_CLAUDE_BIN:-$(command -v claude || true)}"
[[ -n "$claude_bin" ]] || die "claude が PATH に無い"
# Why not PATH 上のパスのまま: ~ の下の symlink は denyRead に当たり、srt の中から辿れない (実体も ~ の下なら allowRead が別に要る)
claude_bin="$(resolve_link "$claude_bin")"

# 秘密はシェル変数にだけ置き、export しない。外の gh には 1 コマンドずつ前置きで渡す
claude_token="$(security find-generic-password -s "$KC_CLAUDE" -w)" \
  || die "Keychain に $KC_CLAUDE が無い"
# Why not 値をそのまま使う: 前後に空白などが混じると、認証は通っても公開前の完全一致の照合だけが外れる
valid_token() {
  local LC_ALL=C
  [[ "$1" =~ ^[A-Za-z0-9_-]+$ ]]
}
valid_token "$claude_token" || die "Keychain の token に英数字と _ と - 以外の文字がある"

# 週間枠: GitHub に触る前に使用率を読む。止めるときは srt の前なので、実行ディレクトリには runner.pid と
# 空のディレクトリしか無い。値は srt の中から読めない場所 (~ の下で allowRead の外) に置く (実行ディレクトリだと、
# 中から hard link で書き換えられる疑いが残る)。実行の後も、その回の最後の使用率の記録として残す
limits="$STATE_DIR/limits/$run_id.json"
mkdir -p "$STATE_DIR/limits"
# budget_stop <exit code> <理由>: 上限に届いたら 4 (想定内。night-batch.sh は夜を終える)、読めなければ 1 (token の
# 失効などの故障。night-batch.sh は起動できなかったとして夜を打ち切り、exit 1 で知らせる)
budget_stop() {
  printf 'night-run: %s。何もせずに止める\n' "$2" >&2
  rm -rf "$run"
  exit "$1"
}
printf '%s\n' "$claude_token" | "$node_bin" "$RELAY" --probe "$limits" \
  || budget_stop 1 "週間枠の使用率を読めない (中継の probe が失敗した)"
budget_rc=0
budget_msg="$(nb_check "$limits" "$(date +%s)" "$reserve_pct" "$margin_pct")" || budget_rc=$?
case "$budget_rc" in
  0) printf 'night-run: 週間枠の%s。着手する\n' "$budget_msg" >&2 ;;
  1) budget_stop 4 "週間枠の${budget_msg}で、1 件の見込み (${margin_pct}%) を足すと上限に届く" ;;
  *) budget_stop 1 "週間枠の使用率を読めない ($limits の形が違う)" ;;
esac
# 読み取り専用。srt の中には渡さず、issue を読むのと公開前の照合にだけ使う
issued="$(nc_issue_token "$repo")" || die "GitHub App の token を発行できない"
# Why not read <<<: here-string は一時ファイルを経由する (nc_issue_token と同じ)
gh_token="${issued%%$'\t'*}"
bot_login="${issued#*$'\t'}"
bot_email="${bot_login#*$'\t'}"
bot_login="${bot_login%%$'\t'*}"
unset issued

# srt と外の gh / git は、何も書かれない空の cwd/ で動かす。
# Why not clone の祖先や tmp/: srt は cwd の配下の **/.git/config と **/.git/hooks/** を必ず書き込み禁止にする
# (srt 0.0.83 の macGetMandatoryDenyEntries) ので、clone もテストの git init も完走しない。
# また agent が書ける場所を srt の外のランナーの cwd にしない
cd "$run/cwd"

default_branch="$(GH_TOKEN="$gh_token" gh repo view "$repo" --json defaultBranchRef --jq .defaultBranchRef.name)" \
  || die "gh repo view が失敗した"
nc_valid_branch "$default_branch" || die "default branch の名前を扱えない: $default_branch"

# issue は外で取り、中へはファイルで渡す。コメントは書き込み権限のある人のものだけを残す
# (public な repo では誰でもコメントでき、それが agent への指示の入口になるため)
GH_TOKEN="$gh_token" gh issue view "$issue" --repo "$repo" \
  --json number,title,body,labels,state,url,comments > "$run/issue/raw.json" \
  || die "gh issue view が失敗した"
jq --argjson priv "$(nc_privileged_json)" '{number, title, body, state, url, labels: [.labels[].name],
     comments: [.comments[] | select(.authorAssociation as $a | $priv | index($a))
       | {author: .author.login, createdAt, body}]}' "$run/issue/raw.json" > "$run/issue/issue.json" \
  || die "issue を読めない"
[[ "$(jq -r .state "$run/issue/issue.json")" == "OPEN" ]] || die "issue が open でない: ${repo}#${issue}"
# この issue を参照している open な issue のうち、同じ repo で書き込み権限のある人が書いたもの (/dev の step 1)
GH_TOKEN="$gh_token" gh api "repos/$repo/issues/$issue/timeline" --paginate > "$run/issue/timeline-raw.json" \
  || die "issue の timeline を取れない"
jq -s --arg repo "$repo" --argjson priv "$(nc_privileged_json)" 'add // [] | [.[] | select(.event == "cross-referenced" and .source.issue.state == "open"
    and .source.issue.pull_request == null and .source.issue.repository.full_name == $repo
    and (.source.issue.author_association as $a | $priv | index($a)))
  | .source.issue | {url: .html_url, title, body}]' "$run/issue/timeline-raw.json" > "$run/issue/cross-refs.json" \
  || die "issue の timeline を読めない"
rm -f "$run/issue/raw.json" "$run/issue/timeline-raw.json"

# git は srt の中で ~/.gitconfig と ~/.config/git/{attributes,ignore} を読めず警告を出す。global の設定を
# この実行ディレクトリへ向け、attributes と ignore の既定 (XDG の下) を無いファイルへ差し替える。
# 中は GitHub に書き込まないので、credential.helper は空にして継承も切る。
# commit の作者は App の bot にして、agent が書いた commit を user のものと見分けられるようにする
cat > "$run/git/config" <<EOF
[user]
	name = $bot_login
	email = $bot_email
[core]
	attributesFile = $run/git/attributes
	excludesFile = $run/git/ignore
[credential]
	helper =
EOF
# 同じ題の commit を止める hook (#586) を中の commit にも通す (#598)。チェックアウトの git/hooks/ を絶対パスで指し、
# srt の allowRead で開ける。Why not ~/.config/git/hooks: ~ の下の symlink は denyRead に当たる。
# Why not clone の git/hooks/: dotfiles 以外の repo に無く、agent が書き換えられる。
# Why not git/config の未配置なら警告して通す分岐: スクリプトはこのランナーと同じチェックアウトにある
git config --file "$run/git/config" hook.same-subject.event commit-msg \
  && git config --file "$run/git/config" hook.same-subject.command \
    "$(printf '%q' "$DOTFILES_DIR/git/hooks/same-subject-commit-msg.sh")" \
  || die "git の設定に hook を書けない"

# CLAUDE_CONFIG_DIR は実行ごとに作る。~/.claude-night は srt の中から読むだけにし、ある実行が置いた
# 設定・memory・MCP の定義が次の実行に残らないようにする
for name in "${NIGHT_LINKS[@]}"; do
  ln -s "$NIGHT_DIR/$name" "$run/config/$name"
done

cat > "$run/CONDITIONS.md" <<EOF
# 夜間ランナーの実行条件

- issue: ${repo}#${issue}
- 実行: \`/dev ${issue}\` を非対話で実行する (夜間ランナー、user は応答しない)
- default branch: ${default_branch}
- issue の内容: ${run}/issue/issue.json (コメントは書き込み権限のある人のものだけ)
- この issue を参照している open な issue: ${run}/issue/cross-refs.json
- 結果の置き場: ${run}/out
- scratchpad: ${run}/tmp (skill の手順の \`<scratchpad>\` はここ。Write できるのは結果の置き場とここだけ)
- turn の上限: ${MAX_TURNS}
- 時間の上限: ${TIMEOUT_MIN} 分
- run: ${run_id}

この環境は GitHub に書き込めない (token を持たない)。push・PR の作成・issue へのコメントとラベルは、
結果の置き場のファイルから、朝に user が確かめてから行う。

Bash の cwd は clone。\`cd\`・\`git -C\` を付けず、パイプや \`;\` \`&&\` でつながずに 1 コマンドずつ打つ。
skill の手順にあるコマンドは、\`~/...\` のパスを含めて書かれた形のまま打つ (展開したパスや、clone・設定の置き場のパスに書き換えない)。
許可の一覧は先頭一致で照合され、外れたものは確認なしで拒否される。\`\$HOME\` などの変数や \`\$(...)\` を含むコマンドは、一覧と同じ文字列でも外れる。
EOF

prompt="$run/CONDITIONS.md を読み、/dev ${issue} を非対話で実行する"

# srt の中から書けた clone/ tmp/ config/ out/ には、agent が git の設定や filter を仕込める。残すと、user が後で
# cd したときにプロンプトの git がそれを srt の外で実行する。先に実行ディレクトリを allowWrite に無い runs/ へ
# 移し、transcript と結果の通常ファイルだけを写してから 4 つを消す。写しに失敗しても消すところまでは進め、
# 結果を写せなかった回は何も公開しない ($copy_failed)。
# Why not その場で消すだけ: srt のプロセスグループから setsid などで抜けたプロセスは KILL が届かず、
# 消した後に同じパスを作り直せる。移した後のパスには srt の規則で書けない (推定。docs の「実機の確認手順」)
relay_pid=""
copy_failed=0
scrubbed=0
duration_sec=0
started_at="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
start_epoch="$(date +%s)"
finalize() {
  [[ -z "$relay_pid" ]] || kill "$relay_pid" 2>/dev/null || true
  [[ "$run" == "$work" ]] || return 0
  duration_sec=$(( $(date +%s) - start_epoch ))
  if mv "$work" "$final"; then
    run="$final"
  else
    # 移せないと、中から書けるままの out/ から写すことになるので、何も公開しない
    copy_failed=1
    printf 'night-run: 実行ディレクトリを移せなかった。その場で消す: %s\n' "$work" >&2
  fi
  local f rel src="$run/config/projects"
  if [[ -d "$src" && ! -L "$src" ]]; then
    while IFS= read -r -d '' f; do
      rel="${f#"$src/"}"
      # Why not dirname "$rel": claude の project のディレクトリ名は - で始まり、オプションと読まれる
      mkdir -p "$run/transcript/$(dirname -- "$rel")" && cp "$f" "$run/transcript/$rel" \
        || printf 'night-run: transcript を写せなかった: %s\n' "$rel" >&2
    done < <(find "$src" -type f -name '*.jsonl' -print0 2>/dev/null)
  fi
  mkdir -p "$run/result" || copy_failed=1
  for f in pr-title.txt pr-body.md dev-failed.md head.bundle; do
    [[ -e "$run/out/$f" || -L "$run/out/$f" ]] || continue
    # Why not -f だけ: symlink と hard link は srt の外のファイルを指しうる。検査と cp の間に差し替えられても
    # 辿らないよう cp -P で写し、写した側 (中からは書けない result/) も確かめる
    if [[ -d "$run/out" && ! -L "$run/out" && -f "$run/out/$f" && ! -L "$run/out/$f" \
      && -n "$(find "$run/out/$f" -links 1 2>/dev/null)" ]] && cp -P "$run/out/$f" "$run/result/$f" \
      && [[ -f "$run/result/$f" && ! -L "$run/result/$f" ]]; then
      :
    else
      copy_failed=1
      printf 'night-run: 結果を写せなかった: %s\n' "$f" >&2
    fi
  done
  ! nc_scrub_run_dir "$run" || scrubbed=1
}
# 公開の処理が $run を読み書きするので、開けなくするのは最後。
# finalize がシグナルなどで途中で終わっていても、消し終えたと分かるまでは消し直す
on_exit() {
  trap '' INT TERM
  finalize || true
  [[ "$scrubbed" == 1 ]] || nc_scrub_run_dir "$run" || nc_seal_run_dir "$run"
}
trap on_exit EXIT

pgit() {
  nc_pgit "$run/publish.git" "$@"
}

status=0
outcome="unknown"
rc=""
subtype="none"

# add_failure <理由>: 止めた理由のコメントを書いて pending に登録する
add_failure() {
  outcome="runner-failed"
  { printf '夜間ランナーがこの issue を止めました。\n\n- 理由: %s\n- run: `%s`\n' "$1" "$run_id" \
    > "$run/failure-comment.md" && nc_add_failed "$repo" "$issue" "$run/failure-comment.md"; } || status=1
}

# finish <result の JSON の 1 行>: 消費量を usage.tsv に足して、結果に合わせて終える
finish() {
  local usage="$STATE_DIR/usage.tsv"
  [[ "$status" == 0 ]] || printf 'night-run: 結果を pending に登録できなかった\n' >&2
  if [[ ! -e "$usage" ]]; then
    printf 'started_at\trepo\tissue\toutcome\texit_code\tsubtype\tnum_turns\tduration_ms\ttotal_cost_usd\twall_sec\trate_limits\tpr_url\trun_id\n' > "$usage"
  fi
  # rate_limits の列は、中継が最後に読んだ週間枠の使用率 (#561)。
  # Why not CLI の rate_limit_event: 1 回の実行で 1 回しか出ず、実行の終わりの値にならない
  local rate_limits
  rate_limits="$(jq -r '"seven_day=\(.utilization)"' "$limits" 2>/dev/null)" || rate_limits=""
  # pr_url の列は、公開を朝に移した (#567) ので空のまま。列の位置は前の行とそろえて残す
  jq -r --arg started "$started_at" --arg repo "$repo" --arg issue "$issue" --arg outcome "$outcome" \
    --arg rc "$rc" --arg subtype "$subtype" --arg wall "$duration_sec" --arg run "$run_id" --arg rl "$rate_limits" \
    '[$started, $repo, $issue, $outcome, $rc, $subtype, (.num_turns // ""), (.duration_ms // ""), (.total_cost_usd // ""), $wall, $rl, "", $run] | map(tostring) | @tsv' \
    <<<"$1" >> "$usage"
  printf 'night-run: %s#%s → %s (run: %s)\n' "$repo" "$issue" "$outcome" "$run_id"
  [[ "$status" == 0 ]] || exit 3
  [[ "$outcome" != over-budget ]] || exit 4
  [[ "$outcome" == "pr" ]] || exit 2
  exit 0
}

# 作業の元は外で取り、中には bundle だけを渡す (中に GitHub の token を渡さない)。App の token は gh の credential
# helper から git に渡し、argv・URL・設定ファイルに書かない。
# Why not GH_TOKEN を前置きしない形: helper は user の keyring の token を返す (2026-12-15 実測、gh 2.107.0)。
# Why not --all や tag も入れる: refs/pull/* は中で使わない。tag は dotfiles の /dev では使わず、照合の base と同じものだけを渡す
# Why not 取った bare repo を srt の後の照合と朝の push にそのまま使う: 実行中は中から読める $run の下にあり、
# 書けないことは Seatbelt の規則だけに頼ることになる。検査の後に消し、srt の後で作り直して SHA を照合する
pre="$run/pre"
pre_git() {
  nc_pgit "$pre/base.git" "$@"
}
mkdir -p "$pre/base.git" || die "default branch を取る bare repo を作れない"
pre_git init --quiet --bare . || die "default branch を取る bare repo を作れない"
GH_TOKEN="$gh_token" pre_git -c credential.helper= -c 'credential.helper=!gh auth git-credential' \
  fetch --quiet --no-tags "$GITHUB_URL/$repo.git" "refs/heads/$default_branch:refs/remotes/origin/base" \
  || die "default branch を取得できない: $default_branch"
base_sha="$(pre_git rev-parse --verify -q 'refs/remotes/origin/base^{commit}')" || die "default branch を読めない"

# unsupported_reason: 扱わない repo なら理由を stdout に出す。tree を読めなければ 1。
# submodule と LFS の中身は bundle に入らず、中から GitHub にも届かないので、作業の途中で取得に失敗する
unsupported_reason() {
  local tree="$pre/base-tree" rc=0
  # Why not ls-tree | grep -q: grep が先に終わると ls-tree が SIGPIPE で落ち、pipefail で「無い」側になる。
  # Why not ループで 1 行ずつ: 10 万件の tree で 3.6 秒かかる (grep は 0.04 秒。2026-12-15 実測、bash 3.2)
  pre_git ls-tree -r -z refs/remotes/origin/base > "$tree" || return 1
  LC_ALL=C grep -qzE -e '^160000 ' -e $'\t\\.gitmodules$' "$tree" || rc=$?
  case "$rc" in
    0) printf 'submodule を使う repo は扱わない'; return 0 ;;
    1) ;;
    *) return 1 ;;
  esac
  rc=0
  # :(glob)**/ は直下の .gitattributes にも当たる (git 2.56.1 で実測)
  pre_git grep -qF 'filter=lfs' refs/remotes/origin/base -- ':(glob)**/.gitattributes' || rc=$?
  case "$rc" in
    0) printf 'Git LFS を使う repo は扱わない' ;;
    1) ;;
    *) return 1 ;;
  esac
}

# 毎回同じ理由で落ちる repo の内容の問題は、exit 1 (night-batch.sh がその夜を打ち切る) にせず、止めた理由を登録して
# exit 2 にする
if ! pre_git fsck --no-dangling --no-progress > "$pre/fsck.log" 2>&1; then
  pre_reason="default branch に git fsck で弾かれる object がある"
else
  pre_reason="$(unsupported_reason)" || die "default branch の tree を読めない"
fi
if [[ -n "$pre_reason" ]]; then
  finalize
  add_failure "${pre_reason}。何もしていない"
  finish '{}'
fi
# HEAD を含まない bundle から clone すると checkout されない (remote HEAD refers to nonexistent ref。git 2.56.1 で実測)。
{ pre_git update-ref "refs/heads/$default_branch" "$base_sha" \
  && pre_git symbolic-ref HEAD "refs/heads/$default_branch" \
  && pre_git bundle create --quiet "$run/base.bundle" HEAD "refs/heads/$default_branch"; } \
  || die "default branch を bundle にできない"
rm -rf "$pre" || die "default branch を取った bare repo を消せない"

# token は stdin で渡す (引数と環境変数は同じ user の他のプロセスから読める)
# Why not tr < /dev/urandom | head: pipefail の下では tr が SIGPIPE で終わり、代入ごと失敗する
fake_token="sk-ant-oat01-night-run-$(head -c 24 /dev/urandom | od -An -tx1 | tr -d ' \n')"
printf '%s\n%s\n' "$claude_token" "$fake_token" | "$node_bin" "$RELAY" --limits "$limits" \
  > "$run/relay-port" 2> "$run/relay.log" &
relay_pid=$!
relay_port=""
for _ in $(seq 1 50); do
  relay_port="$(head -n 1 "$run/relay-port" 2>/dev/null || true)"
  [[ -z "$relay_port" ]] || break
  kill -0 "$relay_pid" 2>/dev/null || break
  sleep 0.1
done
[[ "$relay_port" =~ ^[0-9]+$ ]] || die "中継が起動しない ($run/relay.log)"
write_srt_settings "127.0.0.1:$relay_port"
# Read の allow は symlink の先のパスにも当たらないと効かない。config/ の skills などの先は dotfiles の中で、
# 場所がマシンごとに違うので claude-night/settings.json には書けない。$run は srt の中から書けない
jq -n --arg d "$DOTFILES_DIR" '{permissions: {allow: ["Read(/\($d)/claude/**)", "Read(/\($d)/agents/**)"]}}' \
  > "$run/claude-settings.json" || die "claude の追加の設定を作れない"

# Why not 前景で実行して timeout(1) で止める: macOS に timeout が無く、claude の子プロセスまで止めたい。
# set -m で srt を独立したプロセスグループに入れ、グループごとシグナルを送る。
# set -m の背景ジョブは stdin を /dev/null に付け替えないので、明示する (claude -p が stdin を読む)。
# env -i で、呼び出し元の環境 (shell の設定が export した値など) を srt の中へ持ち込まない。
# INTEGRITY_HOME は無いパスにして、make gate の改ざん検知を SKIP させる。検知は ~/.claude が
# 今のチェックアウトを指すかを見るので clone では必ず NG になり、srt の中からは ~/.claude の中身も読めない
set -m
env -i HOME="$HOME" PATH="$PATH" USER="${USER:-}" LOGNAME="${LOGNAME:-}" LANG="${LANG:-en_US.UTF-8}" \
  CLAUDE_CONFIG_DIR="$run/config" CLAUDE_CODE_TMPDIR="$run/tmp" TMPDIR="$run/tmp" \
  CLAUDE_CODE_OAUTH_TOKEN="$fake_token" ANTHROPIC_BASE_URL="http://127.0.0.1:$relay_port" \
  GH_CONFIG_DIR="$run/tmp/gh" GIT_CONFIG_GLOBAL="$run/git/config" GIT_TERMINAL_PROMPT=0 \
  INTEGRITY_HOME="$run/no-home" \
  NR_BUNDLE="$run/base.bundle" NR_CLONE="$run/clone" NR_OUT="$run/out" \
  NR_DEFAULT_BRANCH="$default_branch" NR_CLAUDE_BIN="$claude_bin" NR_MAX_TURNS="$MAX_TURNS" NR_PROMPT="$prompt" \
  NR_CLAUDE_SETTINGS="$run/claude-settings.json" \
  "$SRT_BIN" --settings "$run/srt-settings.json" -- bash "$INNER" \
  < /dev/null > "$run/stream.jsonl" 2> "$run/stderr.log" &
srt_pid=$!
# srt のプロセスグループに TERM、猶予の後に KILL を送る。グループがもう無ければ 1
stop_srt() {
  kill -TERM -- "-$srt_pid" 2>/dev/null || return 1
  sleep "$KILL_GRACE_SEC"
  kill -KILL -- "-$srt_pid" 2>/dev/null || true
}
(
  sleep "$TIMEOUT_SEC"
  : > "$run/timed-out"
  stop_srt
) &
watch_pid=$!
# 週間枠の見張り: 中継が応答ごとに書く使用率が上限に届いたか、読めなくなったら止める (1 件の見込みは足さない)。
# 独立したプロセスグループなので、night-run.sh が trap を通らずに死んでも巻き込まれない。そのときは片付ける者が
# 居なくなるので、srt と中継と時間の見張りを止めて抜ける (親が生きていれば、srt の後で親がこの見張りを止める)
(
  while sleep "$BUDGET_POLL_SEC"; do
    if ! kill -0 "$$" 2>/dev/null; then
      stop_srt
      kill "$relay_pid" 2>/dev/null
      kill -- "-$watch_pid" 2>/dev/null
      exit 0
    fi
    ! nb_check "$limits" "$(date +%s)" "$reserve_pct" 0 > /dev/null || continue
    # srt が自分で終わっていた回は、印を書かずに結果を採る。
    # Why not 親が rc で見分ける: srt 0.0.83 は中のコマンドが TERM で死ぬと exit 0 で終わり、止めた回と区別できない
    kill -0 "$srt_pid" 2>/dev/null || exit 0
    : > "$run/over-budget"
    stop_srt
    exit 0
  done
) &
budget_pid=$!
on_signal() {
  set +e
  stop_srt
  kill -- "-$watch_pid" "-$budget_pid" 2>/dev/null
  exit 1
}
trap on_signal INT TERM
rc=0
wait "$srt_pid" || rc=$?
kill -- "-$watch_pid" "-$budget_pid" 2>/dev/null || true
wait "$watch_pid" "$budget_pid" 2>/dev/null || true
# srt が先に終わっても、グループに残ったプロセスが clone に書き続けないようにする
kill -KILL -- "-$srt_pid" 2>/dev/null || true
trap - INT TERM
set +m
timed_out=0
[[ ! -e "$run/timed-out" ]] || timed_out=1
over_budget=0
[[ ! -e "$run/over-budget" ]] || over_budget=1
finalize

# 途中で止めた最終行は JSON として壊れていることがあるので、行ごとに fromjson? で読み、最後の result の 1 行にする
result="$(jq -Rcn '[inputs | fromjson? | objects | select(.type == "result")] | last // {}' "$run/stream.jsonl")" \
  || result='{}'
subtype="$(jq -r '.subtype // "none" | tostring' <<<"$result")"
# subtype は中の出力から来て理由のコメントに入るので、決まった形のものだけを使う
valid_subtype() {
  local LC_ALL=C
  [[ "$1" =~ ^[a-z_]{1,40}$ ]]
}
valid_subtype "$subtype" || subtype="unknown"

# 公開してよいかを決める。どのファイルも本物の token と完全一致で照合し、.bin 以外のテキストは secretlint にも
# 掛ける。照合できなかったとき (grep の exit 2 を含む) も「当たった」側に倒す (公開しない)。
# Why not ロケールのまま: UTF-8 では、不正なバイトを含む行で固定文字列が一致しない (BSD grep 2.6.0 で実測)。
# secretlint の無効化の指示文があるものも当たりにする。preset が同梱する filter-comments は、コメントの記法を
# 問わずそこから先を照合しない。パターンをソースで分けて書くのは、このファイルを触る PR を自分で止めないため
contains_secret() {
  local f texts=() hit
  for f in "$@"; do
    [[ -f "$f" ]] || return 0
    hit=0
    LC_ALL=C grep -aqF -e "$claude_token" -e "$gh_token" -- "$f" || hit=$?
    [[ "$hit" == 1 ]] || return 0
    hit=0
    LC_ALL=C grep -aqE -e 'secretlint-(dis''able|en''able)' -- "$f" || hit=$?
    [[ "$hit" == 1 ]] || return 0
    [[ "$f" == *.bin ]] || texts+=("$f")
  done
  ! "$SECRETLINT_BIN" --secretlintrc "$DOTFILES_DIR/.secretlintrc.json" -- ${texts[@]+"${texts[@]}"} \
    > "$run/secretlint.log" 2>&1
}

# bundle を外の bare repo に取り込んで照合し、PR の候補の材料を $run/pending-src に置く。
# 照合の base は、中に渡したのと同じ開始時の default branch (refs/remotes/origin/base) で、GitHub から取り直さない。
# 失敗の理由は $prepare_error に入れる (コメントに書くため。サブシェルで呼ばない)
prepare_error=""
prepare_pr() {
  local title body="$run/pr-body.md" scan="$run/scan"
  local got
  # Why not mkdir -p: 既にあるもの (中が置いた hook や symlink) をそのまま使うことになる。新しく作れなければ止める
  if ! mkdir "$scan" "$run/publish.git"; then
    prepare_error="照合に使うディレクトリを新しく作れなかった"
    return 1
  fi
  # base.bundle は実行中に中から読めた場所にあり、書けないことは Seatbelt の規則だけが守るので、
  # 取り込んだ後で開始時に控えた SHA と照合する
  if ! { pgit init --quiet --bare . \
    && pgit bundle verify --quiet "$run/base.bundle" \
    && pgit fetch --quiet --no-tags "$run/base.bundle" "refs/heads/$default_branch:refs/remotes/origin/base"; } 2> "$scan/base.log"; then
    prepare_error="開始時の default branch を取り込み直せなかった"
    return 1
  fi
  got="$(pgit rev-parse --verify -q refs/remotes/origin/base 2>> "$scan/base.log" || true)"
  if [[ "$got" != "$base_sha" ]]; then
    printf 'expected %s\ngot %s\n' "$base_sha" "$got" >> "$scan/base.log"
    prepare_error="中に渡した default branch の bundle が実行中に書き換えられた (開始時の SHA と合わない。scan/base.log)"
    return 1
  fi
  # Why not そのまま fetch: git fetch は bundle でないファイル (gitdir: <path> の 1 行) も repo として読み、
  # 手元の別の repo の履歴を取り込む。取り込む前に bundle であることを、push の前に default branch と履歴が
  # つながることを確かめる。
  # Why not fsck なしで取り込む: symlink の .gitmodules のような object は bundle verify も素の fetch も通る
  # (git 2.56.1 で実測)。朝の push で GitHub に持ち込まない
  if ! { pgit bundle verify --quiet "$run/result/head.bundle" \
    && pgit -c transfer.fsckObjects=true fetch --quiet --no-tags "$run/result/head.bundle" "HEAD:refs/heads/candidate" \
    && pgit merge-base refs/remotes/origin/base refs/heads/candidate > /dev/null; } 2> "$scan/git.log"; then
    prepare_error="中が作った commit を取り込めなかった (bundle でないか、git fsck で弾かれる object があるか、default branch と履歴がつながらない)"
    return 1
  fi
  if [[ -z "$(pgit rev-list -n 1 refs/remotes/origin/base..refs/heads/candidate)" ]]; then
    prepare_error="default branch から進んだ commit が無い"
    return 1
  fi
  # commit・tree・blob の生の中身を全部並べる (バイナリのファイルや commit の作者欄も照合に入れる)。
  # blob は 1 つずつのファイルにもして secretlint に掛ける。
  # Why not log -p だけを secretlint に掛ける: 行頭の + のせいで、複数行の秘密 (private key) が当たらない
  local type sha blobs=()
  mkdir -p "$scan/blobs"
  if ! { pgit rev-list --objects --no-object-names refs/remotes/origin/base..refs/heads/candidate > "$scan/objects.list" \
    && pgit cat-file --batch < "$scan/objects.list" > "$scan/objects.bin" \
    && pgit cat-file --batch-check='%(objecttype) %(objectname)' < "$scan/objects.list" > "$scan/objects.types" \
    && pgit log -p --format=fuller refs/remotes/origin/base..refs/heads/candidate > "$scan/log.txt"; }; then
    prepare_error="照合する内容を取り出せなかった"
    return 1
  fi
  while read -r type sha; do
    [[ "$type" == blob ]] || continue
    pgit cat-file blob "$sha" > "$scan/blobs/$sha.txt" || { prepare_error="照合する内容を取り出せなかった"; return 1; }
    blobs+=("$scan/blobs/$sha.txt")
  done < "$scan/objects.types"
  title="$(head -n 1 "$run/result/pr-title.txt" | LC_ALL=C tr -d '\000-\037\177')"
  [[ -n "$title" ]] || title="night-run: ${repo}#${issue}"
  if ! { printf '%s\n' "$title" > "$scan/title.txt" \
    && { cat "$run/result/pr-body.md"; printf '\n\nCloses #%s\n' "$issue"; } > "$body"; }; then
    prepare_error="PR の題と本文を書けなかった"
    return 1
  fi
  # 朝の gh pr create に渡す題は、照合した scan/title.txt から読む。
  # 長すぎる題は push の後の gh pr create で落ちるので、ここで止める (上限はバイト数で見る)
  if [[ "$(LC_ALL=C wc -c < "$scan/title.txt")" -gt 500 ]]; then
    prepare_error="PR の題が長すぎる"
    return 1
  fi
  if contains_secret "$scan/objects.bin" "$scan/log.txt" "$scan/title.txt" "$body" ${blobs[@]+"${blobs[@]}"}; then
    prepare_error="公開前の照合で秘密に当たる内容が見つかったので、公開しなかった"
    return 1
  fi
  # 変えたファイルは night-batch.sh が次の夜の重なりの判定に使う。rename は元と先の両方を数える
  # -z: 非 ASCII を含むパスを引用符で囲まずに出させる (重なりの判定は生のパスで glob を当てる)
  if ! pgit diff --name-only -z --no-renames refs/remotes/origin/base...refs/heads/candidate | LC_ALL=C tr '\0' '\n' \
    > "$scan/files.txt"; then
    prepare_error="変えたファイルの一覧を取れなかった"
    return 1
  fi
  mkdir -p "$run/pending-src" && printf 'pr\n' > "$run/pending-src/kind" && printf '%s\n' "$run_id" > "$run/pending-src/run" \
    && printf '%s\n' "$default_branch" > "$run/pending-src/base" && cp "$scan/files.txt" "$run/pending-src/files.txt" \
    || { prepare_error="PR の候補を登録できなかった"; return 1; }
}

reason=""
comment_extra=""
if [[ "$over_budget" == 1 ]]; then
  outcome="over-budget"
elif [[ "$timed_out" == 1 ]]; then
  reason="時間の上限 (${TIMEOUT_MIN} 分) を超えたので止めた。何も公開していない"
elif [[ "$subtype" == "error_max_turns" ]]; then
  reason="turn の上限 (${MAX_TURNS}) に達した。何も公開していない"
elif [[ "$copy_failed" == 1 ]]; then
  reason="中が書いた結果に、写せないもの (通常のファイルでないものなど) があった。何も公開していない"
elif [[ "$rc" != 0 || "$subtype" != success ]]; then
  reason="claude が正常に終わらなかった (終了コード ${rc}、result の subtype ${subtype})。何も公開していない"
elif [[ -f "$run/result/dev-failed.md" ]]; then
  if contains_secret "$run/result/dev-failed.md"; then
    reason="/dev が止めた理由を書いたが、公開前の照合で秘密に当たる内容が見つかったので載せなかった"
  elif { cat "$run/result/dev-failed.md"; printf '\n- run: `%s`\n' "$run_id"; } > "$run/dev-comment.md"; then
    outcome="dev-stopped"
    comment_extra="$run/dev-comment.md"
  else
    reason="/dev が止めた理由をコメントにできなかった"
  fi
elif [[ -f "$run/result/head.bundle" && -f "$run/result/pr-title.txt" && -f "$run/result/pr-body.md" ]]; then
  if [[ "$scrubbed" != 1 ]]; then
    # 終了時に実行ディレクトリごと開けなくするので、朝に publish.git を読めない
    reason="srt の中から書けたものを消しきれなかった。何も公開していない"
  elif prepare_pr; then
    outcome="pr"
  else
    reason="$prepare_error"
  fi
else
  reason="PR の材料 (bundle と題と本文) も、/dev が止めた理由も無いまま終わった (終了コード ${rc}、result の subtype ${subtype})"
fi

if [[ "$outcome" == over-budget ]]; then
  printf 'night-run: 週間枠の上限に届いたので止めた。何も公開せず、pending にも登録しない\n' >&2
elif [[ -n "$reason" ]]; then
  add_failure "$reason"
elif [[ -n "$comment_extra" ]]; then
  nc_add_failed "$repo" "$issue" "$comment_extra" || status=1
else
  nc_add_pending "$repo" "$issue" "$run/pending-src" || status=1
fi
finish "$result"
