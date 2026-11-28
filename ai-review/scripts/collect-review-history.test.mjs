// collect-review-history.mjs の純関数・取得処理の単体テスト（node --test。ネットワーク・gh は使わない）。
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { mkdtempSync, rmSync, symlinkSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import {
  LIMITS, aiMarker, shapeThread, summarizeFiles, buildHistory, emptyHistory,
  fetchThreadNodes, parseArgs, historyWithinBudget,
} from './collect-review-history.mjs';

const scriptPath = join(dirname(fileURLToPath(import.meta.url)), 'collect-review-history.mjs');
const MARKER = '<!-- ai-review-finding reviewer=codex-1 -->';
const ai = (body = '指摘本文', oid = 'c1') => ({ author: { login: 'github-actions' }, body: `${body}\n\n${MARKER}`, originalCommit: { oid } });
const human = (body, oid = 'c1') => ({ author: { login: 'alice' }, body, originalCommit: { oid } });
// GraphQL のノード。comments は [先頭, ...返信]。total を渡すと totalCount だけ増やせる（途中のコメントは省略）
const node = (id, path, comments, extra = {}) => {
  const { total, ...rest } = extra;
  return {
    id, path, line: 10, originalLine: 10, isResolved: false, isOutdated: false, resolvedBy: null,
    comments: { totalCount: total ?? comments.length },
    firstComment: { nodes: comments.slice(0, 1) },
    lastComments: { nodes: comments.slice(-LIMITS.maxReplies) },
    ...rest,
  };
};

test('aiMarker: 末尾マーカー + github-actions だけを AI 指摘とする', () => {
  assert.deepEqual(aiMarker(ai()), { reviewer: 'codex-1' });
  assert.equal(aiMarker({ author: { login: 'alice' }, body: `x ${MARKER}` }), null);
  assert.equal(aiMarker({ author: { login: 'github-actions' }, body: `${MARKER} 後ろに本文` }), null);
  assert.deepEqual(aiMarker({ author: { login: 'github-actions' }, body: 'x\n<!-- codex-review-finding -->\n' }), { reviewer: 'codex' });
  assert.equal(aiMarker(undefined), null);
});

test('shapeThread: github-actions が resolve した AI 指摘に resolved_by が出る', () => {
  const t = shapeThread(node('T1', 'a.js', [ai('先頭'), human('r1'), human('r2'), human('r3'), human('r4')], {
    isResolved: true, isOutdated: true, resolvedBy: { login: 'github-actions' },
  }));
  assert.equal(t.is_resolved, true);
  assert.equal(t.resolved_by, 'github-actions');
  assert.equal(t.is_outdated, true);
  assert.equal(t.is_ai_finding, true);
  assert.equal(t.ai_reviewer, 'codex-1');
  assert.equal(t.original_commit, 'c1');
  assert.equal(t.comment, '先頭');
  assert.equal(t.reply_count, 4);
  assert.deepEqual(t.replies.map(r => r.comment), ['r2', 'r3', 'r4']);
});

test('shapeThread: 未 resolve は resolved_by が null', () => {
  assert.equal(shapeThread(node('T', 'a.js', [human('x')])).resolved_by, null);
});

test('shapeThread: 31 件以上のコメントでも最新 3 件を返信にする', () => {
  const last3 = [human('最新-3'), human('最新-2'), human('最新-1')];
  const n = node('T', 'a.js', [human('先頭'), ...last3], { total: 34 });
  const t = shapeThread(n);
  assert.equal(t.comment, '先頭');
  assert.equal(t.reply_count, 33);
  assert.deepEqual(t.replies.map(r => r.comment), ['最新-3', '最新-2', '最新-1']);
});

test('shapeThread: コメントが少ないスレッドは先頭を返信に含めない', () => {
  const two = shapeThread(node('T', 'a.js', [human('先頭'), human('返信')]));
  assert.deepEqual(two.replies.map(r => r.comment), ['返信']);
  assert.equal(two.reply_count, 1);
  assert.deepEqual(shapeThread(node('T', 'a.js', [human('先頭')])).replies, []);
});

test('shapeThread: 本文の切り詰め・欠損値', () => {
  const long = 'あ'.repeat(LIMITS.firstCommentChars + 10);
  const t = shapeThread({ id: 'T2', isResolved: false, comments: { totalCount: 1 }, firstComment: { nodes: [{ author: null, body: long }] }, lastComments: { nodes: [] } });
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
    node('2', 'a.js', [ai('x', 'c2')], { isResolved: true }),
    node('3', 'a.js', [ai('x', 'c2')]),
    node('4', 'b.js', [human('x', 'c1')]),
    node('5', null, [human('y', 'c9')]),
  ];
  assert.deepEqual(summarizeFiles(nodes.map(n => shapeThread(n))), [
    { path: 'a.js', review_rounds: 2, threads: 3, resolved: 2, ai_findings: 3 },
    { path: 'b.js', review_rounds: 1, threads: 1, resolved: 0, ai_findings: 0 },
  ]);
});

