#!/usr/bin/env bash
set -euo pipefail

# scripts/lib/night-run-gh-token.mjs の回帰テスト。GitHub の API は呼ばず、node --import で fetch を差し替える
# (agent の sandbox では手元のポートを開けない)。
#
# 検証観点:
#   1. JWT: RS256 で署名し、iss は Client ID、有効期間は 10 分以内
#   2. token の発行: この repo の 1 つだけに、Contents・Pull requests・Issues の read だけを求める
#   3. 出力: 1 行目が token、2 行目が App の bot の login と noreply のメールアドレス
#   4. 失敗: API の失敗・形の違う応答・読めない秘密鍵・形の違う引数は exit 1。stderr に秘密鍵・JWT・token を書かない

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd "$SCRIPT_DIR" && git rev-parse --show-toplevel)"
TARGET="$REPO_ROOT/scripts/lib/night-run-gh-token.mjs"

TMP_BASE="${TMPDIR:-/tmp}"
while [ "$TMP_BASE" != "${TMP_BASE%/}" ]; do
  TMP_BASE="${TMP_BASE%/}"
done
WORKDIR="$(mktemp -d "$TMP_BASE/night-gh-token-tests.XXXXXX")"
trap 'rm -rf "$WORKDIR"' EXIT

if ! command -v node >/dev/null; then
  printf 'SKIP: night-gh-token tests (node が無い)\n'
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
contains() { grep -qF -- "$1" "$2" 2>/dev/null; }

# 使い捨ての鍵 (PEM を base64 にした 1 行を stdin で渡す)
node -e '
const { generateKeyPairSync } = require("node:crypto");
const fs = require("node:fs");
const { privateKey, publicKey } = generateKeyPairSync("rsa", { modulusLength: 2048 });
fs.writeFileSync(process.argv[1], Buffer.from(privateKey.export({ type: "pkcs1", format: "pem" })).toString("base64") + "\n");
fs.writeFileSync(process.argv[2], publicKey.export({ type: "spki", format: "pem" }));
' "$WORKDIR/key.b64" "$WORKDIR/pub.pem"

# fetch の代わり: 呼ばれた method・URL・Authorization・本文を FAKE_GH_LOG に 1 行ずつ JSON で残し、
# FAKE_GH_MODE に応じて応答する
cat > "$WORKDIR/fake-fetch.mjs" <<'EOF'
import { appendFileSync } from 'node:fs';
const mode = process.env.FAKE_GH_MODE || 'ok';
globalThis.fetch = async (url, opts = {}) => {
  const path = new URL(url).pathname;
  appendFileSync(process.env.FAKE_GH_LOG, JSON.stringify({ method: opts.method, url, auth: opts.headers?.authorization, body: opts.body ?? null }) + '\n');
  const reply = (status, json) => ({ ok: status < 300, status, json: async () => json });
  if (path === '/app') {
    if (mode === 'bad-json') {
      return { ok: true, status: 200, json: async () => JSON.parse('<html>BODY-SNIPPET-ghs_leak</html>') };
    }
    return reply(200, { slug: 'night-app' });
  }
  if (path.endsWith('/installation')) return mode === 'not-installed' ? reply(404, { message: 'Not Found' }) : reply(200, { id: 77 });
  if (path === '/app/installations/77/access_tokens') {
    return mode === 'no-token' ? reply(201, {}) : reply(201, { token: 'ghs_fake0123456789abcdef' });
  }
  if (path === '/users/night-app%5Bbot%5D') return reply(200, { id: 4242 });
  return reply(500, {});
};
EOF

# run_token <名前> <stdin のファイル> <引数...>: 出力は $C/out / $C/err、exit code は $RC
run_token() {
  C="$WORKDIR/case-$1"
  local input="$2"
  shift 2
  mkdir -p "$C"
  : > "$C/calls.jsonl"
  RC=0
  FAKE_GH_LOG="$C/calls.jsonl" node --import "$WORKDIR/fake-fetch.mjs" "$TARGET" "$@" < "$input" \
    > "$C/out" 2> "$C/err" || RC=$?
}
call() { sed -n "${1}p" "$C/calls.jsonl"; }

# --- 1〜3. 発行 ---
run_token ok "$WORKDIR/key.b64" Iv23test ymnao/example
check "ok: exit 0" eq "$RC" 0
check "ok: 1 行目は token" eq "$(sed -n 1p "$C/out")" ghs_fake0123456789abcdef
check "ok: 2 行目は bot の login と noreply のメールアドレス" \
  eq "$(sed -n 2p "$C/out")" "$(printf 'night-app[bot]\t4242+night-app[bot]@users.noreply.github.com')"
