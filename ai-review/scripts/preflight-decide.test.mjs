// ai-review.yml の preflight（Resolve inputs and decide whether to review）と review ジョブ（home-dir 検証・
// 作業ツリーの正規化・Antigravity CLI の導入と実行）の単体テスト（node --test。ネットワーク・gh は使わない。
// curl・agy などは代役に差し替える）。
// workflow の run: 本文をそのまま取り出して bash で実行するので、テスト用の写しとの乖離が起きない。
// bash 4 以降が要る（本文が ${VAR^^} を使う。GitHub ホステッドの ubuntu は bash 5）。
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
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
  assert.equal(r.outputs.model, 'gemini-4-neon-low');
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
}, setupWorkspace = () => {}, setupRoot = () => {}, installSeconds = null, readOnlyHome = true, afterReadOnly = () => {}, mountOptions = 'ro,relatime', extraEnv = {}, cliName = 'agy', codexEvents = '', usageSummary = true } = {}) {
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
    writeFileSync(join(input, 'pr.diff'), '');
    writeFileSync(join(input, 'changed-files.txt'), '');
    writeFileSync(join(input, 'meta.json'), '{"base_sha":"b","head_sha":"h","merge_base":"m","context_lines":10}');
    writeFileSync(join(bundle, 'normalize-output.mjs'), readFileSync(join(scriptsDir, 'normalize-output.mjs')));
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
      `node -e 'require("fs").writeFileSync(process.argv[1], JSON.stringify({ argv: process.argv.slice(2), env: process.env, cwd: process.cwd() }))' '${record}' "$@"`,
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
      AI_REVIEW_MODEL: 'gemini-4-neon-low',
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
  assert.equal(argValue(argv, '--output-format'), 'json');
  assert.match(argValue(argv, '--json-schema'), /review-schema\.strict\.json$/);
  assert.ok(argv.includes('--disable-slash-commands'));
  assert.match(argValue(argv, '--print-timeout'), /^1560s$/);
  assert.equal(argValue(argv, '--add-dir'), r.input);
  assert.equal(argValue(argv, '--model'), 'gemini-4-neon-low');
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
    'otel.metrics_exporter="none"', 'feedback.enabled=false', 'model="gpt-6.1-sol"', 'model_reasoning_effort="low"']) {
    assert.ok(configs.includes(c), c);
  }
  assert.ok(argv.includes('--output-last-message'));
  assert.ok(argv.includes('--json'));
  assert.equal(env.CODEX_HOME, r.home);
  assert.equal(r.out.review_completed, true);
  // トークンの内訳を数字だけ 1 行で出し、イベント列の本文は出さず、一時ファイルを消す
  assert.match(r.stdout, /AI レビューのトークン: provider=codex input=29120 cached_input=17408 output=2310 reasoning=1536 turns=1 tool_calls=1/);
  assert.doesNotMatch(r.stdout + r.stderr, /SHOULD-NOT-LEAK|SECRET-COMMAND/);
  assert.equal(r.leftovers, false);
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
