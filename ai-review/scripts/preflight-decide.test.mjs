// ai-review.yml の preflight（Resolve inputs and decide whether to review）と review ジョブの home-dir 検証の
// 単体テスト（node --test。ネットワーク・gh は使わない）。
// workflow の run: 本文をそのまま取り出して bash で実行するので、テスト用の写しとの乖離が起きない。
// bash 4 以降が要る（本文が ${VAR^^} を使う。GitHub ホステッドの ubuntu は bash 5）。
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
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
  API_BASE_URL: '',
  API_RESPONSE_FORMAT: 'json_schema',
  SKIP_PREFIXES: '',
  HEAD_REF: 'feat/x',
  VAR_CODEX_HOME_DIR: '',
  VAR_CLAUDE_HOME_DIR: '',
  VAR_GEMINI_HOME_DIR: '',
  VAR_API_BASE_URLS: '',
  HAS_API_KEY: 'false',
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
  fails(decide({ PROVIDER: 'openai-compatible', MODEL: 'm', FIXED_HOME_DIR: 'true' }), /fixed-home-dir/);
  fails(decide({ FIXED_HOME_DIR: 'true', AUTH: 'api-key', HAS_API_KEY: 'true' }), /api-key/);
});

test('fixed-home-dir: claude でも variable があれば variable を使う', () => {
  reviews(decide({ PROVIDER: 'claude', FIXED_HOME_DIR: 'true', VAR_CLAUDE_HOME_DIR: '/srv/claude' }), 'home-dir', '/srv/claude');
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
