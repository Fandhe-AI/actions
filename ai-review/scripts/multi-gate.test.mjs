// ai-review-multi.yml の集約の判定（ai-review-gate）の単体テスト（node --test。ネットワーク・gh は使わない）。
// workflow の run: 本文をそのまま取り出して bash で実行するので、テスト用の写しとの乖離が起きない。
// bash 4 以降が要る（本文が ${VAR^^} を使う。GitHub ホステッドの ubuntu は bash 5）。
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const workflowPath = join(dirname(fileURLToPath(import.meta.url)), '..', '..', '.github', 'workflows', 'ai-review-multi.yml');
const workflow = readFileSync(workflowPath, 'utf8').split('\n');

// `- name: <stepName>` の step の `run: |` ブロックを、インデントを外して返す
function runBlock(stepName) {
  const start = workflow.findIndex((l) => l.trim() === `- name: ${stepName}`);
  assert.notEqual(start, -1, `step が見つからない: ${stepName}`);
  const runAt = workflow.findIndex((l, i) => i > start && /^\s+run: \|$/.test(l));
  assert.notEqual(runAt, -1, `run: | が見つからない: ${stepName}`);
  const runIndent = workflow[runAt].search(/\S/);
  const body = [];
  for (let i = runAt + 1; i < workflow.length; i += 1) {
    const l = workflow[i];
    if (l.trim() !== '' && l.search(/\S/) <= runIndent) break;
    body.push(l);
  }
  const indent = Math.min(...body.filter((l) => l.trim() !== '').map((l) => l.search(/\S/)));
  return body.map((l) => l.slice(indent)).join('\n');
}

const gateScript = runBlock('Aggregate provider results');
const PROVIDERS = ['codex', 'antigravity'];
// local-llm の止めるモード・参考モードを選ぶ org の Actions 変数（2026-12-11。既定は止めるモードで、参考モードは advisory のときだけ）
const MODE_VAR = 'vars.AI_REVIEW_LOCAL_LLM_MODE';

// provider ごとの既定は「success でレビューを実行した」
const BASE_ENV = {
  PROVIDERS: PROVIDERS.join(' '),
  EVENT_NAME: 'pull_request',
  REPOSITORY: 'org/repo',
  HEAD_REPO: 'org/repo',
  HEAD_REF: 'feat/x',
  SKIP_PREFIXES: '',
  ...Object.fromEntries(PROVIDERS.flatMap((p) => {
    const u = p.toUpperCase().replaceAll('-', '_');
    return [[`R_${u}`, 'success'], [`D_${u}`, 'true'], [`S_${u}`, ''], [`B_${u}`, '0']];
  })),
};

function gate(overrides = {}) {
  const dir = mkdtempSync(join(tmpdir(), 'ai-review-gate-'));
  try {
    const summary = join(dir, 'summary');
    const output = join(dir, 'output');
    writeFileSync(summary, '');
    writeFileSync(output, '');
    const env = { PATH: process.env.PATH, ...BASE_ENV, ...overrides, GITHUB_STEP_SUMMARY: summary, GITHUB_OUTPUT: output };
    const r = spawnSync('bash', ['-c', gateScript], { env, encoding: 'utf8' });
    return { status: r.status, out: r.stdout + r.stderr, summary: readFileSync(summary, 'utf8'), output: readFileSync(output, 'utf8') };
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}
const passes = (r) => assert.equal(r.status, 0, r.out);
const fails = (r) => assert.notEqual(r.status, 0, r.out);
const prefixSkipped = { D_CODEX: 'false', S_CODEX: 'branch-prefix', D_ANTIGRAVITY: 'false', S_ANTIGRAVITY: 'branch-prefix' };

test('workflow の needs・env・PROVIDERS が同じ provider の集合になっている', () => {
  const text = workflow.join('\n');
  // gate の needs（local-llm のジョブも needs を持つので、gate のジョブの本文から読む）
  const needs = jobBlock('ai-review-gate').join('\n').match(/^\s+needs: \[([^\]]*)\]$/m)[1].split(',').map((s) => s.trim());
  assert.deepEqual(needs, PROVIDERS);
  assert.match(text, new RegExp(`PROVIDERS: "${PROVIDERS.join(' ')}"`));
  for (const p of PROVIDERS) {
    const u = p.toUpperCase().replaceAll('-', '_');
    for (const [k, o] of [['R', 'result'], ['D', 'outputs.reviewed'], ['S', 'outputs.skip-reason'], ['B', 'outputs.blocking-count']]) {
      assert.ok(text.includes(`${k}_${u}: \${{ needs.${p}.${o} }}`), `${k}_${u} が無い`);
    }
    assert.match(text, new RegExp(`^  ${p}:\\n    uses: Fandhe-AI/actions/\\.github/workflows/ai-review\\.yml@latest$`, 'm'));
  }
});

