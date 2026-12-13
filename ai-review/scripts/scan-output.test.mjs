// ai-review.yml の review ジョブの資格情報混入検査（Scan output for credentials）の単体テスト
// （node --test。ネットワーク・gh は使わない）。
// workflow の run: 本文をそのまま取り出して bash で実行するので、テスト用の写しとの乖離が起きない。
// grep の終了コードは 0（検出）と 1（検出なし）だけを正常とし、2 以上は照合の失敗として
// 公開を中止する（fail-closed）ことを、検出あり・検出なし・壊れたパターン・読み取りの失敗で確かめる。
// 資格情報らしき値はテストの中で組み立てる（リポジトリに値の形をした文字列を置かない）。
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { chmodSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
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

const scanScript = runBlock('Scan output for credentials');
const realGrep = spawnSync('bash', ['-c', 'command -v grep'], { encoding: 'utf8' }).stdout.trim();

const CLEAN = '{"findings":[],"summary":"問題は見つからなかった"}\n';
const fakeToken = () => `ghp_${'A1b2C3d4'.repeat(4)}`;
const fakeKey = () => `dummy-api-key-${'x9'.repeat(10)}`;

// 本文を bash で実行する。content が null なら出力ファイルを作らない（読み取りの失敗）。
// grepShim を渡すと、その本文の grep を PATH の先頭に置く
function scan({ content = CLEAN, env = {}, script = scanScript, grepShim = null } = {}) {
  const dir = mkdtempSync(join(tmpdir(), 'ai-review-scan-'));
  try {
    if (content !== null) writeFileSync(join(dir, 'ai-review.json'), content);
    let path = process.env.PATH;
    if (grepShim !== null) {
      const bin = join(dir, 'bin');
      mkdirSync(bin);
      writeFileSync(join(bin, 'grep'), `#!/usr/bin/env bash\nREAL_GREP='${realGrep}'\n${grepShim}\n`);
      chmodSync(join(bin, 'grep'), 0o755);
      path = `${bin}:${path}`;
    }
    const r = spawnSync('bash', ['-c', script], {
      env: {
        PATH: path,
        RUNNER_TEMP: dir,
        AI_REVIEW_API_KEY: '',
        AI_REVIEW_AUTH_MODE: 'home-dir',
        AI_REVIEW_HOME_DIR: '',
        ...env,
      },
      encoding: 'utf8',
    });
    return { status: r.status, out: r.stdout + r.stderr };
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}

test('検出なし（grep 1）: 公開を続ける', () => {
  const r = scan();
  assert.equal(r.status, 0, r.out);
  assert.match(r.out, /資格情報パターン: 検出なし/);
});

test('検出あり（grep 0）: 既知パターンで公開を中止し、値は出さない', () => {
  const token = fakeToken();
  const r = scan({ content: `{"summary":"${token}"}\n` });
  assert.equal(r.status, 1, r.out);
  assert.match(r.out, /資格情報らしきパターンを検出/);
  assert.ok(!r.out.includes(token), '検出した値をログに出さない');
});

test('検出あり（grep 0）: api-key 認証のキーの実値で公開を中止し、値は出さない', () => {
  const key = fakeKey();
  const r = scan({ content: `{"summary":"${key}"}\n`, env: { AI_REVIEW_AUTH_MODE: 'api-key', AI_REVIEW_API_KEY: key } });
  assert.equal(r.status, 1, r.out);
  assert.match(r.out, /API キーの実値を検出/);
  assert.ok(!r.out.includes(key), '検出した値をログに出さない');
});

test('キーの実値が出力に無ければ公開を続ける', () => {
  const r = scan({ env: { AI_REVIEW_AUTH_MODE: 'api-key', AI_REVIEW_API_KEY: fakeKey() } });
  assert.equal(r.status, 0, r.out);
  assert.match(r.out, /資格情報パターン: 検出なし/);
});

test('壊れたパターン（grep 2）: 検出なしに倒さず照合の失敗で中止する', () => {
  // 本文の既知パターンの照合に、閉じない括弧を足して正規表現の構文エラーにする
  const broken = scanScript.replace("grep -qE 'eyJ", "grep -qE '(eyJ");
  assert.notEqual(broken, scanScript, '既知パターンの grep が本文に見つからない');
  const r = scan({ script: broken });
  assert.equal(r.status, 1, r.out);
  assert.match(r.out, /資格情報パターンの照合に失敗しました（grep の終了コード 2）/);
  assert.doesNotMatch(r.out, /検出なし/);
});

test('読み取りの失敗（grep 2）: 出力ファイルが無ければ照合の失敗で中止する', () => {
  const r = scan({ content: null });
  assert.equal(r.status, 1, r.out);
  assert.match(r.out, /資格情報パターンの照合に失敗しました（grep の終了コード 2）/);
  assert.doesNotMatch(r.out, /検出なし/);
});

test('キーの実値の照合の失敗（grep 2）: 検出なしに倒さず中止する', () => {
  // 既知パターンの照合（-qE）は本物の grep に任せ、キーの照合（-qF）だけを終了コード 2 にする
  const shim = 'if [ "$1" = -qF ]; then exit 2; fi\nexec "${REAL_GREP}" "$@"';
  const r = scan({ env: { AI_REVIEW_AUTH_MODE: 'api-key', AI_REVIEW_API_KEY: fakeKey() }, grepShim: shim });
  assert.equal(r.status, 1, r.out);
  assert.match(r.out, /API キーの実値の照合に失敗しました（grep の終了コード 2）/);
  assert.doesNotMatch(r.out, /検出なし/);
});

test('終了コード 2 を超える値（grep 3 以上）も照合の失敗で中止する', () => {
  const r = scan({ grepShim: 'exit 3' });
  assert.equal(r.status, 1, r.out);
  assert.match(r.out, /資格情報パターンの照合に失敗しました（grep の終了コード 3）/);
});
