#!/usr/bin/env bash
# -e を外している: hook は block を exit 2 で表す正常仕様なので、
# run_hook_in のサブシェルで `|| rc=$?` により exit code を受ける。
# -e を追加すると block 経路 (ci-failure / ci-pending 等) でランナー
# 自身が死に、期待値 2 のケースを検証できなくなる。
set -uo pipefail

# 開発者環境の ~/.gitconfig (commit.gpgsign=true, core.hooksPath 等) が
# make_repo の初期コミットを spurious fail させないよう global/system
# config を切り離す。
export GIT_CONFIG_GLOBAL=/dev/null
export GIT_CONFIG_SYSTEM=/dev/null

# verify-ci-before-pr.sh の block 経路を含むシナリオテスト。
# 旧テスト (tests/hooks/verify-ci-early-exit.cases.jsonl) は非 git の一時
# ディレクトリで実行されるため git 解決に失敗した時点で fail-open し、
# exit 2 の全経路 (MISSING/PENDING/FAILURE) が構造的に検証不能だった。
# ここでは本物の git リポジトリ + GitHub remote 形式の origin を用意し、
# gh / curl を PATH 上のスタブに差し替えて GraphQL 応答を固定することで、
# draft bypass・非 bypass (--draft=false)・CI 状態別の block を検証する。
#
# 限界: スタブは GraphQL 応答を fixture で固定するため、実 GitHub API の
# レスポンス形状変更は検出できない (実 API 経路は運用中の実使用が検証)。
#
# 使い方: run-verify-ci-tests.sh
#   環境変数 HOOK_PATH で hook の場所を上書きできる
#   (デフォルト: <リポジトリルート>/claude/hooks/verify-ci-before-pr.sh)
#
# 依存: bash 3.2+ / jq / git (gh・curl は不要 — スタブを使う)

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd "$SCRIPT_DIR" && git rev-parse --show-toplevel)"
HOOK="${HOOK_PATH:-$REPO_ROOT/claude/hooks/verify-ci-before-pr.sh}"

if [ ! -f "$HOOK" ]; then
  echo "ERROR: hook not found: $HOOK (HOOK_PATH で上書き可)" >&2
  exit 1
fi
for tool in jq git; do
  command -v "$tool" >/dev/null 2>&1 || { echo "ERROR: $tool is required" >&2; exit 1; }
done

BASE="$(mktemp -d "${TMPDIR:-/tmp}/verify-ci-tests.XXXXXX")"
cleanup() { [ -n "${BASE:-}" ] && rm -rf "$BASE"; }
trap cleanup EXIT

# --- gh / curl スタブ ---------------------------------------------------
# gh: `gh auth token` のみ成功しダミートークンを返す
mkdir -p "$BASE/bin"
cat >"$BASE/bin/gh" <<'EOF'
#!/bin/sh
if [ "${1:-}" = "auth" ] && [ "${2:-}" = "token" ]; then
  echo stub-token
  exit 0
fi
exit 1
EOF
# curl: 引数を検証してから VERIFY_CI_FIXTURE の内容を返す。
# hook が Authorization header・testowner/testrepo を含む GraphQL body を
# 正しく送っていることを assert する (誤 endpoint・auth 抜けの退行検出)。
cat >"$BASE/bin/curl" <<'EOF'
#!/bin/sh
args="$*"
case "$args" in
  *"Authorization: bearer stub-token"*) ;;
  *) echo "curl stub: missing/wrong Authorization header: $args" >&2; exit 90 ;;
esac
case "$args" in
  *"api.github.com/graphql"*) ;;
  *) echo "curl stub: unexpected endpoint: $args" >&2; exit 91 ;;
esac
case "$args" in
  *testowner*) ;;
  *) echo "curl stub: GraphQL body missing owner=testowner: $args" >&2; exit 92 ;;
esac
case "$args" in
  *testrepo*) ;;
  *) echo "curl stub: GraphQL body missing repo=testrepo: $args" >&2; exit 92 ;;
esac
if [ -n "${VERIFY_CI_FIXTURE:-}" ] && [ -f "$VERIFY_CI_FIXTURE" ]; then
  cat "$VERIFY_CI_FIXTURE"
  exit 0
