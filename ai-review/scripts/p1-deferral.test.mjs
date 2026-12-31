// P1 の移管（ai-review-multi.yml の入力 p1-deferral-label）の単体テスト（node --test。ネットワーク・gh は使わない）。
// gate の step の本文を workflow から取り出して実行し、「移管の判定 → 集約の判定」を通しで確かめる。
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { createRequire } from 'node:module';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const root = join(dirname(fileURLToPath(import.meta.url)), '..', '..');
const read = (name) => readFileSync(join(root, '.github', 'workflows', name), 'utf8');
const multi = read('ai-review-multi.yml');
const review = read('ai-review.yml');

// `- name: <stepName>` の step の行（次の step・ジョブの手前まで）
function stepLines(text, stepName) {
  const lines = text.split('\n');
  const start = lines.findIndex((l) => l === `      - name: ${stepName}`);
  assert.notEqual(start, -1, `step が見つからない: ${stepName}`);
  const end = lines.findIndex((l, i) => i > start && l.trim() !== '' && l.search(/\S/) <= 6);
  return lines.slice(start, end === -1 ? undefined : end);
}
function block(text, stepName, key) {
  const lines = stepLines(text, stepName);
  const at = lines.findIndex((l) => l.trim() === `${key}: |`);
  assert.notEqual(at, -1, `${key}: | が見つからない: ${stepName}`);
  const body = lines.slice(at + 1);
  const indent = Math.min(...body.filter((l) => l.trim() !== '').map((l) => l.search(/\S/)));
  return body.map((l) => l.slice(indent)).join('\n');
}

const STEP = 'Evaluate P1 deferral';
const deferralScript = block(multi, STEP, 'script');
const gateScript = block(multi, 'Aggregate provider results', 'run');
const AsyncFunction = Object.getPrototypeOf(async () => {}).constructor;

const HEAD = 'a'.repeat(40);
const LABEL = 'ai-review:p1-deferred';
const f = (title, priority = 'P1') => ({ priority, title, location: 'src/x.rs:1' });
const status = (o = {}) => {
  const v = { reviewer: 'codex', run: '777', attempt: '1', completed: 'true', blocking: '1', ...o };
  return `総括\n\n<!-- ai-review-status reviewer=${v.reviewer} run=${v.run} attempt=${v.attempt} completed=${v.completed} blocking=${v.blocking} -->`;
};
const review1 = (o = {}, at = '2026-12-31T01:00:00Z', user = { login: 'github-actions[bot]', type: 'Bot' }) => ({ body: status(o), submitted_at: at, user, commit_id: HEAD });
const labeled = (o = {}) => ({
  id: 10, event: 'labeled', created_at: '2026-12-31T03:00:00Z', label: { name: LABEL },
  actor: { login: 'Owner-Human', type: 'User' }, performed_via_github_app: null, ...o,
});
const issue = (n, o = {}) => ({ number: n, state: 'open', repository_url: 'https://api.github.com/repos/Org/repo', ...o });

