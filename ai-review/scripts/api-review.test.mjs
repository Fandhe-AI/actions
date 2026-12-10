// api-review.mjs の単体テスト（node --test。ローカルの HTTP サーバーだけを使い、外部へは接続しない）。
// 要求の送り方（#459: fetch の 300 秒のヘッダー待ちを避けるため node:http(s) で送る）を確かめる。
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { spawn, spawnSync } from 'node:child_process';
import { createServer } from 'node:http';
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const script = join(dirname(fileURLToPath(import.meta.url)), 'api-review.mjs');

const reply = JSON.stringify({
  model: 'test-model',
  choices: [{ finish_reason: 'stop', message: { content: '{"summary":"ok"}' } }],
  usage: { prompt_tokens: 1, completion_tokens: 1 },
});

// handler(req, res, body) で応答するサーバーを立て、受けた要求を記録する
async function serve(handler) {
  const requests = [];
  const server = createServer((req, res) => {
    const chunks = [];
    req.on('data', c => chunks.push(c));
    req.on('end', () => {
      const body = Buffer.concat(chunks).toString('utf8');
      requests.push({ method: req.method, url: req.url, headers: req.headers, body });
      handler(req, res, body);
    });
  });
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
  const { port } = server.address();
  return {
    url: `http://127.0.0.1:${port}/v1`,
    requests,
    close: () => new Promise(resolve => server.close(resolve)),
  };
}

