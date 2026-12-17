#!/usr/bin/env node
//
// 夜間ランナーの Claude の認証の中継。srt の外で動き、srt の中の claude には偽の token だけを渡す (#559)
//
//   printf '%s\n%s\n' "$real_token" "$fake_token" | node night-run-relay.mjs [--limits <file>] > port.txt
//   printf '%s\n' "$real_token" | node night-run-relay.mjs --probe <file>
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
// - --limits: 応答の週間枠のヘッダー (使用率とリセット時刻) を受けるたびに、最新の値を JSON 1 行で書く (#561)。
//   CLI の rate_limit_event は 1 回の実行で 1 回しか出ないので、実行中の消費はここで追う
// - --probe: 中継はせず、最小の /v1/messages を 1 回送って週間枠のヘッダーを --limits と同じ形で書く。
//   書けたら exit 0。ヘッダーが無い・形が違う・リセット時刻が過ぎている・送れない・応答が来ない (60 秒) なら exit 1 (#561)

import http from 'node:http';
import https from 'node:https';
import { readFileSync, renameSync, writeFileSync } from 'node:fs';
import { pipeline } from 'node:stream';
import { timingSafeEqual } from 'node:crypto';

const UPSTREAM = 'api.anthropic.com';
const PROBE_TIMEOUT_MS = 60_000;
const ALLOWED_PATHS = new Set(['/v1/messages', '/v1/messages/count_tokens']);
const HOP_BY_HOP = new Set([
  'connection', 'keep-alive', 'proxy-connection', 'proxy-authorization', 'proxy-authenticate',
  'transfer-encoding', 'upgrade', 'te', 'trailer', 'host',
]);

// claude -p は turn ごとに呼ぶので、api.anthropic.com への TLS の接続を使い回す
const upstreamAgent = new https.Agent({ keepAlive: true });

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

// readLimits <応答のヘッダー>: 週間枠の使用率 (0〜1) とリセット時刻 (unix 秒)。どちらかが読めなければ null
// Why not Number() だけで見る: 空の値は 0 になり、使用率 0 として通してしまう
function readLimits(headers) {
  const u = headers['anthropic-ratelimit-unified-7d-utilization'];
  const r = headers['anthropic-ratelimit-unified-7d-reset'];
  if (typeof u !== 'string' || !/^[0-9]+(\.[0-9]+)?$/.test(u)) return null;
  if (typeof r !== 'string' || !/^[0-9]+$/.test(r)) return null;
  return { utilization: Number(u), reset: Number(r) };
}

// recordLimits <file> <応答のヘッダー> [notAfter]: 読めて、リセット時刻が notAfter より後のときだけ書く。
// 読む側が書きかけを読まないよう、別名に書いてから置き換える
function recordLimits(file, headers, notAfter = 0) {
  const limits = readLimits(headers);
  if (!file || !limits || limits.reset <= notAfter) return false;
  try {
    writeFileSync(`${file}.tmp`, `${JSON.stringify(limits)}\n`);
    renameSync(`${file}.tmp`, file);
    return true;
  } catch (err) {
    process.stderr.write(`night-run-relay: 週間枠の値を書けない (${err.code ?? ''})\n`);
    return false;
  }
}

function probe(file) {
  const [token] = readFileSync(0, 'utf8').split('\n');
  if (!token) {
    process.stderr.write('night-run-relay: stdin に token を 1 行で渡す\n');
    process.exit(1);
  }
  // Why not claude -p で 1 turn 走らせる: srt と設定ディレクトリの用意が要り、CLI の system prompt の分だけ枠も使う。
  // OAuth の token で /v1/messages を直接呼ぶので、CLI と同じ beta ヘッダーと system の 1 行目を付ける
  const body = JSON.stringify({
    model: 'claude-haiku-4-5',
    max_tokens: 1,
    system: "You are Claude Code, Anthropic's official CLI for Claude.",
    messages: [{ role: 'user', content: '.' }],
  });
  const req = https.request(
    {
      host: UPSTREAM,
      port: 443,
      method: 'POST',
      path: '/v1/messages',
      headers: {
        authorization: `Bearer ${token}`,
        'anthropic-version': '2023-06-01',
        'anthropic-beta': 'oauth-2025-04-20',
        'content-type': 'application/json',
        'content-length': Buffer.byteLength(body),
      },
    },
    (res) => {
      log('POST', '/v1/messages (probe)', res.statusCode);
      res.resume();
      // 状態コードではなくヘッダーが読めたかで決める (枠を使い切った 429 にもヘッダーが付けば、上限の判定で止まる)。
      // 過ぎたリセット時刻は上限 100% に読めてしまうので、着手の前の値としては受けない (実行中にまたぐのは正当)
      process.exitCode = recordLimits(file, res.headers, Math.floor(Date.now() / 1000)) ? 0 : 1;
    },
  );
  // 応答が来ないまま待つと、night-batch.sh がロックを握ったまま次の夜も動かない
  req.setTimeout(PROBE_TIMEOUT_MS, () => req.destroy(Object.assign(new Error('timeout'), { code: 'ETIMEDOUT' })));
  req.on('error', (err) => {
    log('POST', '/v1/messages (probe)', `upstream-error ${err.code ?? ''}`);
    // ヘッダーを読んだ後に本文の途中で切れた回は、読んだ結果を採る
    process.exitCode ??= 1;
  });
  req.end(body);
}

function serve(limitsFile) {
  const [real, fake] = readFileSync(0, 'utf8').split('\n');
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
      { host: UPSTREAM, port: 443, method: 'POST', path: path + url.search, headers, agent: upstreamAgent },
      (up) => {
        log(req.method, path, up.statusCode);
        // 書けなかった回は前の値が残り、night-run.sh の見張りはそれで判定する。どの応答にヘッダーが付くかを
        // 実機で確かめるため、/v1/messages で読めなかった回を残す
        if (limitsFile && !recordLimits(limitsFile, up.headers) && path === '/v1/messages') {
          log(req.method, path, 'no-limits');
        }
        const out = {};
        for (const [name, value] of Object.entries(up.headers)) {
          if (!HOP_BY_HOP.has(name)) out[name] = value;
        }
        res.writeHead(up.statusCode, out);
        // Why not up.pipe(res): 上流が途中で閉じても res を終えず、claude が応答を待ち続ける
        pipeline(up, res, (err) => {
          if (err) log(req.method, path, `stream-error ${err.code ?? ''}`);
        });
      },
    );
    upstream.on('error', (err) => {
      if (res.headersSent) {
        log(req.method, path, `upstream-error ${err.code ?? ''}`);
        res.destroy();
      } else {
        deny(res, req.method, path, 502);
      }
    });
    // claude が応答の途中で切ったら、上流も止める
    res.on('close', () => {
      if (!res.writableFinished) upstream.destroy();
    });
    req.pipe(upstream);
  });

  server.listen(0, '127.0.0.1', () => {
    process.stdout.write(`${server.address().port}\n`);
  });
}

const args = process.argv.slice(2);
if (args[0] === '--probe' && args.length === 2) {
  probe(args[1]);
} else if (args.length === 0 || (args[0] === '--limits' && args.length === 2)) {
  serve(args[1]);
} else {
  process.stderr.write('night-run-relay: 引数は --probe <file> か --limits <file> か無し\n');
  process.exit(1);
}