fi
exit 22
EOF
chmod +x "$BASE/bin/gh" "$BASE/bin/curl"

# --- GraphQL 応答 fixture -----------------------------------------------
mkdir -p "$BASE/fixtures"
cat >"$BASE/fixtures/success.json" <<'EOF'
{"data":{"repository":{"object":{"statusCheckRollup":{"state":"SUCCESS"},"checkSuites":{"nodes":[{"checkRuns":{"nodes":[{"name":"ci","status":"COMPLETED","conclusion":"SUCCESS"}]}}]}}}}}
EOF
cat >"$BASE/fixtures/failure.json" <<'EOF'
{"data":{"repository":{"object":{"statusCheckRollup":{"state":"FAILURE"},"checkSuites":{"nodes":[{"checkRuns":{"nodes":[{"name":"ci","status":"COMPLETED","conclusion":"FAILURE"}]}}]}}}}}
EOF
cat >"$BASE/fixtures/pending.json" <<'EOF'
{"data":{"repository":{"object":{"statusCheckRollup":{"state":"PENDING"},"checkSuites":{"nodes":[{"checkRuns":{"nodes":[{"name":"ci","status":"IN_PROGRESS","conclusion":null}]}}]}}}}}
EOF
cat >"$BASE/fixtures/missing.json" <<'EOF'
{"data":{"repository":{"object":null}}}
EOF
# GitHub 障害時の GraphQL 5xx body (2026-08-18 に実際に返された形、issue #353)。
# curl は成功扱いで body を返すので「呼び出し失敗」経路には入らない
cat >"$BASE/fixtures/unavailable.json" <<'EOF'
{"message": "No server is currently available to service your request. Sorry about that. Please try resubmitting your request and check back shortly."}
EOF

# --- テスト用リポジトリ ---------------------------------------------------
# $1=名前, $2=remote URL ("" なら remote なし), $3=workflows を作るか (yes/no)
make_repo() {
  local dir="$BASE/$1"
  mkdir -p "$dir"
  git -C "$dir" init -q
  git -C "$dir" config gc.auto 0
  git -C "$dir" config maintenance.auto false
  git -C "$dir" config user.email "test@example.com"
  git -C "$dir" config user.name "test"
  printf 'x\n' >"$dir/f.txt"
  git -C "$dir" add -A
  git -C "$dir" commit -qm init
  [ -n "$2" ] && git -C "$dir" remote add origin "$2"
  if [ "$3" = "yes" ]; then
    mkdir -p "$dir/.github/workflows"
    printf 'name: ci\n' >"$dir/.github/workflows/ci.yml"
  fi
  printf '%s' "$dir"
}

GH_REPO=$(make_repo gh-repo "https://github.com/testowner/testrepo.git" yes)
NO_WF_REPO=$(make_repo no-wf "https://github.com/testowner/testrepo.git" no)
NON_GH_REPO=$(make_repo non-gh "https://gitlab.com/o/r.git" yes)

pass=0
fail=0

# fixture 名の typo で curl スタブが exit 22 → hook fail-open (exit 0) と
# なり expect-0 テストが vacuous pass するのを防ぐため fixture 存在を assert。
fixture_path() {
  [ -n "$1" ] || return 0
  if [ ! -f "$BASE/fixtures/$1.json" ]; then
    echo "fixture not found: $BASE/fixtures/$1.json" >&2
    exit 1
  fi
  printf '%s' "$BASE/fixtures/$1.json"
}

# $1=cwd, $2=fixture 名 ("" なら未設定), $3=command。exit code を echo。
run_hook_in() {
  local json rc=0 fixture_env
  fixture_env=$(fixture_path "$2") || exit 1
  json=$(jq -cn --arg c "$3" '{"tool_input":{"command":$c}}')
  printf '%s' "$json" \
    | (cd "$1" && PATH="$BASE/bin:$PATH" VERIFY_CI_FIXTURE="$fixture_env" bash "$HOOK" >/dev/null 2>&1) || rc=$?
  printf '%s' "$rc"
}

check() {
  # $1=名前, $2=期待 exit, $3=実際
  if [ "$3" = "$2" ]; then
    pass=$((pass + 1))
  else
    echo "FAIL $1: expected=$2 got=$3"
    fail=$((fail + 1))
  fi
}

