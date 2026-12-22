// ai-review.yml の preflight（Resolve inputs and decide whether to review）と review ジョブ（home-dir 検証・
// 作業ツリーの正規化・Antigravity CLI の導入と実行・openai-compatible の設定ファイル方式）の単体テスト
// （node --test。外部のネットワーク・gh は使わない。設定ファイル方式は 127.0.0.1 の HTTP サーバーだけを使う。
// curl・agy などは代役に差し替える）。
// workflow の run: 本文をそのまま取り出して bash で実行するので、テスト用の写しとの乖離が起きない。
// bash 4 以降が要る（本文が ${VAR^^} を使う。GitHub ホステッドの ubuntu は bash 5）。
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { spawn, spawnSync } from 'node:child_process';
import { chmodSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, symlinkSync, writeFileSync } from 'node:fs';
import { createServer } from 'node:http';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const workflowPath = join(dirname(fileURLToPath(import.meta.url)), '..', '..', '.github', 'workflows', 'ai-review.yml');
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

const decideScript = runBlock('Resolve inputs and decide whether to review');

// preflight の env（未指定は wrapper の既定値・未設定の variable / secret と同じ）
const BASE_ENV = {
  PROVIDER: 'codex',
  REVIEWER_ID: '',
  REVIEWER_NAME: '',
  MODEL: '',
  EFFORT: '',
  CLI_VERSION: '',
  AUTH: 'auto',
  FIXED_HOME_DIR: 'false',
  INLINE_COMMENTS: 'true',
  ENABLED: 'true',
  RESULT_DEADLINE_MINUTES: '0',
  ADVISORY: 'false',
  API_BASE_URL: '',
  API_RESPONSE_FORMAT: 'json_schema',
  SKIP_PREFIXES: '',
  HEAD_REF: 'feat/x',
  VAR_CODEX_HOME_DIR: '',
  VAR_CLAUDE_HOME_DIR: '',
  VAR_GEMINI_HOME_DIR: '',
  VAR_API_BASE_URLS: '',
  HAS_API_KEY: 'false',
  BLOCK_PRIORITIES: 'P0,P1',
  VAR_BLOCK_PRIORITIES: '',
  VAR_CODEX_BLOCK_PRIORITIES: '',
  VAR_ANTIGRAVITY_BLOCK_PRIORITIES: '',
  VAR_LOCAL_LLM_BLOCK_PRIORITIES: '',
};

