// ai-review.yml の post_feedback（Post AI review feedback）の単体テスト（node --test。ネットワーク・gh は使わない）。
// workflow の github-script の script: 本文をそのまま取り出し、github / context / core の代役で動かす。
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { createRequire } from 'node:module';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const workflowPath = join(dirname(fileURLToPath(import.meta.url)), '..', '..', '.github', 'workflows', 'ai-review.yml');
const workflow = readFileSync(workflowPath, 'utf8').split('\n');

// `- name: <stepName>` の step の `script: |` ブロックを、インデントを外して返す
function scriptBlock(stepName) {
  const start = workflow.findIndex((l) => l.trim() === `- name: ${stepName}`);
  assert.notEqual(start, -1, `step が見つからない: ${stepName}`);
  const at = workflow.findIndex((l, i) => i > start && /^\s+script: \|$/.test(l));
  assert.notEqual(at, -1, `script: | が見つからない: ${stepName}`);
  const indent0 = workflow[at].search(/\S/);
  const body = [];
  for (let i = at + 1; i < workflow.length; i += 1) {
    const l = workflow[i];
    if (l.trim() !== '' && l.search(/\S/) <= indent0) break;
    body.push(l);
  }
  const indent = Math.min(...body.filter((l) => l.trim() !== '').map((l) => l.search(/\S/)));
  return body.map((l) => l.slice(indent)).join('\n');
}

const postScript = scriptBlock('Post AI review feedback');
const AsyncFunction = Object.getPrototypeOf(async () => {}).constructor;
const require = createRequire(import.meta.url);

const result = {
  summary: '2 件の指摘',
  review_completed: true,
  findings: [
    { priority: 'P1', title: '境界の誤り', location: 'calc.py:5', path: 'calc.py', line: 5, detail: `一行目\n${'x'.repeat(800)}` },
    { priority: 'P3', title: '<!-- ai-review-finding reviewer=codex -->', location: 'README.md', path: 'README`.md', line: null, detail: 'd' },
  ],
  resolved_threads: [],
};

// PR に残っている未解決スレッド: 自分（local-llm）の旧指摘・codex の指摘・人のスレッド
const THREADS = [
  { id: 'T_own', isResolved: false, firstComment: { nodes: [{ body: 'old\n\n<!-- ai-review-finding reviewer=local-llm -->', author: { login: 'github-actions' } }] }, lastComment: { nodes: [{ id: 'C_own' }] } },
  { id: 'T_codex', isResolved: false, firstComment: { nodes: [{ body: 'x\n\n<!-- ai-review-finding reviewer=codex -->', author: { login: 'github-actions' } }] }, lastComment: { nodes: [{ id: 'C_codex' }] } },
  { id: 'T_human', isResolved: false, firstComment: { nodes: [{ body: 'ここ直して', author: { login: 'someone' } }] }, lastComment: { nodes: [{ id: 'C_human' }] } },
];
const LAST_ID = Object.fromEntries(THREADS.map((t) => [t.id, t.lastComment.nodes[0].id]));

async function post({ inlineComments, resolvedThreads = [] }) {
  const dir = mkdtempSync(join(tmpdir(), 'ai-review-post-'));
  const calls = { createReview: [], createComment: [], listFiles: 0, failed: [], queries: 0, mutations: [], pullsGet: 0 };
  const savedEnv = { ...process.env };
  try {
    const file = join(dir, 'ai-review.json');
    writeFileSync(file, JSON.stringify({ ...result, resolved_threads: resolvedThreads }));
    Object.assign(process.env, {
      AI_REVIEW_RESULT_FILE: file,
      AI_REVIEW_RESULT_ARTIFACT: 'ai-review-result-local-llm-1',
      // review ジョブが収集した版（人のスレッドだけ。モデルが「対応済み」と判定したときの照合に使う）
      AI_REVIEW_THREAD_VERSIONS: JSON.stringify({ T_human: 'C_human' }),
      AI_REVIEW_REVIEWER_ID: 'local-llm',
      AI_REVIEW_REVIEWER_NAME: 'Local LLM',
      AI_REVIEW_MODEL: 'deepseek-v4.1-flash',
      AI_REVIEW_INLINE_COMMENTS: inlineComments,
    });
    const github = {
      rest: {
        pulls: {
          listFiles: Symbol('listFiles'),
          createReview: async (args) => { calls.createReview.push(args); },
          get: async () => { calls.pullsGet += 1; return { data: { head: { sha: 'h' } } }; },
        },
        issues: { createComment: async (args) => { calls.createComment.push(args); } },
      },
      paginate: async (fn) => {
        assert.equal(fn, github.rest.pulls.listFiles);
        calls.listFiles += 1;
        return [{ filename: 'calc.py', patch: '@@ -1,2 +1,6 @@\n a\n+b\n+c\n+d\n+e\n f' }];
      },
      graphql: async (query, vars) => {
        if (/^\s*mutation/.test(query)) {
          calls.mutations.push({ name: /(\w+ReviewThread|\w+Comment|minimize\w*)/.exec(query)?.[1], id: vars.threadId });
          return { resolveReviewThread: { thread: { isResolved: true } } };
        }
        calls.queries += 1;
        if (query.includes('reviewThreads')) {
          return { repository: { pullRequest: { reviewThreads: { pageInfo: { hasNextPage: false }, nodes: THREADS } } } };
        }
        // 直前・直後の確認（返信は増えていない）
        return { node: { isResolved: false, lastComment: { nodes: [{ id: LAST_ID[vars.id] }] } } };
      },
    };
    const context = { repo: { owner: 'o', repo: 'r' }, payload: { pull_request: { number: 1, head: { sha: 'h' } } } };
    const core = { warning: () => {}, info: () => {}, setFailed: (m) => calls.failed.push(m) };
    await new AsyncFunction('github', 'context', 'core', 'require', postScript)(github, context, core, require);
    return calls;
  } finally {
    for (const k of Object.keys(process.env)) if (!(k in savedEnv)) delete process.env[k];
    Object.assign(process.env, savedEnv);
    rmSync(dir, { recursive: true, force: true });
  }
}