# block 時の stderr 内容検証 (フィードバック契約)。
# $1=名前, $2=期待 grep パターン, $3=fixture 名, $4=command
check_stderr() {
  local json out
  json=$(jq -cn --arg c "$4" '{"tool_input":{"command":$c}}')
  out=$(printf '%s' "$json" \
    | (cd "$GH_REPO" && PATH="$BASE/bin:$PATH" VERIFY_CI_FIXTURE="$BASE/fixtures/$3.json" bash "$HOOK" 2>&1 >/dev/null)) || true
  if grep -q "$2" <<< "$out"; then
    pass=$((pass + 1))
  else
    echo "FAIL $1: stderr が /$2/ にマッチしない"
    fail=$((fail + 1))
  fi
}

# 早期 exit 経路 (bypass / 対象外)。あえて failure fixture を渡すことで、
# bypass 判定が退行して API 到達経路へ落ちた場合に curl スタブが失敗
# JSON を返し hook が exit 2 → テスト FAIL となる (退行検出可)。
# fixture 未設定だと curl スタブが exit 22 → hook が fail-open (exit 0) し、
# 期待値と一致するため退行が検出できない (finding: bypass regression 不可視化)。
check "non-pr-command"   0 "$(run_hook_in "$GH_REPO" failure 'git status')"
check "gh-pr-list"       0 "$(run_hook_in "$GH_REPO" failure 'gh pr list')"
check "draft-bypass"     0 "$(run_hook_in "$GH_REPO" failure 'gh pr create --draft --title t --body b')"
check "draft-d-bypass"   0 "$(run_hook_in "$GH_REPO" failure 'gh pr create -d --title t')"
check "no-workflows"     0 "$(run_hook_in "$NO_WF_REPO" failure 'gh pr create --title t --body b')"
check "non-github"       0 "$(run_hook_in "$NON_GH_REPO" failure 'gh pr create --title t --body b')"

# API 到達経路 (fixture で CI 状態を固定)
check "ci-success"       0 "$(run_hook_in "$GH_REPO" success 'gh pr create --title t --body b')"
check "ci-failure"       2 "$(run_hook_in "$GH_REPO" failure 'gh pr create --title t --body b')"
check "ci-pending"       2 "$(run_hook_in "$GH_REPO" pending 'gh pr create --title t --body b')"
check "commit-missing"   2 "$(run_hook_in "$GH_REPO" missing 'gh pr create --title t --body b')"
# 5xx body は push 未了 (MISSING, exit 2) ではなく skip (exit 0) に倒れ、
# 案内文も「push しろ」ではなく「API が状態を返さない」側を示す (issue #353)
check "api-unavailable-skip" 0 "$(run_hook_in "$GH_REPO" unavailable 'gh pr create --title t --body b')"
check_stderr "stderr-api-unavailable" "CI 状態を返しませんでした" unavailable 'gh pr create --title t --body b'

# --draft=false は bypass しない (draft 判定の退行検出。CI 失敗なら block)
check "draft-false-no-bypass" 2 "$(run_hook_in "$GH_REPO" failure 'gh pr create --draft=false --title t')"