// api-review.mjs を子プロセスで動かす（サーバーが応答できるよう非同期で待つ）
async function run(baseUrl, extraEnv = {}) {
  const dir = mkdtempSync(join(tmpdir(), 'ai-review-api-'));
  try {
    const input = join(dir, 'in');
    mkdirSync(input);
    writeFileSync(join(dir, 'prompt.md'), 'レビューしてください');
    writeFileSync(join(dir, 'schema.json'), '{}');
    writeFileSync(join(input, 'pr.diff'), 'diff --git a/x b/x\n');
    writeFileSync(join(input, 'changed-files.txt'), 'x\n');
    writeFileSync(join(input, 'meta.json'), JSON.stringify({ base_sha: 'b', head_sha: 'h', merge_base: 'm', context_lines: 3 }));
    const outPath = join(dir, 'out.txt');
    const child = spawn(
      process.execPath,
      [script, join(dir, 'prompt.md'), input, join(dir, 'schema.json'), outPath],
      {
        env: {
          PATH: process.env.PATH,
          AI_REVIEW_API_BASE_URL: baseUrl,
          AI_REVIEW_MODEL: 'test-model',
          AI_REVIEW_API_KEY: 'test-key',
          AI_REVIEW_RESPONSE_FORMAT: 'none',
          AI_REVIEW_REQUEST_TIMEOUT_SECONDS: '60',
          ...extraEnv,
        },
      },
    );
    let stdout = '';
    let stderr = '';
    child.stdout.on('data', c => (stdout += c));
    child.stderr.on('data', c => (stderr += c));
    const status = await new Promise(resolve => child.on('close', resolve));
    let out = null;
    try {
      out = readFileSync(outPath, 'utf8');
    } catch {
      /* 書かれていない */
    }
    return { status, stdout, stderr, out };
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}

test('応答ヘッダーが遅くても応答を書き出す', async () => {
  const srv = await serve((_req, res) => {
    setTimeout(() => {
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end(reply);
    }, 1500);
  });
  try {
    const r = await run(srv.url);
    assert.equal(r.status, 0, r.stderr);
    assert.equal(r.out, '{"summary":"ok"}');
    assert.equal(srv.requests.length, 1);
    const [req] = srv.requests;
    assert.equal(req.method, 'POST');
    assert.equal(req.url, '/v1/chat/completions');
    assert.equal(req.headers.authorization, 'Bearer test-key');
    assert.equal(req.headers['content-type'], 'application/json');
    const sent = JSON.parse(req.body);
    assert.equal(sent.model, 'test-model');
    assert.equal(sent.stream, false);
  } finally {
    await srv.close();
  }
});

test('5xx は unexpected status で失敗する', async () => {
  const srv = await serve((_req, res) => {
    res.writeHead(503, 'Service Unavailable');
    res.end('busy');
  });
  try {
    const r = await run(srv.url);
    assert.equal(r.status, 1);
    assert.match(r.stderr, /unexpected status 503 Service Unavailable: busy/);
    assert.equal(r.out, null);
  } finally {
    await srv.close();
  }
});

test('リダイレクトには従わず、転送先へ要求を送らない', async () => {
  const target = await serve((_req, res) => {
    res.writeHead(200, { 'content-type': 'application/json' });
    res.end(reply);
  });
  const srv = await serve((_req, res) => {
    res.writeHead(307, { location: `${target.url}/chat/completions` });
    res.end();
  });
  try {
    const r = await run(srv.url);
    assert.equal(r.status, 1);
    assert.match(r.stderr, /unexpected status 307/);
    assert.equal(target.requests.length, 0);
    assert.equal(r.out, null);
  } finally {
    await srv.close();
    await target.close();
  }
});

test('本文の途中で接続が切れたら error sending request で失敗する', async () => {
  const srv = await serve((_req, res) => {
    res.writeHead(200, { 'content-type': 'application/json', 'content-length': '1000' });
    res.write('{"model":');
    setTimeout(() => res.socket.destroy(), 100);
  });
  try {
    const r = await run(srv.url);
    assert.equal(r.status, 1);
    assert.match(r.stderr, /error sending request: /);
    assert.equal(r.out, null);
  } finally {
    await srv.close();
  }
});

test('chunked の本文が終端なしで切れたら error sending request で失敗する', async () => {
  const srv = await serve((_req, res) => {
    res.writeHead(200, { 'content-type': 'application/json' });
    res.write(reply.slice(0, 20));
    setTimeout(() => res.socket.destroy(), 100);
  });
  try {
    const r = await run(srv.url);
    assert.equal(r.status, 1);
    assert.match(r.stderr, /error sending request: /);
    assert.equal(r.out, null);
  } finally {
    await srv.close();
  }
});

test('http / https 以外の送信先は送らずに失敗する', async () => {
  const r = await run('ftp://127.0.0.1/v1');
  assert.equal(r.status, 1);
  assert.match(r.stderr, /error sending request: Error: unsupported protocol ftp:/);
});

test('資格情報入りの URL へは送らずに失敗する', async () => {
  const srv = await serve((_req, res) => {
    res.writeHead(200, { 'content-type': 'application/json' });
    res.end(reply);
  });
  try {
    const r = await run(srv.url.replace('http://', 'http://user:pw@'));
    assert.equal(r.status, 1);
    assert.match(r.stderr, /error sending request: Error: credentials in URL are not allowed/);
    assert.equal(srv.requests.length, 0);
  } finally {
    await srv.close();
  }
});

test('先頭に BOM がある応答も読める', async () => {
  const srv = await serve((_req, res) => {
    res.writeHead(200, { 'content-type': 'application/json' });
    res.end('\uFEFF' + reply);
  });
  try {
    const r = await run(srv.url);
    assert.equal(r.status, 0, r.stderr);
    assert.equal(r.out, '{"summary":"ok"}');
    assert.equal(srv.requests[0].headers['accept-encoding'], 'identity');
  } finally {
    await srv.close();
  }
});

// ---- AI_REVIEW_REDACT_ERRORS=1（設定ファイル方式）: 接続先・例外の本文・応答本文を出さない ----

test('REDACT_ERRORS=1: 接続の失敗は例外の名前とコードだけを出し、接続先の IP・ポートを出さない', async () => {
  // 一度 listen して閉じたポート（接続は拒否される）
  const srv = await serve(() => {});
  const port = new URL(srv.url).port;
  await srv.close();
  const r = await run(srv.url, { AI_REVIEW_REDACT_ERRORS: '1' });
  assert.equal(r.status, 1);
  assert.match(r.stderr, /^error sending request: Error ECONNREFUSED\n$/);
  assert.doesNotMatch(r.stdout + r.stderr, /127\.0\.0\.1/);
  assert.doesNotMatch(r.stdout + r.stderr, new RegExp(port));
  // 既定（未設定）は今までどおり例外の本文を出す
  const plain = await run(srv.url);
  assert.equal(plain.status, 1);
  assert.match(plain.stderr, /error sending request: Error: connect ECONNREFUSED 127\.0\.0\.1:/);
});

test('REDACT_ERRORS=1: 非 2xx はステータスコードだけを出し、応答本文を出さない', async () => {
  const srv = await serve((_req, res) => {
    res.writeHead(500, 'Internal Server Error');
    res.end('upstream http://127.0.0.1:1/v1 BODY-SHOULD-NOT-LEAK');
  });
  try {
    const r = await run(srv.url, { AI_REVIEW_REDACT_ERRORS: '1' });
    assert.equal(r.status, 1);
    assert.match(r.stderr, /^unexpected status 500\n$/);
    assert.doesNotMatch(r.stdout + r.stderr, /BODY-SHOULD-NOT-LEAK|Internal Server Error|127\.0\.0\.1/);
  } finally {
    await srv.close();
  }
});

test('REDACT_ERRORS=1: 送信前の失敗（資格情報入りの URL）も例外の本文を出さない', async () => {
  const srv = await serve((_req, res) => {
    res.writeHead(200, { 'content-type': 'application/json' });
    res.end(reply);
  });
  try {
    const r = await run(srv.url.replace('http://', 'http://user:pw@'), { AI_REVIEW_REDACT_ERRORS: '1' });
    assert.equal(r.status, 1);
    assert.match(r.stderr, /^error sending request: Error\n$/);
    assert.doesNotMatch(r.stderr, /credentials|user|127\.0\.0\.1/);
    assert.equal(srv.requests.length, 0);
  } finally {
    await srv.close();
  }
});

test('REDACT_ERRORS=1: 成功時の行は要求した model を出し、応答の model を出さない', async () => {
  const srv = await serve((_req, res) => {
    res.writeHead(200, { 'content-type': 'application/json' });
    res.end(JSON.stringify({ ...JSON.parse(reply), model: 'upstream/127.0.0.1:1/SHOULD-NOT-LEAK' }));
  });
  try {
    const r = await run(srv.url, { AI_REVIEW_REDACT_ERRORS: '1' });
    assert.equal(r.status, 0, r.stderr);
    assert.match(r.stdout, /API 応答を受信しました（model="test-model" /);
    assert.doesNotMatch(r.stdout + r.stderr, /SHOULD-NOT-LEAK|127\.0\.0\.1/);
    // 既定（未設定）は今までどおり応答の model を出す
    const plain = await run(srv.url);
    assert.equal(plain.status, 0, plain.stderr);
    assert.match(plain.stdout, /model="upstream\/127\.0\.0\.1:1\/SHOULD-NOT-LEAK"/);
  } finally {
    await srv.close();
  }
});

test('REDACT_ERRORS=1: 本文が無いときの finish_reason は既知の値だけ出し、それ以外は unknown にする', async () => {
  const finish = `stop<!-- http://127.0.0.1:1/ -->${'a'.repeat(60)}`;
  let reason = finish;
  const srv = await serve((_req, res) => {
    res.writeHead(200, { 'content-type': 'application/json' });
    res.end(JSON.stringify({ choices: [{ finish_reason: reason, message: { content: '' } }] }));
  });
  try {
    const r = await run(srv.url, { AI_REVIEW_REDACT_ERRORS: '1' });
    assert.equal(r.status, 1);
    assert.match(r.stderr, /finish_reason=unknown）/);
    assert.doesNotMatch(r.stderr, /127\.0\.0\.1|<!--|aaaa/);
    // 英数字だけの値（内部のホスト名など）も既知の値でなければ出さない
    reason = 'llmhost01';
    const host = await run(srv.url, { AI_REVIEW_REDACT_ERRORS: '1' });
    assert.match(host.stderr, /finish_reason=unknown）/);
    assert.doesNotMatch(host.stderr, /llmhost01/);
    // 既知の値はそのまま出す
    reason = 'content_filter';
    const known = await run(srv.url, { AI_REVIEW_REDACT_ERRORS: '1' });
    assert.match(known.stderr, /finish_reason=content_filter）/);
    // 文字列でない値も unknown にする
    for (const v of [{ host: 'llmhost01' }, 123]) {
      reason = v;
      const odd = await run(srv.url, { AI_REVIEW_REDACT_ERRORS: '1' });
      assert.match(odd.stderr, /finish_reason=unknown）/);
      assert.doesNotMatch(odd.stderr, /llmhost01|123/);
    }
    reason = finish;
    // 既定（未設定）は今までどおり JSON の文字列で出す
    const plain = await run(srv.url);
    assert.equal(plain.status, 1);
    assert.ok(plain.stderr.includes(`finish_reason=${JSON.stringify(finish)}`), plain.stderr);
  } finally {
    await srv.close();
  }
});

test('usage のトークン数は 0 以上の整数だけを出し、それ以外は ? にする', async () => {
  const srv = await serve((_req, res) => {
    res.writeHead(200, { 'content-type': 'application/json' });
    res.end(
      JSON.stringify({
        ...JSON.parse(reply),
        usage: {
          prompt_tokens: 'llmhost01.internal',
          completion_tokens: { host: 'llmhost01' },
          prompt_tokens_details: { cached_tokens: 'llmhost01' },
          completion_tokens_details: { reasoning_tokens: Number.MAX_SAFE_INTEGER + 1 },
        },
      }),
    );
  });
  try {
    for (const extra of [{ AI_REVIEW_REDACT_ERRORS: '1' }, {}]) {
      const r = await run(srv.url, extra);
      assert.equal(r.status, 0, r.stderr);
      assert.match(r.stdout, /prompt_tokens=\? completion_tokens=\?）/);
      assert.doesNotMatch(r.stdout + r.stderr, /llmhost01/);
      assert.doesNotMatch(r.stdout, /cached_input=|reasoning=|input=|output=/);
    }
  } finally {
    await srv.close();
  }
});

// ---- finish_reason（stop 以外は本文が JSON として読めても未完了） ----

const normalizeScript = join(dirname(fileURLToPath(import.meta.url)), 'normalize-output.mjs');

// 結果を normalize-output.mjs に通す（workflow と同じ順。未完了のまま残ることを確かめる）
function normalize(raw) {
  const dir = mkdtempSync(join(tmpdir(), 'ai-review-norm-'));
  try {
    const rawPath = join(dir, 'raw.txt');
    const outPath = join(dir, 'out.json');
    writeFileSync(rawPath, raw);
    const r = spawnSync(process.execPath, [normalizeScript, 'openai-compatible', rawPath, outPath], { encoding: 'utf8' });
    assert.equal(r.status, 0, r.stderr);
    return JSON.parse(readFileSync(outPath, 'utf8'));
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}

const completeJson = JSON.stringify({ summary: 'MODEL-OUTPUT', review_completed: true, findings: [], resolved_threads: [] });

test('finish_reason=length は本文が JSON として読めても未完了の結果を書き、本文を書き出さない', async () => {
  const srv = await serve((_req, res) => {
    res.writeHead(200, { 'content-type': 'application/json' });
    res.end(
      JSON.stringify({
        model: 'test-model',
        choices: [{ finish_reason: 'length', message: { content: completeJson } }],
        usage: { prompt_tokens: 10, completion_tokens: 20, completion_tokens_details: { reasoning_tokens: 15 } },
      }),
    );
  });
  try {
    for (const extra of [{ AI_REVIEW_REDACT_ERRORS: '1' }, {}]) {
      const r = await run(srv.url, extra);
      assert.equal(r.status, 0, r.stderr);
      const result = JSON.parse(r.out);
      assert.equal(result.review_completed, false);
      assert.deepEqual(result.findings, []);
      assert.match(result.summary, /finish_reason=length/);
      assert.doesNotMatch(r.out, /MODEL-OUTPUT/);
      assert.match(r.stderr, /::warning::API 応答が完了していません（finish_reason=length）/);
      // 途中で終わった応答でも usage は出す（reasoning を含む。finish_reason は REDACT_ERRORS=1 なら既知の値、無ければ JSON の文字列）
      assert.match(r.stdout, /API 応答を受信しました（model="test-model" finish_reason=("length"|length) prompt_tokens=10 completion_tokens=20）/);
      assert.match(r.stdout, /AI レビューのトークン: provider=openai-compatible input=10 output=20 reasoning=15 turns=1/);
      // workflow と同じく normalize-output.mjs に通しても未完了のまま
      assert.equal(normalize(r.out).review_completed, false);
    }
  } finally {
    await srv.close();
  }
});

test('finish_reason が stop 以外・無い応答は未完了にし、summary には既知の値だけを入れる', async () => {
  let reason;
  const srv = await serve((_req, res) => {
    res.writeHead(200, { 'content-type': 'application/json' });
    const choice = { message: { content: completeJson } };
    if (reason !== undefined) choice.finish_reason = reason;
    res.end(JSON.stringify({ choices: [choice], usage: { prompt_tokens: 1, completion_tokens: 1 } }));
  });
  try {
    for (const [value, shown] of [
      ['content_filter', 'content_filter'],
      ['tool_calls', 'tool_calls'],
      [null, 'unknown'],
      [undefined, 'unknown'],
      ['llmhost01<!-- x -->', 'unknown'],
      [{ host: 'llmhost01' }, 'unknown'],
    ]) {
      reason = value;
      // REDACT_ERRORS が無くても、PR コメントに出る summary には未知の値を入れない
      const r = await run(srv.url);
      assert.equal(r.status, 0, r.stderr);
      const result = JSON.parse(r.out);
      assert.equal(result.review_completed, false, String(value));
      assert.ok(result.summary.includes(`finish_reason=${shown}）`), result.summary);
      assert.doesNotMatch(r.out, /MODEL-OUTPUT|llmhost01/);
    }
  } finally {
    await srv.close();
  }
});

test('finish_reason=stop は本文を書き出し、受信の行に finish_reason・トークンの行に reasoning を出す', async () => {
  const srv = await serve((_req, res) => {
    res.writeHead(200, { 'content-type': 'application/json' });
    res.end(
      JSON.stringify({
        model: 'test-model',
        choices: [{ finish_reason: 'stop', message: { content: completeJson } }],
        usage: {
          prompt_tokens: 100,
          completion_tokens: 30,
          prompt_tokens_details: { cached_tokens: 40 },
          completion_tokens_details: { reasoning_tokens: 25 },
        },
      }),
    );
  });
  try {
    const r = await run(srv.url, { AI_REVIEW_REDACT_ERRORS: '1' });
    assert.equal(r.status, 0, r.stderr);
    assert.equal(r.out, completeJson);
    assert.doesNotMatch(r.stderr, /::warning::/);
    assert.match(r.stdout, /API 応答を受信しました（model="test-model" finish_reason=stop prompt_tokens=100 completion_tokens=30）/);
    assert.match(r.stdout, /AI レビューのトークン: provider=openai-compatible input=100 cached_input=40 output=30 reasoning=25 turns=1/);
    assert.equal(normalize(r.out).review_completed, true);
  } finally {
    await srv.close();
  }
});