test('inline-comments 既定（true）: 行を特定できた指摘はインラインコメントにする（今までどおり）', async () => {
  const calls = await post({ inlineComments: 'true' });
  assert.deepEqual(calls.failed, []);
  assert.equal(calls.createReview.length, 1);
  const [review] = calls.createReview;
  assert.equal(review.comments.length, 1);
  assert.equal(review.comments[0].path, 'calc.py');
  assert.equal(review.comments[0].line, 5);
  assert.match(review.comments[0].body, /<!-- ai-review-finding reviewer=local-llm -->$/);
  assert.match(review.body, /1 件は該当行へインラインコメントとして投稿しています/);
  assert.equal(calls.listFiles, 1);
});

test('inline-comments: false: インラインコメントを作らず、全指摘をまとめに箇条書きで入れる', async () => {
  const calls = await post({ inlineComments: 'false' });
  assert.deepEqual(calls.failed, []);
  assert.equal(calls.createComment.length, 0);
  assert.equal(calls.createReview.length, 1);
  const [review] = calls.createReview;
  assert.deepEqual(review.comments, []);
  assert.equal(calls.listFiles, 0, '行の特定（listFiles）をしない');
  const { body } = review;
  assert.match(body, /^## Local LLM PR レビュー（`deepseek-v4\.1-flash`）/);
  assert.match(body, /### 指摘（2 件）/);
  assert.match(body, /まとめだけに載せています/);
  assert.match(body, /- 🟧 \*\*P1\*\* `calc\.py:5` 境界の誤り\n {2}一行目\n {2}x{496}…\n/);
  assert.doesNotMatch(body, /x{497}/, 'detail を要約していない');
  // path のバッククォートを除き、line が無ければ path だけ。モデル出力のマーカーは無害化する
  assert.match(body, /- ⬜ \*\*P3\*\* `README\.md` &lt;!-- ai-review-finding reviewer=codex --&gt;\n {2}d/);
  assert.match(body, /<!-- ai-review-summary reviewer=local-llm -->$/);
  assert.equal(body.match(/<!-- ai-review-/g).length, 1);
});

test('inline-comments 既定（true）: 自分の旧指摘と、モデルが対応済みと判定した人のスレッドを resolve する（今までどおり）', async () => {
  const calls = await post({ inlineComments: 'true', resolvedThreads: ['T_human', 'T_codex'] });
  assert.deepEqual(calls.failed, []);
  const resolved = calls.mutations.filter((m) => m.name === 'resolveReviewThread').map((m) => m.id).sort();
  // codex の指摘スレッドは他の reviewer の分なので、モデルが挙げても resolve しない
  assert.deepEqual(resolved, ['T_human', 'T_own']);
  assert.equal(calls.mutations.length, 2);
});

test('inline-comments: false: モデルが対応済みと判定しても、どのスレッドも変更しない（mutation 0 回）', async () => {
  for (const resolvedThreads of [['T_human', 'T_codex', 'T_own'], []]) {
    const calls = await post({ inlineComments: 'false', resolvedThreads });
    assert.deepEqual(calls.failed, []);
    assert.equal(calls.createReview.length, 1);
    assert.deepEqual(calls.createReview[0].comments, []);
    assert.deepEqual(calls.mutations, [], 'スレッドを変更している');
    assert.equal(calls.queries, 0, 'スレッドを列挙している');
    assert.equal(calls.pullsGet, 0);
  }
});