function decide(overrides = {}) {
  const dir = mkdtempSync(join(tmpdir(), 'ai-review-decide-'));
  try {
    const outFile = join(dir, 'output');
    writeFileSync(outFile, '');
    const env = { PATH: process.env.PATH, ...BASE_ENV, ...overrides, GITHUB_OUTPUT: outFile };
    const r = spawnSync('bash', ['-c', decideScript], { env, encoding: 'utf8' });
    const outputs = {};
    for (const line of readFileSync(outFile, 'utf8').split('\n')) {
      const eq = line.indexOf('=');
      if (eq > 0) outputs[line.slice(0, eq)] = line.slice(eq + 1);
    }
    return { status: r.status, stdout: r.stdout, stderr: r.stderr, outputs };
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}

const reviews = (r, authMode, homeDir) => {
  assert.equal(r.status, 0, r.stdout + r.stderr);
  assert.equal(r.outputs.run, 'true');
  assert.equal(r.outputs['auth-mode'], authMode);
  assert.equal(r.outputs['home-dir'], homeDir);
};
const skips = (r, reason) => {
  assert.equal(r.status, 0, r.stdout + r.stderr);
  assert.equal(r.outputs.run, 'false');
  assert.equal(r.outputs['skip-reason'], reason);
};
const fails = (r, pattern) => {
  assert.notEqual(r.status, 0);
  assert.notEqual(r.outputs.run, 'true');
  assert.match(r.stdout, pattern);
};

// ---- 直接の呼び出し（fixed-home-dir 既定 false）: 従来の挙動 ----

test('直接の呼び出し: variable も secret も無ければ not-configured で skip', () => {
  for (const provider of ['codex', 'claude', 'gemini']) {
    skips(decide({ PROVIDER: provider }), 'not-configured');
  }
});

test('直接の呼び出し: variable があれば home-dir', () => {
  reviews(decide({ VAR_CODEX_HOME_DIR: '/srv/codex-home' }), 'home-dir', '/srv/codex-home');
  reviews(decide({ PROVIDER: 'gemini', VAR_GEMINI_HOME_DIR: '/srv/gemini-home' }), 'home-dir', '/srv/gemini-home');
});

test('直接の呼び出し: secret だけなら api-key、auth: home-dir では skip', () => {
  reviews(decide({ HAS_API_KEY: 'true' }), 'api-key', '');
  skips(decide({ HAS_API_KEY: 'true', AUTH: 'home-dir' }), 'not-configured');
});

test('直接の呼び出し: variable が相対パス・.. を含むと失敗', () => {
  fails(decide({ VAR_CODEX_HOME_DIR: 'relative' }), /CODEX_HOME_DIR/);
  fails(decide({ VAR_CODEX_HOME_DIR: '/opt/../etc' }), /CODEX_HOME_DIR/);
});

test('直接の呼び出し: skip-branch-prefixes の一致は branch-prefix で skip', () => {
  skips(decide({ SKIP_PREFIXES: 'chore/skills-update-', HEAD_REF: 'chore/skills-update-1', VAR_CODEX_HOME_DIR: '/srv/c' }), 'branch-prefix');
});

test('直接の呼び出し: API provider の既存の分岐', () => {
  skips(decide({ PROVIDER: 'grok', MODEL: 'grok-5' }), 'not-configured');
  reviews(decide({ PROVIDER: 'grok', MODEL: 'grok-5', HAS_API_KEY: 'true' }), 'api-key', '');
  skips(decide({ PROVIDER: 'openai-compatible', MODEL: 'm' }), 'not-configured');
});

test('不正な auth は失敗', () => {
  fails(decide({ AUTH: 'other' }), /auth input/);
});

// ---- fixed-home-dir: true（multi からの呼び出し） ----

test('fixed-home-dir: variable が無ければ provider ごとの決まったパスを使う', () => {
  reviews(decide({ FIXED_HOME_DIR: 'true' }), 'home-dir', '/opt/codex');
  reviews(decide({ PROVIDER: 'gemini', FIXED_HOME_DIR: 'true' }), 'home-dir', '/opt/gemini');
  reviews(decide({ FIXED_HOME_DIR: 'true', AUTH: 'home-dir' }), 'home-dir', '/opt/codex');
});

test('fixed-home-dir: variable があれば variable を優先する', () => {
  reviews(decide({ FIXED_HOME_DIR: 'true', VAR_CODEX_HOME_DIR: '/srv/codex-home' }), 'home-dir', '/srv/codex-home');
  reviews(decide({ PROVIDER: 'gemini', FIXED_HOME_DIR: 'true', VAR_GEMINI_HOME_DIR: '/srv/g' }), 'home-dir', '/srv/g');
  fails(decide({ FIXED_HOME_DIR: 'true', VAR_CODEX_HOME_DIR: 'relative' }), /CODEX_HOME_DIR/);
});

test('fixed-home-dir: secret があっても決まったパスの home-dir を使う（auth: auto）', () => {
  reviews(decide({ FIXED_HOME_DIR: 'true', HAS_API_KEY: 'true' }), 'home-dir', '/opt/codex');
});

test('fixed-home-dir: 決まったパスの無い provider・api-key との併用は skip せず失敗', () => {
  fails(decide({ PROVIDER: 'claude', FIXED_HOME_DIR: 'true' }), /決まったパスがありません/);
  fails(decide({ PROVIDER: 'grok', MODEL: 'grok-5', HAS_API_KEY: 'true', FIXED_HOME_DIR: 'true' }), /fixed-home-dir/);
  fails(decide({ FIXED_HOME_DIR: 'true', AUTH: 'api-key', HAS_API_KEY: 'true' }), /api-key/);
});

// ---- openai-compatible + fixed-home-dir: true（設定ファイル方式。multi の local-llm） ----

const fixedFile = { PROVIDER: 'openai-compatible', MODEL: 'deepseek-v4.1-flash', FIXED_HOME_DIR: 'true' };

test('設定ファイル方式: /opt/llm を使い、接続先は preflight で決めない', () => {
  const r = decide({ ...fixedFile, EFFORT: 'low', REVIEWER_ID: 'local-llm', REVIEWER_NAME: 'Local LLM' });
  reviews(r, 'fixed-file', '/opt/llm');
  assert.equal(r.outputs.mode, 'api');
  assert.equal(r.outputs['api-base-url'], '');
  assert.equal(r.outputs.model, 'deepseek-v4.1-flash');
  assert.equal(r.outputs.effort, 'low');
  assert.equal(r.outputs['reviewer-id'], 'local-llm');
  assert.equal(r.outputs['reviewer-name'], 'Local LLM');
});

test('設定ファイル方式: api-base-url・許可リストの variable・secret API_KEY・auth の明示との混在は失敗', () => {
  fails(decide({ ...fixedFile, API_BASE_URL: 'http://127.0.0.1:8000/v1', VAR_API_BASE_URLS: 'http://127.0.0.1:8000/v1' }), /api-base-url/);
  fails(decide({ ...fixedFile, API_BASE_URL: 'http://127.0.0.1:8000/v1' }), /api-base-url/);
  fails(decide({ ...fixedFile, VAR_API_BASE_URLS: 'http://127.0.0.1:8000/v1' }), /AI_REVIEW_API_BASE_URLS/);
  fails(decide({ ...fixedFile, HAS_API_KEY: 'true' }), /API_KEY/);
  for (const auth of ['api-key', 'home-dir']) {
    fails(decide({ ...fixedFile, AUTH: auth }), /auth/);
  }
});

test('設定ファイル方式: model が無い・不正なら失敗', () => {
  fails(decide({ ...fixedFile, MODEL: '' }), /model input が必須/);
  fails(decide({ ...fixedFile, MODEL: 'bad model' }), /model input/);
});

test('設定ファイル方式: 設定ミスは skip 対象のブランチでも失敗にし、正しい設定は branch-prefix で skip', () => {
  fails(decide({ ...fixedFile, HAS_API_KEY: 'true', SKIP_PREFIXES: 'chore/', HEAD_REF: 'chore/x' }), /API_KEY/);
  skips(decide({ ...fixedFile, SKIP_PREFIXES: 'chore/', HEAD_REF: 'chore/x' }), 'branch-prefix');
});

test('直接の呼び出し（fixed-home-dir なし）の openai-compatible は今までどおり', () => {
  skips(decide({ PROVIDER: 'openai-compatible', MODEL: 'm', API_BASE_URL: 'http://127.0.0.1:8000/v1' }), 'not-configured');
  const r = decide({ PROVIDER: 'openai-compatible', MODEL: 'm', API_BASE_URL: 'http://127.0.0.1:8000/v1', VAR_API_BASE_URLS: 'http://127.0.0.1:8000/v1' });
  reviews(r, 'none', '');
  assert.equal(r.outputs['api-base-url'], 'http://127.0.0.1:8000/v1');
  reviews(decide({ PROVIDER: 'openai-compatible', MODEL: 'm', API_BASE_URL: 'http://127.0.0.1:8000/v1', VAR_API_BASE_URLS: 'http://127.0.0.1:8000/v1', HAS_API_KEY: 'true' }), 'api-key', '');
});

test('inline-comments: false は設定ファイル方式でだけ通し、true / false 以外は失敗', () => {
  reviews(decide({ ...fixedFile, INLINE_COMMENTS: 'false' }), 'fixed-file', '/opt/llm');
  fails(decide({ FIXED_HOME_DIR: 'true', INLINE_COMMENTS: 'false' }), /inline-comments: false/);
  fails(decide({ VAR_CODEX_HOME_DIR: '/srv/codex', INLINE_COMMENTS: 'false' }), /inline-comments: false/);
  fails(decide({ PROVIDER: 'openai-compatible', MODEL: 'm', API_BASE_URL: 'http://127.0.0.1:8000/v1', VAR_API_BASE_URLS: 'http://127.0.0.1:8000/v1', INLINE_COMMENTS: 'false' }), /inline-comments: false/);
  // 設定ミスは skip 対象のブランチでも失敗にする
  fails(decide({ VAR_CODEX_HOME_DIR: '/srv/codex', INLINE_COMMENTS: 'false', SKIP_PREFIXES: 'chore/', HEAD_REF: 'chore/x' }), /inline-comments: false/);
  fails(decide({ ...fixedFile, INLINE_COMMENTS: 'no' }), /inline-comments input/);
});

// 止められる構成（local-llm の構成と、codex・antigravity の fixed-home-dir: true。2026-12-11 の provider の一時無効化）では
// preflight 自体が if で起動しない（multi-gate.test.mjs で if: の式を固定している）。その構成で preflight に来た場合も失敗にする
test('enabled: false で preflight に来たら失敗（止められる構成では preflight 自体が起動しない）', () => {
  const fixedFile = { PROVIDER: 'openai-compatible', MODEL: 'm', FIXED_HOME_DIR: 'true', INLINE_COMMENTS: 'false' };
  fails(decide({ ENABLED: 'false', VAR_CODEX_HOME_DIR: '/srv/codex' }), /enabled: false/);
  fails(decide({ ENABLED: 'false', FIXED_HOME_DIR: 'true' }), /enabled: false/);
  fails(decide({ ENABLED: 'false', PROVIDER: 'antigravity', FIXED_HOME_DIR: 'true' }), /enabled: false/);
  fails(decide({ ENABLED: 'false', PROVIDER: 'openai-compatible', MODEL: 'm', API_BASE_URL: 'http://127.0.0.1:8000/v1', VAR_API_BASE_URLS: 'http://127.0.0.1:8000/v1' }), /enabled: false/);
  fails(decide({ ENABLED: 'false', PROVIDER: 'openai-compatible', MODEL: 'm', FIXED_HOME_DIR: 'true' }), /enabled: false/);
  // skip 対象のブランチ・資格情報が無い（not-configured になる）構成でも skip にせず失敗にする
  fails(decide({ ENABLED: 'false', SKIP_PREFIXES: 'chore/', HEAD_REF: 'chore/x' }), /enabled: false/);
  fails(decide({ ENABLED: 'false' }), /enabled: false/);
  // 値の検証
  fails(decide({ ...fixedFile, ENABLED: 'no' }), /enabled input/);
  reviews(decide({ ...fixedFile, ENABLED: 'true' }), 'fixed-file', '/opt/llm');
});

test('result-deadline-minutes は local-llm の構成でだけ 0 以外を通し、開始時刻と分数を出す', () => {
  const llm = { PROVIDER: 'openai-compatible', MODEL: 'm', FIXED_HOME_DIR: 'true', INLINE_COMMENTS: 'false' };
  const before = Math.floor(Date.now() / 1000);
  const r = decide({ ...llm, RESULT_DEADLINE_MINUTES: '30' });
  reviews(r, 'fixed-file', '/opt/llm');
  assert.equal(r.outputs['deadline-minutes'], '30');
  const at = Number(r.outputs['started-at']);
  assert.ok(Number.isInteger(at) && at >= before && at <= Math.floor(Date.now() / 1000) + 1, `started-at: ${r.outputs['started-at']}`);
  assert.equal(decide({ ...llm }).outputs['deadline-minutes'], '0');
  reviews(decide({ ...llm, RESULT_DEADLINE_MINUTES: '1440' }), 'fixed-file', '/opt/llm');
  reviews(decide({ ...llm, RESULT_DEADLINE_MINUTES: '5' }), 'fixed-file', '/opt/llm');
  // ほかの構成では 0 以外を失敗にする（skip 対象のブランチでも）
  fails(decide({ VAR_CODEX_HOME_DIR: '/srv/codex', RESULT_DEADLINE_MINUTES: '30' }), /result-deadline-minutes は openai-compatible/);
  fails(decide({ PROVIDER: 'openai-compatible', MODEL: 'm', FIXED_HOME_DIR: 'true', RESULT_DEADLINE_MINUTES: '30' }), /result-deadline-minutes は openai-compatible/);
  fails(decide({ VAR_CODEX_HOME_DIR: '/srv/codex', RESULT_DEADLINE_MINUTES: '30', SKIP_PREFIXES: 'chore/', HEAD_REF: 'chore/x' }), /result-deadline-minutes は openai-compatible/);
  // 値の検証
  // 1〜4 は review が必ず締切で止まるので受け付けない
  for (const v of ['', '-1', '1', '4', '1441', '30.5', '030', '1e3', '30\n']) {
    fails(decide({ ...llm, RESULT_DEADLINE_MINUTES: v }), /result-deadline-minutes は 0 または 5〜1440/);
  }
});

test('指摘で review を失敗させない汎用の入力（fail-on-findings）は持たない（fail-closed の弱体化を防ぐ。#464）', () => {
  const wf = readFileSync(new URL('../../.github/workflows/ai-review.yml', import.meta.url), 'utf8');
  assert.doesNotMatch(wf, /fail-on-findings|FAIL_ON_FINDINGS/);
});

test('advisory: true は local-llm の構成（設定ファイル方式・inline-comments: false）でだけ通す（2026-12-11。ほかは skip 対象のブランチでも失敗）', () => {
  const llm = { PROVIDER: 'openai-compatible', MODEL: 'm', FIXED_HOME_DIR: 'true', INLINE_COMMENTS: 'false' };
  reviews(decide({ ...llm, ADVISORY: 'true' }), 'fixed-file', '/opt/llm');
  reviews(decide({ ...llm, ADVISORY: 'false' }), 'fixed-file', '/opt/llm');
  for (const o of [
    { VAR_CODEX_HOME_DIR: '/srv/codex' },
    { FIXED_HOME_DIR: 'true' },
    { PROVIDER: 'antigravity', FIXED_HOME_DIR: 'true' },
    { PROVIDER: 'openai-compatible', MODEL: 'm', FIXED_HOME_DIR: 'true' },
    { PROVIDER: 'openai-compatible', MODEL: 'm', API_BASE_URL: 'http://127.0.0.1:8000/v1', VAR_API_BASE_URLS: 'http://127.0.0.1:8000/v1' },
    { VAR_CODEX_HOME_DIR: '/srv/codex', SKIP_PREFIXES: 'chore/', HEAD_REF: 'chore/x' },
  ]) {
    fails(decide({ ...o, ADVISORY: 'true' }), /advisory: true は openai-compatible/);
  }
  fails(decide({ ...llm, ADVISORY: 'yes' }), /advisory input/);
});

test('fixed-home-dir: claude でも variable があれば variable を使う', () => {
  reviews(decide({ PROVIDER: 'claude', FIXED_HOME_DIR: 'true', VAR_CLAUDE_HOME_DIR: '/srv/claude' }), 'home-dir', '/srv/claude');
});

test('effort: claude も既定は low（default でモデル既定に戻す・明示した値は保つ）', () => {
  const r = decide({ PROVIDER: 'claude', VAR_CLAUDE_HOME_DIR: '/srv/claude' });
  reviews(r, 'home-dir', '/srv/claude');
  assert.equal(r.outputs.effort, 'low');
  assert.equal(decide({ PROVIDER: 'claude', VAR_CLAUDE_HOME_DIR: '/srv/claude', EFFORT: 'default' }).outputs.effort, '');
  assert.equal(decide({ PROVIDER: 'claude', VAR_CLAUDE_HOME_DIR: '/srv/claude', EFFORT: 'high' }).outputs.effort, 'high');
  assert.equal(decide({ VAR_CODEX_HOME_DIR: '/srv/codex' }).outputs.effort, 'low');
  assert.equal(decide({ PROVIDER: 'gemini', VAR_GEMINI_HOME_DIR: '/srv/gemini' }).outputs.effort, '');
});

test('fixed-home-dir: 設定ミスは skip 対象のブランチでも失敗にする', () => {
  fails(decide({ PROVIDER: 'grok', MODEL: 'grok-5', FIXED_HOME_DIR: 'true', SKIP_PREFIXES: 'chore/', HEAD_REF: 'chore/x' }), /fixed-home-dir/);
});

test('fixed-home-dir: skip-branch-prefixes の一致は branch-prefix で skip', () => {
  skips(decide({ FIXED_HOME_DIR: 'true', SKIP_PREFIXES: 'chore/skills-update-', HEAD_REF: 'chore/skills-update-1' }), 'branch-prefix');
});

test('fixed-home-dir: true / false 以外は失敗', () => {
  fails(decide({ FIXED_HOME_DIR: '/tmp/x' }), /fixed-home-dir/);
});

// ---- review ジョブ: home-dir がランナーに無ければ失敗（skip しない） ----

// Run AI review のうち、認証ディレクトリを決める部分（ephemeral_home の作成から auth_home の決定まで）
const authHomeScript = (() => {
  const lines = runBlock('Run AI review').split('\n');
  const from = lines.findIndex((l) => l.startsWith('ephemeral_home="$RUNNER_TEMP/ai-review-home"'));
  const elseAt = lines.findIndex((l, i) => i > from && l === '  auth_home="${ephemeral_home}"');
  assert.ok(from !== -1 && elseAt !== -1, 'Run AI review の home-dir 検証部分が見つからない');
  assert.equal(lines[elseAt + 1], 'fi');
  return ['set -euo pipefail', ...lines.slice(from, elseAt + 2), 'printf "%s" "${auth_home}" > "$RUNNER_TEMP/auth_home"'].join('\n');
})();

function resolveAuthHome(homeDir, setup = () => {}) {
  const root = mkdtempSync(join(tmpdir(), 'ai-review-auth-'));
  try {
    const workspace = join(root, 'workspace');
    const runnerTemp = join(root, 'temp');
    mkdirSync(workspace);
    mkdirSync(runnerTemp);
    const home = homeDir(root, { workspace, runnerTemp });
    setup(home);
    const env = {
      PATH: process.env.PATH,
      AI_REVIEW_AUTH_MODE: 'home-dir',
      AI_REVIEW_HOME_DIR: home,
      GITHUB_WORKSPACE: workspace,
      RUNNER_TEMP: runnerTemp,
    };
    const r = spawnSync('bash', ['-c', authHomeScript], { env, encoding: 'utf8' });
    let authHome = '';
    try { authHome = readFileSync(join(runnerTemp, 'auth_home'), 'utf8'); } catch { /* 失敗時は無い */ }
    return { status: r.status, stdout: r.stdout, authHome, home };
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
}

test('review: home-dir がランナーに無ければ失敗する', () => {
  const r = resolveAuthHome((root) => join(root, 'opt', 'codex'));
  assert.notEqual(r.status, 0);
  assert.match(r.stdout, /runner 上に存在しません/);
});

test('review: home-dir があればそのディレクトリを使う', () => {
  const r = resolveAuthHome((root) => join(root, 'opt', 'codex'), (home) => mkdirSync(home, { recursive: true }));
  assert.equal(r.status, 0, r.stdout);
  assert.equal(r.authHome, r.home);
});

test('review: home-dir が作業ディレクトリの内側なら失敗する', () => {
  const r = resolveAuthHome((_root, { workspace }) => join(workspace, 'codex'), (home) => mkdirSync(home, { recursive: true }));
  assert.notEqual(r.status, 0);
  assert.match(r.stdout, /内側を指しています/);
});

// ---- antigravity（Antigravity CLI。決まったパスだけで動き、variable・secret を使わない） ----

test('antigravity: fixed-home-dir: true で /opt/antigravity を使い、既定の model・cli-version を解決する', () => {
  const r = decide({ PROVIDER: 'antigravity', FIXED_HOME_DIR: 'true' });
  reviews(r, 'home-dir', '/opt/antigravity');
  assert.equal(r.outputs.mode, 'agentic');
  assert.equal(r.outputs.model, 'gemini-4-neon-medium');
  assert.equal(r.outputs['cli-version'], '1.5.25');
  assert.equal(r.outputs.effort, '');
  assert.equal(r.outputs['reviewer-id'], 'antigravity');
  assert.equal(r.outputs['reviewer-name'], 'Antigravity');
});

test('antigravity: model input で上書きできる', () => {
  const r = decide({ PROVIDER: 'antigravity', FIXED_HOME_DIR: 'true', MODEL: 'gemini-4-neon-high' });
  reviews(r, 'home-dir', '/opt/antigravity');
  assert.equal(r.outputs.model, 'gemini-4-neon-high');
});

test('antigravity: fixed-home-dir が無ければ secret API_KEY があっても skip（api-key にしない）', () => {
  skips(decide({ PROVIDER: 'antigravity' }), 'not-configured');
  skips(decide({ PROVIDER: 'antigravity', HAS_API_KEY: 'true' }), 'not-configured');
});

test('antigravity: fixed-home-dir: true では secret API_KEY があっても決まったパスを使う', () => {
  reviews(decide({ PROVIDER: 'antigravity', FIXED_HOME_DIR: 'true', HAS_API_KEY: 'true' }), 'home-dir', '/opt/antigravity');
});

test('antigravity: auth: api-key は失敗（skip 対象のブランチでも）', () => {
  fails(decide({ PROVIDER: 'antigravity', AUTH: 'api-key', HAS_API_KEY: 'true' }), /api-key/);
  fails(decide({ PROVIDER: 'antigravity', AUTH: 'api-key', SKIP_PREFIXES: 'chore/', HEAD_REF: 'chore/x' }), /api-key/);
});

test('antigravity: reasoning-effort は失敗（default は省略として通す）', () => {
  fails(decide({ PROVIDER: 'antigravity', FIXED_HOME_DIR: 'true', EFFORT: 'high' }), /slug/);
  reviews(decide({ PROVIDER: 'antigravity', FIXED_HOME_DIR: 'true', EFFORT: 'default' }), 'home-dir', '/opt/antigravity');
});

// ---- multi の Actions 変数によるモデルの切り替え（2026-12-11。AI_REVIEW_CODEX_MODEL・AI_REVIEW_CODEX_EFFORT・
// AI_REVIEW_ANTIGRAVITY_MODEL）。変数が無い・空なら multi は '' を渡し、既定のまま ----

test('multi の変数: 空の model・reasoning-effort は既定（codex: gpt-6.1-sol・low / antigravity: gemini-4-neon-medium）', () => {
  const c = decide({ FIXED_HOME_DIR: 'true', MODEL: '', EFFORT: '' });
  reviews(c, 'home-dir', '/opt/codex');
  assert.equal(c.outputs.model, 'gpt-6.1-sol');
  assert.equal(c.outputs.effort, 'low');
  const a = decide({ PROVIDER: 'antigravity', FIXED_HOME_DIR: 'true', MODEL: '' });
  reviews(a, 'home-dir', '/opt/antigravity');
  assert.equal(a.outputs.model, 'gemini-4-neon-medium');
});

test('multi の変数: antigravity は gemini-4-neon-low・high を通す', () => {
  for (const m of ['gemini-4-neon-low', 'gemini-4-neon-high']) {
    const r = decide({ PROVIDER: 'antigravity', FIXED_HOME_DIR: 'true', MODEL: m });
    reviews(r, 'home-dir', '/opt/antigravity');
    assert.equal(r.outputs.model, m);
  }
});

test('multi の変数: codex の effort は low〜ultra と default を通す', () => {
  for (const e of ['low', 'medium', 'high', 'xhigh', 'max', 'ultra']) {
    const r = decide({ FIXED_HOME_DIR: 'true', EFFORT: e });
    reviews(r, 'home-dir', '/opt/codex');
    assert.equal(r.outputs.effort, e);
  }
  assert.equal(decide({ FIXED_HOME_DIR: 'true', EFFORT: 'default' }).outputs.effort, '');
});

test('multi の変数: 形の合わない値は preflight で失敗する（skip-branch-prefixes に一致するブランチでも）', () => {
  const skipBranch = { SKIP_PREFIXES: 'chore/skills-update-', HEAD_REF: 'chore/skills-update-1' };
  for (const extra of [{}, skipBranch]) {
    fails(decide({ FIXED_HOME_DIR: 'true', MODEL: 'gpt 6.1', ...extra }), /model input/);
    fails(decide({ FIXED_HOME_DIR: 'true', EFFORT: 'minimal', ...extra }), /reasoning-effort/);
    fails(decide({ PROVIDER: 'antigravity', FIXED_HOME_DIR: 'true', MODEL: 'gemini-4-neon-low ', ...extra }), /model input/);
  }
});

test('既存の provider の fixed-home-dir は変わらない', () => {
  reviews(decide({ FIXED_HOME_DIR: 'true' }), 'home-dir', '/opt/codex');
  reviews(decide({ PROVIDER: 'gemini', FIXED_HOME_DIR: 'true' }), 'home-dir', '/opt/gemini');
});

// ---- review ジョブ: 作業ツリーの CLI のプロジェクト設定の削除 ----

const extractScript = runBlock('Extract review control files from base branch');

function git(cwd, ...args) {
  const r = spawnSync('git', args, { cwd, encoding: 'utf8', env: { ...process.env, GIT_CONFIG_NOSYSTEM: '1', HOME: cwd } });
  assert.equal(r.status, 0, r.stderr);
  return r.stdout.trim();
}

test('review: 作業ツリーの .agents / .agent / _agents / _agent などを削除し、指示ファイルは base 版にそろえる', () => {
  const root = mkdtempSync(join(tmpdir(), 'ai-review-extract-'));
  try {
    const repo = join(root, 'repo');
    const runnerTemp = join(root, 'temp');
    mkdirSync(repo);
    mkdirSync(join(runnerTemp, 'ai-review-bundle'), { recursive: true });
    writeFileSync(join(runnerTemp, 'ai-review-bundle', 'review.md'), '既定の指示\n');
    writeFileSync(join(runnerTemp, 'ai-review-bundle', 'review-schema.json'), '{"type":"object"}\n');
    writeFileSync(join(runnerTemp, 'ai-review-bundle', 'strip-schema.mjs'), readFileSync(join(dirname(fileURLToPath(import.meta.url)), 'strip-schema.mjs')));
    git(repo, 'init', '-q');
    writeFileSync(join(repo, 'AGENTS.md'), 'base の AGENTS.md\n');
    writeFileSync(join(repo, 'a.txt'), 'a\n');
    git(repo, 'add', '.');
    git(repo, '-c', 'user.name=t', '-c', 'user.email=t@example.invalid', 'commit', '-qm', 'base');
    const baseSha = git(repo, 'rev-parse', 'HEAD');
    // PR が足したもの: 各 CLI のプロジェクト設定・指示ファイル
    for (const d of ['.agents', '.agent', '_agents', '_agent', '.codex', '.claude', '.gemini']) {
      mkdirSync(join(repo, d, 'sub'), { recursive: true });
      writeFileSync(join(repo, d, 'hooks.json'), '{}');
    }
    writeFileSync(join(repo, '.mcp.json'), '{}');
    writeFileSync(join(repo, '.env'), 'X=1');
    writeFileSync(join(repo, 'AGENTS.md'), 'PR の AGENTS.md\n');
    writeFileSync(join(repo, 'GEMINI.md'), 'PR の GEMINI.md\n');
    mkdirSync(join(repo, 'src'));
    writeFileSync(join(repo, 'src', 'GEMINI.md'), 'PR の GEMINI.md\n');
    git(repo, 'add', '-A');
    git(repo, '-c', 'user.name=t', '-c', 'user.email=t@example.invalid', 'commit', '-qm', 'pr');
    const headSha = git(repo, 'rev-parse', 'HEAD');
    const env = {
      PATH: process.env.PATH,
      HOME: root,
      GIT_CONFIG_NOSYSTEM: '1',
      RUNNER_TEMP: runnerTemp,
      BASE_SHA: baseSha,
      HEAD_SHA: headSha,
      PROMPT_PATH: '.github/ai-review/prompts/review.md',
      SCHEMA_PATH: '.github/ai-review/review-schema.json',
    };
    const r = spawnSync('bash', ['-c', extractScript], { cwd: repo, env, encoding: 'utf8' });
    assert.equal(r.status, 0, r.stdout + r.stderr);
    for (const f of ['.agents', '.agent', '_agents', '_agent', '.codex', '.claude', '.gemini', '.mcp.json', '.env', 'GEMINI.md', join('src', 'GEMINI.md')]) {
      assert.equal(spawnSync('test', ['-e', join(repo, f)]).status, 1, `${f} が残っている`);
    }
    assert.equal(readFileSync(join(repo, 'AGENTS.md'), 'utf8'), 'base の AGENTS.md\n');
    assert.equal(readFileSync(join(repo, 'a.txt'), 'utf8'), 'a\n');
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

// ---- review ジョブ: Antigravity CLI の導入（版の固定と sha512 の照合） ----
// curl・uname（と pclmulqdq の判定の grep）を PATH の先頭の代役に差し替えて動かす（ネットワークは使わない）

const installScript = runBlock('Install Antigravity CLI');
const PINNED_ARM64_SHA = /sha_arm64=([0-9a-f]{128})/.exec(installScript)?.[1];

function install({ version = '1.5.25', arch = 'aarch64', tarball = null, noPclmul = false, script = installScript } = {}) {
  const root = mkdtempSync(join(tmpdir(), 'ai-review-agy-install-'));
  try {
    const bin = join(root, 'stub-bin');
    const runnerTemp = join(root, 'temp');
    mkdirSync(bin);
    mkdirSync(runnerTemp);
    const curlLog = join(root, 'curl.log');
    writeFileSync(join(bin, 'uname'), `#!/bin/bash\ncase "$1" in -s) echo Linux ;; -m) echo ${arch} ;; esac\n`, { mode: 0o755 });
    // -o の行き先へ用意した tarball（無ければ別物）を書き、URL を記録する
    writeFileSync(join(bin, 'curl'), [
      '#!/bin/bash',
      'out=""; url=""',
      'while [ "$#" -gt 0 ]; do case "$1" in -o) out="$2"; shift 2 ;; https://*) url="$1"; shift ;; *) shift ;; esac; done',
      `echo "$url" >> '${curlLog}'`,
      tarball ? `cp '${tarball}' "$out"` : 'echo tampered > "$out"',
    ].join('\n') + '\n', { mode: 0o755 });
    if (noPclmul) writeFileSync(join(bin, 'grep'), '#!/bin/bash\nexit 1\n', { mode: 0o755 });
    const env = { PATH: `${bin}:${process.env.PATH}`, HOME: root, RUNNER_TEMP: runnerTemp, CLI_VERSION: version };
    const r = spawnSync('bash', ['-c', script], { env, encoding: 'utf8' });
    let urls = [];
    try { urls = readFileSync(curlLog, 'utf8').trim().split('\n').filter(Boolean); } catch { /* 呼ばれていない */ }
    const agy = join(runnerTemp, 'ai-cli', 'bin', 'agy');
    const st = spawnSync('stat', ['-c', '%a', agy], { encoding: 'utf8' });
    const st2 = st.status === 0 ? st : spawnSync('stat', ['-f', '%Lp', agy], { encoding: 'utf8' });
    const mode = st2.status === 0 ? st2.stdout.trim() : null;
    // 書き込み権限を外した置き場所を戻してから片付ける
    spawnSync('chmod', ['-R', 'u+w', runnerTemp]);
    return { status: r.status, stdout: r.stdout, stderr: r.stderr, urls, mode };
  } finally {
    spawnSync('chmod', ['-R', 'u+w', root]);
    rmSync(root, { recursive: true, force: true });
  }
}

test('install: 既定の版の sha512 が表にある', () => {
  assert.ok(PINNED_ARM64_SHA, 'sha_arm64 が見つからない');
  assert.match(installScript, /sha_x64=[0-9a-f]{128}/);
});

test('install: 表に無い版は取得せずに失敗する', () => {
  const r = install({ version: '9.9.9' });
  assert.notEqual(r.status, 0);
  assert.match(r.stdout, /sha512 の表にありません/);
  assert.deepEqual(r.urls, []);
});

test('install: sha512 が合わなければ展開せずに失敗する', () => {
  const r = install();
  assert.notEqual(r.status, 0);
  assert.match(r.stdout, /sha512 が表の値と一致しません/);
  assert.deepEqual(r.urls, ['https://storage.googleapis.com/antigravity-public/antigravity-cli/1.5.25-4542227695927296/linux-arm/cli_linux_arm64.tar.gz']);
  assert.equal(r.mode, null);
});

test('install: x86_64 で pclmulqdq が無ければ取得せずに失敗する', () => {
  const r = install({ arch: 'x86_64', noPclmul: true });
  assert.notEqual(r.status, 0);
  assert.match(r.stdout, /pclmulqdq/);
  assert.deepEqual(r.urls, []);
});

test('install: 対象外のアーキテクチャは失敗する', () => {
  const r = install({ arch: 'riscv64' });
  assert.notEqual(r.status, 0);
  assert.deepEqual(r.urls, []);
});

test('install: sha512 が合えば agy として書き込み不可で置き、--version を動かす', () => {
  const root = mkdtempSync(join(tmpdir(), 'ai-review-agy-tar-'));
  try {
    writeFileSync(join(root, 'antigravity'), '#!/bin/sh\necho "agy-stub $AGY_CLI_DISABLE_AUTO_UPDATE"\n', { mode: 0o755 });
    const tarball = join(root, 'cli.tar.gz');
    assert.equal(spawnSync('tar', ['-czf', tarball, '-C', root, 'antigravity']).status, 0);
    const sha = spawnSync('sha512sum', [tarball], { encoding: 'utf8' }).stdout.split(' ')[0];
    // 表の値をテスト用の tarball の値に差し替えた本文で、照合が通る経路を確かめる
    const script = installScript.replace(PINNED_ARM64_SHA, sha);
    const r = install({ tarball, script });
    assert.equal(r.status, 0, r.stdout + r.stderr);
    assert.match(r.stdout, /agy-stub true/);
    assert.equal(r.mode, '555');
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

// ---- review ジョブ: Run AI review（antigravity）を代役の agy で通して動かす ----
// 代役は受け取った引数と環境を記録し、試験（#385）と同じ形の結果（1 行の JSON）を出す

const runScript = runBlock('Run AI review');
const scriptsDir = dirname(fileURLToPath(import.meta.url));

function runAntigravity({ agyOutput, agyExit = 0, setupHome = (home) => {
  mkdirSync(join(home, '.gemini', 'antigravity-cli'), { recursive: true });
  writeFileSync(join(home, '.gemini', 'antigravity-cli', 'antigravity-oauth-token'), 'dummy');
}, setupWorkspace = () => {}, setupRoot = () => {}, installSeconds = null, readOnlyHome = true, afterReadOnly = () => {}, mountOptions = 'ro,relatime', extraEnv = {}, cliName = 'agy', codexEvents = '', usageSummary = true, diffText = '' } = {}) {
  const root = mkdtempSync(join(tmpdir(), 'ai-review-run-agy-'));
  try {
    const workspace = join(root, 'workspace');
    const runnerTemp = join(root, 'temp');
    const home = join(root, 'opt', 'antigravity');
    mkdirSync(workspace);
    mkdirSync(home, { recursive: true });
    setupHome(home);
    setupWorkspace(workspace);
    setupRoot(root);
    // ランナーでは読み取り専用で mount する（書き込めるとレビューを中止する）
    if (readOnlyHome) spawnSync('chmod', ['-R', 'a-w', home]);
    afterReadOnly(home);
    const input = join(runnerTemp, 'ai-review-input');
    const bundle = join(runnerTemp, 'ai-review-bundle');
    const bin = join(runnerTemp, 'ai-cli', 'bin');
    mkdirSync(input, { recursive: true });
    mkdirSync(bundle, { recursive: true });
    mkdirSync(bin, { recursive: true });
    writeFileSync(join(runnerTemp, 'review.md'), 'レビューの指示\n');
    writeFileSync(join(runnerTemp, 'review-schema.json'), '{"type":"object"}');
    writeFileSync(join(runnerTemp, 'review-schema.strict.json'), '{"type":"object"}');
    writeFileSync(join(input, 'pr.diff'), diffText);
    writeFileSync(join(input, 'changed-files.txt'), '');
    writeFileSync(join(input, 'meta.json'), '{"base_sha":"b","head_sha":"h","merge_base":"m","context_lines":10}');
    writeFileSync(join(bundle, 'normalize-output.mjs'), readFileSync(join(scriptsDir, 'normalize-output.mjs')));
    writeFileSync(join(bundle, 'embed-inputs.mjs'), readFileSync(join(scriptsDir, 'embed-inputs.mjs')));
    writeFileSync(join(bundle, 'codex-instructions.md'), readFileSync(join(scriptsDir, '..', 'codex-instructions.md')));
    if (usageSummary) writeFileSync(join(bundle, 'usage-summary.mjs'), readFileSync(join(scriptsDir, 'usage-summary.mjs')));
    const eventsFile = join(root, 'codex-events.jsonl');
    writeFileSync(eventsFile, codexEvents);
    if (installSeconds !== null) writeFileSync(join(runnerTemp, 'agy-install-seconds'), `${installSeconds}\n`);
    const record = join(root, 'agy-record.json');
    const outFile = join(root, 'agy-output.json');
    writeFileSync(outFile, agyOutput);
    // findmnt の代役（HOME を含む mount の options を返す。null は findmnt が無い）
    const stubBin = join(root, 'stub-bin');
    mkdirSync(stubBin);
    if (mountOptions !== null) writeFileSync(join(stubBin, 'findmnt'), `#!/bin/sh\necho '${mountOptions}'\n`, { mode: 0o755 });
    // codex の代役は結果を --output-last-message のファイルへ書く（agy は stdout）
    writeFileSync(join(bin, cliName), [
      '#!/bin/bash',
      `node -e 'let stdin = ""; try { stdin = require("fs").readFileSync(0, "utf8"); } catch {} require("fs").writeFileSync(process.argv[1], JSON.stringify({ argv: process.argv.slice(2), env: process.env, cwd: process.cwd(), stdin }))' '${record}' "$@"`,
      cliName === 'codex'
        ? `prev=''; for a in "$@"; do if [ "$prev" = --output-last-message ]; then cat '${outFile}' > "$a"; fi; prev="$a"; done; cat '${eventsFile}'`
        : `cat '${outFile}'`,
      `exit ${agyExit}`,
    ].join('\n') + '\n', { mode: 0o755 });
    // findmnt を PATH から外す（null の場合）ため、PATH は代役の後に node・基本コマンドの場所だけを並べる
    const env = {
      PATH: `${stubBin}:${dirname(process.execPath)}:/usr/bin:/bin`,
      HOME: root,
      GEMINI_API_KEY: 'should-be-unset',
      GOOGLE_API_KEY: 'should-be-unset',
      AGY_ADC_AUTH: 'true',
      XDG_CONFIG_HOME: join(root, 'xdg'),
      GITHUB_WORKSPACE: workspace,
      RUNNER_TEMP: runnerTemp,
      AI_REVIEW_PROVIDER: 'antigravity',
      AI_REVIEW_MODE: 'agentic',
      AI_REVIEW_MODEL: 'gemini-4-neon-medium',
      AI_REVIEW_REASONING_EFFORT: '',
      AI_REVIEW_AUTH_MODE: 'home-dir',
      AI_REVIEW_HOME_DIR: home,
      AI_REVIEW_API_BASE_URL: '',
      AI_REVIEW_RESPONSE_FORMAT: 'json_schema',
      AI_REVIEW_MAX_DIFF_BYTES: '300000',
      AI_REVIEW_API_KEY: '',
      TIMEOUT_MINUTES: '30',
      THREAD_COUNT: '0',
      HISTORY_COUNT: '0',
      ...extraEnv,
    };
    const r = spawnSync('bash', ['-c', runScript], { cwd: workspace, env, encoding: 'utf8' });
    let rec = null;
    try { rec = JSON.parse(readFileSync(record, 'utf8')); } catch { /* 呼ばれていない */ }
    let out = null;
    try { out = JSON.parse(readFileSync(join(runnerTemp, 'ai-review.json'), 'utf8')); } catch { /* 無い */ }
    const leftovers = existsSync(join(runnerTemp, 'ai-review-codex-events.jsonl'));
    return { status: r.status, stdout: r.stdout, stderr: r.stderr, rec, out, home, input, leftovers };
  } finally {
    spawnSync('chmod', ['-R', 'u+w', root]);
    rmSync(root, { recursive: true, force: true });
  }
}

const trialResult = (overrides = {}) => JSON.stringify({
  conversation_id: 'conv-should-not-leak',
  status: 'SUCCESS',
  response: 'RESPONSE-BODY-SHOULD-NOT-LEAK',
  num_turns: 1,
  finished_reason: null,
  denied_actions: [],
  structured_output: {
    summary: '1 件',
    review_completed: true,
    findings: [{ priority: 'P2', title: 't', location: 'calc.py:5', path: 'calc.py', line: 5, detail: 'd' }],
  },
  ...overrides,
}) + '\n';

const argValue = (argv, flag) => argv[argv.indexOf(flag) + 1];

test('run: antigravity の出力を他の provider と同じ形式に整形する', () => {
  const r = runAntigravity({ agyOutput: trialResult() });
  assert.equal(r.status, 0, r.stdout + r.stderr);
  assert.deepEqual(r.out, {
    summary: '1 件',
    review_completed: true,
    findings: [{ priority: 'P2', title: 't', location: 'calc.py:5', path: 'calc.py', line: 5, detail: 'd' }],
    resolved_threads: [],
  });
  assert.doesNotMatch(r.stdout + r.stderr, /conv-should-not-leak|RESPONSE-BODY/);
});

test('run: agy に決まったフラグ・HOME・拒否の規則を渡し、API キーの変数を渡さない', () => {
  const r = runAntigravity({ agyOutput: trialResult() });
  assert.equal(r.status, 0, r.stdout + r.stderr);
  const { argv, env } = r.rec;
  assert.equal(argv[0], '-p');
  assert.match(argv[1], /レビューの指示/);
  // antigravity は -p の引数で渡すため、差分などのレビュー入力を埋め込まない（プロセス一覧から読めるため。2026-12-13）
  assert.doesNotMatch(argv[1], /-----BEGIN /);
  assert.equal(argValue(argv, '--output-format'), 'json');
  assert.match(argValue(argv, '--json-schema'), /review-schema\.strict\.json$/);
  assert.ok(argv.includes('--disable-slash-commands'));
  assert.match(argValue(argv, '--print-timeout'), /^1560s$/);
  assert.equal(argValue(argv, '--add-dir'), r.input);
  assert.equal(argValue(argv, '--model'), 'gemini-4-neon-medium');
  assert.ok(!argv.includes('--dangerously-skip-permissions'));
  const settings = JSON.parse(argValue(argv, '--settings'));
  assert.equal(settings.agentMode, '');
  assert.equal(settings.toolPermission, 'request-review');
  assert.equal(settings.useG1Credits, false);
  for (const rule of ['write_file(*)', 'command(*)', 'read_url(*)', 'execute_url(*)', 'mcp(*)', `read_file(${r.home})`,
    `read_file(${r.home}/.gemini)`, `read_file(${r.home}/.config)`,
    `read_file(${r.home}/.gemini/antigravity-cli/antigravity-oauth-token)`,
    `read_file(${r.home}/.config/antigravity/credential-user-scope)`]) {
    assert.ok(settings.permissions.deny.includes(rule), rule);
  }
  assert.ok(!settings.permissions.deny.some((d) => d.startsWith('search_web')), 'search_web は許可する');
  assert.equal(env.HOME, r.home);
  assert.equal(env.AGY_CLI_DISABLE_AUTO_UPDATE, 'true');
  for (const k of ['GEMINI_API_KEY', 'GOOGLE_API_KEY', 'AGY_ADC_AUTH', 'XDG_CONFIG_HOME']) {
    assert.equal(env[k], undefined, k);
  }
});

test('run: HOME・配下のディレクトリが書き込めれば agy を呼ばずに失敗する', () => {
  const r = runAntigravity({ agyOutput: trialResult(), readOnlyHome: false });
  assert.notEqual(r.status, 0);
  assert.match(r.stdout, /書き込めます/);
  assert.equal(r.rec, null);
  // HOME は読み取り専用でも、配下に書き込めるディレクトリ（入れ子の rw の mount 等）があれば失敗する
  const nested = runAntigravity({
    agyOutput: trialResult(),
    afterReadOnly: (home) => spawnSync('chmod', ['u+w', join(home, '.gemini', 'antigravity-cli')]),
  });
  assert.notEqual(nested.status, 0);
  assert.match(nested.stdout, /書き込めます/);
  assert.equal(nested.rec, null);
  // ディレクトリはすべて書き込めなくても、既存のファイルが書き込めれば失敗する
  const file = runAntigravity({
    agyOutput: trialResult(),
    afterReadOnly: (home) => spawnSync('chmod', ['u+w', join(home, '.gemini', 'antigravity-cli', 'antigravity-oauth-token')]),
  });
  assert.notEqual(file.status, 0);
  assert.match(file.stdout, /書き込めます/);
  assert.equal(file.rec, null);
});

test('run: HOME を含む mount が ro でない・findmnt が無ければ agy を呼ばずに失敗する', () => {
  for (const mountOptions of ['rw,relatime', 'rw,noatime,errors=remount-ro', '', null]) {
    const r = runAntigravity({ agyOutput: trialResult(), mountOptions });
    assert.notEqual(r.status, 0, String(mountOptions));
    assert.equal(r.rec, null, String(mountOptions));
  }
});

test('run: ログイン情報のファイルが無ければ agy を呼ばずに失敗する', () => {
  const r = runAntigravity({ agyOutput: trialResult(), setupHome: () => {} });
  assert.notEqual(r.status, 0);
  assert.match(r.stdout, /antigravity-oauth-token/);
  assert.equal(r.rec, null);
});

test('run: 終了コード 0 でも status が SUCCESS でなければ失敗し、本文をログに出さない', () => {
  const r = runAntigravity({ agyOutput: trialResult({ status: 'ERROR', finished_reason: 'error', error: 'authentication failed or timed out', structured_output: undefined }) });
  assert.notEqual(r.status, 0);
  assert.equal(r.out, null);
  assert.match(r.stdout, /status="ERROR"/);
  assert.doesNotMatch(r.stdout + r.stderr, /conv-should-not-leak|RESPONSE-BODY/);
});

test('run: agy の終了コード 3 はタイムアウトとして失敗する', () => {
  const r = runAntigravity({ agyOutput: trialResult({ status: 'ERROR', finished_reason: 'print_timeout' }), agyExit: 3 });
  assert.notEqual(r.status, 0);
  assert.match(r.stdout, /print-timeout/);
  assert.doesNotMatch(r.stdout + r.stderr, /conv-should-not-leak|RESPONSE-BODY/);
});

test('run: 終了コード 3 でも print_timeout 以外はタイムアウトと扱わない（恒久エラーは再実行せず失敗）', () => {
  const r = runAntigravity({ agyOutput: trialResult({ status: 'ERROR', finished_reason: 'error', error: 'model failed', structured_output: undefined }), agyExit: 3 });
  assert.notEqual(r.status, 0);
  assert.doesNotMatch(r.stdout, /print-timeout/);
  assert.match(r.stdout, /実行に失敗しました（exit 3/);
});

test('run: ホーム側の hooks.json・plugins・MCP サーバーがあれば agy を呼ばずに失敗する', () => {
  const withToken = (extra) => (home) => {
    mkdirSync(join(home, '.gemini', 'antigravity-cli'), { recursive: true });
    writeFileSync(join(home, '.gemini', 'antigravity-cli', 'antigravity-oauth-token'), 'dummy');
    mkdirSync(join(home, '.gemini', 'config'), { recursive: true });
    extra(join(home, '.gemini', 'config'));
  };
  for (const extra of [
    (cfg) => writeFileSync(join(cfg, 'hooks.json'), '{}'),
    (cfg) => mkdirSync(join(cfg, 'plugins', 'x'), { recursive: true }),
    (cfg) => writeFileSync(join(cfg, 'mcp_config.json'), '{"mcpServers":{"x":{"command":"/bin/true"}}}'),
    (cfg) => writeFileSync(join(cfg, 'mcp_config.json'), 'not json'),
  ]) {
    const r = runAntigravity({ agyOutput: trialResult(), setupHome: withToken(extra) });
    assert.notEqual(r.status, 0);
    assert.equal(r.rec, null);
  }
  // 空の MCP の設定・空の plugins は通す
  for (const extra of [
    (cfg) => writeFileSync(join(cfg, 'mcp_config.json'), '{"mcpServers":{}}'),
    (cfg) => writeFileSync(join(cfg, 'mcp_config.json'), '{}'),
    (cfg) => mkdirSync(join(cfg, 'plugins')),
  ]) {
    const r = runAntigravity({ agyOutput: trialResult(), setupHome: withToken(extra) });
    assert.equal(r.status, 0, r.stdout + r.stderr);
  }
});

test('run: レビュー入力の親（$RUNNER_TEMP の側）・agy の HOME に .agents 等があれば agy を呼ばずに失敗する', () => {
  for (const d of ['.agents', '_agent']) {
    const r = runAntigravity({ agyOutput: trialResult(), setupRoot: (root) => mkdirSync(join(root, d)) });
    assert.notEqual(r.status, 0, d);
    assert.equal(r.rec, null, d);
  }
  const withAgents = (home) => {
    mkdirSync(join(home, '.gemini', 'antigravity-cli'), { recursive: true });
    writeFileSync(join(home, '.gemini', 'antigravity-cli', 'antigravity-oauth-token'), 'dummy');
    mkdirSync(join(home, '.agents'));
  };
  const r = runAntigravity({ agyOutput: trialResult(), setupHome: withAgents });
  assert.notEqual(r.status, 0);
  assert.equal(r.rec, null);
});

test('run: 導入にかかった秒数を agy の上限から差し引く', () => {
  const r = runAntigravity({ agyOutput: trialResult(), installSeconds: 200 });
  assert.equal(r.status, 0, r.stdout + r.stderr);
  assert.equal(argValue(r.rec.argv, '--print-timeout'), '1360s');
});

test('run: 作業ツリーに .agent 等が残っていれば agy を呼ばずに失敗する', () => {
  for (const d of ['.agents', '.agent', '_agents', '_agent']) {
    const r = runAntigravity({ agyOutput: trialResult(), setupWorkspace: (ws) => mkdirSync(join(ws, d)) });
    assert.notEqual(r.status, 0, d);
    assert.equal(r.rec, null, d);
  }
});

// ---- codex: テレメトリと履歴の保存を止める ----

test('codex: 下限の表に無い model でも cli-version は 0.131.0 以上（--ephemeral のため）', () => {
  fails(decide({ VAR_CODEX_HOME_DIR: '/opt/codex-home', MODEL: 'gpt-x', CLI_VERSION: '0.130.0' }), /codex CLI 0\.131\.0 以降が必要です（履歴を残さない --ephemeral/);
  fails(decide({ VAR_CODEX_HOME_DIR: '/opt/codex-home', MODEL: 'gpt-x', CLI_VERSION: '0.131.0-alpha.1' }), /0\.131\.0 以降が必要/);
  const r = decide({ VAR_CODEX_HOME_DIR: '/opt/codex-home', MODEL: 'gpt-x', CLI_VERSION: '0.131.0' });
  reviews(r, 'home-dir', '/opt/codex-home');
  assert.equal(r.outputs['cli-version'], '0.131.0');
  // model ごとの下限（いずれも 0.131.0 より上）は従来どおり
  fails(decide({ VAR_CODEX_HOME_DIR: '/opt/codex-home', CLI_VERSION: '0.159.0' }), /model gpt-6\.1-sol は codex CLI 0\.159\.1 以降が必要/);
});

test('run: codex に --ephemeral とテレメトリ・履歴を止める --config を渡す', () => {
  const r = runAntigravity({
    cliName: 'codex',
    codexEvents: [
      { type: 'thread.started', thread_id: 'thread-should-not-leak' },
      { type: 'item.completed', item: { type: 'command_execution', command: 'cat SECRET-COMMAND', aggregated_output: 'OUTPUT-SHOULD-NOT-LEAK' } },
      { type: 'item.completed', item: { type: 'agent_message', text: 'MESSAGE-SHOULD-NOT-LEAK' } },
      { type: 'turn.completed', usage: { input_tokens: 29120, cached_input_tokens: 17408, output_tokens: 2310, reasoning_output_tokens: 1536 } },
    ].map((e) => JSON.stringify(e)).join('\n') + '\n',
    agyOutput: JSON.stringify(JSON.parse(trialResult()).structured_output),
    setupHome: () => {},
    readOnlyHome: false,
    extraEnv: { AI_REVIEW_PROVIDER: 'codex', AI_REVIEW_MODEL: 'gpt-6.1-sol', AI_REVIEW_REASONING_EFFORT: 'low' },
  });
  assert.equal(r.status, 0, r.stdout + r.stderr);
  const { argv, env } = r.rec;
  assert.equal(argv[0], 'exec');
  assert.equal(argValue(argv, '--sandbox'), 'read-only');
  assert.ok(argv.includes('--ephemeral'));
  const configs = argv.filter((_, i) => i > 0 && argv[i - 1] === '--config');
  for (const c of ['project_doc_max_bytes=0', 'history.persistence="none"', 'analytics.enabled=false',
    'features.multi_agent=false', 'web_search="disabled"', 'tools.view_image=false', 'tool_output_token_limit=4000',
    'otel.metrics_exporter="none"', 'feedback.enabled=false', 'model="gpt-6.1-sol"', 'model_reasoning_effort="low"']) {
    assert.ok(configs.includes(c), c);
  }
  // 組み込みの指示を同梱のレビュー用の短い指示へ差し替える
  assert.ok(configs.some((c) => /^model_instructions_file=".*\/ai-review-bundle\/codex-instructions\.md"$/.test(c)), 'model_instructions_file');
  // 指示文（標準入力）にレビュー入力を nonce 付きの区切りで埋め込み、読み直さないよう案内する（2026-12-13）
  assert.match(r.rec.stdin, /-----BEGIN PR DIFF [0-9a-f]{24}-----/);
  assert.match(r.rec.stdin, /ブロックにあるファイルはツールで読み直さない/);
  // コマンド実行ツールは外さない（認証・権限などに触れる変更で呼び出し元を確かめられるように）
  assert.ok(!configs.includes('features.shell_tool=false'), 'ツールを外した');
  assert.ok(argv.includes('--output-last-message'));
  assert.ok(argv.includes('--json'));
  assert.equal(env.CODEX_HOME, r.home);
  assert.equal(r.out.review_completed, true);
  // トークンの内訳を数字だけ 1 行で出し、イベント列の本文は出さず、一時ファイルを消す
  assert.match(r.stdout, /AI レビューのトークン: provider=codex input=29120 cached_input=17408 output=2310 reasoning=1536 turns=1 tool_calls=1/);
  assert.doesNotMatch(r.stdout + r.stderr, /SHOULD-NOT-LEAK|SECRET-COMMAND/);
  assert.equal(r.leftovers, false);
});

test('run: codex は差分を埋め込めなかったときだけ、ツールの出力 1 回分の上限を 20000 に上げる', () => {
  const r = runAntigravity({
    cliName: 'codex',
    diffText: `diff --git a/x b/x\n${'+x\n'.repeat(120000)}`,
    codexEvents: JSON.stringify({ type: 'turn.completed', usage: { input_tokens: 1, cached_input_tokens: 0, output_tokens: 1 } }) + '\n',
    agyOutput: JSON.stringify(JSON.parse(trialResult()).structured_output),
    setupHome: () => {},
    readOnlyHome: false,
    extraEnv: { AI_REVIEW_PROVIDER: 'codex', AI_REVIEW_MODEL: 'gpt-6.1-sol', AI_REVIEW_REASONING_EFFORT: 'low' },
  });
  assert.equal(r.status, 0, r.stdout + r.stderr);
  const configs = r.rec.argv.filter((_, i) => i > 0 && r.rec.argv[i - 1] === '--config');
  assert.ok(configs.includes('tool_output_token_limit=20000'), configs.join(' '));
  assert.doesNotMatch(r.rec.stdin, /-----BEGIN PR DIFF /);
  assert.match(r.stdout, /ファイル参照のまま: pr\.diff/);
});

test('run: codex は差分の一部だけを埋め込んだときも、ツールの出力 1 回分の上限を 20000 に上げる', () => {
  const r = runAntigravity({
    cliName: 'codex',
    diffText: `diff --git a/a b/a\n+a\ndiff --git a/x b/x\n${'+x\n'.repeat(120000)}`,
    codexEvents: JSON.stringify({ type: 'turn.completed', usage: { input_tokens: 1, cached_input_tokens: 0, output_tokens: 1 } }) + '\n',
    agyOutput: JSON.stringify(JSON.parse(trialResult()).structured_output),
    setupHome: () => {},
    readOnlyHome: false,
    extraEnv: { AI_REVIEW_PROVIDER: 'codex', AI_REVIEW_MODEL: 'gpt-6.1-sol', AI_REVIEW_REASONING_EFFORT: 'low' },
  });
  assert.equal(r.status, 0, r.stdout + r.stderr);
  const configs = r.rec.argv.filter((_, i) => i > 0 && r.rec.argv[i - 1] === '--config');
  assert.ok(configs.includes('tool_output_token_limit=20000'), configs.join(' '));
  assert.match(r.rec.stdin, /-----BEGIN PR DIFF PARTIAL [0-9a-f]{24}-----\ndiff --git a\/a b\/a\n\+a\n-----END/);
  assert.match(r.stdout, /pr\.diff の一部（1\/2 ファイル）/);
});

test('run: codex の要約に失敗しても、error のメッセージだけを伏せて出し、失敗の判定に使う', () => {
  const r = runAntigravity({
    cliName: 'codex',
    agyOutput: '',
    agyExit: 1,
    usageSummary: false,
    codexEvents: [
      { type: 'item.completed', item: { type: 'agent_message', text: 'MESSAGE-SHOULD-NOT-LEAK' } },
      { type: 'error', message: 'unexpected status 401 Unauthorized org-AbCdEf1234567890 someone@example.com' },
    ].map((e) => JSON.stringify(e)).join('\n') + '\n',
    extraEnv: { AI_REVIEW_PROVIDER: 'codex', AI_REVIEW_MODEL: 'gpt-6.1-sol', AI_REVIEW_REASONING_EFFORT: 'low' },
  });
  assert.equal(r.status, 1);
  assert.match(r.stdout, /codex error: unexpected status 401 Unauthorized \[REDACTED_ID\] \[REDACTED_EMAIL\]/);
  assert.match(r.stdout, /AI レビューの実行に失敗しました/);
  assert.doesNotMatch(r.stdout + r.stderr, /SHOULD-NOT-LEAK|AbCdEf1234567890|someone@example\.com/);
  assert.equal(r.leftovers, false);
});

test('run: antigravity の usage を数字だけ 1 行で出す', () => {
  const r = runAntigravity({ agyOutput: trialResult({ usage: { input_tokens: 1200, output_tokens: 300, detail: { thinking_tokens: 90, label: 'x' } } }) });
  assert.equal(r.status, 0, r.stdout + r.stderr);
  assert.match(r.stdout, /AI レビューのトークン: provider=antigravity input_tokens=1200 output_tokens=300 detail_thinking_tokens=90 turns=1/);
  assert.doesNotMatch(r.stdout + r.stderr, /conv-should-not-leak|RESPONSE-BODY/);
});

// ---- review ジョブ: Run AI review（openai-compatible の設定ファイル方式） ----
// 設定ファイルのディレクトリ（ランナーでは /opt/llm を読み取り専用で mount する）を一時ディレクトリに作り、
// api-review.mjs は同梱版（または env を記録する代役）を使う。HTTP サーバーへ応答させるため非同期で動かす

const LLM_KEY = 'llm-test-key-0123456789';

async function serveLlm(handler) {
  const requests = [];
  const server = createServer((req, res) => {
    const chunks = [];
    req.on('data', (c) => chunks.push(c));
    req.on('end', () => {
      requests.push({ url: req.url, headers: req.headers, body: Buffer.concat(chunks).toString('utf8') });
      handler(req, res);
    });
  });
  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  return { url: `http://127.0.0.1:${server.address().port}/v1`, port: server.address().port, requests, close: () => new Promise((resolve) => server.close(resolve)) };
}

const llmReply = (structured) => JSON.stringify({
  model: 'deepseek-v4.1-flash',
  choices: [{ finish_reason: 'stop', message: { content: JSON.stringify(structured) } }],
  usage: { prompt_tokens: 10, completion_tokens: 5 },
});
const llmResult = { summary: 'ok', review_completed: true, findings: [], resolved_threads: [] };

async function runLlm({
  config = (baseUrl) => JSON.stringify({ base_url: baseUrl, api_key: LLM_KEY }),
  baseUrl = 'http://127.0.0.1:9/v1',
  fileMode = 0o400,
  setupDir = () => {},
  dirReadOnly = true,
  mountOptions = 'ro,relatime',
  insideWorkspace = false,
  recorder = false,
  extraEnv = {},
} = {}) {
  const root = mkdtempSync(join(tmpdir(), 'ai-review-run-llm-'));
  try {
    const workspace = join(root, 'workspace');
    const runnerTemp = join(root, 'temp');
    const llmDir = insideWorkspace ? join(workspace, 'llm') : join(root, 'opt', 'llm');
    mkdirSync(workspace, { recursive: true });
    mkdirSync(llmDir, { recursive: true });
    const llmFile = join(llmDir, 'llm.json');
    if (config !== null) {
      writeFileSync(llmFile, config(baseUrl));
      spawnSync('chmod', [fileMode.toString(8), llmFile]);
    }
    setupDir(llmDir, root);
    if (dirReadOnly) spawnSync('chmod', ['a-w', llmDir]);
    const input = join(runnerTemp, 'ai-review-input');
    const bundle = join(runnerTemp, 'ai-review-bundle');
    mkdirSync(input, { recursive: true });
    mkdirSync(bundle, { recursive: true });
    writeFileSync(join(runnerTemp, 'review.md'), 'レビューの指示\n');
    writeFileSync(join(runnerTemp, 'review-schema.json'), '{"type":"object"}');
    writeFileSync(join(runnerTemp, 'review-schema.strict.json'), '{"type":"object"}');
    writeFileSync(join(input, 'pr.diff'), 'diff --git a/x b/x\n');
    writeFileSync(join(input, 'changed-files.txt'), 'M\tx\n');
    writeFileSync(join(input, 'meta.json'), '{"base_sha":"b","head_sha":"h","merge_base":"m","context_lines":10}');
    for (const f of ['normalize-output.mjs', 'collect-review-history.mjs']) {
      writeFileSync(join(bundle, f), readFileSync(join(scriptsDir, f)));
    }
    const record = join(root, 'api-record.json');
    if (recorder) {
      // 代役: 受け取った env を記録し、結果を書く
      writeFileSync(join(bundle, 'api-review.mjs'), [
        "import { writeFileSync } from 'node:fs';",
        `writeFileSync(${JSON.stringify(record)}, JSON.stringify(process.env));`,
        `writeFileSync(process.argv[5], ${JSON.stringify(JSON.stringify(llmResult))});`,
      ].join('\n'));
    } else {
      writeFileSync(join(bundle, 'api-review.mjs'), readFileSync(join(scriptsDir, 'api-review.mjs')));
    }
    const stubBin = join(root, 'stub-bin');
    mkdirSync(stubBin);
    if (mountOptions !== null) writeFileSync(join(stubBin, 'findmnt'), `#!/bin/sh\necho '${mountOptions}'\n`, { mode: 0o755 });
    const env = {
      PATH: `${stubBin}:${dirname(process.execPath)}:/usr/bin:/bin`,
      HOME: root,
      GITHUB_WORKSPACE: workspace,
      RUNNER_TEMP: runnerTemp,
      AI_REVIEW_PROVIDER: 'openai-compatible',
      AI_REVIEW_MODE: 'api',
      AI_REVIEW_MODEL: 'deepseek-v4.1-flash',
      AI_REVIEW_REASONING_EFFORT: 'low',
      AI_REVIEW_AUTH_MODE: 'fixed-file',
      AI_REVIEW_HOME_DIR: llmDir,
      AI_REVIEW_API_BASE_URL: '',
      AI_REVIEW_RESPONSE_FORMAT: 'json_schema',
      AI_REVIEW_MAX_DIFF_BYTES: '300000',
      AI_REVIEW_API_KEY: '',
      TIMEOUT_MINUTES: '30',
      THREAD_COUNT: '0',
      HISTORY_COUNT: '0',
      ...extraEnv,
    };
    const child = spawn('bash', ['-c', runScript], { cwd: workspace, env });
    let stdout = '';
    let stderr = '';
    child.stdout.on('data', (c) => (stdout += c));
    child.stderr.on('data', (c) => (stderr += c));
    const status = await new Promise((resolve) => child.on('close', resolve));
    let rec = null;
    try { rec = JSON.parse(readFileSync(record, 'utf8')); } catch { /* 呼ばれていない */ }
    let out = null;
    try { out = JSON.parse(readFileSync(join(runnerTemp, 'ai-review.json'), 'utf8')); } catch { /* 無い */ }
    // Scan output for credentials も同じ設定ファイルで動かす
    let scan = null;
    if (out !== null) {
      const s = spawnSync('bash', ['-c', runBlock('Scan output for credentials')], {
        env: { PATH: env.PATH, RUNNER_TEMP: runnerTemp, AI_REVIEW_API_KEY: '', AI_REVIEW_AUTH_MODE: 'fixed-file', AI_REVIEW_HOME_DIR: llmDir },
        encoding: 'utf8',
      });
      scan = { status: s.status, stdout: s.stdout };
    }
    return { status, stdout, stderr, rec, out, scan, llmDir, runnerTemp };
  } finally {
    spawnSync('chmod', ['-R', 'u+w', root]);
    rmSync(root, { recursive: true, force: true });
  }
}

// ::add-mask:: の行を除いた出力にキーが出ていないこと
const withoutMask = (text) => text.split('\n').filter((l) => !l.startsWith('::add-mask::')).join('\n');

test('run: 設定ファイル方式は llm.json の接続先とキーだけで要求を送り、キーをマスクする', async () => {
  const srv = await serveLlm((_req, res) => {
    res.writeHead(200, { 'content-type': 'application/json' });
    res.end(llmReply(llmResult));
  });
  try {
    const r = await runLlm({ baseUrl: srv.url });
    assert.equal(r.status, 0, r.stdout + r.stderr);
    assert.equal(srv.requests.length, 1);
    assert.equal(srv.requests[0].url, '/v1/chat/completions');
    assert.equal(srv.requests[0].headers.authorization, `Bearer ${LLM_KEY}`);
    assert.equal(JSON.parse(srv.requests[0].body).model, 'deepseek-v4.1-flash');
    assert.deepEqual(r.out, llmResult);
    const lines = r.stdout.split('\n');
    assert.ok(lines.includes(`::add-mask::${LLM_KEY}`), 'キーをマスクしていない');
    assert.ok(lines.includes(`::add-mask::${srv.url}`), '接続先をマスクしていない');
    assert.doesNotMatch(withoutMask(r.stdout + r.stderr), new RegExp(LLM_KEY));
    assert.equal(r.scan.status, 0, r.scan.stdout);
  } finally {
    await srv.close();
  }
});

test('run: 結果の締切があれば要求の上限を締切の 60 秒前までに縮め、要求の直前に残りが 2 分未満なら送らない', async () => {
  const dir = mkdtempSync(join(tmpdir(), 'ai-review-deadline-out-'));
  try {
    const now = Math.floor(Date.now() / 1000);
    // 締切まで 10 分: 上限は 10 × 60 − 60 = 540 秒前後
    const out1 = join(dir, 'o1');
    writeFileSync(out1, '');
    const near = await runLlm({ recorder: true, extraEnv: { AI_REVIEW_DEADLINE: String(now + 600), GITHUB_OUTPUT: out1 } });
    assert.equal(near.status, 0, near.stdout + near.stderr);
    const t = Number(near.rec.AI_REVIEW_REQUEST_TIMEOUT_SECONDS);
    assert.ok(t <= 540 && t >= 530, `上限: ${t}`);
    assert.doesNotMatch(readFileSync(out1, 'utf8'), /stale/);
    // 締切が遠ければ従来どおり 1680 秒
    const far = await runLlm({ recorder: true, extraEnv: { AI_REVIEW_DEADLINE: String(now + 7200), GITHUB_OUTPUT: out1 } });
    assert.equal(far.rec.AI_REVIEW_REQUEST_TIMEOUT_SECONDS, '1680');
    // 残り 2 分未満（締切の 60 秒前まで 120 秒未満）: 要求を送らず失敗し、stale を出す
    for (const left of [170, 0, -3600]) {
      const out2 = join(dir, `o2-${left}`);
      writeFileSync(out2, '');
      const late = await runLlm({ recorder: true, extraEnv: { AI_REVIEW_DEADLINE: String(now + left), GITHUB_OUTPUT: out2 } });
      assert.equal(late.status, 1, late.stdout + late.stderr);
      assert.equal(late.rec, null, '要求を送っている');
      assert.match(late.stdout, /結果の締切（result-deadline-minutes）が近いため、要求を送らずに終わります/);
      assert.match(readFileSync(out2, 'utf8'), /^stale=true$/m);
    }
    // 締切が無い・不正なら従来どおり
    for (const v of ['', 'x']) {
      const r = await runLlm({ recorder: true, extraEnv: { AI_REVIEW_DEADLINE: v, GITHUB_OUTPUT: out1 } });
      assert.equal(r.rec.AI_REVIEW_REQUEST_TIMEOUT_SECONDS, '1680');
    }
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test('run: 設定ファイル方式は上限 1680 秒・REDACT_ERRORS=1 で api-review.mjs を起動する', async () => {
  const r = await runLlm({ recorder: true, baseUrl: 'http://127.0.0.1:9/v1' });
  assert.equal(r.status, 0, r.stdout + r.stderr);
  // 既定の 30 分では 30 × 60 − 120 = 1680（2026-12-08 に 840 から延長）
  assert.equal(r.rec.AI_REVIEW_REQUEST_TIMEOUT_SECONDS, '1680');
  assert.equal(r.rec.AI_REVIEW_REDACT_ERRORS, '1');
  assert.equal(r.rec.AI_REVIEW_API_BASE_URL, 'http://127.0.0.1:9/v1');
  assert.equal(r.rec.AI_REVIEW_API_KEY, LLM_KEY);
  // ジョブの timeout が短ければ、そちらに合わせる
  const short = await runLlm({ recorder: true, extraEnv: { TIMEOUT_MINUTES: '10' } });
  assert.equal(short.status, 0, short.stdout + short.stderr);
  assert.equal(short.rec.AI_REVIEW_REQUEST_TIMEOUT_SECONDS, String(10 * 60 - 120));
  // 上限は 1680 秒（ジョブの timeout が長くてもゲートウェイ側の上限より先に切る）
  const long = await runLlm({ recorder: true, extraEnv: { TIMEOUT_MINUTES: '60' } });
  assert.equal(long.status, 0, long.stdout + long.stderr);
  assert.equal(long.rec.AI_REVIEW_REQUEST_TIMEOUT_SECONDS, '1680');
  // 下限は 120 秒
  const tiny = await runLlm({ recorder: true, extraEnv: { TIMEOUT_MINUTES: '2' } });
  assert.equal(tiny.status, 0, tiny.stdout + tiny.stderr);
  assert.equal(tiny.rec.AI_REVIEW_REQUEST_TIMEOUT_SECONDS, '120');
});

test('設定ファイル方式の api-review.mjs は上限 + 30 秒の timeout で包む（ジョブの timeout で cancelled にしない）', () => {
  const at = workflow.findIndex((l) => l.includes('AI_REVIEW_REQUEST_TIMEOUT_SECONDS="${llm_request_timeout}"'));
  assert.ok(at >= 0, '設定ファイル方式の起動が見つからない');
  assert.match(workflow[at + 1], /^\s+"\$\{with_llm_timeout\[@\]\}" node "\$\{bundle\}\/api-review\.mjs"/);
  assert.ok(workflow.some((l) => l.trim() === 'llm_kill_timeout=$(( llm_request_timeout + 30 ))'), 'llm_kill_timeout が無い');
  assert.ok(workflow.some((l) => l.trim() === 'with_llm_timeout=(timeout --kill-after=10 "${llm_kill_timeout}")'), 'with_llm_timeout が無い');
});

test('run: 設定ファイル方式は再実行せず、接続先・応答本文をログに出さない', async () => {
  const srv = await serveLlm((_req, res) => {
    res.writeHead(503, 'Service Unavailable');
    res.end('BODY-SHOULD-NOT-LEAK');
  });
  try {
    const r = await runLlm({ baseUrl: srv.url });
    assert.notEqual(r.status, 0);
    assert.equal(srv.requests.length, 1, '再実行している');
    assert.match(r.stdout, /unexpected status 503/);
    assert.match(r.stdout, /AI レビューの実行に失敗しました/);
    assert.doesNotMatch(r.stdout, /再実行します/);
    const shown = withoutMask(r.stdout + r.stderr);
    assert.doesNotMatch(shown, /BODY-SHOULD-NOT-LEAK|Service Unavailable|127\.0\.0\.1/);
    assert.doesNotMatch(shown, new RegExp(String(srv.port)));
    assert.equal(r.out, null);
  } finally {
    await srv.close();
  }
});

test('run: 出力にキーの実値が混ざれば Scan output for credentials で止める', async () => {
  const srv = await serveLlm((_req, res) => {
    res.writeHead(200, { 'content-type': 'application/json' });
    res.end(llmReply({ ...llmResult, summary: `leak ${LLM_KEY}` }));
  });
  try {
    const r = await runLlm({ baseUrl: srv.url });
    assert.equal(r.status, 0, r.stdout + r.stderr);
    assert.notEqual(r.scan.status, 0);
    assert.match(r.scan.stdout, /API キーの実値を検出/);
  } finally {
    await srv.close();
  }
});

test('run: 設定ファイルが無い・権限が緩い・書ける・symlink なら要求を送らずに失敗する', async () => {
  const srv = await serveLlm((_req, res) => {
    res.writeHead(200, { 'content-type': 'application/json' });
    res.end(llmReply(llmResult));
  });
  try {
    const cases = {
      無い: { config: null },
      'group が読める': { fileMode: 0o440 },
      'other が読める': { fileMode: 0o404 },
      書ける: { fileMode: 0o600 },
      読めない: { fileMode: 0o000 },
      'ディレクトリが書ける': { dirReadOnly: false },
      'ro の mount でない': { mountOptions: 'rw,relatime' },
      'findmnt が無い': { mountOptions: null },
      '作業ディレクトリの内側': { insideWorkspace: true },
      symlink: {
        config: null,
        setupDir: (dir, root) => {
          const real = join(root, 'real.json');
          writeFileSync(real, JSON.stringify({ base_url: srv.url, api_key: LLM_KEY }), { mode: 0o400 });
          symlinkSync(real, join(dir, 'llm.json'));
        },
      },
    };
    for (const [name, opts] of Object.entries(cases)) {
      const r = await runLlm({ baseUrl: srv.url, ...opts });
      assert.notEqual(r.status, 0, name);
      assert.match(r.stdout, /::error::.*設定ファイル/, name);
      assert.equal(r.out, null, name);
    }
    assert.equal(srv.requests.length, 0);
  } finally {
    await srv.close();
  }
});

test('run: llm.json の形式違い・不正な base_url・キーなら要求を送らずに失敗し、値を出さない', async () => {
  const srv = await serveLlm((_req, res) => {
    res.writeHead(200, { 'content-type': 'application/json' });
    res.end(llmReply(llmResult));
  });
  try {
    const host = srv.url.replace('http://', '');
    const configs = {
      'JSON でない': () => 'base_url=x',
      配列: () => '[]',
      'api_key が無い': (u) => JSON.stringify({ base_url: u }),
      'api_key が数値': (u) => JSON.stringify({ base_url: u, api_key: 123 }),
      'api_key が空': (u) => JSON.stringify({ base_url: u, api_key: '' }),
      'api_key に改行': (u) => JSON.stringify({ base_url: u, api_key: `${LLM_KEY}\n::warning::x` }),
      'api_key の末尾に改行': (u) => JSON.stringify({ base_url: u, api_key: `${LLM_KEY}\n` }),
      'api_key に %（マスクの復号で実値とずれる）': (u) => JSON.stringify({ base_url: u, api_key: `${LLM_KEY}%41` }),
      'api_key に空白': (u) => JSON.stringify({ base_url: u, api_key: `${LLM_KEY} x` }),
      'api_key が 8 文字未満': (u) => JSON.stringify({ base_url: u, api_key: 'abc1234' }),
      'api_key が 512 文字超': (u) => JSON.stringify({ base_url: u, api_key: 'a'.repeat(513) }),
      'api_key に非 ASCII': (u) => JSON.stringify({ base_url: u, api_key: `${LLM_KEY}é` }),
      'base_url が無い': () => JSON.stringify({ api_key: LLM_KEY }),
      'base_url に userinfo': () => JSON.stringify({ base_url: `http://user:pw@${host}`, api_key: LLM_KEY }),
      'base_url にクエリ': (u) => JSON.stringify({ base_url: `${u}?x=1`, api_key: LLM_KEY }),
      'base_url にフラグメント': (u) => JSON.stringify({ base_url: `${u}#x`, api_key: LLM_KEY }),
      'base_url が ftp': () => JSON.stringify({ base_url: `ftp://${host}`, api_key: LLM_KEY }),
      'base_url に改行': (u) => JSON.stringify({ base_url: `${u}\n::warning::x`, api_key: LLM_KEY }),
    };
    for (const [name, config] of Object.entries(configs)) {
      const r = await runLlm({ baseUrl: srv.url, config });
      assert.notEqual(r.status, 0, name);
      assert.match(r.stdout, /::error::.*設定ファイル/, name);
      assert.doesNotMatch(r.stdout, /::warning::x/, name);
      assert.doesNotMatch(withoutMask(r.stdout + r.stderr), new RegExp(LLM_KEY), name);
      assert.equal(r.out, null, name);
    }
    assert.equal(srv.requests.length, 0);
  } finally {
    await srv.close();
  }
});

test('run: 直接の呼び出し（api-key）の API provider は今までどおり（伏せ字・マスクなし、step の env の接続先とキー）', async () => {
  const r = await runLlm({
    recorder: true,
    config: null,
    extraEnv: { AI_REVIEW_AUTH_MODE: 'api-key', AI_REVIEW_HOME_DIR: '', AI_REVIEW_API_BASE_URL: 'http://127.0.0.1:9/v1', AI_REVIEW_API_KEY: 'direct-key' },
  });
  assert.equal(r.status, 0, r.stdout + r.stderr);
  assert.equal(r.rec.AI_REVIEW_REDACT_ERRORS, undefined);
  assert.equal(r.rec.AI_REVIEW_REQUEST_TIMEOUT_SECONDS, String(30 * 60 - 180));
  assert.equal(r.rec.AI_REVIEW_API_BASE_URL, 'http://127.0.0.1:9/v1');
  assert.equal(r.rec.AI_REVIEW_API_KEY, 'direct-key');
  assert.doesNotMatch(r.stdout, /::add-mask::/);
});

// ---- review ジョブ: Scan output for credentials（sk- の判定と fail-closed） ----

// ダミー値は実在のキーにならない繰り返しで、ソースに sk- の字面を置かないよう実行時に連結する
const SK = 's' + 'k-';
const scanScript = runBlock('Scan output for credentials');
const realGrep = spawnSync('bash', ['-c', 'command -v grep'], { encoding: 'utf8' }).stdout.trim();

// summary に text を入れた ai-review.json を置いて step 本文を実行する（script で本文を差し替えられる。
// write: false なら ai-review.json を置かない。grepShim を渡すと、その本文の grep を PATH の先頭に置く。
// 本物の grep は ${REAL_GREP} で呼べる）
function scanOutput(text, { script = scanScript, write = true, apiKey = '', grepShim = null } = {}) {
  const dir = mkdtempSync(join(tmpdir(), 'ai-review-scan-'));
  try {
    let path = process.env.PATH;
    if (grepShim !== null) {
      const bin = join(dir, 'bin');
      mkdirSync(bin);
      writeFileSync(join(bin, 'grep'), `#!/usr/bin/env bash\nREAL_GREP='${realGrep}'\n${grepShim}\n`);
      chmodSync(join(bin, 'grep'), 0o755);
      path = `${bin}:${path}`;
    }
    if (write) {
      writeFileSync(join(dir, 'ai-review.json'), JSON.stringify({
        summary: text, review_completed: true, resolved_threads: [], findings: [],
      }));
    }
    const r = spawnSync('bash', ['-c', script], {
      env: { PATH: path, RUNNER_TEMP: dir, AI_REVIEW_API_KEY: apiKey, AI_REVIEW_AUTH_MODE: 'home-dir', AI_REVIEW_HOME_DIR: '/nonexistent' },
      encoding: 'utf8',
    });
    return { status: r.status, out: r.stdout + r.stderr };
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}

test('scan: task-548-… のようなファイル名の途中の sk- は検出しない', () => {
  const cases = [
    'docs/x/task-548-deployment-form-comparison.md',
    'see docs/x/task-548-deployment-form-comparison.md:12 and task-584-migration-procedure',
    'ai-review/task-584-migration-procedure/README.md',
    'risk-assessment-report-for-the-new-plan',
    '"path": "docs/task-1234-add-the-login-form-and-tests.md"',
  ];
  for (const text of cases) {
    const r = scanOutput(text);
    assert.equal(r.status, 0, text + r.out);
    assert.match(r.out, /資格情報パターン: 検出なし/, text);
  }
});

test('scan: sk- のキーは接頭文字（英数字・_・\\n）や語の並びの連結にかかわらず検出し、値を出さない', () => {
  const keys = {
    英大小数字: SK + 'Zq9Xw2'.repeat(5),
    proj: SK + 'proj-' + 'Ab3dEf7H'.repeat(5),
    ant: SK + 'ant-api03-' + 'Ab_C-d9x'.repeat(6),
    svcacct: SK + 'svcacct-' + 'Q1w2E3r4'.repeat(5),
    '小文字 hex 32 文字': SK + '0a1b2c3d'.repeat(4),
    '小文字 UUID 形': SK + '1a2b3c4d-5e6f-7a8b-9c0d-1e2f3a4b5c6d',
    '小文字の 16 文字以上の区間': SK + 'abc-' + 'q'.repeat(16) + '-xyz',
    '空の区間': SK + 'aaa--bbb-ccc-ddd-eee',
  };
  for (const [name, key] of Object.entries(keys)) {
    const texts = {
      単独: `key ${key} here`,
      英字の接頭: `abc${key}`,
      'ta の接頭': `ta${key}`,
      '_ の接頭': `_${key}`,
      '改行の直後（JSON では \\n）': `line\n${key}`,
      '語の並びに連結': `task-548-deployment-${key}`,
    };
    for (const [how, text] of Object.entries(texts)) {
      const r = scanOutput(text);
      assert.notEqual(r.status, 0, `${name}/${how}`);
      assert.match(r.out, /::error::.*sk-/, `${name}/${how}`);
      assert.doesNotMatch(r.out, /検出なし/, `${name}/${how}`);
      assert.ok(!r.out.includes(key), `${name}/${how}: 値を出さない`);
    }
  }
});

test('scan: 英字と数字が混ざる区間を持つ名前は検出側に倒す（UUID 形・hex のキーを残すための既知の限界）', () => {
  // secret-scan の走査でも検出側に倒れる字面なので、sk- を実行時に連結する
  for (const text of ['docs/ta' + SK + '12-add-oauth2-login-flow.md', 'ta' + SK + '7-e2e-tests-for-the-form']) {
    const r = scanOutput(text);
    assert.notEqual(r.status, 0, text);
    assert.match(r.out, /::error::.*sk-/, text);
  }
});

test('scan: 照合の式が壊れている・出力が無いときは「検出なし」に倒さず失敗する', () => {
  const broken = {
    cred_pattern: scanScript.replace("cred_pattern='eyJ[", "cred_pattern='(eyJ["),
    sk_pattern: scanScript.replace("sk_pattern='sk-[A-Za-z0-9_-]{20,}'", "sk_pattern='sk-[A-Za-z0-9_-{20,}'"),
    sk_benign: scanScript.replace("sk_benign='sk-(", "sk_benign='sk-(("),
  };
  for (const [name, script] of Object.entries(broken)) {
    assert.notEqual(script, scanScript, `${name} を壊せていない`);
    const r = scanOutput('docs/x/task-548-deployment-form-comparison.md', { script });
    assert.notEqual(r.status, 0, name);
    assert.match(r.out, /照合に失敗/, name);
    assert.doesNotMatch(r.out, /検出なし/, name);
  }
  const r = scanOutput('', { write: false });
  assert.notEqual(r.status, 0);
  assert.match(r.out, /照合に失敗/);
  assert.doesNotMatch(r.out, /検出なし/);
});

test('scan: sk- の式は secret-scan の検出器と同じ文字列に保つ', () => {
  // 2 か所の式が食い違うと、同じトークンの判定が ai-review の公開前の照合と secret-scan で分かれる
  const scanner = readFileSync(join(dirname(workflowPath), '..', '..', 'secret-scan', 'scripts', 'secret-scan.sh'), 'utf8');
  for (const name of ['sk_pattern', 'sk_benign']) {
    const re = new RegExp(`^\\s*${name}='([^']*)'$`, 'gm');
    const inWorkflow = [...scanScript.matchAll(re)].map((m) => m[1]);
    const inScanner = [...scanner.matchAll(re)].map((m) => m[1]);
    assert.equal(inWorkflow.length, 1, `${name}: workflow`);
    assert.equal(inScanner.length, 1, `${name}: secret-scan.sh`);
    assert.equal(inScanner[0], inWorkflow[0], name);
  }
});

test('scan: api-key 認証のキーの実値は形にかかわらず検出する', () => {
  const key = 'direct-' + 'key-'.repeat(3) + '0123';
  const r = scanOutput(`leak ${key}`, { apiKey: key });
  assert.notEqual(r.status, 0);
  assert.match(r.out, /API キーの実値を検出/);
  assert.ok(!r.out.includes(key), '検出した値をログに出さない');
});

test('scan: api-key 認証のキーの実値が出力に無ければ公開を続ける', () => {
  const r = scanOutput('問題は見つからなかった', { apiKey: 'direct-' + 'key-'.repeat(3) + '0123' });
  assert.equal(r.status, 0, r.out);
  assert.match(r.out, /資格情報パターン: 検出なし/);
});

test('scan: sk- 以外の既知パターンを検出し、値を出さない', () => {
  // 値の形の文字列をリポジトリに置かないよう実行時に組み立てる
  const token = 'gh' + 'p_' + 'A1b2C3d4'.repeat(4);
  const r = scanOutput(`leak ${token}`);
  assert.notEqual(r.status, 0);
  assert.match(r.out, /資格情報らしきパターンを検出/);
  assert.ok(!r.out.includes(token), '検出した値をログに出さない');
});

test('scan: 各照合の grep が 2 以上で終わったら「検出なし」に倒さず失敗する', () => {
  // 狙った照合の grep（最初の引数で見分ける）だけを失敗させ、ほかは本物の grep に任せる
  const text = 'docs/x/task-548-deployment-form-comparison.md';
  const apiKey = 'direct-' + 'key-'.repeat(3) + '0123';
  assert.equal(scanOutput(text, { apiKey, grepShim: 'exec "${REAL_GREP}" "$@"' }).status, 0);
  for (const opt of ['-qE', '-aoE', '-cvxE', '-qF']) {
    for (const code of [2, 3]) {
      const grepShim = `if [ "$1" = ${opt} ]; then exit ${code}; fi\nexec "\${REAL_GREP}" "$@"`;
      const r = scanOutput(text, { apiKey, grepShim });
      assert.notEqual(r.status, 0, `${opt}/${code}`);
      assert.match(r.out, new RegExp(`照合に失敗したため（grep の終了コード ${code}）`), `${opt}/${code}`);
      assert.doesNotMatch(r.out, /検出なし/, `${opt}/${code}`);
    }
  }
});

// ---- review ジョブ: Gate on blocking findings ----

function blockGate(env) {
  const dir = mkdtempSync(join(tmpdir(), 'ai-review-block-'));
  try {
    const temp = join(dir, 'temp');
    mkdirSync(temp);
    writeFileSync(join(temp, 'ai-review.json'), JSON.stringify({
      summary: 's', review_completed: true, resolved_threads: [],
      findings: [{ priority: 'P1', title: 't', location: 'x:1', path: 'x', line: 1, detail: 'd' }, { priority: 'P3', title: 't', location: 'x:2', path: 'x', line: 2, detail: 'd' }],
    }));
    const outFile = join(dir, 'output');
    writeFileSync(outFile, '');
    const r = spawnSync('bash', ['-c', runBlock('Gate on blocking findings')], {
      env: { PATH: process.env.PATH, RUNNER_TEMP: temp, GITHUB_OUTPUT: outFile, BLOCK_PRIORITIES: 'P0,P1', ...env },
      encoding: 'utf8',
    });
    return { status: r.status, out: r.stdout + r.stderr, output: readFileSync(outFile, 'utf8') };
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}

test('gate: advisory（local-llm の構成の参考モード）では件数を出して失敗にしない。true 以外では従来どおり失敗', () => {
  const adv = blockGate({ ADVISORY: 'true' });
  assert.equal(adv.status, 0, adv.out);
  assert.match(adv.output, /^count=1$/m);
  assert.match(adv.out, /::warning::.*参考のレビュー（advisory）のため失敗にしません/);
  for (const v of ['false', '', 'TRUE', '1']) {
    const r = blockGate({ ADVISORY: v });
    assert.equal(r.status, 1, r.out);
    assert.match(r.output, /^count=1$/m);
  }
  // block-priorities の検査は advisory でも失敗
  assert.equal(blockGate({ ADVISORY: 'true', BLOCK_PRIORITIES: 'P0' }).status, 1);
});

test('gate: ブロック対象の指摘があれば失敗し、件数を出す（環境変数で外せない）', () => {
  for (const env of [{}, { FAIL_ON_FINDINGS: 'false' }]) {
    const r = blockGate(env);
    assert.equal(r.status, 1, r.out);
    assert.match(r.output, /^count=1$/m);
  }
  // block-priorities の検査（空・P0/P1 の除外）は失敗
  assert.equal(blockGate({ BLOCK_PRIORITIES: '' }).status, 1);
  assert.equal(blockGate({ BLOCK_PRIORITIES: 'P0' }).status, 1);
});

// ---- ブロック対象の priority の Actions 変数（2026-12-21 オーナー決定） ----
// 優先順は provider の変数 > 共通の変数 > 入力。下げられるのは変数だけで P0 は必須。preflight と Gate on blocking
// findings で同じ本文の関数を使い、同じ結果になることを固定する

function bpFunctionBody(script) {
  const lines = script.split('\n');
  const from = lines.findIndex((l) => l.startsWith('# >>> block-priorities'));
  const to = lines.findIndex((l) => l.startsWith('# <<< block-priorities'));
  assert.ok(from >= 0 && to > from, 'block-priorities の解決の目印が無い');
  return lines.slice(from, to + 1).join('\n');
}

test('block-priorities: preflight と Gate on blocking findings の解決の本文は同じ', () => {
  assert.equal(bpFunctionBody(decideScript), bpFunctionBody(runBlock('Gate on blocking findings')));
});

test('block-priorities: 変数は ai-review.yml の preflight と Gate の 2 か所だけで読み、名前を取り違えない', () => {
  const text = workflow.join('\n');
  for (const [envName, varName] of [
    ['VAR_BLOCK_PRIORITIES', 'AI_REVIEW_BLOCK_PRIORITIES'],
    ['VAR_CODEX_BLOCK_PRIORITIES', 'AI_REVIEW_CODEX_BLOCK_PRIORITIES'],
    ['VAR_ANTIGRAVITY_BLOCK_PRIORITIES', 'AI_REVIEW_ANTIGRAVITY_BLOCK_PRIORITIES'],
    ['VAR_LOCAL_LLM_BLOCK_PRIORITIES', 'AI_REVIEW_LOCAL_LLM_BLOCK_PRIORITIES'],
  ]) {
    const uses = [...text.matchAll(new RegExp(`vars\\.${varName}\\b`, 'g'))];
    assert.equal(uses.length, 2, varName);
    assert.equal(text.split(`          ${envName}: \${{ vars.${varName} }}`).length - 1, 2, envName);
  }
  // Gate は解決済みの reviewer-id と provider で選ぶ
  const gate = workflow.slice(workflow.findIndex((l) => l.trim() === '- name: Gate on blocking findings'));
  assert.ok(gate.slice(0, 20).includes('          BP_REVIEWER_ID: ${{ needs.preflight.outputs.reviewer-id }}'));
  assert.ok(gate.slice(0, 20).includes('          PROVIDER: ${{ inputs.provider }}'));
});

// provider ごとの構成（preflight の env と、Gate の env）
const BP_CONFIGS = {
  codex: { decide: { PROVIDER: 'codex', FIXED_HOME_DIR: 'true' }, gate: { PROVIDER: 'codex', BP_REVIEWER_ID: 'codex' } },
  antigravity: { decide: { PROVIDER: 'antigravity', FIXED_HOME_DIR: 'true' }, gate: { PROVIDER: 'antigravity', BP_REVIEWER_ID: 'antigravity' } },
  'local-llm': {
    decide: { PROVIDER: 'openai-compatible', FIXED_HOME_DIR: 'true', INLINE_COMMENTS: 'false', REVIEWER_ID: 'local-llm', MODEL: 'm' },
    gate: { PROVIDER: 'openai-compatible', BP_REVIEWER_ID: 'local-llm' },
  },
  // 組が合わない（reviewer-id を local-llm にした codex）・ほかの reviewer-id（claude）は共通の変数だけ
  'codex-as-local-llm': { decide: { PROVIDER: 'codex', FIXED_HOME_DIR: 'true', REVIEWER_ID: 'local-llm' }, gate: { PROVIDER: 'codex', BP_REVIEWER_ID: 'local-llm' } },
  claude: { decide: { PROVIDER: 'claude', VAR_CLAUDE_HOME_DIR: '/opt/claude' }, gate: { PROVIDER: 'claude', BP_REVIEWER_ID: 'claude' } },
};

// preflight と Gate の両方で解決し、{ ok, set, source, out } を返す（両方の結果が一致することも確かめる）
function resolveBoth(config, vars) {
  const c = BP_CONFIGS[config];
  const d = decide({ ...c.decide, ...vars });
  const g = blockGate({ ...c.gate, ...vars });
  const dm = /ブロック対象の priority: (\S*)（(\S+)）/.exec(d.stdout);
  const gm = /^priorities=(.*)$/m.exec(g.output);
  const gs = /^source=(.*)$/m.exec(g.output);
  const dRes = d.status === 0 && dm ? { ok: true, set: dm[1], source: dm[2] } : { ok: false };
  // Gate は指摘（P1・P3）で失敗しうるので、解決できたかは出力の有無で見る
  const gRes = gm && gs ? { ok: true, set: gm[1], source: gs[1] } : { ok: false };
  assert.deepEqual(gRes, dRes, `${config}: preflight と Gate の結果が違う\n${d.stdout}${d.stderr}\n${g.out}`);
  if (dRes.ok) {
    assert.equal(d.outputs['block-priorities'], dRes.set, config);
    assert.equal(d.outputs['block-source'], dRes.source, config);
  } else {
    assert.notEqual(d.status, 0, d.stdout);
    assert.notEqual(g.status, 0, g.out);
  }
  return { ...dRes, out: d.stdout + d.stderr + g.out };
}

test('block-priorities: 変数が無ければ入力（既定 P0,P1）を使う', () => {
  for (const config of Object.keys(BP_CONFIGS)) {
    const r = resolveBoth(config, {});
    assert.deepEqual([r.ok, r.set, r.source], [true, 'P0,P1', 'input'], config);
  }
  const r = resolveBoth('codex', { BLOCK_PRIORITIES: 'P0,P1,P2' });
  assert.deepEqual([r.set, r.source], ['P0,P1,P2', 'input']);
});

test('block-priorities: 優先順は provider の変数 > 共通の変数 > 入力（変数は入力の P0,P1,P2 にも勝つ）', () => {
  const vars = { BLOCK_PRIORITIES: 'P0,P1,P2', VAR_BLOCK_PRIORITIES: 'P0,P1', VAR_LOCAL_LLM_BLOCK_PRIORITIES: 'P0' };
  const expected = {
    codex: ['P0,P1', 'AI_REVIEW_BLOCK_PRIORITIES'],
    antigravity: ['P0,P1', 'AI_REVIEW_BLOCK_PRIORITIES'],
    'local-llm': ['P0', 'AI_REVIEW_LOCAL_LLM_BLOCK_PRIORITIES'],
    'codex-as-local-llm': ['P0,P1', 'AI_REVIEW_BLOCK_PRIORITIES'],
    claude: ['P0,P1', 'AI_REVIEW_BLOCK_PRIORITIES'],
  };
  for (const [config, [set, source]] of Object.entries(expected)) {
    const r = resolveBoth(config, vars);
    assert.deepEqual([r.ok, r.set, r.source], [true, set, source], config);
  }
});

test('block-priorities: provider の変数は reviewer-id と provider の組が合うときだけ（ほかは共通の変数か入力）', () => {
  const vars = { VAR_CODEX_BLOCK_PRIORITIES: 'P0,P3', VAR_ANTIGRAVITY_BLOCK_PRIORITIES: 'P0,P2', VAR_LOCAL_LLM_BLOCK_PRIORITIES: 'P0' };
  const expected = {
    codex: ['P0,P3', 'AI_REVIEW_CODEX_BLOCK_PRIORITIES'],
    antigravity: ['P0,P2', 'AI_REVIEW_ANTIGRAVITY_BLOCK_PRIORITIES'],
    'local-llm': ['P0', 'AI_REVIEW_LOCAL_LLM_BLOCK_PRIORITIES'],
    'codex-as-local-llm': ['P0,P1', 'input'],
    claude: ['P0,P1', 'input'],
  };
  for (const [config, [set, source]] of Object.entries(expected)) {
    const r = resolveBoth(config, vars);
    assert.deepEqual([r.ok, r.set, r.source], [true, set, source], config);
  }
});

test('block-priorities: 値は前後の空白・空の区切り・重複・順序を正規化する', () => {
  const r = resolveBoth('local-llm', { VAR_LOCAL_LLM_BLOCK_PRIORITIES: ' P2 ,, P0,P0 ,' });
  assert.deepEqual([r.ok, r.set], [true, 'P0,P2']);
});

test('block-priorities: 変数の P0 抜き・空白やカンマだけ・不正な値は preflight と Gate の両方で拒否し、値を出さない', () => {
  for (const bad of ['P1', 'P1,P2', ' ', ',', ' , ', 'P4', 'p0', 'P0;P1', 'P0 P1', 'P0\nP1', 'P0,ZZLEAK']) {
    for (const [config, name] of [['codex', 'VAR_BLOCK_PRIORITIES'], ['codex', 'VAR_CODEX_BLOCK_PRIORITIES'], ['antigravity', 'VAR_ANTIGRAVITY_BLOCK_PRIORITIES'], ['local-llm', 'VAR_LOCAL_LLM_BLOCK_PRIORITIES']]) {
      const r = resolveBoth(config, { [name]: bad });
      assert.equal(r.ok, false, `${config} ${name}=${JSON.stringify(bad)}`);
      assert.doesNotMatch(r.out, /ZZLEAK/);
    }
  }
  // provider の変数が誤っていれば、共通の変数が正しくてもそちらへ倒さない
  assert.equal(resolveBoth('codex', { VAR_CODEX_BLOCK_PRIORITIES: 'P1', VAR_BLOCK_PRIORITIES: 'P0,P1' }).ok, false);
  // 共通の変数が誤っていれば入力へ倒さない
  assert.equal(resolveBoth('antigravity', { VAR_BLOCK_PRIORITIES: 'P2' }).ok, false);
  // メッセージは変数名だけ
  const msg = decide({ ...BP_CONFIGS.codex.decide, VAR_CODEX_BLOCK_PRIORITIES: 'P1' });
  assert.match(msg.stdout, /::error::Actions 変数 AI_REVIEW_CODEX_BLOCK_PRIORITIES に P0 が含まれていません/);
});

test('block-priorities: 入力では P1 を外せない（変数があっても入力は検査する）', () => {
  for (const input of ['P0', 'P1', 'P0,P2', '', ' , ', 'P0,P1,P5']) {
    for (const vars of [{}, { VAR_BLOCK_PRIORITIES: 'P0' }, { VAR_CODEX_BLOCK_PRIORITIES: 'P0' }]) {
      const r = resolveBoth('codex', { BLOCK_PRIORITIES: input, ...vars });
      assert.equal(r.ok, false, `${JSON.stringify(input)} ${JSON.stringify(vars)}`);
    }
  }
});

test('block-priorities: 誤った値は skip-branch-prefixes に一致するブランチでも preflight で失敗する', () => {
  const skipped = decide({ ...BP_CONFIGS.codex.decide, SKIP_PREFIXES: 'feat/' });
  assert.equal(skipped.outputs['skip-reason'], 'branch-prefix');
  for (const vars of [{ VAR_BLOCK_PRIORITIES: 'P1' }, { VAR_CODEX_BLOCK_PRIORITIES: '' , BLOCK_PRIORITIES: 'P0' }]) {
    const r = decide({ ...BP_CONFIGS.codex.decide, SKIP_PREFIXES: 'feat/', ...vars });
    assert.equal(r.status, 1, r.stdout);
    assert.equal(r.outputs['skip-reason'], undefined);
  }
});

test('block-priorities: preflight はレビューする run で集合と出どころを出力する', () => {
  const r = decide({ ...BP_CONFIGS['local-llm'].decide, VAR_LOCAL_LLM_BLOCK_PRIORITIES: 'P0' });
  assert.equal(r.status, 0, r.stdout + r.stderr);
  assert.equal(r.outputs.run, 'true');
  assert.equal(r.outputs['block-priorities'], 'P0');
  assert.equal(r.outputs['block-source'], 'AI_REVIEW_LOCAL_LLM_BLOCK_PRIORITIES');
});

test('gate: 変数で P1 を外すと P1 の指摘では失敗せず、使った集合と出どころを出力・Summary に出す', () => {
  const dir = mkdtempSync(join(tmpdir(), 'ai-review-block-summary-'));
  try {
    const summary = join(dir, 'summary');
    writeFileSync(summary, '');
    const r = blockGate({ ...BP_CONFIGS['local-llm'].gate, VAR_LOCAL_LLM_BLOCK_PRIORITIES: 'P0', GITHUB_STEP_SUMMARY: summary });
    assert.equal(r.status, 0, r.out);
    assert.match(r.output, /^count=0$/m);
    assert.match(r.output, /^priorities=P0$/m);
    assert.match(r.output, /^source=AI_REVIEW_LOCAL_LLM_BLOCK_PRIORITIES$/m);
    assert.match(r.out, /ブロック対象（P0（AI_REVIEW_LOCAL_LLM_BLOCK_PRIORITIES））の指摘なし/);
    assert.match(readFileSync(summary, 'utf8'), /ブロック対象の priority: P0（AI_REVIEW_LOCAL_LLM_BLOCK_PRIORITIES）。該当する指摘: 0 件/);
    // codex・antigravity は local-llm の変数では変わらず、P1 で失敗する
    for (const p of ['codex', 'antigravity']) {
      const c = blockGate({ ...BP_CONFIGS[p].gate, VAR_LOCAL_LLM_BLOCK_PRIORITIES: 'P0' });
      assert.equal(c.status, 1, c.out);
      assert.match(c.output, /^count=1$/m);
      assert.match(c.out, /ブロック対象（P0,P1（入力 block-priorities））/);
    }
    // P3 を足すと P1・P3 の 2 件
    const p3 = blockGate({ ...BP_CONFIGS.codex.gate, VAR_BLOCK_PRIORITIES: 'P0,P1,P3' });
    assert.equal(p3.status, 1);
    assert.match(p3.output, /^count=2$/m);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});