test('buildHistory: 件数上限は新しいスレッドを残し、truncated・実数を示す', () => {
  const nodes = [0, 1, 2].map(i => node(`T${i}`, 'a.js', [human('x', `c${i}`)]));
  const h = buildHistory(nodes, { repo: 'o/r', pr: 7, limits: { ...LIMITS, maxThreads: 1 } });
  assert.equal(h.total_threads, 3);
  assert.equal(h.fetched_threads, 3);
  assert.equal(h.included_threads, 1);
  assert.equal(h.truncated, true);
  assert.equal(h.files[0].review_rounds, 3);
  assert.deepEqual(h.threads.map(t => t.id), ['T2']);
});

test('buildHistory: 文字数の上限は files[] を含む整形後の JSON 全体で数える', () => {
  const nodes = Array.from({ length: 6 }, (_, i) => node(`T${i}`, `f${i}.js`, [human('x'.repeat(300), `c${i}`)]));
  const limits = { ...LIMITS, maxTotalChars: 3000 };
  const h = buildHistory(nodes, { limits });
  assert.ok(JSON.stringify(h, null, 2).length <= 3000);
  assert.ok(h.included_threads < 6);
  assert.equal(h.truncated, true);
  assert.equal(h.threads.at(-1).id, 'T5');
  // 全件が収まる上限では切り詰めない
  const full = buildHistory(nodes, { limits: { ...LIMITS, maxTotalChars: 100000 } });
  assert.equal(full.included_threads, 6);
  assert.equal(full.truncated, false);
});

test('buildHistory: 上限が極端に小さくても最新 1 件は残す', () => {
  const nodes = [0, 1].map(i => node(`T${i}`, 'a.js', [human('x')]));
  const h = buildHistory(nodes, { limits: { ...LIMITS, maxTotalChars: 1 } });
  assert.deepEqual(h.threads.map(t => t.id), ['T1']);
});

test('buildHistory: 取得が未完了（complete: false）なら truncated で、実数を total_threads に出す', () => {
  const h = buildHistory([node('T', 'a.js', [human('x')])], { totalCount: 1500, complete: false });
  assert.equal(h.total_threads, 1500);
  assert.equal(h.fetched_threads, 1);
  assert.equal(h.truncated, true);
});

test('emptyHistory: 履歴なしの形', () => {
  assert.deepEqual(emptyHistory({ repo: 'o/r', pr: 1 }), {
    version: 1, repo: 'o/r', pr: 1, total_threads: 0, fetched_threads: 0, included_threads: 0,
    truncated: false, files: [], files_truncated: false, threads: [],
  });
});

// 新しい側から取る API の模擬。page i は { nodes, hasPreviousPage }
const page = (nodes, prev, totalCount = 0) => ({
  ok: true, status: 200,
  json: async () => ({ data: { repository: { pullRequest: { reviewThreads: { totalCount, pageInfo: { hasPreviousPage: Boolean(prev), startCursor: prev ?? null }, nodes } } } } }),
});

