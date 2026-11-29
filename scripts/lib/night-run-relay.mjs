#!/usr/bin/env node
//
// 夜間ランナーの Claude の認証の中継。srt の外で動き、srt の中の claude には偽の token だけを渡す (#559)
//
//   printf '%s\n%s\n' "$real_token" "$fake_token" | node night-run-relay.mjs > port.txt
//
// - stdin の 1 行目が本物の token、2 行目が中に渡す偽の token。どちらも引数や環境変数では受けない
//   (同じ user の他のプロセスから ps で読めるため)
// - 127.0.0.1 の空きポートで待ち、ポート番号を stdout に 1 行書く
// - Authorization が偽の token のリクエストだけを、本物の token に差し替えて api.anthropic.com へ送る。
//   差し替えるのはヘッダーだけで、本文には触らない (本文の中の偽の token を本物にすると、モデルの文脈に
//   本物が入る。docs/night-runner-isolation.md の「資格情報」)
// - 通すのは POST の /v1/messages と /v1/messages/count_tokens だけ。それ以外は 403 にして path を
//   stderr に残す (token で別の資格情報を作る API などに届かせないため)
// - stderr にはメソッド・path・状態コードだけを書く。ヘッダーと本文は書かない

import http from 'node:http';
import https from 'node:https';
import { timingSafeEqual } from 'node:crypto';

const UPSTREAM = 'api.anthropic.com';
const ALLOWED_PATHS = new Set(['/v1/messages', '/v1/messages/count_tokens']);
const HOP_BY_HOP = new Set([
  'connection', 'keep-alive', 'proxy-connection', 'proxy-authorization', 'proxy-authenticate',
  'transfer-encoding', 'upgrade', 'te', 'trailer', 'host',
]);

function readStdin() {
  return new Promise((resolve, reject) => {
    let data = '';
    process.stdin.setEncoding('utf8');
    process.stdin.on('data', (chunk) => { data += chunk; });
    process.stdin.on('end', () => resolve(data));
    process.stdin.on('error', reject);
  });
}

function log(method, path, status) {
  process.stderr.write(`${new Date().toISOString()} ${method} ${path} ${status}\n`);
}

function sameSecret(a, b) {
  const x = Buffer.from(a);
  const y = Buffer.from(b);
  return x.length === y.length && timingSafeEqual(x, y);
}

function deny(res, method, path, status) {
  log(method, path, status);
  res.writeHead(status, { 'content-type': 'text/plain' });
  res.end(`night-run-relay: ${status}\n`);
}

const [real, fake] = (await readStdin()).split('\n');
if (!real || !fake || real === fake) {
  process.stderr.write('night-run-relay: stdin に本物と偽の token を 1 行ずつ渡す\n');
  process.exit(1);
}

const server = http.createServer((req, res) => {
  // srt の proxy を通ると absolute-form (http://127.0.0.1:port/...) で届くことがあるので、URL として読む
  let url;
  try {
    url = new URL(req.url, 'http://relay.invalid');
  } catch {
    deny(res, req.method, '(unparsable)', 400);
    return;
  }
  const path = url.pathname;
  if (req.method !== 'POST' || !ALLOWED_PATHS.has(path)) {
    deny(res, req.method, path, 403);
    return;
  }
  if (!sameSecret(req.headers.authorization ?? '', `Bearer ${fake}`)) {
    deny(res, req.method, path, 401);
    return;
  }

  const headers = {};
  for (const [name, value] of Object.entries(req.headers)) {
    if (!HOP_BY_HOP.has(name) && name !== 'authorization' && name !== 'x-api-key') headers[name] = value;
  }
  headers.authorization = `Bearer ${real}`;

  const upstream = https.request(
    { host: UPSTREAM, port: 443, method: 'POST', path: path + url.search, headers },
    (up) => {
      log(req.method, path, up.statusCode);
      const out = {};
      for (const [name, value] of Object.entries(up.headers)) {
        if (!HOP_BY_HOP.has(name)) out[name] = value;
      }
      res.writeHead(up.statusCode, out);
      up.pipe(res);
    },
  );
  upstream.on('error', (err) => {
    log(req.method, path, `upstream-error ${err.code ?? ''}`);
    if (res.headersSent) res.destroy();
    else deny(res, req.method, path, 502);
  });
  req.on('aborted', () => upstream.destroy());
  req.pipe(upstream);
});

server.listen(0, '127.0.0.1', () => {
  process.stdout.write(`${server.address().port}\n`);
});