// 既定は「codex が P1 1 件だけで失敗し、すべての条件を満たす」。body は識別子の一覧から本文を作る関数
const okBody = (ids) => `## 概要\n\nx\n\n## 対象外\n\n${ids.map((id) => `- ${id}: #42 別の Issue で直す`).join('\n')}\n`;
async function run({ env = {}, pr = {}, body = okBody, events = [labeled()], reviews = [review1()], files, commits = [{ commit: { message: 'fix: x' } }], issues = { 42: issue(42) }, errors = {} } = {}) {
  const base = {
    PROVIDERS: 'codex antigravity', LABEL, APPROVERS: 'someone, owner-human', RUN_ID: '777', RUN_ACTOR: 'pr-author', PR_NUMBER: '5',
    HEAD_SHA: HEAD, HEAD_REPO: 'Org/repo', BASE_REF: 'main',
    R_CODEX: 'failure', D_CODEX: 'true', B_CODEX: '1', F_CODEX: JSON.stringify([f('指摘 A')]),
    R_ANTIGRAVITY: 'success', D_ANTIGRAVITY: 'true', B_ANTIGRAVITY: '0', F_ANTIGRAVITY: '',
    ...env,
  };
  const calls = { api: 0 };
  const once = async (prBody) => {
    const r = { outputs: {}, summary: '', log: [] };
    const summary = { addRaw: (t) => { r.summary += t; return summary; }, write: async () => summary };
    const core = { info: (m) => r.log.push(m), warning: (m) => r.log.push(m), setOutput: (k, v) => { r.outputs[k] = v; }, summary };
    const lists = { events, reviews, commits, files: files ?? [{ filename: 'src/x.rs' }] };
    const api = (name) => { calls.api += 1; if (errors[name]) throw Object.assign(new Error('secret-in-message'), { status: errors[name] }); };
    const github = {
      graphql: async (q, vars) => {
        api('pr');
        assert.deepEqual(vars, { owner: 'Org', repo: 'repo', number: 5 });
        return { repository: { pullRequest: {
          state: 'OPEN', headRefOid: HEAD, baseRefName: 'main', title: 'fix: x', commits: { totalCount: commits.length }, body: prBody, createdAt: '2026-12-31T00:00:00Z', lastEditedAt: '2026-12-31T02:00:00Z', changedFiles: lists.files.length,
          author: { login: 'pr-author' }, labels: { nodes: [{ name: LABEL }] }, closingIssuesReferences: { totalCount: 0, nodes: [] }, ...pr,
        } } };
      },
      paginate: async (route) => { api(route); return lists[route]; },
      rest: {
        issues: { listEvents: 'events', get: async ({ issue_number: n }) => { api('issue'); if (!issues[n]) throw Object.assign(new Error('x'), { status: 404 }); return { data: issues[n] }; } },
        pulls: { listReviews: 'reviews', listFiles: 'files', listCommits: 'commits' },
      },
    };
    const saved = { ...process.env };
    try {
      Object.assign(process.env, base);
      await new AsyncFunction('github', 'context', 'core', 'require', deferralScript)(github, { repo: { owner: 'Org', repo: 'repo' } }, core, createRequire(import.meta.url));
    } finally {
      for (const k of Object.keys(process.env)) if (!(k in saved)) delete process.env[k];
      Object.assign(process.env, saved);
    }
    return r;
  };
  // 1 回目は対応づけの無い本文で走らせ、利用者と同じようにログから識別子を読む
  const ids = [...(await once('')).log.join('\n').matchAll(/^(P1-[0-9a-f]{12}) /gm)].map((m) => m[1]);
  calls.api = 0;
  const r = await once(body(ids));

  const dir = mkdtempSync(join(tmpdir(), 'ai-review-deferral-'));
  try {
    const out = join(dir, 'output');
    writeFileSync(out, '');
    const g = spawnSync('bash', ['-c', gateScript], {
      env: {
        PATH: process.env.PATH, EVENT_NAME: 'pull_request', REPOSITORY: 'Org/repo', HEAD_REF: 'feat/x', SKIP_PREFIXES: '', ...base,
        DEFERRED_PROVIDERS: r.outputs['deferred-providers'] ?? '', GITHUB_STEP_SUMMARY: join(dir, 'summary'), GITHUB_OUTPUT: out,
      },
      encoding: 'utf8',
    });
    return { ...r, ids, api: calls.api, gate: g.status, gateOut: g.stdout + g.stderr, gateOutput: readFileSync(out, 'utf8') };
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}
const passes = (r) => {
  assert.equal(r.outputs['deferred-providers'] !== undefined, true, r.summary);
  assert.equal(r.gate, 0, r.gateOut);
};
const rejects = (r, reason) => {
  assert.equal(r.outputs['deferred-providers'], undefined, r.summary);
  assert.equal(r.gate, 1, r.gateOut);
  assert.match(r.summary, reason);
};

test('すべての条件を満たせば通し、local-llm の判定へ進む。Summary に指摘・アカウント・Issue を残す', async () => {
  const r = await run();
  passes(r);
  assert.equal(r.outputs['deferred-providers'], 'codex');
  assert.equal(r.gateOutput, 'providers-passed=true\n');
  assert.match(r.summary, /成立: P1 の指摘 1 件/);
  assert.ok(r.summary.includes(`- \`${r.ids[0]}\` → #42（codex）\`src/x.rs:1\` \`指摘 A\``), r.summary);
  assert.match(r.summary, /ラベルを付けたアカウント: `Owner-Human`（`2026-12-31T03:00:00Z`。アカウントの記録で、人が操作したことの証明ではない）/);
});

test('2 つの provider が P1 で失敗したら、全指摘の対応づけが要る', async () => {
  const both = {
    env: { R_ANTIGRAVITY: 'failure', B_ANTIGRAVITY: '2', F_ANTIGRAVITY: JSON.stringify([f('B'), f('B')]) },
    reviews: [review1(), review1({ reviewer: 'antigravity', blocking: '2' })],
    issues: { 42: issue(42), 43: issue(43) },
  };
  const r = await run({ ...both, body: (ids) => `## 対象外\n${ids.map((id, i) => `- ${id}: #${i ? 43 : 42}`).join('\n')}` });
  passes(r);
  assert.equal(new Set(r.ids).size, 3, '同じ題名の指摘でも識別子は別');
  rejects(await run({ ...both, body: (ids) => okBody(ids.slice(1)) }), /1 対 1 に対応づいていない/);
});

test('既定は無効: step は p1-deferral-label があるときだけ走り、入力の既定は空', () => {
  const step = stepLines(multi, STEP);
  assert.ok(step.includes("        if: inputs.p1-deferral-label != ''"));
  for (const name of ['p1-deferral-label', 'p1-deferral-approvers']) {
    assert.match(multi, new RegExp(`\\n      ${name}:\\n        description: >-\\n(?: {10}.*\\n)+        type: string\\n        required: false\\n        default: ""\\n`));
  }
  assert.match(review, /\n      expose-blocking-findings:\n        description: >-\n(?: {10}.*\n)+        type: boolean\n        required: false\n        default: false\n/);
  const passed = multi.split('\n').filter((l) => /^ {6}expose-blocking-findings:/.test(l));
  assert.deepEqual(passed, Array(2).fill("      expose-blocking-findings: ${{ inputs.p1-deferral-label != '' }}"));
  assert.match(multi, /\n {10}DEFERRED_PROVIDERS: \$\{\{ steps\.deferral\.outputs\.deferred-providers \}\}\n/);
});

test('未信頼の値を式で script・run に埋め込まない。pull_request_target を使わない', () => {
  assert.doesNotMatch(deferralScript, /\$\{\{/);
  assert.doesNotMatch(gateScript, /\$\{\{/);
  assert.doesNotMatch(multi, /^\s*pull_request_target:/m);
});

test('失敗した provider が無い・fork の PR では、API を呼ばず何も出さない', async () => {
  const none = await run({ env: { R_CODEX: 'success', B_CODEX: '0', F_CODEX: '' } });
  assert.deepEqual([none.api, none.summary, none.outputs, none.gate], [0, '', {}, 0]);
  const fork = await run({ env: { HEAD_REPO: 'someone/repo' } });
  assert.deepEqual([fork.api, fork.outputs, fork.gate], [0, {}, 1]);
});

test('P0 が 1 件でもあれば落ちる（同じ provider・別の provider）。P1 以外のブロック対象も同じ', async () => {
  for (const list of [[f('A'), f('Z', 'P0')], [f('A'), f('Z', 'P2')], [f('A'), { title: 'x' }], [f('A'), null]]) {
    const r = await run({ env: { B_CODEX: '2', F_CODEX: JSON.stringify(list) }, reviews: [review1({ blocking: '2' })] });
    rejects(r, /codex に P1 以外（P0 など）/);
    assert.equal(r.api, 0);
  }
  rejects(await run({
    env: { R_ANTIGRAVITY: 'failure', B_ANTIGRAVITY: '1', F_ANTIGRAVITY: JSON.stringify([f('Z', 'P0')]) },
    reviews: [review1(), review1({ reviewer: 'antigravity' })],
  }), /antigravity に P1 以外/);
});

test('未実行・失敗・取り消し・出力の読み取り失敗は落ちる', async () => {
  for (const v of ['cancelled', '', 'timed_out']) rejects(await run({ env: { R_ANTIGRAVITY: v } }), /取り消されたか、結果の分からない/);
  assert.equal((await run({ env: { R_ANTIGRAVITY: 'skipped', D_ANTIGRAVITY: 'false' } })).gate, 1);
  assert.equal((await run({ env: { D_ANTIGRAVITY: 'false', S_ANTIGRAVITY: 'not-configured' } })).gate, 1);
  assert.equal((await run({ env: { D_ANTIGRAVITY: 'false', S_ANTIGRAVITY: 'branch-prefix' } })).gate, 1);
  for (const env of [{ D_CODEX: 'false' }, { B_CODEX: '' }, { B_CODEX: '0' }, { B_CODEX: 'x' }]) rejects(await run({ env }), /指摘以外の理由/);
  for (const v of ['', '{', '{}', '[]', JSON.stringify([f('A'), f('B')])]) rejects(await run({ env: { F_CODEX: v } }), /指摘の一覧を読めない/);
});

test('集約の判定は、レビューを完了して failure になった provider だけに移管を効かせる', () => {
  const g = (env) => spawnSync('bash', ['-c', gateScript], { env: {
    PATH: process.env.PATH, PROVIDERS: 'codex antigravity', EVENT_NAME: 'pull_request', REPOSITORY: 'o/r', HEAD_REPO: 'o/r', HEAD_REF: 'x', SKIP_PREFIXES: '',
    R_CODEX: 'failure', D_CODEX: 'true', R_ANTIGRAVITY: 'success', D_ANTIGRAVITY: 'true', DEFERRED_PROVIDERS: 'codex',
    GITHUB_STEP_SUMMARY: '/dev/null', GITHUB_OUTPUT: '/dev/null', ...env } }).status;
  assert.equal(g({}), 0);
  for (const env of [{ R_CODEX: 'cancelled' }, { R_CODEX: 'skipped' }, { R_CODEX: '' }, { D_CODEX: 'false' }, { DEFERRED_PROVIDERS: '' }, { DEFERRED_PROVIDERS: 'antigravity' },
    { DEFERRED_PROVIDERS: 'codex2' }, { R_ANTIGRAVITY: 'failure' }, { X_CODEX: 'true' }]) assert.equal(g(env), 1, JSON.stringify(env));
});

test('ラベル: 付いていない・外した後・設定の誤りは落ちる', async () => {
  rejects(await run({ pr: { labels: { nodes: [{ name: 'other' }] } } }), /ラベルが付いていない/);
  rejects(await run({ events: [] }), /付与イベントを特定できない/);
  rejects(await run({ events: [labeled({ label: { name: 'other' } })] }), /付与イベントを特定できない/);
  rejects(await run({ events: [labeled(), labeled({ id: 11, event: 'unlabeled', created_at: '2026-12-31T04:00:00Z' })] }), /付与イベントを特定できない/);
  rejects(await run({ env: { LABEL: ' ' } }), /空白だけ/);
  for (const v of ['', ' , ']) rejects(await run({ env: { APPROVERS: v } }), /approvers が空/);
  for (const v of ['owner-human,dependabot[bot]', '*', 'owner human']) rejects(await run({ env: { APPROVERS: v } }), /login でない値/);
});

test('ラベルを付けたアカウント: 一覧に無い・bot・App・自己承認・付け直しは落ちる', async () => {
  rejects(await run({ events: [labeled({ actor: { login: 'owner-human2', type: 'User' } })] }), /p1-deferral-approvers に無い/);
  rejects(await run({ events: [labeled({ actor: { login: 'Owner-Human', type: 'Bot' } })] }), /bot・GitHub App/);
  rejects(await run({ events: [labeled({ performed_via_github_app: { slug: 'app' } })] }), /bot・GitHub App/);
  rejects(await run({ events: [labeled({ performed_via_github_app: undefined })] }), /bot・GitHub App/);
  rejects(await run({ pr: { author: { login: 'owner-human' } } }), /自己承認/);
  rejects(await run({ env: { RUN_ACTOR: 'OWNER-HUMAN' } }), /自己承認/);
  // 許可したアカウントの後に、ほかのアカウントが付け直した（同じ秒でも id の順で最後を見る）
  const other = { actor: { login: 'mallory', type: 'User' } };
  rejects(await run({ events: [labeled({ id: 12, ...other }), labeled({ id: 11, event: 'unlabeled', ...other }), labeled({ id: 10 })] }), /p1-deferral-approvers に無い/);
});

test('鮮度: 新しい push・レビューのやり直し・本文の後からの編集の後は、古いラベルでは落ちる', async () => {
  rejects(await run({ pr: { headRefOid: 'b'.repeat(40) } }), /今の HEAD ではない/);
  // ラベルより後（同時刻を含む）に、この run の指摘が投稿された
  for (const at of ['2026-12-31T03:00:00Z', '2026-12-31T03:30:00Z']) rejects(await run({ reviews: [review1({}, at)] }), /投稿より前に付いている/);
  rejects(await run({ reviews: [review1(), review1({ attempt: '2' }, '2026-12-31T03:30:00Z')] }), /投稿より前に付いている/);
  for (const at of ['2026-12-31T03:00:00Z', '2026-12-31T03:30:00Z']) rejects(await run({ pr: { lastEditedAt: at } }), /本文が編集された/);
  passes(await run({ pr: { lastEditedAt: null } }));
});

test('鮮度: この run の指摘の投稿を確かめられなければ落ちる（別の run・未完了・件数の違い・github-actions 以外）', async () => {
  const user = { login: 'github-actions', type: 'User' };
  for (const reviews of [[], [review1({ run: '776' })], [review1({ reviewer: 'antigravity' })], [review1({ completed: 'false', blocking: 'none' })], [review1({ blocking: '2' })],
    [review1({}, undefined, user)], [review1(), review1({ attempt: '2', blocking: '3' })]]) {
    rejects(await run({ reviews }), /PR レビューとして投稿されていない/);
  }
  rejects(await run({ reviews: [review1({}, 'x')] }), /投稿より前/);
});

test('.github を変える PR・変更ファイルを読み切れない PR は落ちる', async () => {
  rejects(await run({ files: [{ filename: 'a' }, { filename: '.github/workflows/ai-review.yml' }] }), /\.github を変更する/);
  rejects(await run({ files: [{ filename: 'a', previous_filename: '.github/workflows/ai-review.yml' }] }), /\.github を変更する/);
  rejects(await run({ pr: { changedFiles: 3001 } }), /読み切れない/);
  rejects(await run({ files: [] }), /読み切れない/);
});

test('本文: 「対象外」節の見える所に 1 対 1 の対応づけが無ければ落ちる', async () => {
  const bad = {
    空: () => '',
    番号なし: (i) => `## 対象外\n- ${i[0]}: 後続で対応`,
    節の外: (i) => `## 概要\n- ${i[0]}: #42\n## 対象外\nなし`,
    節の後: (i) => `## 対象外\n### 小見出し\n## 検証\n- ${i[0]}: #42`,
    別リポジトリ: (i) => `## 対象外\n- ${i[0]}: Org/other#42`,
    URL: (i) => `## 対象外\n- ${i[0]}: https://github.com/Org/repo/issues/42`,
    見える囮: (i) => `## 対象外\n- ${i[0]}: #42\n\n別の行に ${i[0]}`,
    フェンスの中: (i) => `## 対象外\n\`\`\`\n- ${i[0]}: #42\n\`\`\``,
    重複: (i) => `## 対象外\n- ${i[0]}: #42\n- ${i[0]}: #43`,
    別の識別子: () => '## 対象外\n- P1-000000000000: #42',
    番号が続く: (i) => `## 対象外\n- ${i[0]}: #42a`,
  };
  for (const [name, body] of Object.entries(bad)) {
    const r = await run({ body });
    assert.equal(r.outputs['deferred-providers'], undefined, name);
    rejects(r, /1 対 1 に対応づいていない/);
    assert.ok(r.summary.includes(r.ids[0]), `${name}: 識別子を案内していない`);
  }
  for (const ok of ['## Out of scope', '### 対象外（移管）']) passes(await run({ body: (i) => `${ok}\r\n#### 小見出し\r\n* ${i[0]}: #42\r\n` }));
});

test('本文: 画面に出ない行を作れる HTML は、どこにあっても落ちる（折りたたみ・コメント・ずらしたフェンスの中も）', async () => {
  const wraps = [
    (m) => `## 対象外\n<!--\n${m}\n-->`, (m) => `## 対象外\n<!--\n${m}`, (m) => `## 対象外\n<div title="\n${m}\n">end</div>`,
    (m) => `<?\n## 対象外\n${m}\n?>`, (m) => `## 対象外\n   <!X\n${m}\n>`, (m) => `- a\n\n  \`\`\`\n<?\n\`\`\`\n## 対象外\n${m}\n?>`,
    (m) => `## 対象外\n\nなし <details><summary>補足</summary>\n\n${m}`, (m) => `x <DETAILS>\n\n## 対象外\n${m}`, (m) => `\`Vec<T>\`\n## 対象外\n${m}`,
  ];
  for (const w of wraps) rejects(await run({ body: (i) => w(`- ${i[0]}: #42`) }), /PR 本文に HTML/);
  passes(await run({ body: (i) => `1 < 2 -> 3\n## 対象外\n- ${i[0]}: #42` }));
});

test('同じ HEAD に新しい run があれば、古い run の gate の re-run では通さない', async () => {
  const later = '2026-12-31T02:30:00Z';
  for (const reviewer of ['codex', 'antigravity', 'local-llm']) rejects(await run({ reviews: [review1(), review1({ run: '888', reviewer }, later)] }), /新しいレビューが始まっている/);
  // 新しい run が投稿前に取り消されていても、reopen のイベントで分かる
  const reopened = (created_at) => ({ id: 1, event: 'reopened', created_at });
  for (const at of [later, '2026-12-31T01:00:00Z', undefined]) rejects(await run({ events: [reopened(at), labeled()] }), /新しいレビューが始まっている/);
  passes(await run({ events: [reopened('2026-12-31T00:30:00Z'), labeled()], reviews: [review1({ run: '700' }, '2026-12-31T00:10:00Z'), review1()] }));
  rejects(await run({ pr: { baseRefName: 'other' } }), /base がレビューの後に変わった/);
});

test('識別子は HEAD・run・指摘の中身で変わる（前の対応づけを使い回せない）', async () => {
  const base = (await run()).ids[0];
  const others = await Promise.all([{ RUN_ID: '778' }, { HEAD_SHA: 'b'.repeat(40) }, { F_CODEX: JSON.stringify([f('指摘 B')]) }].map(async (env) => env));
  for (const env of others) assert.notEqual((await run({ env })).ids[0], base);
});

test('移管先: PR・close 済み・別リポジトリ・存在しない番号・この PR が閉じる Issue は落ちる', async () => {
  rejects(await run({ issues: { 42: issue(42, { pull_request: {} }) } }), /Issue ではなく PR/);
  rejects(await run({ issues: { 42: issue(42, { state: 'closed' }) } }), /open ではない/);
  rejects(await run({ issues: { 42: issue(42, { repository_url: 'https://api.github.com/repos/Org/other' }) } }), /同じリポジトリ/);
  rejects(await run({ issues: { 42: issue(7) } }), /同じリポジトリ/);
  rejects(await run({ issues: {} }), /HTTP 404/);
  const node = { number: 42, repository: { nameWithOwner: 'org/Repo' } };
  rejects(await run({ pr: { closingIssuesReferences: { totalCount: 1, nodes: [node] } } }), /マージで閉じる/);
  rejects(await run({ pr: { closingIssuesReferences: { totalCount: 101, nodes: [] } } }), /一覧を読めない/);
  rejects(await run({ pr: { closingIssuesReferences: null } }), /一覧を読めない/);
  for (const t of ['Fixes #42', 'x\n\ncloses: Org/repo#42', 'resolved https://github.com/Org/repo/issues/42', 'fix GH-42']) {
    rejects(await run({ commits: [{ commit: { message: t } }] }), /閉じる書き方/);
    rejects(await run({ pr: { title: t } }), /閉じる書き方/);
  }
  passes(await run({ commits: [{ commit: { message: 'fix: x\n\nFixes #421, Refs #42' } }] }));
  rejects(await run({ pr: { commits: { totalCount: 251 } } }), /コミットの一覧を読み切れない/);
});

test('API の失敗は落ち、応答の文面は出さない', async () => {
  for (const name of ['pr', 'events', 'reviews', 'files', 'commits', 'issue']) {
    const r = await run({ errors: { [name]: 403 } });
    rejects(r, /HTTP 403/);
    assert.doesNotMatch(r.summary + r.log.join('\n'), /secret-in-message/);
  }
  for (const env of [{ PR_NUMBER: '' }, { RUN_ID: 'x' }, { HEAD_SHA: '' }]) rejects(await run({ env }), /特定できない/);
  rejects(await run({ pr: { state: 'CLOSED' } }), /open の PR として読めない/);
});

test('Summary の未信頼の文字列はコード表記に収め、ログには出さない', async () => {
  const evil = '`</code>\n::error::x\n# 見出し\u202e @org';
  const r = await run({ env: { F_CODEX: JSON.stringify([{ priority: 'P1', title: evil, location: evil }]) } });
  passes(r);
  const line = r.summary.split('\n').find((l) => l.includes(r.ids[0]));
  assert.equal(line.split('`').length, 7, line);
  assert.match(line, /<\/code> ::error::x # 見出し {2}@org/);
  assert.doesNotMatch(r.log.join('\n'), /::error::|見出し/);
});

// ---- ai-review.yml: ブロック対象の指摘の一覧（expose-blocking-findings） ----

function blockStep(findings, expose) {
  const dir = mkdtempSync(join(tmpdir(), 'ai-review-expose-'));
  try {
    mkdirSync(join(dir, 'temp'));
    writeFileSync(join(dir, 'temp', 'ai-review.json'), JSON.stringify({ findings }));
    const out = join(dir, 'output');
    writeFileSync(out, '');
    const env = { PATH: process.env.PATH, RUNNER_TEMP: join(dir, 'temp'), GITHUB_OUTPUT: out, BLOCK_PRIORITIES: 'P0,P1' };
    if (expose !== undefined) env.EXPOSE_FINDINGS = expose;
    const r = spawnSync('bash', ['-c', block(review, 'Gate on blocking findings', 'run')], { env, encoding: 'utf8' });
    return { status: r.status, out: r.stdout + r.stderr, output: readFileSync(out, 'utf8') };
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}

test('指摘の一覧は true のときだけ 1 行で出し、判定・ほかの出力・ログは変えない', () => {
  const findings = [{ priority: 'P1', title: 'a\ncount=0', location: 'x'.repeat(300), detail: 'd' }, { priority: 'P0', title: 'z', location: 'y' }, { priority: 'P2', title: 'n', location: 'n' }];
  const off = blockStep(findings);
  assert.deepEqual(blockStep(findings, 'false'), off);
  assert.equal(off.output, 'count=2\npriorities=P0,P1\nsource=input\n');
  const on = blockStep(findings, 'true');
  assert.deepEqual([on.status, on.out], [1, off.out]);
  assert.ok(on.output.startsWith(off.output));
  const extra = on.output.slice(off.output.length);
  assert.equal(extra.split('\n').length, 2);
  assert.deepEqual(JSON.parse(extra.replace('findings=', '')), [{ priority: 'P1', title: 'a\ncount=0', location: 'x'.repeat(200) }, { priority: 'P0', title: 'z', location: 'y' }]);
});

test('指摘の一覧は 0 件・31 件以上では出さない（multi の gate は移管を認めない）', () => {
  assert.doesNotMatch(blockStep([], 'true').output, /findings=/);
  assert.match(blockStep(Array(30).fill(f('a')), 'true').output, /findings=/);
  const many = blockStep(Array(31).fill(f('a')), 'true');
  assert.equal(many.status, 1);
  assert.doesNotMatch(many.output, /findings=/);
});
