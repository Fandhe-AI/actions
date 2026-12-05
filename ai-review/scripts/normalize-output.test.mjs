// normalize-output.mjs の単体テスト（node --test。ネットワーク・gh は使わない）。
// antigravity（agy -p --output-format json --json-schema）の結果オブジェクトは、試験（Fandhe-AI/actions#385）で
// 記録した形（status・finished_reason・num_turns・denied_actions・structured_output）に合わせる。
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const script = join(dirname(fileURLToPath(import.meta.url)), 'normalize-output.mjs');

function normalize(provider, raw) {
  const dir = mkdtempSync(join(tmpdir(), 'ai-review-normalize-'));
  try {
    const rawPath = join(dir, 'raw');
    const outPath = join(dir, 'out.json');
    writeFileSync(rawPath, raw);
    const r = spawnSync(process.execPath, [script, provider, rawPath, outPath], { encoding: 'utf8' });
    let out = null;
    try { out = JSON.parse(readFileSync(outPath, 'utf8')); } catch { /* 書かれていない */ }
    return { status: r.status, stdout: r.stdout, stderr: r.stderr, out };
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}

const review = {
  summary: '1 件の指摘',
  review_completed: true,
  findings: [{ priority: 'P1', title: 'ゼロ除算', location: 'calc.py:5', path: 'calc.py', line: 5, detail: '空のリストで落ちる' }],
  resolved_threads: ['PRRT_abc'],
};

// agy の出力（1 行の JSON）。conversation_id・response は正規化の結果にもログにも出さない
const agy = (overrides = {}) => JSON.stringify({
  conversation_id: 'conv-should-not-leak',
  status: 'SUCCESS',
  response: 'RESPONSE-BODY-SHOULD-NOT-LEAK',
  duration_seconds: 12.3,
  num_turns: 1,
  finished_reason: null,
  denied_actions: [],
  structured_output: review,
  json_schema: { type: 'object' },
  usage: { input_tokens: 1, output_tokens: 1 },
  ...overrides,
}) + '\n';

test('antigravity: status SUCCESS と structured_output を他の provider と同じ形に正規化する', () => {
  const r = normalize('antigravity', agy());
  assert.equal(r.status, 0, r.stderr);
  assert.deepEqual(r.out, review);
  assert.doesNotMatch(JSON.stringify(r.out), /conv-should-not-leak|RESPONSE-BODY/);
});

test('antigravity: 指摘 0 件も完了として正規化する', () => {
  const r = normalize('antigravity', agy({ structured_output: { summary: 'なし', review_completed: true, findings: [] } }));
  assert.equal(r.status, 0, r.stderr);
  assert.deepEqual(r.out, { summary: 'なし', review_completed: true, findings: [], resolved_threads: [] });
});

test('antigravity: 終了コード 0 でも status が SUCCESS でなければ CLI のエラー（exit 2）', () => {
  for (const status of ['ERROR', 'CANCELED', 'INTERRUPTED', 'INVALID', 'WAITING', 'RUNNING', undefined]) {
    const r = normalize('antigravity', agy({ status, finished_reason: 'error', error: 'authentication failed or timed out' }));
    assert.equal(r.status, 2, `status=${status}`);
    assert.equal(r.out, null);
    assert.match(r.stderr, /antigravity がエラー応答/);
    assert.doesNotMatch(r.stderr, /conv-should-not-leak|RESPONSE-BODY/);
  }
});

test('antigravity: structured_output が無い・object でなければ response へ倒さず exit 2', () => {
  for (const so of [undefined, null, 'text', ['a'], 1]) {
    const r = normalize('antigravity', agy({ structured_output: so, response: JSON.stringify(review) }));
    assert.equal(r.status, 2, `structured_output=${JSON.stringify(so)}`);
    assert.equal(r.out, null);
  }
});

test('antigravity: 一時エラーの判定に使えるよう error の要約をログへ出す', () => {
  const r = normalize('antigravity', agy({ status: 'ERROR', error: 'RESOURCE_EXHAUSTED: quota', structured_output: undefined }));
  assert.equal(r.status, 2);
  assert.match(r.stderr, /RESOURCE_EXHAUSTED/);
});

test('antigravity: JSON でない出力は exit 2', () => {
  assert.equal(normalize('antigravity', 'not json').status, 2);
  assert.equal(normalize('antigravity', '').status, 2);
});

test('antigravity: 契約に合わない structured_output は未完了の結果へ置き換える（fail-closed）', () => {
  const r = normalize('antigravity', agy({ structured_output: { summary: 'x', review_completed: true, findings: [{ priority: 'P9', title: 't', detail: 'd' }] } }));
  assert.equal(r.status, 0);
  assert.equal(r.out.review_completed, false);
  assert.deepEqual(r.out.findings, []);
});
