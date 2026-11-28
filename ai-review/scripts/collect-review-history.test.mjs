// collect-review-history.mjs の純関数・取得処理の単体テスト（node --test。ネットワーク・gh は使わない）。
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import {
  LIMITS, aiMarker, shapeThread, summarizeFiles, truncateThreads, buildHistory, emptyHistory,
  fetchThreadNodes, parseArgs,
} from './collect-review-history.mjs';

const MARKER = '<!-- ai-review-finding reviewer=codex-1 -->';
const ai = (body = '指摘本文', login = 'github-actions[bot]') => ({ author: { login }, body: `${body}\n\n${MARKER}`, originalCommit: { oid: 'c1' } });
const human = (body, oid = 'c1') => ({ author: { login: 'alice' }, body, originalCommit: { oid } });
const node = (id, path, comments, extra = {}) => ({
  id, path, line: 10, originalLine: 10, isResolved: false, isOutdated: false,
  comments: { totalCount: comments.length, nodes: comments }, ...extra,
});

test('aiMarker: 末尾マーカー + github-actions だけを AI 指摘とする', () => {
  assert.deepEqual(aiMarker(ai()), { reviewer: 'codex-1' });
  assert.equal(aiMarker({ author: { login: 'alice' }, body: `x ${MARKER}` }), null);
  assert.equal(aiMarker({ author: { login: 'github-actions' }, body: `${MARKER} 後ろに本文` }), null);
  assert.deepEqual(aiMarker({ author: { login: 'github-actions' }, body: 'x\n<!-- codex-review-finding -->\n' }), { reviewer: 'codex' });
  assert.equal(aiMarker(undefined), null);
});

test('shapeThread: resolve 済み・AI 指摘・マーカー除去・返信の抜粋', () => {
  const t = shapeThread(node('T1', 'a.js', [ai('先頭'), human('r1'), human('r2'), human('r3'), human('r4')], { isResolved: true, isOutdated: true }));
  assert.equal(t.is_resolved, true);
  assert.equal(t.is_outdated, true);
  assert.equal(t.is_ai_finding, true);
  assert.equal(t.ai_reviewer, 'codex-1');
  assert.equal(t.original_commit, 'c1');
  assert.equal(t.comment, '先頭');
  assert.equal(t.reply_count, 4);
  assert.deepEqual(t.replies.map(r => r.comment), ['r2', 'r3', 'r4']);
});

test('shapeThread: 人のスレッド・本文の切り詰め・欠損値', () => {
  const long = 'あ'.repeat(LIMITS.firstCommentChars + 10);
  const t = shapeThread({ id: 'T2', isResolved: false, comments: { nodes: [{ author: null, body: long }] } });
  assert.equal(t.is_ai_finding, false);
  assert.equal(t.author, null);
  assert.equal(t.path, null);
  assert.equal(t.original_commit, null);
  assert.match(t.comment, /…（10 文字省略）$/);
  assert.equal(t.reply_count, 0);
});

test('summarizeFiles: 箇所ごとの巡（コミット）の数', () => {
  const nodes = [
    node('1', 'a.js', [ai()], { isResolved: true }),
    node('2', 'a.js', [{ ...ai(), originalCommit: { oid: 'c2' } }], { isResolved: true }),
    node('3', 'a.js', [{ ...ai(), originalCommit: { oid: 'c2' } }]),
    node('4', 'b.js', [human('x', 'c1')]),
    node('5', null, [human('y', 'c9')]),
  ];
  const files = summarizeFiles(nodes.map(n => shapeThread(n)));
  assert.deepEqual(files, [
    { path: 'a.js', review_rounds: 2, threads: 3, resolved: 2, ai_findings: 3 },
    { path: 'b.js', review_rounds: 1, threads: 1, resolved: 0, ai_findings: 0 },
  ]);
});

test('truncateThreads: 件数上限は新しいスレッドを残す', () => {
  const ts = Array.from({ length: 5 }, (_, i) => ({ id: `T${i}` }));
  assert.deepEqual(truncateThreads(ts, { ...LIMITS, maxThreads: 2 }).map(t => t.id), ['T3', 'T4']);
});

test('truncateThreads: 総文字数の上限（最新 1 件は必ず残す）', () => {
  const ts = ['T0', 'T1', 'T2'].map(id => ({ id, pad: 'x'.repeat(100) }));
  const one = JSON.stringify(ts[0]).length;
  assert.deepEqual(truncateThreads(ts, { ...LIMITS, maxTotalChars: one * 2 + 1 }).map(t => t.id), ['T1', 'T2']);
  assert.deepEqual(truncateThreads(ts, { ...LIMITS, maxTotalChars: 1 }).map(t => t.id), ['T2']);
});

