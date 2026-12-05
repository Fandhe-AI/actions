// usage-summary.mjs の単体テスト（node --test）。数値だけを出し、本文・ID・不正なキーを出さないことを確かめる。
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { formatLine, maskMessage, summarize } from './usage-summary.mjs';

const script = join(dirname(fileURLToPath(import.meta.url)), 'usage-summary.mjs');
const jsonl = events => events.map(e => JSON.stringify(e)).join('\n') + '\n';

test('codex: turn.completed の usage を足し合わせ、ツールの呼び出しを数える', () => {
  const lines = summarize('codex', jsonl([
    { type: 'thread.started', thread_id: 'THREAD-ID' },
    { type: 'item.completed', item: { type: 'command_execution', command: 'cat a', aggregated_output: 'BODY' } },
    { type: 'item.completed', item: { type: 'command_execution', command: 'cat b', aggregated_output: 'BODY' } },
    { type: 'item.completed', item: { type: 'reasoning', text: 'THINKING' } },
    { type: 'item.completed', item: { type: 'agent_message', text: 'MESSAGE' } },
    { type: 'turn.completed', usage: { input_tokens: 100, cached_input_tokens: 40, output_tokens: 20, reasoning_output_tokens: 10 } },
    { type: 'turn.completed', usage: { input_tokens: 5, cached_input_tokens: 0, output_tokens: 1, reasoning_output_tokens: 0 } },
  ]));
  assert.deepEqual(lines, ['AI レビューのトークン: provider=codex input=105 cached_input=40 output=21 reasoning=10 turns=2 tool_calls=2']);
});

test('codex: error・turn.failed のメッセージを 1 行ずつ出す（一時エラーの判定用）', () => {
  const lines = summarize('codex', jsonl([
    { type: 'error', message: 'stream disconnected\nbefore completion' },
    { type: 'turn.failed', error: { message: 'unexpected status 503 Service Unavailable' } },
  ]));
  assert.equal(lines[0], 'codex error: stream disconnected before completion');
  assert.equal(lines[1], 'codex error: unexpected status 503 Service Unavailable');
  assert.equal(lines[2], 'AI レビューのトークン: provider=codex tool_calls=0');
});

test('codex: エラーのメッセージの ID・メールアドレスを伏せ、ステータスは残す', () => {
  const [line] = summarize('codex', jsonl([
    { type: 'error', message: 'unexpected status 429 Too Many Requests: org-AbCdEf1234567890 req_0123456789abcdef user-xyzXYZ12345678 for someone@example.com' },
  ]));
  assert.equal(line, 'codex error: unexpected status 429 Too Many Requests: [REDACTED_ID] [REDACTED_ID] [REDACTED_ID] for [REDACTED_EMAIL]');
  assert.equal(maskMessage('stream disconnected before completion'), 'stream disconnected before completion');
  assert.equal(maskMessage('x'.repeat(600)).length, 500);
});

test('codex: 壊れた行・空の入力でも落ちない', () => {
  assert.deepEqual(summarize('codex', 'not json\n{"type":\n'), ['AI レビューのトークン: provider=codex tool_calls=0']);
  assert.deepEqual(summarize('codex', ''), ['AI レビューのトークン: provider=codex tool_calls=0']);
});

test('claude: usage と num_turns を出し、result の本文は出さない', () => {
  const lines = summarize('claude', JSON.stringify({
    result: 'BODY', session_id: 'SESSION',
    usage: { input_tokens: 12, cache_creation_input_tokens: 3000, cache_read_input_tokens: 9000, output_tokens: 800 },
    num_turns: 6,
  }));
  assert.deepEqual(lines, ['AI レビューのトークン: provider=claude input=12 cache_creation_input=3000 cached_input=9000 output=800 turns=6']);
});

test('gemini: stats.models をモデルをまたいで足し合わせる', () => {
  const lines = summarize('gemini', JSON.stringify({
    response: 'BODY',
    stats: {
      models: {
        'model-a': { api: { totalRequests: 2 }, tokens: { prompt: 100, candidates: 10, cached: 50, thoughts: 7, tool: 1 } },
        'model-b': { api: { totalRequests: 1 }, tokens: { prompt: 20, candidates: 2, cached: 0, thoughts: 0, tool: 0 } },
      },
      tools: { totalCalls: 4 },
    },
  }));
  assert.deepEqual(lines, ['AI レビューのトークン: provider=gemini input=120 cached_input=50 output=12 reasoning=7 tool=1 requests=3 tool_calls=4']);
});

test('antigravity: 数値の項目だけを出し、文字列・不正なキー・本文は出さない', () => {
  const [line] = summarize('antigravity', JSON.stringify({
    conversation_id: 'CONV', response: 'BODY', num_turns: 3,
    usage: { input_tokens: 10, model: 'NAME', 'bad key': 5, nested: { out: 2, deep: { x: 1 } }, neg: -1, frac: 1.5 },
  }));
  assert.equal(line, 'AI レビューのトークン: provider=antigravity input_tokens=10 nested_out=2 turns=3');
});

test('読めない・数値が無いときは「取得できず」', () => {
  assert.deepEqual(summarize('claude', 'not json'), ['AI レビューのトークン: provider=claude 取得できず']);
  assert.deepEqual(summarize('antigravity', '{}'), ['AI レビューのトークン: provider=antigravity 取得できず']);
  assert.equal(formatLine('x;rm', [['a', 1]]), 'AI レビューのトークン: provider=unknown a=1');
});

test('CLI: ファイルが無くても終了コード 0 で 1 行出す', () => {
  const dir = mkdtempSync(join(tmpdir(), 'usage-summary-'));
  try {
    const missing = spawnSync(process.execPath, [script, 'claude', join(dir, 'none.json')], { encoding: 'utf8' });
    assert.equal(missing.status, 0);
    assert.equal(missing.stdout, 'AI レビューのトークン: provider=claude 取得できず\n');
    const f = join(dir, 'events.jsonl');
    writeFileSync(f, jsonl([{ type: 'turn.completed', usage: { input_tokens: 1, cached_input_tokens: 0, output_tokens: 2, reasoning_output_tokens: 0 } }]));
    const ok = spawnSync(process.execPath, [script, 'codex', f], { encoding: 'utf8' });
    assert.equal(ok.status, 0);
    assert.equal(ok.stdout, 'AI レビューのトークン: provider=codex input=1 cached_input=0 output=2 reasoning=0 turns=1 tool_calls=0\n');
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});