check "ok: 呼ぶのは 4 つ" eq "$(wc -l < "$C/calls.jsonl" | tr -d ' ')" 4
check "ok: installation はこの repo のもの" eq "$(call 2 | jq -r .url)" "https://api.github.com/repos/ymnao/example/installation"
check "ok: token はこの repo の 1 つだけに発行する" eq "$(call 3 | jq -c '.body | fromjson | .repositories')" '["example"]'
check "ok: 求める権限は 3 つの read だけ" \
  eq "$(call 3 | jq -c '.body | fromjson | .permissions')" '{"contents":"read","pull_requests":"read","issues":"read"}'
check "ok: bot の ID は発行した token で引く" eq "$(call 4 | jq -r .auth)" "Bearer ghs_fake0123456789abcdef"
jwt="$(call 1 | jq -r '.auth | sub("^Bearer "; "")')"
printf '%s' "$jwt" > "$C/jwt"
node -e '
const fs = require("node:fs");
const { createVerify } = require("node:crypto");
const [h, p, s] = fs.readFileSync(process.argv[1], "utf8").split(".");
const header = JSON.parse(Buffer.from(h, "base64url"));
const payload = JSON.parse(Buffer.from(p, "base64url"));
const ok = createVerify("RSA-SHA256").update(`${h}.${p}`).verify(fs.readFileSync(process.argv[2]), s, "base64url");
const now = Math.floor(Date.now() / 1000);
console.log([header.alg, payload.iss, ok, payload.exp - payload.iat <= 600, payload.iat <= now, payload.exp > now].join(" "));
' "$C/jwt" "$WORKDIR/pub.pem" > "$C/jwt-check"
check "ok: JWT は RS256、iss は Client ID、署名が通り、有効期間は 10 分以内で今を含む" \
  eq "$(cat "$C/jwt-check")" "RS256 Iv23test true true true true"
check "ok: installation 以降も同じ JWT を使う" eq "$(call 3 | jq -r .auth)" "Bearer $jwt"

# --- 4. 失敗 ---
key_body="$(head -c 40 "$WORKDIR/key.b64")"
FAKE_GH_MODE=not-installed run_token not-installed "$WORKDIR/key.b64" Iv23test ymnao/example
check "not-installed: exit 1" eq "$RC" 1
check "not-installed: stderr にパスと状態コード" contains "GET /repos/ymnao/example/installation: 404" "$C/err"
check "not-installed: stdout に何も出さない" eq "$(cat "$C/out")" ""
check "not-installed: stderr に秘密鍵を書かない" not contains "$key_body" "$C/err"
check "not-installed: stderr に JWT を書かない" not grep -q 'eyJ' "$C/err"

FAKE_GH_MODE=no-token run_token no-token "$WORKDIR/key.b64" Iv23test ymnao/example
check "no-token: 応答に token が無ければ exit 1" eq "$RC" 1
check "no-token: stdout に何も出さない" eq "$(cat "$C/out")" ""

FAKE_GH_MODE=bad-json run_token bad-json "$WORKDIR/key.b64" Iv23test ymnao/example
check "bad-json: 本文が JSON でなければ exit 1" eq "$RC" 1
check "bad-json: stderr にパスを書く" contains "GET /app: 本文を読めない" "$C/err"
check "bad-json: stderr に本文を書かない" not contains "BODY-SNIPPET" "$C/err"

printf 'not-a-key\n' > "$WORKDIR/bad.b64"
run_token bad-key "$WORKDIR/bad.b64" Iv23test ymnao/example
check "bad-key: 読めない秘密鍵は exit 1" eq "$RC" 1
check "bad-key: API を呼ばない" eq "$(wc -l < "$C/calls.jsonl" | tr -d ' ')" 0

i=0
for bad in 'ymnao/example;id' 'ymnao' '../x' 'ymnao/..' 'ymnao/.'; do
  i=$((i + 1))
  run_token "bad-repo-$i" "$WORKDIR/key.b64" Iv23test "$bad"
  check "bad repo ($bad): exit 1" eq "$RC" 1
  check "bad repo ($bad): API を呼ばない" eq "$(wc -l < "$C/calls.jsonl" | tr -d ' ')" 0
done
run_token bad-client "$WORKDIR/key.b64" 'Iv23;x' ymnao/example
check "bad client id: exit 1" eq "$RC" 1

printf '\nnight-gh-token tests: %d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
