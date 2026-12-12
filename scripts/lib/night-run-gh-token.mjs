#!/usr/bin/env node
//
// 夜間ランナーの GitHub App の installation token を発行する (#567)
//
//   printf '%s\n' "$app_key_base64" | node night-run-gh-token.mjs <client_id> <owner/repo>
//
// - stdin の 1 行目が App の秘密鍵 (PEM) を base64 にしたもの。引数や環境変数では受けない
//   (同じ user の他のプロセスから ps で読めるため)。Keychain には 1 行で置くので base64 にしてある
// - stdout の 1 行目が token、2 行目が App の bot の login と commit 用のメールアドレス (タブ区切り)
// - token は <owner/repo> の 1 つだけに、Contents・Pull requests・Issues の read に絞って発行する。
//   寿命は 1 時間 (GitHub の仕様)。App 自身も読み取りだけの権限で作る (#567) ので、ここで write を求めると拒否される
// - 失敗したら stderr に API のパスと状態コードだけを書いて exit 1。応答の本文と token は書かない

import { readFileSync } from 'node:fs';
import { createPrivateKey, createSign } from 'node:crypto';

const API = 'https://api.github.com';
const PERMISSIONS = { contents: 'read', pull_requests: 'read', issues: 'read' };

function die(msg) {
  process.stderr.write(`night-run-gh-token: ${msg}\n`);
  process.exit(1);
}

function b64url(s) {
  return Buffer.from(s).toString('base64url');
}

const [clientId, repo] = process.argv.slice(2);
if (!clientId || !/^[A-Za-z0-9.]+$/.test(clientId) || !repo || !/^[A-Za-z0-9-]+\/[A-Za-z0-9_.-]+$/.test(repo)) {
  die('usage: night-run-gh-token.mjs <client_id> <owner/repo> (秘密鍵の base64 は stdin)');
}
const [owner, name] = repo.split('/');
if (name === '.' || name === '..') die('repo の名前を扱えない');

let key;
try {
  const pem = Buffer.from(readFileSync(0, 'utf8').split('\n')[0].trim(), 'base64').toString('utf8');
  key = createPrivateKey(pem);
} catch {
  die('stdin の秘密鍵を読めない (PEM を base64 にした 1 行を渡す)');
}

// iat を 60 秒戻し、exp を 10 分以内にするのは GitHub の JWT の要件
// (https://docs.github.com/en/apps/creating-github-apps/authenticating-with-a-github-app/generating-a-json-web-token-jwt-for-a-github-app)
const now = Math.floor(Date.now() / 1000);
const unsigned = `${b64url(JSON.stringify({ alg: 'RS256', typ: 'JWT' }))}.${b64url(
  JSON.stringify({ iat: now - 60, exp: now + 540, iss: clientId }),
)}`;
const jwt = `${unsigned}.${createSign('RSA-SHA256').update(unsigned).sign(key, 'base64url')}`;

async function call(method, path, auth, body) {
  let res;
  try {
    res = await fetch(`${API}${path}`, {
      method,
      headers: {
        accept: 'application/vnd.github+json',
        authorization: `Bearer ${auth}`,
        'user-agent': 'night-run',
        'x-github-api-version': '2022-11-28',
        ...(body ? { 'content-type': 'application/json' } : {}),
      },
      body: body ? JSON.stringify(body) : undefined,
      signal: AbortSignal.timeout(30000),
    });
  } catch {
    die(`${method} ${path}: 届かない`);
  }
  if (!res.ok) die(`${method} ${path}: ${res.status}`);
  try {
    return await res.json();
  } catch {
    // 本文は token を含みうるので出さない
    die(`${method} ${path}: 本文を読めない`);
  }
}

const app = await call('GET', '/app', jwt);
const installation = await call('GET', `/repos/${owner}/${name}/installation`, jwt);
const issued = await call('POST', `/app/installations/${installation.id}/access_tokens`, jwt, {
  repositories: [name],
  permissions: PERMISSIONS,
});
if (typeof issued.token !== 'string' || !issued.token || typeof app.slug !== 'string') {
  die('応答の形が想定と違う');
}
const login = `${app.slug}[bot]`;
const bot = await call('GET', `/users/${encodeURIComponent(login)}`, issued.token);
if (typeof bot.id !== 'number') die('応答の形が想定と違う');
process.stdout.write(`${issued.token}\n${login}\t${bot.id}+${login}@users.noreply.github.com\n`);