// provider のジョブの本文（`  <provider>:` から次の 2 字下げのキーの手前まで。コメント行は除く）
function jobBlock(name) {
  const start = workflow.findIndex((l) => l === `  ${name}:`);
  assert.ok(start >= 0, `${name} のジョブが無い`);
  const lines = [];
  for (let i = start + 1; i < workflow.length; i += 1) {
    const l = workflow[i];
    if (/^ {2}\S/.test(l)) break;
    if (/^\s*#/.test(l) || l.trim() === '') continue;
    lines.push(l);
  }
  return lines;
}

test('各 provider のジョブは同名の provider を fixed-home-dir で呼び、権限は contents: read と pull-requests: write だけ', () => {
  for (const p of PROVIDERS) {
    const b = jobBlock(p);
    assert.ok(b.includes(`      provider: ${p}`), `${p}: provider が ${p} でない`);
    assert.ok(b.includes('      fixed-home-dir: true'), `${p}: fixed-home-dir: true が無い`);
    const at = b.indexOf('    permissions:');
    assert.ok(at >= 0, `${p}: permissions が無い`);
    const perms = [];
    for (let i = at + 1; i < b.length && /^ {6}\S/.test(b[i]); i += 1) perms.push(b[i].trim());
    assert.deepEqual(perms.sort(), ['contents: read', 'pull-requests: write'], `${p}: permissions が想定と違う`);
    assert.equal(b.filter((l) => /^ {4}permissions:/.test(l)).length, 1, `${p}: permissions が複数ある`);
    assert.ok(!b.some((l) => /^ {4}secrets:/.test(l)), `${p}: secrets を渡している`);
  }
});

test('全 provider が success でレビューを実行したら通し、local-llm の step へ進む（providers-passed=true）', () => {
  const r = gate();
  passes(r);
  assert.match(r.summary, /\| codex \| success \| true \|/);
  assert.equal(r.output, 'providers-passed=true\n');
});

test('失敗・fork・接頭辞の通過では local-llm の step へ進まない（providers-passed を出さない）', () => {
  const failed = gate({ R_CODEX: 'failure' });
  fails(failed);
  assert.equal(failed.output, '');
  const fork = gate({ R_CODEX: 'skipped', D_CODEX: 'false', R_ANTIGRAVITY: 'skipped', D_ANTIGRAVITY: 'false', HEAD_REPO: 'someone/repo' });
  passes(fork);
  assert.equal(fork.output, '');
  assert.match(fork.summary, /local-llm: 未実施（fork の PR）/);
  const prefix = gate({ ...prefixSkipped, SKIP_PREFIXES: 'chore/', HEAD_REF: 'chore/x' });
  passes(prefix);
  assert.equal(prefix.output, '');
  assert.match(prefix.summary, /local-llm: 未実施（skip-branch-prefixes に一致）/);
});

test('どれか 1 つでも success 以外（失敗・取り消し・skipped・空）なら失敗', () => {
  for (const v of ['failure', 'cancelled', 'skipped', '']) {
    fails(gate({ R_ANTIGRAVITY: v }));
  }
});

test('レビューを実行していない provider があれば失敗（not-configured・理由なし・reviewed 欠落）', () => {
  fails(gate({ D_ANTIGRAVITY: 'false', S_ANTIGRAVITY: 'not-configured' }));
  fails(gate({ D_ANTIGRAVITY: 'false', S_ANTIGRAVITY: '' }));
  fails(gate({ D_CODEX: '', S_CODEX: '' }));
});

test('全 provider が skip-branch-prefixes に一致し、gate 自身の判定も一致すれば通す', () => {
  passes(gate({ ...prefixSkipped, SKIP_PREFIXES: ' chore/skills-update- , chore/submodule-update-', HEAD_REF: 'chore/submodule-update-1' }));
});

test('branch-prefix の skip でも、gate 自身の接頭辞の判定が一致しなければ失敗', () => {
  fails(gate({ ...prefixSkipped, SKIP_PREFIXES: 'chore/skills-update-', HEAD_REF: 'feat/x' }));
  fails(gate({ ...prefixSkipped, SKIP_PREFIXES: '' }));
  // 接頭辞の * をパターンとして解釈しない
  fails(gate({ ...prefixSkipped, SKIP_PREFIXES: 'chore/*', HEAD_REF: 'chore/x' }));
});

test('一部の provider だけが branch-prefix で skip したら失敗', () => {
  fails(gate({ D_CODEX: 'false', S_CODEX: 'branch-prefix', SKIP_PREFIXES: 'chore/', HEAD_REF: 'chore/x' }));
});

test('fork の PR は、何も実行されていなければ通す', () => {
  const none = { R_CODEX: 'skipped', D_CODEX: 'false', R_ANTIGRAVITY: 'skipped', D_ANTIGRAVITY: 'false' };
  passes(gate({ ...none, HEAD_REPO: 'someone/repo' }));
  fails(gate({ ...none, HEAD_REPO: 'someone/repo', D_ANTIGRAVITY: 'true' }));
});

test('pull_request 以外のイベント・head の repo が不明なら失敗', () => {
  fails(gate({ EVENT_NAME: 'push' }));
  fails(gate({ EVENT_NAME: 'pull_request_target' }));
  fails(gate({ HEAD_REPO: '' }));
});

// ---- local-llm（#368。2026-12-08 から gate の判定に入る。needs には入れない） ----

test('local-llm は設定ファイル方式の openai-compatible を呼び、まとめだけ・指摘での失敗は他と同じ', () => {
  const b = jobBlock('local-llm');
  assert.deepEqual(b.filter((l) => /^ {4}uses: /.test(l)), ['    uses: Fandhe-AI/actions/.github/workflows/ai-review.yml@latest']);
  // 入力 local-llm（既定 true。2026-12-07 に一時停止、2026-12-08 に再開）と停止スイッチだけを ai-review.yml の enabled へ
  // 渡して走らせるかを決める（codex・antigravity の結果では止めない。2026-12-11 の 2 回目の決定。下の「並行に走らせる」）
  assert.ok(b.includes(`      enabled: \${{ ${LOCAL_LLM_ENABLED} }}`), 'local-llm: enabled の式が想定と違う');
  for (const l of [
    'provider: openai-compatible', 'fixed-home-dir: true', 'runner: llm', 'reviewer-id: local-llm',
    'reviewer-name: Local LLM', 'inline-comments: false',
  ]) {
    assert.ok(b.includes(`      ${l}`), `local-llm: ${l} が無い`);
  }
  // 汎用の「指摘で失敗させない入力」（fail-on-findings）は持たない（#464 の P0）。参考モードは local-llm の構成に限る
  // advisory を、org の Actions 変数 AI_REVIEW_LOCAL_LLM_MODE が advisory のときだけ true にする（2026-12-11 の 2 回目の決定。既定は止めるモード）
  assert.ok(!b.some((l) => /fail-on-findings/.test(l)), 'local-llm: fail-on-findings を渡している');
  assert.deepEqual(b.filter((l) => /^ {6}advisory: /.test(l)), [`      advisory: \${{ ${MODE_VAR} == 'advisory' }}`]);
  // model・effort は Actions 変数で上書きでき、無ければ従来の値（deepseek-v4.1-flash・low）にする
  assert.deepEqual(b.filter((l) => /^ {6}model: /.test(l)), [
    "      model: ${{ vars.AI_REVIEW_LOCAL_LLM_MODEL || 'deepseek-v4.1-flash' }}",
  ]);
  assert.deepEqual(b.filter((l) => /^ {6}reasoning-effort: /.test(l)), [
    "      reasoning-effort: ${{ vars.AI_REVIEW_LOCAL_LLM_EFFORT || 'low' }}",
  ]);
  // ほかの provider と同じく multi の input を素通しする
  for (const k of ['post-feedback-runner', 'skip-branch-prefixes', 'collaborators-only', 'allowed-bot-actors',
    'block-priorities', 'prompt-path', 'schema-path', 'diff-context-lines', 'timeout-minutes']) {
    assert.ok(b.includes(`      ${k}: \${{ inputs.${k} }}`), `local-llm: ${k} を素通ししていない`);
  }
  // 接続先・キーは GitHub 側から渡さない
  assert.ok(!b.some((l) => /api-base-url|^ {4}secrets:|API_KEY/.test(l)), 'local-llm: 接続先・secret を渡している');
  const at = b.indexOf('    permissions:');
  const perms = [];
  for (let i = at + 1; i < b.length && /^ {6}\S/.test(b[i]); i += 1) perms.push(b[i].trim());
  assert.deepEqual(perms.sort(), ['contents: read', 'pull-requests: write']);
});

test('local-llm は gate の needs・PROVIDERS・needs の env に無い（割り当て待ちに gate を付き合わせない）', () => {
  const gateJob = jobBlock('ai-review-gate').join('\n');
  assert.doesNotMatch(gateJob, /needs\.local-llm|_LOCAL_LLM:/);
  const needs = gateJob.match(/^\s+needs: \[([^\]]*)\]$/m)[1].split(',').map((s) => s.trim());
  assert.ok(!needs.includes('local-llm'));
  assert.ok(!PROVIDERS.includes('local-llm'));
});

