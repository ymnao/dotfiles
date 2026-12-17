#!/usr/bin/env bash
set -euo pipefail

# scripts/lib/night-run-relay.mjs の --probe の回帰テスト (#561)。Anthropic の API は呼ばず、node --import で
# https.request を差し替える (agent の sandbox では手元のポートを開けないので、中継のサーバー側は扱わない)。
#
# 検証観点:
#   1. 送り先: api.anthropic.com の POST /v1/messages に、stdin の token を Authorization で、max_tokens 1 で送る
#   2. 書くもの: 週間枠のヘッダー (使用率とリセット時刻) が両方読めたときだけ JSON 1 行を書いて exit 0。
#      状態コードは見ない (429 でもヘッダーがあれば書く)
#   3. fail-closed: ヘッダーが無い・空・数の形でない・リセット時刻が過ぎている・通信の失敗・応答が来ない (timeout) は
#      書かずに exit 1
#   4. 引数と stdin の形が違えば exit 1。stderr に token を書かない

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd "$SCRIPT_DIR" && git rev-parse --show-toplevel)"
TARGET="$REPO_ROOT/scripts/lib/night-run-relay.mjs"

TMP_BASE="${TMPDIR:-/tmp}"
while [ "$TMP_BASE" != "${TMP_BASE%/}" ]; do
  TMP_BASE="${TMP_BASE%/}"
done
WORKDIR="$(mktemp -d "$TMP_BASE/night-relay-tests.XXXXXX")"
trap 'rm -rf "$WORKDIR"' EXIT

if ! command -v node >/dev/null; then
  printf 'SKIP: night-relay tests (node が無い)\n'
  exit 0
fi

pass=0
fail=0
check() {
  local name="$1"
  shift
  if "$@"; then
    pass=$((pass + 1)); printf 'PASS: %s\n' "$name"
  else
    fail=$((fail + 1)); printf 'FAIL: %s\n' "$name"
  fi
}
not() { ! "$@"; }
eq() { [ "$1" = "$2" ]; }
absent() { [ ! -e "$1" ] && [ ! -L "$1" ]; }
contains() { grep -qF -- "$1" "$2" 2>/dev/null; }

# https.request の代わり: 送り先・Authorization・本文を FAKE_LOG に JSON 1 行で残し、FAKE_MODE で応答を選ぶ。
# ヘッダーの値は FAKE_UTIL / FAKE_RESET (未設定なら正しい値、"-" なら付けない)
cat > "$WORKDIR/fake-https.mjs" <<'EOF'
import https from 'node:https';
import { EventEmitter } from 'node:events';
import { appendFileSync } from 'node:fs';
const mode = process.env.FAKE_MODE || 'ok';
const value = (name, fallback) => (process.env[name] === undefined ? fallback : process.env[name]);
https.request = (opts, cb) => {
  const req = new EventEmitter();
  let onTimeout = null;
  req.setTimeout = (ms, f) => { onTimeout = f; return req; };
  req.destroy = (err) => { setImmediate(() => req.emit('error', err)); };
  req.end = (body) => {
    appendFileSync(process.env.FAKE_LOG, JSON.stringify({ host: opts.host, method: opts.method, path: opts.path,
      auth: opts.headers.authorization, body: JSON.parse(body) }) + '\n');
    setImmediate(() => {
      // 応答が来ない: 呼び側が付けた timeout が切れた形にする (付けていなければ何も起きずに終わる)
      if (mode === 'hang') { if (onTimeout) onTimeout(); return; }
      if (mode === 'error') { req.emit('error', Object.assign(new Error('refused'), { code: 'ECONNREFUSED' })); return; }
      const headers = {};
      const u = value('FAKE_UTIL', '0.07');
      const r = value('FAKE_RESET', '4102444800');
      if (u !== '-') headers['anthropic-ratelimit-unified-7d-utilization'] = u;
      if (r !== '-') headers['anthropic-ratelimit-unified-7d-reset'] = r;
      const res = new EventEmitter();
      res.statusCode = mode === '429' ? 429 : 200;
      res.headers = headers;
      res.resume = () => {};
      cb(res);
      // ヘッダーを読んだ後に本文の途中で切れた形
      if (mode === 'late-error') req.emit('error', Object.assign(new Error('reset'), { code: 'ECONNRESET' }));
    });
  };
  return req;
};
EOF