# --- fix-or-issue-or-dismiss ポリシー (defer(未起票) 検査) --------------
# body-file に defer(未起票) が含まれる normal PR は block (CI 状態に無関係)。
# fixture に success を渡すことで「defer 検査が退行して CI 経路に落ちたら
# exit 0 になり FAIL する」構造にする (bypass 系テストと同じ退行検出設計)。
printf '## 追跡先\n| f.sh:1 — x | defer(未起票) |\n' > "$BASE/defer-body.md"
printf '## 追跡先\nなし\n' > "$BASE/clean-body.md"
check "defer-in-body-file" 2 "$(run_hook_in "$GH_REPO" success "gh pr create --title t --body-file $BASE/defer-body.md")"
check "defer-body-file-eq" 2 "$(run_hook_in "$GH_REPO" success "gh pr create --title t --body-file=$BASE/defer-body.md")"
check "clean-body-file"    0 "$(run_hook_in "$GH_REPO" success "gh pr create --title t --body-file $BASE/clean-body.md")"
# 引用符付きパス (gh pr create --body-file "/path/x.md" 形式) も解決される
check "defer-body-file-quoted" 2 "$(run_hook_in "$GH_REPO" success "gh pr create --title t --body-file \"$BASE/defer-body.md\"")"
# double quote 内のスペース含みパスも解決される (bare-token 抽出だと途中で
# 切れて marker 検査が silent skip する退行の検出)
mkdir -p "$BASE/sp ace"
cp "$BASE/defer-body.md" "$BASE/sp ace/defer.md"
check "defer-body-file-space-path" 2 "$(run_hook_in "$GH_REPO" success "gh pr create --title t --body-file \"$BASE/sp ace/defer.md\"")"
# single quote 囲みのスペース含みパスも解決される
check "defer-body-file-sq-space" 2 "$(run_hook_in "$GH_REPO" success "gh pr create --title t --body-file '$BASE/sp ace/defer.md'")"
# inline --body 内の marker も block
check "defer-inline-body"  2 "$(run_hook_in "$GH_REPO" success 'gh pr create --title t --body "追跡: defer(未起票)"')"
# --title 内に marker 文字列があるだけでは block しない (--body 値限定検査。
# CI success fixture なので defer 検査が誤発火しなければ exit 0)
check "marker-in-title-only" 0 "$(run_hook_in "$GH_REPO" success 'gh pr create --title "defer(未起票) の説明" --body clean')"
# 実際の --body が title より後にある通常順序では、title 値内の
# 「 --body <marker>」文字列に惑わされない (greedy 抽出が最後の出現 = 実
# --body を取るため。逆順は既知の保守的 false positive として hook 内に記載)
check "fake-body-in-title" 0 "$(run_hook_in "$GH_REPO" success 'gh pr create --title "説明 --body defer(未起票)" --body clean')"

# --- fail-closed: 検査不能な --body-file 形式は block -------------------
# stdin 形式
check "body-file-stdin"      2 "$(run_hook_in "$GH_REPO" success 'gh pr create --title t --body-file -')"
# 変数展開 (hook からファイル解決不能)
check "body-file-var"        2 "$(run_hook_in "$GH_REPO" success 'gh pr create --title t --body-file "$TMPDIR/body.md"')"
# 存在しないパス
check "body-file-missing"    2 "$(run_hook_in "$GH_REPO" success "gh pr create --title t --body-file $BASE/no-such.md")"
check_stderr "stderr-fail-closed" "検査可能な実ファイルとして解決できません" success 'gh pr create --title t --body-file -'

# 読み取り不能な body-file も fail-closed (grep 失敗 = 検査不能の迂回防止)。
# root は chmod 000 でも読めるため skip (tests/brewfile-drift と同じ guard)
if [ "$(id -u)" -ne 0 ]; then
  cp "$BASE/defer-body.md" "$BASE/unreadable-body.md"
  chmod 000 "$BASE/unreadable-body.md"
  check "body-file-unreadable" 2 "$(run_hook_in "$GH_REPO" success "gh pr create --title t --body-file $BASE/unreadable-body.md")"
fi

# --- 短縮エイリアス (-F / -b) も迂回できない --------------------------
check "defer-short-F"       2 "$(run_hook_in "$GH_REPO" success "gh pr create --title t -F $BASE/defer-body.md")"
check "defer-short-b"       2 "$(run_hook_in "$GH_REPO" success 'gh pr create --title t -b "追跡: defer(未起票)"')"
check "clean-short-F"       0 "$(run_hook_in "$GH_REPO" success "gh pr create --title t -F $BASE/clean-body.md")"
# draft は WIP なので defer が残っていても bypass (draft 判定が先勝ち)
check "defer-draft-bypass" 0 "$(run_hook_in "$GH_REPO" failure "gh pr create --draft --title t --body-file $BASE/defer-body.md")"

# defer block 時の stderr にポリシー説明が含まれる
check_stderr "stderr-defer-policy" "fix-or-issue-or-dismiss" success "gh pr create --title t --body-file $BASE/defer-body.md"