test('fetchThreadNodes: 新しい側から取り、時系列順に並べて返す・query のみを送る', async () => {
  const calls = [];
  const fetchImpl = async (url, init) => {
    calls.push(JSON.parse(init.body));
    return calls.length === 1 ? page([{ id: 'C' }, { id: 'D' }], 'cur1', 4) : page([{ id: 'A' }, { id: 'B' }], null, 4);
  };
  const r = await fetchThreadNodes({ owner: 'o', repo: 'r', number: 1, token: 't', url: 'https://x', fetchImpl });
  assert.deepEqual(r.nodes.map(n => n.id), ['A', 'B', 'C', 'D']);
  assert.equal(r.complete, true);
  assert.equal(r.totalCount, 4);
  assert.equal(calls[1].variables.cursor, 'cur1');
  assert.ok(calls.every(c => !/mutation/i.test(c.query) && /last: 100, before:/.test(c.query)));
});

test('fetchThreadNodes: 1000 件超のスレッドは新しい 1000 件を残し、complete: false', async () => {
  let n = 1200;
  const fetchImpl = async () => {
    const nodes = Array.from({ length: 100 }, (_, i) => ({ id: `T${n - 100 + i}` }));
    n -= 100;
    return page(nodes, `cur${n}`, 1200);
  };
  const r = await fetchThreadNodes({ owner: 'o', repo: 'r', number: 1, token: 't', url: 'https://x', fetchImpl });
  assert.equal(r.nodes.length, 1000);
  assert.equal(r.complete, false);
  assert.equal(r.nodes.at(-1).id, 'T1199'); // 最新が残る
  assert.equal(r.nodes[0].id, 'T200');
  const h = buildHistory(r.nodes, { totalCount: r.totalCount, complete: r.complete });
  assert.equal(h.total_threads, 1200);
  assert.equal(h.fetched_threads, 1000);
  assert.equal(h.truncated, true);
  assert.equal(h.threads.at(-1).id, 'T1199');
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

test('historyWithinBudget: 差分と合わせた予算を超えたら履歴だけを落とす', () => {
  const text = 'h'.repeat(1000);
  assert.equal(historyWithinBudget(text, 500, 2000), text);
  assert.equal(historyWithinBudget(text, 500, 1500), text); // ちょうど収まる
  assert.equal(historyWithinBudget(text, 501, 1500), null);
  assert.equal(historyWithinBudget(text, 500, 0), text); // 上限なし
  assert.equal(historyWithinBudget(null, 500, 100), null);
  assert.equal(historyWithinBudget('あ'.repeat(400), 0, 1000), null); // バイト数（日本語は 3 バイト）で数える
});

const unreachableEnv = { PATH: process.env.PATH, GH_TOKEN: 'dummy', GITHUB_GRAPHQL_URL: 'http://127.0.0.1:1/graphql' };

test('CLI: 使い方の誤りは exit 2、--fail-open は取得失敗でも exit 0 で空の履歴', () => {
  assert.equal(spawnSync('node', [scriptPath, '--repo', 'bad'], { encoding: 'utf8' }).status, 2);
  // 到達不能な URL へ向ける（実ネットワークは使わない）。トークンは偽値で、gh は呼ばれない
  const open = spawnSync('node', [scriptPath, '--repo', 'o/r', '--pr', '1', '--fail-open'], { encoding: 'utf8', env: unreachableEnv });
  assert.equal(open.status, 0);
  assert.equal(JSON.parse(open.stdout).total_threads, 0);
  assert.equal(spawnSync('node', [scriptPath, '--repo', 'o/r', '--pr', '1'], { encoding: 'utf8', env: unreachableEnv }).status, 1);
});

test('CLI: symlink 経由で起動しても実行される（何もせず exit 0 にならない）', () => {
  const dir = mkdtempSync(join(tmpdir(), 'crh-'));
  try {
    const link = join(dir, 'link.mjs');
    symlinkSync(scriptPath, link);
    assert.equal(spawnSync('node', [link, '--repo', 'bad'], { encoding: 'utf8' }).status, 2);
    const r = spawnSync('node', [link, '--repo', 'o/r', '--pr', '1', '--fail-open'], { encoding: 'utf8', env: unreachableEnv });
    assert.equal(r.status, 0);
    assert.equal(JSON.parse(r.stdout).version, 1);
    // import しただけでは main が走らない
    const imp = join(dir, 'imp.mjs');
    writeFileSync(imp, `import ${JSON.stringify(scriptPath)}; console.log('imported');`);
    const i = spawnSync('node', [imp], { encoding: 'utf8', env: unreachableEnv });
    assert.equal(i.stdout.trim(), 'imported');
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});
