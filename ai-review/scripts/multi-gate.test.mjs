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
    writeFileSync(summary, '');
    const env = { PATH: process.env.PATH, ...BASE_ENV, ...overrides, GITHUB_STEP_SUMMARY: summary };
    const r = spawnSync('bash', ['-c', gateScript], { env, encoding: 'utf8' });
    return { status: r.status, out: r.stdout + r.stderr, summary: readFileSync(summary, 'utf8') };
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}
const passes = (r) => assert.equal(r.status, 0, r.out);
const fails = (r) => assert.notEqual(r.status, 0, r.out);
const prefixSkipped = { D_CODEX: 'false', S_CODEX: 'branch-prefix', D_ANTIGRAVITY: 'false', S_ANTIGRAVITY: 'branch-prefix' };

test('workflow の needs・env・PROVIDERS が同じ provider の集合になっている', () => {
  const text = workflow.join('\n');
  const needs = text.match(/^\s+needs: \[([^\]]*)\]$/m)[1].split(',').map((s) => s.trim());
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

test('全 provider が success でレビューを実行したら通す', () => {
  const r = gate();
  passes(r);
  assert.match(r.summary, /\| codex \| success \| true \|/);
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

// ---- local-llm（gate の外。観察中。#368） ----

test('local-llm は設定ファイル方式の openai-compatible を呼び、まとめだけ・指摘での失敗は他と同じ', () => {
  const b = jobBlock('local-llm');
  assert.equal(b[0], '    uses: Fandhe-AI/actions/.github/workflows/ai-review.yml@latest');
  // 入力 local-llm（既定 true。2026-12-07 に一時停止、2026-12-08 に再開）を ai-review.yml の enabled へ渡して走らせるかを決める
  assert.ok(b.includes('      enabled: ${{ inputs.local-llm }}'), 'local-llm: enabled: ${{ inputs.local-llm }} が無い');
  for (const l of [
    'provider: openai-compatible', 'fixed-home-dir: true', 'runner: llm', 'reviewer-id: local-llm',
    'reviewer-name: Local LLM', 'reasoning-effort: low', 'inline-comments: false',
  ]) {
    assert.ok(b.includes(`      ${l}`), `local-llm: ${l} が無い`);
  }
  // 指摘で失敗させない入力は fail-closed の弱体化になるため渡さない（#464 の P0）
  assert.ok(!b.some((l) => /fail-on-findings/.test(l)), 'local-llm: fail-on-findings を渡している');
  assert.ok(b.some((l) => /^ {6}model: \S+$/.test(l)), 'local-llm: model が無い');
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

test('local-llm は gate の needs・PROVIDERS・env に無い（gate は local-llm を待たない）', () => {
  const gateJob = jobBlock('ai-review-gate').join('\n');
  assert.doesNotMatch(gateJob, /local-llm|LOCAL_LLM/);
  const needs = gateJob.match(/^\s+needs: \[([^\]]*)\]$/m)[1].split(',').map((s) => s.trim());
  assert.ok(!needs.includes('local-llm'));
  assert.ok(!PROVIDERS.includes('local-llm'));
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

test('multi の provider のジョブは呼び出し側に if: を持たない（止めても check が子ジョブ名で出る）', () => {
  for (const p of callerJobs) {
    assert.ok(!jobBlock(p).some((l) => /^ {4}if:/.test(l)), `${p}: 呼び出し側に if: がある`);
  }
});

test('enabled を渡すのは local-llm だけ（gate の対象の provider は止められない）', () => {
  for (const p of PROVIDERS) {
    assert.ok(!jobBlock(p).some((l) => /^ {6}enabled:/.test(l)), `${p}: enabled を渡している`);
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

test('ai-review.yml の preflight は local-llm の構成でだけ enabled: false で起動しない（ほかの構成では起動して失敗する）', () => {
  assert.equal(
    reviewJobIfs().get('preflight'),
    "(inputs.enabled || !(inputs.provider == 'openai-compatible' && inputs.fixed-home-dir && !inputs.inline-comments)) && github.event.pull_request.head.repo.full_name == github.repository",
  );
  // multi の local-llm はその構成で呼ぶ（止めたときに preflight が起動しない）
  const b = jobBlock('local-llm');
  for (const l of ['provider: openai-compatible', 'fixed-home-dir: true', 'inline-comments: false']) {
    assert.ok(b.includes(`      ${l}`), `local-llm: ${l} が無い`);
  }
});

test('ai-review.yml の review・post_feedback の if: が inputs.enabled を条件に含む（止めたらどのジョブもランナーを要求しない）', () => {
  const jobs = reviewJobIfs();
  assert.deepEqual([...jobs.keys()].sort(), ['post_feedback', 'preflight', 'review']);
  jobs.delete('preflight');
  for (const [name, cond] of jobs) {
    assert.ok(cond, `${name}: if: が無い`);
    const expr = cond.replace(/^\$\{\{\s*/, '').replace(/\s*\}\}$/, '');
    // inputs.enabled を && の 1 項として持つ（|| で他の条件と並べると止まらない）
    assert.doesNotMatch(expr, /\|\|/, `${name}: if: に || がある`);
    assert.ok(expr.split('&&').map((t) => t.trim()).includes('inputs.enabled'), `${name}: if: に inputs.enabled が無い: ${cond}`);
  }
});