# 同上を UTF-8 ロケール固定で。heredoc の ${DEFER_MARKER} が bare $DEFER_MARKER に
# 退行すると bash 3.2 では多バイト文字「」」の一部バイトを変数名に取り込み
# unbound variable でポリシー説明が消える (呼び出し元が LC_ALL=C だと発火しない
# ため明示 pin)。bash 4+ の Linux CI では原理的に再現しない macOS 専用の防御 (#181)
LC_ALL=en_US.UTF-8 LANG=en_US.UTF-8 check_stderr "stderr-defer-policy-utf8" "fix-or-issue-or-dismiss" success "gh pr create --title t --body-file $BASE/defer-body.md"

# --- 承認の記録が無い「直さない指摘」 (#618) ---------------------------
# $1=名前, $2=期待 exit, $3=「レビュー指摘と対応」の中身, $4=「追跡先」の中身
check_review() {
  printf '## Summary\nx\n\n## レビュー指摘と対応\n%s\n\n## Draft 判定\n| 判定 | 根拠 |\n|---|---|\n| normal | step 4 |\n\n## 追跡先\n%s\n' \
    "$3" "$4" > "$BASE/review-$1.md"
  check "$1" "$2" "$(run_hook_in "$GH_REPO" success "gh pr create --title t --body-file $BASE/review-$1.md")"
}
TBL='| 指摘 | 対応 |
|---|---|
'
SUMMARY_TBL='| Perspective | Verdict | Findings | Confirmed | Refuted | Fixed | Report-only | Unresolved |
|---|---|---|---|---|---|---|---|
| security | FIXED | 3 | 2 | 1 | 2 | 0 | 0 |
| qa-fixture | SKIPPED (sandbox) | - | - | - | - | - | - |

'
# ymnao/artificial-market#501 / #502 / ymnao/dotfiles#619 の本文の形
DISMISS_501="${SUMMARY_TBL}| 周 | 指摘 | 対応 |
|---|---|---|
| 1 | 範囲が落ちた | 修正 18a3f00 |

紙面のため入れなかったもの:

| 指摘 | 入れなかった理由 |
|---|---|
| 図 1 の記号の重なり | 学会原稿と共用の図 |"
DISMISS_502="${TBL}| 用語の定義が遠い | 修正済み (\`724ff16\`) |
| 最大の下落率の列を落とす | 対応しない。登録した量なので残す |"
DISMISS_619="${TBL}| PATH 補完のテストが無い | 修正済み (ffe1eea) |
| 順序のテストが無い | 対応しない。将来の変更に備えるテストのため |"
RECORD='| f:1 — x | (c) 対応しない | 追跡しない (user 指示: 紙面の都合で了承) |'
check_review "dismiss-501" 2 "$DISMISS_501" "なし"
check_review "dismiss-502" 2 "$DISMISS_502" "なし"
check_review "dismiss-619" 2 "$DISMISS_619" "なし"
check_review "dismiss-501-recorded" 0 "$DISMISS_501" "$RECORD"
check_stderr "stderr-dismiss-row" "登録した量なので残す" success "gh pr create --title t --body-file $BASE/review-dismiss-502.md"
# inline の本文も同じ検査を通る
INLINE_502=$(cat "$BASE/review-dismiss-502.md")
check "dismiss-inline-body" 2 "$(run_hook_in "$GH_REPO" success "gh pr create --title t --body '$INLINE_502'")"
check "dismiss-inline-b" 2 "$(run_hook_in "$GH_REPO" success "gh pr create --title t -b '$INLINE_502'")"
INLINE_RECORDED=$(cat "$BASE/review-dismiss-501-recorded.md")
check "dismiss-inline-recorded" 0 "$(run_hook_in "$GH_REPO" success "gh pr create --title t --body '$INLINE_RECORDED'")"
# awk が失敗したら通さない
mkdir -p "$BASE/broken-awk"
cp "$BASE/bin/gh" "$BASE/bin/curl" "$BASE/broken-awk/"
printf '#!/bin/sh\nexit 2\n' > "$BASE/broken-awk/awk"
chmod +x "$BASE/broken-awk/awk"
out=$(jq -cn --arg c "gh pr create --title t --body-file $BASE/clean-body.md" '{"tool_input":{"command":$c}}' \
  | (cd "$GH_REPO" && PATH="$BASE/broken-awk:$PATH" VERIFY_CI_FIXTURE="$BASE/fixtures/success.json" bash "$HOOK" 2>&1; echo "rc=$?"))