# run_probe <名前> [env...]: stdin に token を渡して --probe を動かす。出力は $C/out / $C/err、exit code は $RC
run_probe() {
  C="$WORKDIR/case-$1"
  shift
  mkdir -p "$C"
  local rc=0
  printf 'tok-real-0123\n' | env FAKE_LOG="$C/calls.jsonl" "$@" \
    node --import "$WORKDIR/fake-https.mjs" "$TARGET" --probe "$C/limits.json" > "$C/out" 2> "$C/err" || rc=$?
  RC="$rc"
}

run_probe ok
check "ok: exit 0" eq "$RC" 0
check "ok: 使用率とリセット時刻を JSON 1 行で書く" eq "$(cat "$C/limits.json")" '{"utilization":0.07,"reset":4102444800}'
check "ok: api.anthropic.com の POST /v1/messages に送る" \
  eq "$(jq -r '"\(.host) \(.method) \(.path)"' "$C/calls.jsonl")" "api.anthropic.com POST /v1/messages"
check "ok: stdin の token を Authorization で送る" eq "$(jq -r .auth "$C/calls.jsonl")" "Bearer tok-real-0123"
check "ok: max_tokens は 1" eq "$(jq -r .body.max_tokens "$C/calls.jsonl")" 1
check "ok: 1 回だけ送る" eq "$(wc -l < "$C/calls.jsonl" | tr -d ' ')" 1
check "ok: stderr に token を書かない" not contains tok-real "$C/err"
check "ok: 書きかけのファイルを残さない" absent "$C/limits.json.tmp"

run_probe status-429 FAKE_MODE=429
check "429: ヘッダーが読めれば exit 0 (状態コードは見ない)" eq "$RC" 0
check "429: 書く" test -f "$C/limits.json"

run_probe late-error FAKE_MODE=late-error
check "ヘッダーの後の切断: 読んだ結果を採って exit 0" eq "$RC" 0
check "ヘッダーの後の切断: 書く" test -f "$C/limits.json"

run_probe integer FAKE_UTIL=1
check "使用率 1: exit 0" eq "$RC" 0
check "使用率 1: そのまま書く" eq "$(jq -r .utilization "$C/limits.json")" 1

i=0
for spec in FAKE_UTIL=- FAKE_RESET=- FAKE_UTIL= FAKE_RESET= FAKE_UTIL=1e-2 FAKE_UTIL=-0.1 FAKE_UTIL=.5 \
  'FAKE_UTIL=0.03, 0.04' FAKE_RESET=1.5 FAKE_RESET=2026-12-17T00:00:00Z "FAKE_RESET=$(($(date +%s) - 60))"; do
  i=$((i + 1))
  run_probe "bad-header-$i" "$spec"
  check "読めないヘッダー ($spec): exit 1" eq "$RC" 1
  check "読めないヘッダー ($spec): 書かない" absent "$C/limits.json"
done

run_probe error FAKE_MODE=error
check "通信の失敗: exit 1" eq "$RC" 1
check "通信の失敗: 書かない" absent "$C/limits.json"
check "通信の失敗: 理由を stderr に残す" contains "upstream-error ECONNREFUSED" "$C/err"

run_probe hang FAKE_MODE=hang
check "応答が来ない: timeout で exit 1" eq "$RC" 1
check "応答が来ない: 理由を stderr に残す" contains "upstream-error ETIMEDOUT" "$C/err"

C="$WORKDIR/case-no-token"
mkdir -p "$C"
RC=0
printf '\n' | env FAKE_LOG="$C/calls.jsonl" node --import "$WORKDIR/fake-https.mjs" "$TARGET" --probe "$C/limits.json" \
  > "$C/out" 2> "$C/err" || RC=$?
check "token が無い: exit 1" eq "$RC" 1
check "token が無い: 送らない" absent "$C/calls.jsonl"

# bad_args <名前> <引数...>: 形の違う引数で起動する
bad_args() {
  C="$WORKDIR/case-bad-args-$1"
  shift
  mkdir -p "$C"
  RC=0
  printf 'tok-real-0123\n' | env FAKE_LOG="$C/calls.jsonl" node --import "$WORKDIR/fake-https.mjs" "$TARGET" "$@" \
    > "$C/out" 2> "$C/err" || RC=$?
  check "引数 ($*): exit 1" eq "$RC" 1
  check "引数 ($*): 送らない" absent "$C/calls.jsonl"
}
bad_args probe-only --probe
bad_args limits-only --limits
bad_args probe-extra --probe a b
bad_args unknown --other x

printf '\nnight-relay tests: %d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