test('buildHistory: 切り詰めても files は全スレッドで数える', () => {
  const nodes = [0, 1, 2].map(i => node(`T${i}`, 'a.js', [{ ...human('x'), originalCommit: { oid: `c${i}` } }]));
  const h = buildHistory(nodes, { repo: 'o/r', pr: 7, limits: { ...LIMITS, maxThreads: 1 } });
  assert.equal(h.total_threads, 3);
  assert.equal(h.included_threads, 1);
  assert.equal(h.truncated, true);
  assert.equal(h.files[0].review_rounds, 3);
  assert.deepEqual(h.threads.map(t => t.id), ['T2']);
  assert.equal(h.repo, 'o/r');
});

test('emptyHistory: 履歴なしの形', () => {
  assert.deepEqual(emptyHistory({ repo: 'o/r', pr: 1 }), {
    version: 1, repo: 'o/r', pr: 1, total_threads: 0, included_threads: 0, truncated: false, files: [], threads: [],
  });
});

const page = (nodes, next) => ({
  ok: true, status: 200,
  json: async () => ({ data: { repository: { pullRequest: { reviewThreads: { pageInfo: { hasNextPage: Boolean(next), endCursor: next ?? null }, nodes } } } } }),
});

test('fetchThreadNodes: ページをたどる・query のみを送る', async () => {
  const calls = [];
  const fetchImpl = async (url, init) => {
    calls.push(JSON.parse(init.body));
    return calls.length === 1 ? page([{ id: 'A' }], 'cur1') : page([{ id: 'B' }]);
  };
  const nodes = await fetchThreadNodes({ owner: 'o', repo: 'r', number: 1, token: 't', url: 'https://x', fetchImpl });
  assert.deepEqual(nodes.map(n => n.id), ['A', 'B']);
  assert.equal(calls[1].variables.cursor, 'cur1');
  assert.ok(calls.every(c => !/mutation/i.test(c.query)));
});

test('fetchThreadNodes: HTTP エラー・GraphQL エラー・PR 不在は例外', async () => {
  const run = fetchImpl => fetchThreadNodes({ owner: 'o', repo: 'r', number: 1, token: 't', url: 'https://x', fetchImpl });
  await assert.rejects(run(async () => ({ ok: false, status: 502 })), /HTTP 502/);
  await assert.rejects(run(async () => ({ ok: true, json: async () => ({ errors: [{ message: 'boom' }] }) })), /boom/);
  await assert.rejects(run(async () => ({ ok: true, json: async () => ({ data: { repository: { pullRequest: null } } }) })), /見つからない/);
});

test('parseArgs: 検証', () => {
  assert.deepEqual(parseArgs(['--repo', 'o/r', '--pr', '12', '--fail-open']), { owner: 'o', repo: 'r', number: 12, out: null, failOpen: true });
  assert.throws(() => parseArgs(['--repo', 'bad', '--pr', '1']), /--repo/);
  assert.throws(() => parseArgs(['--repo', 'o/r', '--pr', '0']), /--pr/);
  assert.throws(() => parseArgs(['--repo', 'o/r', '--pr']), /値がない/);
  assert.throws(() => parseArgs(['--repo', 'o/r', '--pr', '1', '--x']), /未知/);
});

test('CLI: 使い方の誤りは exit 2、--fail-open は取得失敗でも exit 0 で空の履歴', () => {
  const script = join(dirname(fileURLToPath(import.meta.url)), 'collect-review-history.mjs');
  const bad = spawnSync('node', [script, '--repo', 'bad'], { encoding: 'utf8' });
  assert.equal(bad.status, 2);
  // 到達不能な URL へ向ける（実ネットワークは使わない）。トークンは偽値で、gh は呼ばれない
  const env = { PATH: process.env.PATH, GH_TOKEN: 'dummy', GITHUB_GRAPHQL_URL: 'http://127.0.0.1:1/graphql' };
  const open = spawnSync('node', [script, '--repo', 'o/r', '--pr', '1', '--fail-open'], { encoding: 'utf8', env });
  assert.equal(open.status, 0);
  assert.equal(JSON.parse(open.stdout).total_threads, 0);
  const closed = spawnSync('node', [script, '--repo', 'o/r', '--pr', '1'], { encoding: 'utf8', env });
  assert.equal(closed.status, 1);
});