case "$out" in
  *"表の検査に失敗しました"*rc=2) check "awk-failure-blocks" ok ok ;;
  *) check "awk-failure-blocks" ok "$out" ;;
esac
# 記録は「追跡先」に無ければ数えない
check_review "record-outside-track" 2 "$DISMISS_502

追跡しない (user 指示: x)" "なし"
# 直さない理由の中に、修正・誤検出などの語があっても受理しない
check_review "reason-mentions-fix" 2 "${TBL}| x | 修正コスト > 便益 |" "なし"
check_review "fix-negated" 2 "${TBL}| x | fix しない |" "なし"
check_review "reason-mentions-done" 2 "${TBL}| x | 前の PR で直した。今回は入れない |" "なし"
check_review "reason-mentions-number" 2 "${TBL}| x | 上限 1048576 文字のまま |" "なし"
check_review "reason-starts-with-done" 2 "${TBL}| x | 直したほうがよいが今回は入れない |" "なし"
check_review "reason-starts-with-false-positive" 2 "${TBL}| x | 誤検出が増えるので入れない |" "なし"
check_review "reason-cites-hash" 2 "${TBL}| x | 意図どおり (18a3f00 で意図して入れた) |" "なし"
check_review "issue-not-filed" 2 "${TBL}| x | 起票しない。#598 と重複 |" "なし"
check_review "partial-fix" 2 "${TBL}| x | 一部を修正 (\`724ff16\`)。5.2 節の断りは残した |" "なし"
check_review "postponed" 2 "${TBL}| x | 見送り (18a3f00) |" "なし"
check_review "shell-comment-in-section" 2 "再現コマンド:
# make test を実行
make test

${TBL}| x | 対応しない |" "なし"
check_review "dismiss-with-hash" 2 "${TBL}| x | 対応しない (18a3f00) |" "なし"
check_review "blank-disposition" 2 "${TBL}| x | — |" "なし"