test('gate の権限は pull-requests: read だけ・timeout は 30 分の待ちが入る 40 分・待ちの step は上の step の通過時だけ', () => {
  const b = jobBlock('ai-review-gate');
  const at = b.indexOf('    permissions:');
  assert.ok(at >= 0, 'gate に permissions が無い');
  const perms = [];
  for (let i = at + 1; i < b.length && /^ {6}\S/.test(b[i]); i += 1) perms.push(b[i].trim());
  assert.deepEqual(perms, ['pull-requests: read']);
  assert.ok(b.includes('    timeout-minutes: 40'));
  const text = b.join('\n');
  assert.match(text, /- name: Wait for local-llm result\n\s+if: steps\.aggregate\.outputs\.providers-passed == 'true'\n\s+uses: actions\/github-script@[0-9a-f]{40} # v7/);
  for (const l of ['LOCAL_LLM_ENABLED: ${{ inputs.local-llm }}', "LOCAL_LLM_OFF: ${{ vars.AI_REVIEW_LOCAL_LLM == 'off' }}",
    "LOCAL_LLM_ADVISORY: ${{ vars.AI_REVIEW_LOCAL_LLM_MODE == 'advisory' }}",
    "LOCAL_LLM_MODE_UNKNOWN: ${{ vars.AI_REVIEW_LOCAL_LLM_MODE != '' && vars.AI_REVIEW_LOCAL_LLM_MODE != 'advisory' && vars.AI_REVIEW_LOCAL_LLM_MODE != 'blocking' }}",
    'RUN_ID: ${{ github.run_id }}', 'RUN_ATTEMPT: ${{ github.run_attempt }}',
    'PR_NUMBER: ${{ github.event.pull_request.number }}', 'PR_UPDATED_AT: ${{ github.event.pull_request.updated_at }}',
    'WAIT_SECONDS: "1800"', 'POLL_SECONDS: "60"']) {
    assert.ok(b.includes(`          ${l}`), `gate の待ちの step に ${l} が無い`);
  }
});

// ---- 停止しても check を子ジョブ名で出す（呼び出し側の if: ではなく ai-review.yml の enabled で止める） ----
// 呼び出し側のジョブの if: で止めた reusable workflow の呼び出しは子ジョブに展開されず、check が子ジョブ名の無い
// 「<ジョブ ID> / local-llm」1 件になる。利用側の「ai-review / local-llm / *」の宣言と一致させるため、止める条件は
// 呼び出し先（ai-review.yml）の各ジョブの if に置く。

const reviewWorkflow = readFileSync(join(dirname(workflowPath), 'ai-review.yml'), 'utf8').split('\n');

// ai-review.yml の on.workflow_call.inputs の名前 → 本文の行（6 字下げのキーから次のキーの手前まで）
function reviewInputs() {
  const at = reviewWorkflow.indexOf('    inputs:');
  assert.ok(at >= 0, 'ai-review.yml の inputs が無い');
  const inputs = new Map();
  let cur = null;
  for (let i = at + 1; i < reviewWorkflow.length; i += 1) {
    const l = reviewWorkflow[i];
    if (/^ {0,4}\S/.test(l)) break;
    const m = l.match(/^ {6}([a-z0-9-]+):$/);
    if (m) {
      cur = [];
      inputs.set(m[1], cur);
    } else if (cur && l.trim() !== '') {
      cur.push(l.trim());
    }
  }
  return inputs;
}

// ai-review.yml の jobs の名前 → そのジョブの if: の値
function reviewJobIfs() {
  const at = reviewWorkflow.indexOf('jobs:');
  assert.ok(at >= 0, 'ai-review.yml の jobs が無い');
  const jobs = new Map();
  let cur = null;
  for (let i = at + 1; i < reviewWorkflow.length; i += 1) {
    const l = reviewWorkflow[i];
    if (/^\S/.test(l)) break;
    const m = l.match(/^ {2}([a-z0-9_-]+):$/);
    if (m) {
      cur = m[1];
      jobs.set(cur, null);
    } else if (cur) {
      const f = l.match(/^ {4}if: (.+)$/);
      if (f) jobs.set(cur, f[1]);
    }
  }
  return jobs;
}

// multi の provider のジョブ（ai-review.yml を呼ぶもの）
const callerJobs = [...PROVIDERS, 'local-llm'];

test('gate の runs-on は gate-runner → 可視性の既定（private は gha-light）の順・gate-runner は provider へ渡さない', () => {
  const b = jobBlock('ai-review-gate');
  const runsOn = b.filter((l) => /^ {4}runs-on: /.test(l));
  assert.deepEqual(runsOn, [
    "    runs-on: ${{ inputs.gate-runner != '' && (startsWith(inputs.gate-runner, '[') && fromJSON(inputs.gate-runner) || inputs.gate-runner)"
      + " || (github.event.repository.private && 'gha-light' || 'ubuntu-latest') }}",
  ]);
  // gate-runner は gate だけの input（preflight / post_feedback は post-feedback-runner のまま）
  for (const p of [...PROVIDERS, 'local-llm']) {
    assert.ok(!jobBlock(p).some((l) => /gate-runner/.test(l)), `${p}: gate-runner を渡している`);
  }
  // multi の input として string・既定空で定義する（空なら従来どおり）
  const at = workflow.indexOf('      gate-runner:');
  assert.ok(at >= 0, 'multi の inputs に gate-runner が無い');
  const def = [];
  for (let i = at + 1; i < workflow.length && /^ {8}/.test(workflow[i]); i += 1) def.push(workflow[i].trim());
  assert.ok(def.includes('type: string'), 'gate-runner が string でない');
  assert.ok(def.includes('required: false'), 'gate-runner が required');
  assert.ok(def.includes('default: ""'), 'gate-runner の既定が空でない');
  // gate の step は input を run: へ埋め込まない（runs-on が呼び出し側の値で決まるため。env 経由だけ）
  // run: はブロック（| / >）でもインラインでも、`- run:`（step の先頭）でも拾う（インラインは同じ行、ブロックは続く深い字下げの行）
  const runs = [];
  for (let i = 0; i < b.length; i += 1) {
    const m = b[i].match(/^ {6}(?:- | {2})run:(.*)$/);
    if (!m) continue;
    const body = [m[1]];
    if (/^\s*[|>][-+]?\s*$/.test(m[1])) {
      for (let j = i + 1; j < b.length && (/^ {10}/.test(b[j]) || b[j].trim() === ''); j += 1) body.push(b[j]);
    }
    runs.push(body.join('\n'));
  }
  assert.ok(runs.length >= 1, 'gate の run: が見つからない');
  for (const r of runs) assert.doesNotMatch(r, /\$\{\{/, 'gate の run: に式を埋め込んでいる');
  // gate は PR のコードを取得しない: step の uses は actions/github-script だけ（actions/checkout などを使わない）
  const uses = b.filter((l) => /^ {6}(- )? {0,2}uses: /.test(l)).map((l) => l.replace(/^.*uses: /, '').split('@')[0]);
  assert.ok(uses.length >= 1, 'gate の uses が見つからない');
  for (const u of uses) assert.equal(u, 'actions/github-script', `gate が ${u} を使っている（PR のコードを取得しない前提）`);
  assert.ok(!b.some((l) => /git (clone|fetch|checkout)|gh pr checkout/.test(l)), 'gate が git で PR のコードを取得している');
});

test('multi の provider のジョブは呼び出し側で止めない（止めても check が子ジョブ名で出る）', () => {
  for (const p of PROVIDERS) {
    assert.ok(!jobBlock(p).some((l) => /^ {4}if:/.test(l)), `${p}: 呼び出し側に if: がある`);
  }
  // local-llm も呼び出し側に if: を持たない（needs も持たないので、止めるのは enabled だけ）
  assert.deepEqual(jobBlock('local-llm').filter((l) => /^ {4}if:/.test(l)), []);
});

// ---- local-llm を codex・antigravity と並行に走らせる（2026-12-11 の 2 回目の決定） ----
// local-llm は needs を持たず、codex・antigravity と同時に始まる。止めるのは入力 local-llm と停止スイッチだけ
// （2026-12-10 の「codex・antigravity の後に走らせ、gate の失敗が決まったら走らせない」形はやめた）。

// enabled の式。最後の項は org の Actions 変数による停止（AI_REVIEW_LOCAL_LLM が off。gate の待ちの step も同じ変数を見て
// 未実施で通す。下の「local LLM の停止」）
const LOCAL_LLM_SWITCH = "vars.AI_REVIEW_LOCAL_LLM != 'off'";
const LOCAL_LLM_ENABLED = ['inputs.local-llm', LOCAL_LLM_SWITCH].join(' && ');

test('local-llm には結果の締切（result-deadline-minutes）を渡さない（既定の 0。待ちの上限は gate の側で持つ）', () => {
  assert.ok(!jobBlock('local-llm').some((l) => /result-deadline-minutes/.test(l)), 'local-llm に締切を渡している');
  for (const p of PROVIDERS) assert.ok(!jobBlock(p).some((l) => /result-deadline-minutes/.test(l)), `${p}: 締切を渡している`);
  // gate の待ちの上限は 30 分（step の開始から。local-llm の review の timeout と同じ長さ）
  const wait = jobBlock('ai-review-gate').map((l) => l.match(/^ {10}WAIT_SECONDS: "([0-9]+)"$/)).find(Boolean);
  assert.ok(wait, 'gate に WAIT_SECONDS が無い');
  assert.equal(Number(wait[1]), 30 * 60);
});

// ai-review.yml の review の「Resolve result deadline」（締切の計算。actions/github-script の script: 本文を取り出して実行する）
function reviewScriptBlock(stepName) {
  const start = reviewWorkflow.findIndex((l) => l.trim() === `- name: ${stepName}`);
  assert.notEqual(start, -1, `step が見つからない: ${stepName}`);
  const at = reviewWorkflow.findIndex((l, i) => i > start && /^\s+script: \|$/.test(l));
  const indent0 = reviewWorkflow[at].search(/\S/);
  const body = [];
  for (let i = at + 1; i < reviewWorkflow.length; i += 1) {
    const l = reviewWorkflow[i];
    if (l.trim() !== '' && l.search(/\S/) <= indent0) break;
    body.push(l);
  }
  const indent = Math.min(...body.filter((l) => l.trim() !== '').map((l) => l.search(/\S/)));
  return body.map((l) => l.slice(indent)).join('\n');
}

async function resolveDeadline({ env = {}, reviews = [], fail = null } = {}) {
  const outputs = {};
  const warnings = [];
  const saved = { ...process.env };
  try {
    Object.assign(process.env, { STARTED_AT: '', DEADLINE_MINUTES: '30', REVIEWER_ID: 'local-llm', RUN_ID: '777', RUN_ATTEMPT: '1', PR_NUMBER: '5', PR_UPDATED_AT: '', ...env });
    const github = {
      graphql: async (_q, vars) => {
        assert.equal(vars.number, 5);
        assert.ok(vars.request?.signal, 'request の上限時間が無い');
        if (fail) throw fail;
        return { repository: { pullRequest: { reviews: { nodes: reviews } } } };
      },
    };
    const core = { setOutput: (k, v) => { outputs[k] = v; }, warning: (m) => warnings.push(m), info: () => {} };
    const fn = new (Object.getPrototypeOf(async () => {}).constructor)('github', 'context', 'core', reviewScriptBlock('Resolve result deadline'));
    await fn(github, { repo: { owner: 'o', repo: 'r' } }, core);
    return { outputs, warnings };
  } finally {
    for (const k of Object.keys(process.env)) if (!(k in saved)) delete process.env[k];
    Object.assign(process.env, saved);
  }
}

const statusMarker = (reviewer, run = '777', attempt = '1') =>
  `本文\n<!-- ai-review-status reviewer=${reviewer} run=${run} attempt=${attempt} completed=true blocking=0 -->\n<!-- ai-review-summary reviewer=${reviewer} -->`;
const iso = (sec) => new Date(sec * 1000).toISOString();

test('review: 締切の起点は同じ run・attempt のほかの reviewer の最後の総括（gate の待ちの開始以前）。無ければ PR の更新時刻', async () => {
  const now = Math.floor(Date.now() / 1000);
  // preflight が遅れて始まっても、gate の待ちの開始以前（codex・antigravity の最後の総括）から数える
  const r = await resolveDeadline({
    env: { STARTED_AT: String(now) },
    reviews: [
      { body: statusMarker('codex'), createdAt: iso(now - 1500), author: { login: 'github-actions' } },
      { body: statusMarker('antigravity'), createdAt: iso(now - 1400), author: { login: 'github-actions' } },
      // 別の run・別の attempt・自分・github-actions 以外の投稿は起点にしない
      { body: statusMarker('codex', '776'), createdAt: iso(now - 9000), author: { login: 'github-actions' } },
      { body: statusMarker('codex', '777', '2'), createdAt: iso(now - 9000), author: { login: 'github-actions' } },
      { body: statusMarker('local-llm'), createdAt: iso(now - 9000), author: { login: 'github-actions' } },
      { body: statusMarker('codex'), createdAt: iso(now - 9000), author: { login: 'someone' } },
    ],
  });
  assert.equal(r.outputs.deadline, String(now - 1400 + 1800));
  assert.equal(r.outputs.stale, undefined);
  // 残り 3 分未満なら stale
  const late = await resolveDeadline({ env: { STARTED_AT: String(now) }, reviews: [{ body: statusMarker('codex'), createdAt: iso(now - 1700), author: { login: 'github-actions[bot]' } }] });
  assert.equal(late.outputs.stale, 'true');
  // 総括が無い・読めないときは PR の更新時刻（gate の待ちの開始より前）から数える
  const none = await resolveDeadline({ env: { STARTED_AT: String(now), PR_UPDATED_AT: iso(now - 300) } });
  assert.equal(none.outputs.deadline, String(now - 300 + 1800));
  assert.equal(none.outputs.stale, undefined);
  const err = await resolveDeadline({ env: { STARTED_AT: String(now), PR_UPDATED_AT: iso(now - 300) }, fail: new Error('boom') });
  assert.equal(err.outputs.deadline, String(now - 300 + 1800));
  assert.equal(err.warnings.length, 1);
  // 総括も PR の更新時刻も読めなければ要求を送らない
  const unknown = await resolveDeadline({ env: { STARTED_AT: String(now) }, fail: new Error('boom') });
  assert.equal(unknown.outputs.stale, 'true');
  assert.equal(unknown.outputs.deadline, undefined);
  // preflight の開始より後の総括・更新時刻では起点を遅らせない
  const after = await resolveDeadline({ env: { STARTED_AT: String(now - 60) }, reviews: [{ body: statusMarker('codex'), createdAt: iso(now), author: { login: 'github-actions' } }] });
  assert.equal(after.outputs.deadline, String(now - 60 + 1800));
  const after2 = await resolveDeadline({ env: { STARTED_AT: String(now - 60), PR_UPDATED_AT: iso(now) } });
  assert.equal(after2.outputs.deadline, String(now - 60 + 1800));
  const old = await resolveDeadline({ env: { STARTED_AT: String(now - 3 * 3600), PR_UPDATED_AT: iso(now - 3 * 3600) } });
  assert.equal(old.outputs.stale, 'true');
  // 値が読めないときは締切なし（従来どおり）
  for (const env of [{ STARTED_AT: 'x' }, { STARTED_AT: String(now), DEADLINE_MINUTES: '0' }, { STARTED_AT: String(now), DEADLINE_MINUTES: '' }]) {
    const x = await resolveDeadline({ env });
    assert.deepEqual(x.outputs, {});
  }
});

test('review: 締切の step は締切の分数が 0 以外のときだけ走り、stale なら止める step が続く・要求の直前の確認にも締切を渡す', () => {
  const text = reviewWorkflow.join('\n');
  assert.match(text, /- name: Resolve result deadline\n\s+id: deadline\n\s+if: needs\.preflight\.outputs\.deadline-minutes != '' && needs\.preflight\.outputs\.deadline-minutes != '0'\n\s+uses: actions\/github-script@[0-9a-f]{40} # v7\n/);
  assert.match(text, /- name: Stop after result deadline\n\s+if: steps\.deadline\.outputs\.stale == 'true'\n/);
  assert.match(text, /\n {10}AI_REVIEW_DEADLINE: \$\{\{ steps\.deadline\.outputs\.deadline \}\}\n/);
  assert.match(text, /- name: Run AI review\n\s+id: ai\n/);
  assert.match(text, /\n {6}stale: \$\{\{ steps\.deadline\.outputs\.stale == 'true' \|\| steps\.ai\.outputs\.stale == 'true' \}\}\n/);
});

test('review: org の Actions 変数 AI_REVIEW_LOCAL_LLM が off なら、local-llm の構成の review は最初の step で要求を送らずに失敗する', () => {
  const steps = reviewWorkflow.indexOf('    steps:', reviewWorkflow.indexOf('  review:'));
  const first = reviewWorkflow.findIndex((l, i) => i > steps && /^ {6}- name: /.test(l));
  assert.equal(reviewWorkflow[first], '      - name: Stop while local LLM is switched off');
  assert.equal(reviewWorkflow[first + 1], "        if: inputs.provider == 'openai-compatible' && inputs.fixed-home-dir && !inputs.inline-comments && vars.AI_REVIEW_LOCAL_LLM == 'off'");
  // stale を立てない（post_feedback が未完了の状態マーカーを付け、待っている gate が未実施で通す）
  const body = reviewWorkflow.slice(first, reviewWorkflow.findIndex((l, i) => i > first && /^ {6}- name: /.test(l))).join('\n');
  assert.match(body, /\n {10}set -euo pipefail\n {10}echo "::error::/);
  assert.match(body, /\n {10}exit 1\n/);
  assert.doesNotMatch(body, /stale|GITHUB_OUTPUT/);
});

test('local-llm は needs を持たず、codex・antigravity と同時に始まる', () => {
  const b = jobBlock('local-llm');
  assert.ok(!b.some((l) => /^ {4}needs:/.test(l)), 'local-llm に needs がある');
  // enabled は codex・antigravity の結果を見ない
  const enabled = b.find((l) => /^ {6}enabled: /.test(l));
  assert.ok(enabled && !/needs\./.test(enabled), enabled);
});

test('codex・antigravity が失敗しても gate は local-llm を待たずに失敗する（待ちの step へ進まない）', () => {
  for (const env of [{ R_CODEX: 'failure' }, { R_ANTIGRAVITY: 'cancelled' }, { D_CODEX: 'false', S_CODEX: 'not-configured' }]) {
    const g = gate(env);
    fails(g);
    assert.doesNotMatch(g.output, /providers-passed=true/);
  }
});

test('codex・antigravity の model（codex は effort も）は Actions 変数で上書きでき、無ければ空（ai-review.yml の既定）', () => {
  // 2026-12-11。変数が無い・空なら '' を渡す（入力の既定も '' で、ai-review.yml の preflight が provider の既定を使う）
  // 2026-12-12 から、再 push のレビュー（synchronize の 1 回目の試行）では _REPUSH の変数を先に見る（下のテスト）
  const codex = jobBlock('codex');
  assert.deepEqual(codex.filter((l) => /^ {6}model: /.test(l)), [`      model: \${{ ${repushExpr('AI_REVIEW_CODEX_MODEL')} }}`]);
  assert.deepEqual(codex.filter((l) => /^ {6}reasoning-effort: /.test(l)), [`      reasoning-effort: \${{ ${repushExpr('AI_REVIEW_CODEX_EFFORT')} }}`]);
  const ag = jobBlock('antigravity');
  assert.deepEqual(ag.filter((l) => /^ {6}model: /.test(l)), [`      model: \${{ ${repushExpr('AI_REVIEW_ANTIGRAVITY_MODEL')} }}`]);
  // antigravity の effort は slug の末尾で選ぶ（reasoning-effort を渡すと preflight が失敗する）
  assert.ok(!ag.some((l) => /^ {6}reasoning-effort:/.test(l)), 'antigravity: reasoning-effort を渡している');
  // provider ごとの変数を取り違えない
  assert.ok(!codex.some((l) => /AI_REVIEW_(ANTIGRAVITY|LOCAL_LLM)_/.test(l)), 'codex: 他の provider の変数を読んでいる');
  assert.ok(!ag.some((l) => /AI_REVIEW_(CODEX|LOCAL_LLM)_/.test(l)), 'antigravity: 他の provider の変数を読んでいる');
});

// ---- 再 push のレビューの model・effort（2026-12-12。AI_REVIEW_*_REPUSH） ----
// 判定は pull_request の synchronize の 1 回目の試行だけ。re-run は元の event を引き継ぐため run_attempt で最初のレビュー扱いにする

function repushExpr(base) {
  return `github.event_name == 'pull_request' && github.event.action == 'synchronize' && github.run_attempt == '1' && vars.${base}_REPUSH || vars.${base} || ''`;
}

// with: の値の式（==・&&・||・文字列・github.*・vars.* だけ）を Actions と同じ規則で評価する。
// && / || は JS と同じく値を返し、空文字は偽。無い変数・プロパティは空文字（Actions の vars も無いと空文字）
function evalWith(line, ctx) {
  const m = /^\s*[a-z-]+: \$\{\{ (.*) \}\}$/.exec(line);
  assert.ok(m, `式の形ではない: ${line}`);
  const src = m[1];
  assert.match(src, /^(?:\s|==|&&|\|\||'[^']*'|(?:github|vars)(?:\.[A-Za-z_][A-Za-z0-9_]*)+)+$/, `想定外のトークン: ${src}`);
  const get = (path) => path.split('.').reduce((o, k) => (o == null ? undefined : o[k]), ctx) ?? '';
  const js = src.replace(/\b(?:github|vars)(?:\.[A-Za-z_][A-Za-z0-9_]*)+/g, (p) => `get(${JSON.stringify(p)})`).replace(/==/g, '===');
  return new Function('get', `return (${js});`)(get);
}

const withLine = (job, key) => jobBlock(job).find((l) => l.startsWith(`      ${key}: `));
const ctxOf = (action, attempt, vars, eventName = 'pull_request') => ({ github: { event_name: eventName, event: action === undefined ? {} : { action }, run_attempt: attempt }, vars });

test('再 push: synchronize の 1 回目の試行だけ _REPUSH を使い、それ以外は通常の変数（最初のレビュー）', () => {
  const cases = [
    ['codex', 'model', 'AI_REVIEW_CODEX_MODEL'],
    ['codex', 'reasoning-effort', 'AI_REVIEW_CODEX_EFFORT'],
    ['antigravity', 'model', 'AI_REVIEW_ANTIGRAVITY_MODEL'],
  ];
  for (const [job, key, base] of cases) {
    const line = withLine(job, key);
    const both = { [base]: 'first', [`${base}_REPUSH`]: 'repush' };
    assert.equal(evalWith(line, ctxOf('synchronize', '1', both)), 'repush', `${job} ${key}: synchronize`);
    for (const a of ['opened', 'reopened', 'ready_for_review', undefined]) {
      assert.equal(evalWith(line, ctxOf(a, '1', both)), 'first', `${job} ${key}: ${a}`);
    }
    // 手動の再実行（元の event の synchronize を引き継ぐ）は最初のレビュー扱い
    assert.equal(evalWith(line, ctxOf('synchronize', '2', both)), 'first', `${job} ${key}: re-run`);
    // workflow_dispatch など pull_request 以外
    assert.equal(evalWith(line, ctxOf('synchronize', '1', both, 'pull_request_target')), 'first', `${job} ${key}: 他の event`);
    // _REPUSH が無い・空なら通常の変数にそろえる（今の挙動を変えない）
    assert.equal(evalWith(line, ctxOf('synchronize', '1', { [base]: 'first' })), 'first', `${job} ${key}: _REPUSH 無し`);
    assert.equal(evalWith(line, ctxOf('synchronize', '1', { [base]: 'first', [`${base}_REPUSH`]: '' })), 'first', `${job} ${key}: _REPUSH 空`);
    // _REPUSH だけあるときは最初のレビューは既定（''）のまま
    assert.equal(evalWith(line, ctxOf('opened', '1', { [`${base}_REPUSH`]: 'repush' })), '', `${job} ${key}: 通常の変数無し`);
    assert.equal(evalWith(line, ctxOf('synchronize', '1', {})), '', `${job} ${key}: 変数無し`);
  }
});

test('再 push: local-llm は _REPUSH を読まず、antigravity に reasoning-effort を足さない', () => {
  assert.ok(!jobBlock('local-llm').some((l) => /_REPUSH/.test(l)), 'local-llm が _REPUSH を読んでいる');
  assert.ok(!jobBlock('antigravity').some((l) => /reasoning-effort|AI_REVIEW_ANTIGRAVITY_EFFORT/.test(l)), 'antigravity に effort の指定がある');
  assert.ok(!jobBlock('ai-review-gate').some((l) => /_REPUSH/.test(l)), 'gate が _REPUSH を読んでいる');
});

// ---- provider の一時無効化（2026-12-11。org の Actions 変数 AI_REVIEW_DISABLED_PROVIDERS） ----
// 名前 1 つと一致したときだけ外す。job の enabled と gate の X_<PROVIDER> は同じ式（gate は値から判定し直さない）

const disabledExpr = (p) => `vars.AI_REVIEW_DISABLED_PROVIDERS == '${p}'`;

test('codex・antigravity の enabled は変数が名前 1 つと一致したときだけ false で、gate の X_<PROVIDER> と同じ式', () => {
  const gateJob = jobBlock('ai-review-gate');
  for (const p of PROVIDERS) {
    const u = p.toUpperCase().replaceAll('-', '_');
    assert.deepEqual(jobBlock(p).filter((l) => /^ {6}enabled:/.test(l)), [`      enabled: \${{ !(${disabledExpr(p)}) }}`], `${p}: enabled の式が想定と違う`);
    assert.ok(gateJob.includes(`          X_${u}: \${{ ${disabledExpr(p)} }}`), `gate に X_${u} が無い・式が違う`);
  }
  assert.ok(gateJob.includes('          DISABLED_PROVIDERS: ${{ vars.AI_REVIEW_DISABLED_PROVIDERS }}'), 'gate に DISABLED_PROVIDERS が無い');
  // 変数を読むのは codex・antigravity の enabled と gate の env だけ（local-llm は対象外）
  const uses = workflow.filter((l) => !/^\s*#/.test(l) && /vars\.AI_REVIEW_DISABLED_PROVIDERS/.test(l));
  assert.equal(uses.length, PROVIDERS.length * 2 + 1, uses.join('\n'));
  assert.ok(!jobBlock('local-llm').some((l) => /AI_REVIEW_DISABLED_PROVIDERS/.test(l)), 'local-llm が変数を読んでいる');
});

// 変数の値 → job と gate の X_<PROVIDER>（GitHub の式の == は大文字・小文字を問わない文字列の一致）
const disabledEnv = (value) => ({
  DISABLED_PROVIDERS: value,
  ...Object.fromEntries(PROVIDERS.map((p) => [`X_${p.toUpperCase()}`, String(value.toLowerCase() === p)])),
});
// enabled: false で呼んだ provider の needs の値（preflight・review・post_feedback が skipped。outputs は reviewed が false・ほかは空）
const notRun = (p, result = 'success') => {
  const u = p.toUpperCase();
  return { [`R_${u}`]: result, [`D_${u}`]: 'false', [`S_${u}`]: '', [`B_${u}`]: '' };
};

test('無効化: 未設定・空なら従来どおり両方を判定する', () => {
  for (const v of [undefined, '']) {
    const env = v === undefined ? {} : disabledEnv(v);
    const r = gate(env);
    passes(r);
    assert.match(r.output, /providers-passed=true/);
    assert.doesNotMatch(r.summary, /無効化中/);
    assert.doesNotMatch(r.out, /::warning::/);
    fails(gate({ ...env, ...notRun('codex') }));
    fails(gate({ ...env, ...notRun('antigravity') }));
  }
});

test('無効化: 名前 1 つと一致したら、その provider を外して残りで判定し、Summary に無効化中と出す', () => {
  for (const [p, other] of [['codex', 'antigravity'], ['antigravity', 'codex']]) {
    for (const v of [p, p.toUpperCase()]) {
      for (const result of ['success', 'skipped']) {
        const r = gate({ ...disabledEnv(v), ...notRun(p, result) });
        passes(r);
        assert.match(r.output, /providers-passed=true/);
        assert.match(r.summary, new RegExp(`- ${p}: 無効化中`));
        assert.match(r.summary, new RegExp(`\\| ${p} \\| ${result} \\| false \\| 無効化中 \\|`));
        assert.doesNotMatch(r.summary, new RegExp(`- ${other}: 無効化中`));
      }
    }
    // 残る provider は従来どおり（実行して通ったときだけ成功）
    const ou = other.toUpperCase();
    fails(gate({ ...disabledEnv(p), ...notRun(p), [`R_${ou}`]: 'failure' }));
    fails(gate({ ...disabledEnv(p), ...notRun(p), [`D_${ou}`]: 'false', [`S_${ou}`]: 'not-configured' }));
    fails(gate({ ...disabledEnv(p), ...notRun(p), [`D_${ou}`]: 'false', [`S_${ou}`]: '' }));
  }
});

test('無効化: 外した provider がレビューを実行していた・ジョブ結果が success・skipped 以外なら失敗（判定不能）', () => {
  for (const p of PROVIDERS) {
    const u = p.toUpperCase();
    const r = gate({ ...disabledEnv(p) });
    fails(r);
    assert.match(r.out, /無効化中なのにレビューが実行されています/);
    for (const result of ['failure', 'cancelled', '']) {
      const f = gate({ ...disabledEnv(p), ...notRun(p), [`R_${u}`]: result });
      fails(f);
      assert.match(f.out, /success・skipped ではありません/);
    }
    // enabled: false なら preflight は起動せず skip-reason は空。理由があれば job が走っている（食い違い）
    for (const reason of ['not-configured', 'branch-prefix']) {
      const f = gate({ ...disabledEnv(p), ...notRun(p), [`S_${u}`]: reason });
      fails(f);
      assert.match(f.out, /preflight が起動しています/);
    }
  }
});

test('無効化: 両方を外す値は受け付けず失敗する（順序・空白・大文字を問わない。fork・接頭辞の一致でも）', () => {
  const both = ['codex,antigravity', 'antigravity,codex', ' Codex , ANTIGRAVITY ', 'codex,antigravity,', 'codex,local-llm,antigravity'];
  for (const v of both) {
    // 値が名前 1 つと一致しないので、どちらの job も外されずに走る（X_* は false）
    const env = disabledEnv(v);
    assert.equal(env.X_CODEX, 'false');
    assert.equal(env.X_ANTIGRAVITY, 'false');
    const r = gate(env);
    fails(r);
    assert.match(r.out, /両方を外そうとしています/);
    assert.ok(!r.out.includes(v), '値を出している');
    assert.doesNotMatch(r.output, /providers-passed/);
    fails(gate({ ...env, HEAD_REPO: 'someone/fork', ...Object.fromEntries(PROVIDERS.map((p) => [`D_${p.toUpperCase()}`, 'false'])) }));
    fails(gate({ ...env, ...prefixSkipped, SKIP_PREFIXES: 'chore/', HEAD_REF: 'chore/x' }));
  }
});

test('無効化: 名前 1 つと一致しない値は何も外さず警告し、両方を判定する（値は出さない）', () => {
  for (const v of ['codx', 'local-llm', ' codex', 'codex,', 'codex,codex', 'gemini', 'codex antigravity', 'zz-typo-value-9']) {
    const env = disabledEnv(v);
    const r = gate(env);
    passes(r);
    assert.match(r.out, /::warning::Actions 変数 AI_REVIEW_DISABLED_PROVIDERS に/);
    assert.ok(!(r.out + r.summary).includes('zz-typo-value-9'), '値を出している');
    assert.doesNotMatch(r.summary, /無効化中/);
    // 何も外さないので、走っていない provider は従来どおり失敗
    fails(gate({ ...env, ...notRun('codex') }));
    fails(gate({ ...env, ...notRun('antigravity') }));
  }
});

test('無効化: fork の PR・接頭辞の一致は、残る provider で従来どおり判定する', () => {
  for (const p of PROVIDERS) {
    const other = PROVIDERS.find((q) => q !== p).toUpperCase();
    // fork: どちらも走っていない
    passes(gate({ ...disabledEnv(p), ...notRun(p), HEAD_REPO: 'someone/fork', [`D_${other}`]: 'false' }));
    // 接頭辞: 残る provider が branch-prefix で skip し、gate の判定も一致すれば通す
    const skipOther = { [`D_${other}`]: 'false', [`S_${other}`]: 'branch-prefix' };
    passes(gate({ ...disabledEnv(p), ...notRun(p), ...skipOther, SKIP_PREFIXES: 'chore/', HEAD_REF: 'chore/x' }));
    // gate の判定が一致しなければ失敗
    fails(gate({ ...disabledEnv(p), ...notRun(p), ...skipOther, SKIP_PREFIXES: 'chore/', HEAD_REF: 'feat/x' }));
  }
});

test('multi の入力 local-llm は boolean で既定 true（2026-12-08 に再開）', () => {
  const at = workflow.indexOf('      local-llm:');
  assert.ok(at >= 0, '入力 local-llm が無い');
  const body = [];
  for (let i = at + 1; i < workflow.length && /^ {8}/.test(workflow[i]); i += 1) body.push(workflow[i].trim());
  assert.ok(body.includes('type: boolean'), body.join('\n'));
  assert.ok(body.includes('default: true'), body.join('\n'));
});

test('multi が ai-review.yml へ渡す with: のキーは、すべて ai-review.yml の inputs にある', () => {
  // 未定義の入力を渡すと multi の run 全体（gate を含む）が起動時に失敗する。actionlint は @latest の
  // 呼び出し先の inputs を照合しないので、ここで照合する
  const inputs = reviewInputs();
  for (const p of callerJobs) {
    const b = jobBlock(p);
    const at = b.indexOf('    with:');
    assert.ok(at >= 0, `${p}: with: が無い`);
    for (let i = at + 1; i < b.length && /^ {6}\S/.test(b[i]); i += 1) {
      const key = b[i].trim().split(':')[0];
      assert.ok(inputs.has(key), `${p}: ai-review.yml に無い入力 ${key} を渡している`);
    }
  }
});

test('ai-review.yml の enabled は boolean で既定 true（multi 以外の呼び出しは従来どおり実行する）', () => {
  const body = reviewInputs().get('enabled');
  assert.ok(body, 'ai-review.yml に入力 enabled が無い');
  assert.ok(body.includes('type: boolean'), body.join('\n'));
  assert.ok(body.includes('default: true'), body.join('\n'));
});

test('ai-review.yml の preflight は local-llm の構成と codex・antigravity の fixed-home-dir: true でだけ enabled: false で起動しない（ほかの構成では起動して失敗する）', () => {
  assert.equal(
    reviewJobIfs().get('preflight'),
    "(inputs.enabled || !((inputs.provider == 'openai-compatible' && inputs.fixed-home-dir && !inputs.inline-comments) || ((inputs.provider == 'codex' || inputs.provider == 'antigravity') && inputs.fixed-home-dir))) && github.event.pull_request.head.repo.full_name == github.repository",
  );
  // multi の codex・antigravity はその構成で呼ぶ（provider の一時無効化で止めたときに preflight が起動しない）
  for (const p of PROVIDERS) {
    assert.ok(jobBlock(p).includes('      fixed-home-dir: true'), `${p}: fixed-home-dir: true が無い`);
  }
  // multi の local-llm はその構成で呼ぶ（止めたときに preflight が起動しない）
  const b = jobBlock('local-llm');
  for (const l of ['provider: openai-compatible', 'fixed-home-dir: true', 'inline-comments: false']) {
    assert.ok(b.includes(`      ${l}`), `local-llm: ${l} が無い`);
  }
});

// 式を括弧の外の && で分ける
function topLevelAnd(expr) {
  const terms = [];
  let depth = 0;
  let cur = '';
  for (let i = 0; i < expr.length; i += 1) {
    const c = expr[i];
    if (c === '(') depth += 1;
    if (c === ')') depth -= 1;
    if (depth === 0 && expr.startsWith('&&', i)) {
      terms.push(cur.trim());
      cur = '';
      i += 1;
      continue;
    }
    cur += c;
  }
  terms.push(cur.trim());
  return terms;
}

test('ai-review.yml の review・post_feedback の if: が inputs.enabled を条件に含む（止めたらどのジョブもランナーを要求しない）', () => {
  const jobs = reviewJobIfs();
  assert.deepEqual([...jobs.keys()].sort(), ['post_feedback', 'preflight', 'review']);
  jobs.delete('preflight');
  for (const [name, cond] of jobs) {
    assert.ok(cond, `${name}: if: が無い`);
    const expr = cond.replace(/^\$\{\{\s*/, '').replace(/\s*\}\}$/, '');
    // inputs.enabled を括弧の外の && の 1 項として持つ（括弧の外の || で他の条件と並べると止まらない）
    const terms = topLevelAnd(expr);
    assert.ok(terms.includes('inputs.enabled'), `${name}: if: に inputs.enabled が無い: ${cond}`);
    assert.ok(terms.every((t) => !/\|\|/.test(t) || /^\(.*\)$/.test(t)), `${name}: if: の括弧の外に || がある: ${cond}`);
  }
});

test('post_feedback は結果があるときと、local-llm の構成で review が失敗したときだけ走る', () => {
  assert.equal(
    reviewJobIfs().get('post_feedback'),
    "${{ always() && inputs.enabled && (needs.review.outputs.result_artifact != '' || (needs.review.result == 'failure' && needs.review.outputs.stale != 'true' && inputs.provider == 'openai-compatible' && inputs.fixed-home-dir && !inputs.inline-comments)) }}",
  );
  const at = reviewWorkflow.findIndex((l) => l.trim() === '- name: Download review result');
  assert.equal(reviewWorkflow[at + 1].trim(), "if: needs.review.outputs.result_artifact != ''");
});

// ---- gate の 2 つ目の step（local-llm の結果を待って読む） ----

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

const waitScript = scriptBlock('Wait for local-llm result');
const AsyncFunction = Object.getPrototypeOf(async () => {}).constructor;

const marker = (o = {}) => {
  const v = { reviewer: 'local-llm', run: '777', attempt: '1', completed: 'true', blocking: '0', ...o };
  return `## Local LLM PR レビュー\n\n本文\n\n<!-- ai-review-status reviewer=${v.reviewer} run=${v.run} attempt=${v.attempt} completed=${v.completed} blocking=${v.blocking} -->\n<!-- ai-review-summary reviewer=${v.reviewer} -->`;
};
const bot = (body, createdAt = '2026-12-08T00:05:00Z') => ({ body, createdAt, author: { login: 'github-actions' } });

// reviews: 取得ごとの PR レビューの列（配列の配列。最後の要素を以降も返す）。Error を入れるとその回は例外
async function wait({ reviews = [[]], comments = [], env = {}, pages = null, delayMs = 0 } = {}) {
  const calls = { reviews: 0, comments: 0, failed: [], summary: '', warnings: [] };
  const saved = { ...process.env };
  try {
    Object.assign(process.env, {
      LOCAL_LLM_ENABLED: 'true', LOCAL_LLM_ADVISORY: 'false', RUN_ID: '777', RUN_ATTEMPT: '1', PR_NUMBER: '5', PR_UPDATED_AT: '2026-12-08T00:00:00Z', WAIT_SECONDS: '0', POLL_SECONDS: '0', ...env,
    });
    const github = {
      graphql: async (query, vars) => {
        assert.equal(vars.number, 5);
        assert.ok(vars.request?.signal, 'request の上限時間が無い');
        if (/comments\(last: 100, before: \$cursor\)/.test(query)) {
          calls.comments += 1;
          return { repository: { pullRequest: { comments: { pageInfo: { hasPreviousPage: false }, nodes: comments } } } };
        }
        assert.match(query, /reviews\(last: 100, before: \$cursor\)/);
        if (delayMs) await new Promise((r) => setTimeout(r, delayMs));
        if (pages) {
          // pages: 新しい順のページの列（cursor は次に返すページの番号）
          const i = vars.cursor === null ? 0 : Number(vars.cursor);
          calls.reviews += 1;
          return { repository: { pullRequest: { reviews: { pageInfo: { hasPreviousPage: i + 1 < pages.length, startCursor: String(i + 1) }, nodes: pages[i] } } } };
        }
        const r = reviews[Math.min(calls.reviews, reviews.length - 1)];
        calls.reviews += 1;
        if (r instanceof Error) throw r;
        return { repository: { pullRequest: { reviews: { pageInfo: { hasPreviousPage: false }, nodes: r } } } };
      },
    };
    const summary = { addRaw: (t) => { calls.summary += t; return summary; }, write: async () => summary };
    const core = { info: () => {}, warning: (m) => calls.warnings.push(m), setFailed: (m) => calls.failed.push(m), summary };
    const context = { repo: { owner: 'o', repo: 'r' } };
    await new AsyncFunction('github', 'context', 'core', waitScript)(github, context, core);
    return calls;
  } finally {
    for (const k of Object.keys(process.env)) if (!(k in saved)) delete process.env[k];
    Object.assign(process.env, saved);
  }
}
const ok = (c) => assert.deepEqual(c.failed, [], c.summary);
const blocked = (c) => assert.equal(c.failed.length, 1, c.summary);

test('参考モード（AI_REVIEW_LOCAL_LLM_MODE が advisory）: 待たず、PR レビューを読まず、完走した P0/P1 でも止めない', async () => {
  const started = Date.now();
  const c = await wait({ env: { WAIT_SECONDS: '1800', POLL_SECONDS: '60', LOCAL_LLM_ADVISORY: 'true' }, reviews: [[bot(marker({ blocking: '3' }))]] });
  ok(c);
  assert.equal(c.reviews, 0, 'PR レビューを読んでいる');
  assert.equal(c.comments, 0, 'PR のコメントを読んでいる');
  assert.ok(Date.now() - started < 1000, '待っている');
  assert.match(c.summary, /参考のレビュー（gate は待たず、結果で止めない。/);
  assert.deepEqual(c.warnings, []);
  // off と重なっても読まない（off の「出ている結果を 1 回読んで止める」は止めるモードだけ）
  const off = await wait({ env: { LOCAL_LLM_ADVISORY: 'true', LOCAL_LLM_OFF: 'true' }, reviews: [[bot(marker({ blocking: '3' }))]] });
  ok(off);
  assert.equal(off.reviews, 0);
});

test('止めるモードが既定: advisory を明示したとき以外（式の評価結果が true 以外）は待って読み、完走した P0/P1 で止める', async () => {
  for (const v of ['false', '', 'TRUE', undefined]) {
    const c = await wait({ env: { LOCAL_LLM_ADVISORY: v }, reviews: [[bot(marker({ blocking: '3' }))]] });
    blocked(c);
    assert.equal(c.reviews, 1);
  }
});

test('止めるモード: 変数に blocking・advisory 以外の値（誤記など）が入っていれば、値を出さずに警告し、止めるモードとして扱う', async () => {
  const c = await wait({ env: { LOCAL_LLM_MODE_UNKNOWN: 'true' }, reviews: [[bot(marker({ blocking: '3' }))]] });
  blocked(c);
  assert.equal(c.warnings.length, 1);
  assert.match(c.warnings[0], /AI_REVIEW_LOCAL_LLM_MODE に blocking・advisory 以外の値が入っています。local-llm は止めるモードとして扱います/);
  // 未設定・空・blocking なら警告しない
  const none = await wait({ env: { LOCAL_LLM_MODE_UNKNOWN: 'false' }, reviews: [[bot(marker())]] });
  ok(none);
  assert.deepEqual(none.warnings, []);
});

test('待ち: 入力 local-llm: false なら読まずに未実施で通す', async () => {
  const c = await wait({ env: { LOCAL_LLM_ENABLED: 'false' }, reviews: [[bot(marker({ blocking: '3' }))]] });
  ok(c);
  assert.equal(c.reviews, 0);
  assert.match(c.summary, /未実施（入力 local-llm: false）/);
});

test('待ち: org の Actions 変数 AI_REVIEW_LOCAL_LLM が off なら待たず、出ている結果だけを 1 回読んで判定する', async () => {
  // 結果が無ければ未実施で通す（上限まで待たない。WAIT_SECONDS を大きくしても 1 回で終わる）
  const none = await wait({ env: { LOCAL_LLM_OFF: 'true', WAIT_SECONDS: '1800', POLL_SECONDS: '60' }, reviews: [[]] });
  ok(none);
  assert.equal(none.reviews, 1);
  assert.match(none.summary, /未実施（org の Actions 変数 AI_REVIEW_LOCAL_LLM が off。local LLM の保守中で、出ている結果も無い）/);
  // 完走して出たブロック対象の指摘（同じ attempt・前の attempt）は off でも止める
  blocked(await wait({ env: { LOCAL_LLM_OFF: 'true', WAIT_SECONDS: '1800' }, reviews: [[bot(marker({ blocking: '3' }))]] }));
  blocked(await wait({ env: { LOCAL_LLM_OFF: 'true', WAIT_SECONDS: '1800', RUN_ATTEMPT: '2' }, reviews: [[bot(marker({ blocking: '1' }))]] }));
  // 完走して指摘 0 件ならレビュー済みとして通す
  const done = await wait({ env: { LOCAL_LLM_OFF: 'true', WAIT_SECONDS: '1800' }, reviews: [[bot(marker())]] });
  ok(done);
  assert.match(done.summary, /レビュー済み・ブロック対象の指摘なし/);
  // off 以外（式の評価結果が false）は従来どおり待って読む
  blocked(await wait({ env: { LOCAL_LLM_OFF: 'false' }, reviews: [[bot(marker({ blocking: '3' }))]] }));
});

test('待ち: 同じ run・attempt で完了しブロック対象の指摘が 1 件以上なら失敗', async () => {
  const c = await wait({ reviews: [[bot(marker({ blocking: '2' }))]] });
  blocked(c);
  assert.match(c.failed[0], /ブロック対象の指摘が 2 件/);
});

test('待ち: 完了しブロック対象の指摘 0 件なら通す', async () => {
  const c = await wait({ reviews: [[bot(marker())]] });
  ok(c);
  assert.match(c.summary, /レビュー済み・ブロック対象の指摘なし/);
});

test('待ち: 未完了（completed=false）・完了でも数が無い（none）は未実施で通す（P0/P1 と誤認しない）', async () => {
  for (const o of [{ completed: 'false', blocking: 'none' }, { completed: 'false', blocking: '4' }, { completed: 'true', blocking: 'none' }]) {
    const c = await wait({ reviews: [[bot(marker(o))]] });
    ok(c);
    assert.match(c.summary, /未実施/);
  }
});

test('待ち: 結果が出るまで確認を続け、出たところで判定する', async () => {
  const c = await wait({ env: { WAIT_SECONDS: '5', POLL_SECONDS: '0.01' }, reviews: [[], [], [bot(marker({ blocking: '1' }))]] });
  blocked(c);
  assert.equal(c.reviews, 3);
  assert.equal(c.comments, 0, '上限の前にコメントを読んでいる');
});

test('待ち: 上限までに結果が出なければ未実施で通す（上限ではコメントも 1 回だけ読む）', async () => {
  const c = await wait({ env: { WAIT_SECONDS: '0.05', POLL_SECONDS: '0.01' }, reviews: [[]] });
  ok(c);
  assert.ok(c.reviews >= 2);
  assert.equal(c.comments, 1);
  assert.match(c.summary, /未実施（0 分待っても結果が出ない/);
});

test('待ち: createReview の失敗で issue コメントへ退避した結果も、上限のときに読んで判定する', async () => {
  const c = await wait({ comments: [bot(marker({ blocking: '1' }))] });
  blocked(c);
});

test('待ち: 別の run・別の reviewer・github-actions 以外の投稿・壊れたマーカーは読まない', async () => {
  const c = await wait({
    reviews: [[
      bot(marker({ run: '778', blocking: '5' })),
      bot(marker({ reviewer: 'codex', blocking: '5' })),
      { body: marker({ blocking: '5' }), author: { login: 'someone' } },
      { body: marker({ blocking: '5' }), author: null },
      bot(marker({ blocking: '5' }).replace('completed=true', 'completed=yes')),
    ]],
  });
  ok(c);
  assert.match(c.summary, /未実施/);
});

test('待ち: 同じ run・attempt に「指摘なし」と「指摘あり」が並んだら止める（偽の指摘なしで隠せない）', async () => {
  const c = await wait({ reviews: [[bot(marker({ blocking: '0' })), bot(marker({ blocking: '1' }))]] });
  blocked(c);
});

test('待ち: 今の attempt の結果を優先する（前の attempt の指摘では止めない）', async () => {
  const c = await wait({ env: { RUN_ATTEMPT: '2' }, reviews: [[bot(marker({ attempt: '1', blocking: '3' })), bot(marker({ attempt: '2', blocking: '0' }))]] });
  ok(c);
});

test('待ち: gate だけを re-run した（今の attempt の結果が上限まで出ない）ときは、同じ run の前の attempt の最後の結果を使う', async () => {
  const c = await wait({ env: { RUN_ATTEMPT: '3' }, reviews: [[bot(marker({ attempt: '1', blocking: '0' })), bot(marker({ attempt: '2', blocking: '1' }))]] });
  blocked(c);
  const c2 = await wait({ env: { RUN_ATTEMPT: '3' }, reviews: [[bot(marker({ attempt: '1', blocking: '4' })), bot(marker({ attempt: '2', blocking: '0' }))]] });
  ok(c2);
  // 後の attempt の結果は使わない
  const c3 = await wait({ env: { RUN_ATTEMPT: '1' }, reviews: [[bot(marker({ attempt: '2', blocking: '1' }))]] });
  ok(c3);
});

test('待ち: 一時的な取得の失敗は再試行し、権限・不存在の失敗は待たずに未実施で通す', async () => {
  const transient = Object.assign(new Error('502'), { status: 502 });
  const c = await wait({ env: { WAIT_SECONDS: '5', POLL_SECONDS: '0.01' }, reviews: [transient, [bot(marker({ blocking: '1' }))]] });
  blocked(c);
  for (const e of [Object.assign(new Error('403'), { status: 403 }), Object.assign(new Error('gql'), { errors: [{ type: 'FORBIDDEN' }] })]) {
    const c2 = await wait({ env: { WAIT_SECONDS: '5', POLL_SECONDS: '0.01' }, reviews: [e] });
    ok(c2);
    assert.equal(c2.reviews, 1);
    assert.match(c2.summary, /判定不能: PR レビューを読めない/);
  }
  // 上限まで読めなければ判定不能で通す
  const c3 = await wait({ env: { WAIT_SECONDS: '0.03', POLL_SECONDS: '0.01' }, reviews: [transient] });
  ok(c3);
  assert.match(c3.summary, /判定不能/);
});

test('待ち: run・attempt・PR 番号が不正なら読まずに未実施で通す', async () => {
  for (const env of [{ RUN_ID: '' }, { RUN_ID: '7a' }, { RUN_ATTEMPT: '0' }, { PR_NUMBER: '' }]) {
    const c = await wait({ env, reviews: [[bot(marker({ blocking: '1' }))]] });
    ok(c);
    assert.equal(c.reviews, 0);
  }
});

test('待ち: 投稿が積まれても、PR の更新時刻より前に届くまで遡って読む（押し出しで本物を隠せない）', async () => {
  const spam = (n) => Array.from({ length: n }, () => ({ body: 'x', createdAt: '2026-12-08T00:10:00Z', author: { login: 'someone' } }));
  const c = await wait({ pages: [spam(100), spam(100), [...spam(50), bot(marker({ blocking: '1' }))]] });
  blocked(c);
  assert.equal(c.reviews, 3);
  // 更新時刻より 10 分以上前の投稿に届いたら、それより前は読まない
  const old = { body: 'old', createdAt: '2026-12-07T00:00:00Z', author: { login: 'someone' } };
  const c2 = await wait({ pages: [[bot(marker()), old], [bot(marker({ blocking: '9' }))]] });
  ok(c2);
  assert.equal(c2.reviews, 1);
});

test('待ち: rate limit の 403 は一時的な失敗として再試行する', async () => {
  const limited = Object.assign(new Error('API rate limit exceeded'), { status: 403 });
  const c = await wait({ env: { WAIT_SECONDS: '5', POLL_SECONDS: '0.01' }, reviews: [limited, [bot(marker({ blocking: '1' }))]] });
  blocked(c);
  const gqlLimited = Object.assign(new Error('gql'), { errors: [{ type: 'RATE_LIMITED' }] });
  const c2 = await wait({ env: { WAIT_SECONDS: '5', POLL_SECONDS: '0.01' }, reviews: [gqlLimited, [bot(marker())]] });
  ok(c2);
  assert.equal(c2.reviews, 2);
});

test('待ち: 遡りの取得にも締切（上限 + 2 分）を掛け、締切を過ぎたら打ち切って判定する', async () => {
  // 上限 0 秒・締切 120 秒。1 ページ 0.05 秒 × 20 ページなら締切内なので全部読む
  const spam = (n) => Array.from({ length: n }, () => ({ body: 'x', createdAt: '2026-12-08T00:10:00Z', author: { login: 'someone' } }));
  const many = Array.from({ length: 25 }, () => spam(100));
  const c = await wait({ pages: many, delayMs: 1 });
  ok(c);
  assert.equal(c.reviews, 20, '遡りの上限（20 ページ）で止まらない');
  // 締切を過ぎていれば 1 ページも読まずに打ち切る（WAIT_SECONDS を負の締切になる値にはできないので、上限 + 2 分を待てない代わりに
  // Date.now を進めて確かめる）
  const realNow = Date.now;
  let calls = 0;
  Date.now = () => { calls += 1; return realNow() + (calls > 1 ? 10 * 60 * 1000 : 0); };
  try {
    const c2 = await wait({ pages: [[bot(marker({ blocking: '1' }))]] });
    ok(c2);
    assert.equal(c2.reviews, 0);
    assert.ok(c2.warnings.some((w) => /締切で打ち切りました/.test(w)), c2.warnings.join('\n'));
  } finally {
    Date.now = realNow;
  }
});

test('ai-review.yml の preflight / post_feedback の既定は private が gha-light・public が ubuntu-latest', () => {
  const single = readFileSync(join(dirname(workflowPath), 'ai-review.yml'), 'utf8').split('\n');
  const expected = "    runs-on: ${{ inputs.post-feedback-runner != '' && (startsWith(inputs.post-feedback-runner, '[') && fromJSON(inputs.post-feedback-runner) || inputs.post-feedback-runner)"
    + " || (github.event.repository.private && 'gha-light' || 'ubuntu-latest') }}";
  for (const job of ['preflight', 'post_feedback']) {
    const at = single.indexOf(`  ${job}:`);
    assert.ok(at >= 0, `ai-review.yml に ${job} が無い`);
    const runsOn = single.slice(at + 1).find((l) => /^ {4}runs-on: /.test(l));
    assert.equal(runsOn, expected, `${job} の runs-on が想定と違う`);
  }
});

// ---- local-llm の参考モードと止めるモード（2026-12-11 オーナー決定） ----

test('モードの切り替えは同じ変数・同じ比較で揃え、codex・antigravity には渡さない・timeout は変えない', () => {
  const text = workflow.join('\n');
  // 参考モードにするのは == 'advisory' だけ（local-llm の advisory と gate の LOCAL_LLM_ADVISORY）。もう 1 つは警告用の判定
  const uses = [...text.matchAll(/vars\.AI_REVIEW_LOCAL_LLM_MODE(?!L)[^}]*/g)].map((m) => m[0].trim());
  assert.equal(uses.length, 3, uses.join('\n'));
  assert.equal(uses.filter((u) => u === "vars.AI_REVIEW_LOCAL_LLM_MODE == 'advisory'").length, 2, uses.join('\n'));
  assert.ok(uses.includes("vars.AI_REVIEW_LOCAL_LLM_MODE != '' && vars.AI_REVIEW_LOCAL_LLM_MODE != 'advisory' && vars.AI_REVIEW_LOCAL_LLM_MODE != 'blocking'"), uses.join('\n'));
  for (const p of PROVIDERS) {
    const b = jobBlock(p);
    assert.ok(!b.some((l) => /AI_REVIEW_LOCAL_LLM_MODE|advisory|result-deadline-minutes/.test(l)), `${p}: local-llm のモードの値を渡している`);
  }
  // timeout（と ai-review.yml の 1 回の要求の上限）は local-llm も含めて入力 timeout-minutes のまま（2026-12-11。延ばさない）
  for (const p of callerJobs) {
    assert.deepEqual(jobBlock(p).filter((l) => /^ {6}timeout-minutes: /.test(l)), ['      timeout-minutes: ${{ inputs.timeout-minutes }}'], `${p}: timeout-minutes を素通ししていない`);
  }
});

test('ai-review.yml の advisory は boolean で既定 false（直接の呼び出しは従来どおり）', () => {
  const a = reviewInputs().get('advisory');
  assert.ok(a, 'ai-review.yml に入力 advisory が無い');
  assert.ok(a.includes('type: boolean') && a.includes('default: false'), a.join('\n'));
});

test('ai-review.yml の Gate on blocking findings は local-llm の構成のときだけ advisory を効かせる', () => {
  const at = reviewWorkflow.findIndex((l) => l.trim() === '- name: Gate on blocking findings');
  assert.ok(at >= 0);
  const body = reviewWorkflow.slice(at, reviewWorkflow.findIndex((l, i) => i > at && /^ {8}run: \|$/.test(l)));
  assert.ok(body.includes("          ADVISORY: ${{ inputs.advisory && inputs.provider == 'openai-compatible' && inputs.fixed-home-dir && !inputs.inline-comments }}"), body.join('\n'));
});

// ---- ブロック対象の priority の Actions 変数（2026-12-21 オーナー決定） ----

test('multi はブロック対象の priority の変数を読まず、入力 block-priorities をそのまま全 provider に渡す', () => {
  const text = workflow.join('\n');
  assert.doesNotMatch(text, /vars\.AI_REVIEW_[A-Z_]*BLOCK_PRIORITIES/);
  for (const p of callerJobs) {
    assert.deepEqual(jobBlock(p).filter((l) => /block-priorities:/.test(l)), ['      block-priorities: ${{ inputs.block-priorities }}'], p);
  }
});