check_review "no-table" 0 "該当なし (tier=low)" "なし"
check_review "summary-only" 0 "$SUMMARY_TBL" "なし"
check_review "all-fixed" 0 "${SUMMARY_TBL}${TBL}| x | 修正済み (\`724ff16\`) |
| y | 修正 18a3f00 |
| z | 修正 |
| w | **fix** — 参照に置換 |
| v | 限定を書いた (\`7bd6172\`) |
| u | \`21cac50\` |
| t | 量を替えた (\`9a81a41\`。2 周目でさらに替えた) |" "なし"
check_review "no-finding-rows" 0 '| 出所 | 指摘 | 対応 |
|---|---|---|
| /simplify | なし | — |
| codex | — | PASS |
| codex | x | **REFUTED**: `a\|b` で再現しない |
| codex | y | REFUTED - 再現しない |' "なし"
check_review "issue-filed" 0 "${TBL}| x | (b) https://github.com/o/r/issues/1 |
| y | 起票 #598 (user 判断) |
| z | (b) #598 |
| w | (b) 統合 issue #210 |
| v | 起票済み (#598) |" "なし"

# marker 同期検証: hook の DEFER_MARKER リテラルが pr skill (SKILL.md) にも
# 同一表記で存在すること。どちらか一方だけ表記を変えると
# fix-or-issue-or-dismiss ポリシーが黙って無効化される drift を機械的に検出する。
hook_marker=$(sed -nE 's/^DEFER_MARKER="(.*)"$/\1/p' "$HOOK" | head -1)
if [ -n "$hook_marker" ] && grep -qF "$hook_marker" "$REPO_ROOT/claude/skills/pr/SKILL.md"; then
  pass=$((pass + 1))
else
  echo "FAIL marker-sync: hook の DEFER_MARKER ('$hook_marker') が claude/skills/pr/SKILL.md に見つからない"
  fail=$((fail + 1))
fi

# ブロック時の stderr に失敗 check 名が含まれる。IFS=$'\t' read の
# 空フィールド潰れ (pending 空のとき failed が pending 側にずれて
# 「詳細不明」になる) の回帰検出を兼ねる。
check_stderr "stderr-failed-check-names" "ci (FAILURE)" failure 'gh pr create --title t --body b'

# PENDING ブロック時の stderr に進行中 check 名が含まれる
check_stderr "stderr-pending-check-names" "進行中: ci" pending 'gh pr create --title t --body b'

# --- -R / --head は cwd の HEAD と別の ref を指すので CI を確認できず block (#382)
# success fixture を渡すので、検知が退行して cwd の HEAD 判定に落ちると exit 0 で FAIL する
check "repo-and-head-flags" 2 "$(run_hook_in "$GH_REPO" success 'gh pr create -R testowner/testrepo --head fix/x --title t --body b')"
check "head-eq-flag"        2 "$(run_hook_in "$GH_REPO" success 'gh pr create --head=fix/x --title t --body b')"
check "head-short-flag"     2 "$(run_hook_in "$GH_REPO" success 'gh pr create -H fix/x --title t --body b')"
check "repo-short-flag"     2 "$(run_hook_in "$GH_REPO" success 'gh pr create -R testowner/testrepo --title t --body b')"
# 値を詰めた短縮形 (gh は -Rowner/repo / -Hbranch も受け付ける)
check "repo-short-attached" 2 "$(run_hook_in "$GH_REPO" success 'gh pr create -Rtestowner/testrepo --title t --body b')"
check "head-short-attached" 2 "$(run_hook_in "$GH_REPO" success 'gh pr create -Hfix/x --title t --body b')"
# 似た名前の別フラグでは止めない
check "reviewer-flag-not-target" 0 "$(run_hook_in "$GH_REPO" success 'gh pr create --reviewer someone --title t --body b')"
check "repo-long-flag"     2 "$(run_hook_in "$GH_REPO" success 'gh pr create --repo testowner/testrepo --title t --body b')"
# cwd に workflow が無い別 repo からの -R も止まる (従来は workflow 不在で素通り)
check "repo-flag-no-workflows" 2 "$(run_hook_in "$NO_WF_REPO" success 'gh pr create -R testowner/testrepo --title t --body b')"
check "repo-head-draft-bypass" 0 "$(run_hook_in "$GH_REPO" failure 'gh pr create --draft -R testowner/testrepo --head fix/x --title t')"
check_stderr "stderr-repo-head-flags" "gh pr ready" success 'gh pr create -R testowner/testrepo --head fix/x --title t --body b'

# --- gh pr new は gh pr create の alias なので同じ検査を通る (#388) -------
check "new-alias-ci-success"   0 "$(run_hook_in "$GH_REPO" success 'gh pr new --title t --body b')"
check "new-alias-ci-failure"   2 "$(run_hook_in "$GH_REPO" failure 'gh pr new --title t --body b')"
check "new-alias-draft-bypass" 0 "$(run_hook_in "$GH_REPO" failure 'gh pr new --draft --title t --body b')"
check "new-alias-defer-body"   2 "$(run_hook_in "$GH_REPO" success 'gh pr new --title t --body "追跡: defer(未起票)"')"
check "new-alias-repo-flag"    2 "$(run_hook_in "$GH_REPO" success 'gh pr new -R testowner/testrepo --title t --body b')"

# --- hook 入力の cwd を基準に判定する (#471) ------------------------------
# hook プロセスの cwd ($1) と入力 JSON の cwd ($2) を分けて渡す。
# $3=fixture 名, $4=command。stderr を echo し、exit code を最終行に足す
run_hook_payload_cwd() {
  local json out rc=0 fixture_env
  fixture_env=$(fixture_path "$3") || exit 1
  json=$(jq -cn --arg c "$4" --arg d "$2" '{"tool_input":{"command":$c},"cwd":$d}')
  out=$(printf '%s' "$json" \
    | (cd "$1" && PATH="$BASE/bin:$PATH" VERIFY_CI_FIXTURE="$fixture_env" bash "$HOOK" 2>&1 >/dev/null)) || rc=$?
  printf '%s\nrc=%s' "$out" "$rc"
}
last_rc() { printf '%s' "${1##*rc=}"; }

# プロセス側は workflow 無しで素通りする repo。入力側の CI 失敗で止まること
out=$(run_hook_payload_cwd "$NO_WF_REPO" "$GH_REPO" failure 'gh pr create --title t --body b')
check "payload-cwd-ci-failure" 2 "$(last_rc "$out")"
# 逆向き: 入力側が workflow 無しなら、プロセス側の CI 失敗に引きずられない
out=$(run_hook_payload_cwd "$GH_REPO" "$NO_WF_REPO" failure 'gh pr create --title t --body b')
check "payload-cwd-no-workflows" 0 "$(last_rc "$out")"
# 存在しない cwd は元の場所の HEAD で判定せず通す
out=$(run_hook_payload_cwd "$GH_REPO" "$BASE/no-such-dir" failure 'gh pr create --title t --body b')
check "payload-cwd-missing-dir" 0 "$(last_rc "$out")"
# ただし cwd に依存しない defer / -R 検査は続け、相対 --body-file は解決不能で止める
out=$(run_hook_payload_cwd "$GH_REPO" "$BASE/no-such-dir" success "gh pr create --title t --body-file $BASE/defer-body.md")
check "payload-cwd-missing-dir-defer" 2 "$(last_rc "$out")"
out=$(run_hook_payload_cwd "$GH_REPO" "$BASE/no-such-dir" success 'gh pr create -R testowner/testrepo --title t --body b')
check "payload-cwd-missing-dir-repo-flag" 2 "$(last_rc "$out")"
out=$(run_hook_payload_cwd "$GH_REPO" "$BASE/no-such-dir" success "gh pr create --title t --body-file $BASE/clean-body.md")
check "payload-cwd-missing-dir-abs-clean-body" 0 "$(last_rc "$out")"
cp "$BASE/clean-body.md" "$GH_REPO/rel-clean.md"
out=$(run_hook_payload_cwd "$GH_REPO" "$BASE/no-such-dir" success 'gh pr create --title t --body-file rel-clean.md')
if [ "$(last_rc "$out")" = 2 ] && grep -q "絶対パスで渡してください" <<< "$out"; then
  pass=$((pass + 1))
else
  echo "FAIL payload-cwd-missing-dir-relative-body: cwd 不能の案内付きで止まっていない: $out"
  fail=$((fail + 1))
fi

# 実際の worktree: 元のチェックアウトと worktree で HEAD が違う
git -C "$GH_REPO" worktree add -q -b wt-471 "$BASE/wt"
git -C "$BASE/wt" commit -q --allow-empty -m wt
# make_repo の workflows は commit 外なので worktree には現れない
mkdir -p "$BASE/wt/.github/workflows"
printf 'name: ci\n' >"$BASE/wt/.github/workflows/ci.yml"
wt_sha=$(git -C "$BASE/wt" rev-parse HEAD)
main_sha=$(git -C "$GH_REPO" rev-parse HEAD)
out=$(run_hook_payload_cwd "$GH_REPO" "$BASE/wt" missing 'gh pr create --title t --body b')
if [ "$wt_sha" != "$main_sha" ] && [ "$(last_rc "$out")" = 2 ] \
  && grep -qF "HEAD ($wt_sha)" <<< "$out" \
  && ! grep -qF "$main_sha" <<< "$out"; then
  pass=$((pass + 1))
else
  echo "FAIL worktree-head: worktree の HEAD ($wt_sha) を見ていない: $out"
  fail=$((fail + 1))
fi

# 相対 --body-file は入力の cwd を基準に解決する
cp "$BASE/defer-body.md" "$BASE/wt/rel-body.md"
cp "$BASE/clean-body.md" "$GH_REPO/rel-body.md"
out=$(run_hook_payload_cwd "$GH_REPO" "$BASE/wt" success 'gh pr create --title t --body-file rel-body.md')
if [ "$(last_rc "$out")" = 2 ] && grep -q "fix-or-issue-or-dismiss" <<< "$out"; then
  pass=$((pass + 1))
else
  echo "FAIL relative-body-file-payload-cwd: 入力 cwd 側の defer を検出していない: $out"
  fail=$((fail + 1))
fi
out=$(run_hook_payload_cwd "$BASE/wt" "$GH_REPO" success 'gh pr create --title t --body-file rel-body.md')
check "relative-body-file-clean-side" 0 "$(last_rc "$out")"

echo "----"
echo "verify-ci tests: $pass passed, $fail failed"
[ "$fail" = 0 ] || exit 1
exit 0
