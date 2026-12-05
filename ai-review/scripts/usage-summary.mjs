// ai-review reusable workflow のトークン使用量の 1 行要約。
//
// agentic provider の CLI の結果（codex は --json のイベント列、claude・gemini・antigravity は
// 結果の JSON）から、トークンの内訳とターン数・ツールの呼び出し数を数字だけで 1 行に出す。
// プロンプト・応答の本文・会話の ID・モデル名などの文字列は出さない（数値だけを採り、
// キーも固定の名前か英数字と _ だけのものに限る）。出力の削減の効果を測るための記録で、
// 取れない値は出さない。読めないときも終了コードは 0（レビューの成否に影響させない）。
//
// codex のイベント列からは、一時エラーの判定（ワークフローの transient_pattern）に使えるよう、
// error・turn.failed のメッセージの先頭も 1 行ずつ出す（--json では進捗が stdout のイベントに
// なり、ログへ出なくなるため。公開時は呼び出し側が資格情報のパターンをマスクする）。
//
// 本スクリプトは PR が改変できない信頼済み参照（呼び出された workflow と同一 SHA の
// Fandhe-AI/actions checkout）から実行される。
//
// 使い方: node usage-summary.mjs <provider> <path>
//   codex: <path> は `codex exec --json` の stdout（JSONL）
//   claude / gemini / antigravity: <path> は CLI の結果の JSON

import { readFileSync, realpathSync } from 'node:fs';
import { pathToFileURL } from 'node:url';

export const PREFIX = 'AI レビューのトークン:';

const isCount = v => Number.isSafeInteger(v) && v >= 0;
const KEY_RE = /^[A-Za-z][A-Za-z0-9_]{0,40}$/;

// 数値の組を `key=value` の並びにする（値が数でない・キーが不正なものは落とす）
export const formatLine = (provider, pairs) => {
  const parts = [];
  for (const [k, v] of pairs) {
    if (KEY_RE.test(k) && isCount(v)) parts.push(`${k}=${v}`);
  }
  const p = KEY_RE.test(provider) ? provider : 'unknown';
  return parts.length > 0 ? `${PREFIX} provider=${p} ${parts.join(' ')}` : `${PREFIX} provider=${p} 取得できず`;
};

const sum = (acc, key, v) => {
  if (isCount(v)) acc.set(key, (acc.get(key) ?? 0) + v);
};

const TOOL_ITEMS = new Set(['command_execution', 'mcp_tool_call', 'web_search', 'file_change']);

// codex exec --json のイベント列。usage は turn.completed ごとに足し合わせる
export const fromCodexEvents = text => {
  const acc = new Map();
  const errors = [];
  let turns = 0;
  let tools = 0;
  for (const line of String(text).split('\n')) {
    if (line.trim() === '') continue;
    let ev;
    try {
      ev = JSON.parse(line);
    } catch {
      continue;
    }
    if (!ev || typeof ev !== 'object') continue;
    if (ev.type === 'turn.completed') {
      turns += 1;
      const u = ev.usage ?? {};
      sum(acc, 'input', u.input_tokens);
      sum(acc, 'cached_input', u.cached_input_tokens);
      sum(acc, 'output', u.output_tokens);
      sum(acc, 'reasoning', u.reasoning_output_tokens);
    } else if (ev.type === 'item.completed' && TOOL_ITEMS.has(ev.item?.type)) {
      tools += 1;
    } else if (ev.type === 'error') {
      errors.push(String(ev.message ?? ''));
    } else if (ev.type === 'turn.failed') {
      errors.push(String(ev.error?.message ?? ''));
    }
  }
  const pairs = [...acc];
  if (turns > 0) pairs.push(['turns', turns]);
  pairs.push(['tool_calls', tools]);
  return { pairs, errors };
};

const parseWrapper = text => {
  try {
    return JSON.parse(text);
  } catch {
    // 出力の前にログ行が混ざる場合に備え、最後の行から JSON を探す
    const lines = String(text).trim().split('\n');
    try {
      return JSON.parse(lines[lines.length - 1]);
    } catch {
      return null;
    }
  }
};

// claude -p --output-format json。推論のトークンは output_tokens に含まれる（別に出ない）
export const fromClaude = w => {
  const u = w?.usage ?? {};
  return [
    ['input', u.input_tokens],
    ['cache_creation_input', u.cache_creation_input_tokens],
    ['cached_input', u.cache_read_input_tokens],
    ['output', u.output_tokens],
    ['turns', w?.num_turns],
  ];
};

// gemini -o json。stats.models.<model>.tokens をモデルをまたいで足し合わせる
export const fromGemini = w => {
  const acc = new Map();
  const models = w?.stats?.models;
  if (models && typeof models === 'object') {
    for (const m of Object.values(models)) {
      const t = m?.tokens ?? {};
      sum(acc, 'input', t.prompt);
      sum(acc, 'cached_input', t.cached);
      sum(acc, 'output', t.candidates);
      sum(acc, 'reasoning', t.thoughts);
      sum(acc, 'tool', t.tool);
      sum(acc, 'requests', m?.api?.totalRequests);
    }
  }
  const pairs = [...acc];
  pairs.push(['tool_calls', w?.stats?.tools?.totalCalls]);
  return pairs;
};

// agy -p --output-format json。usage のキーの名前は公開資料に無いため、数値の項目をそのまま出す
// （1 段の入れ子まで。キーは英数字と _ だけ）
export const fromAntigravity = w => {
  const pairs = [];
  const u = w?.usage;
  if (u && typeof u === 'object' && !Array.isArray(u)) {
    for (const [k, v] of Object.entries(u)) {
      if (isCount(v)) {
        pairs.push([k, v]);
      } else if (v && typeof v === 'object' && !Array.isArray(v)) {
        for (const [k2, v2] of Object.entries(v)) {
          if (isCount(v2)) pairs.push([`${k}_${k2}`, v2]);
        }
      }
    }
  }
  pairs.push(['turns', w?.num_turns]);
  return pairs.slice(0, 24);
};

// エラーのメッセージに入りうる識別子（組織・要求・利用者などの ID）とメールアドレスを伏せる。
// HTTP のステータス・エラーの種類の文言は残す（一時エラーの判定に使う）
export const maskMessage = m =>
  String(m)
    .replace(/\s+/g, ' ')
    .replace(/(?:org|req|user|proj|sess|resp|thread)[-_][A-Za-z0-9]{8,}/g, '[REDACTED_ID]')
    .replace(/[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}/g, '[REDACTED_EMAIL]')
    .slice(0, 500);

export const summarize = (provider, text) => {
  if (provider === 'codex') {
    const { pairs, errors } = fromCodexEvents(text);
    return [...errors.map(e => `codex error: ${maskMessage(e)}`), formatLine(provider, pairs)];
  }
  const w = parseWrapper(text);
  if (!w || typeof w !== 'object') return [formatLine(provider, [])];
  switch (provider) {
    case 'claude':
      return [formatLine(provider, fromClaude(w))];
    case 'gemini':
      return [formatLine(provider, fromGemini(w))];
    case 'antigravity':
      return [formatLine(provider, fromAntigravity(w))];
    default:
      return [formatLine(provider, [])];
  }
};

// 直接実行されたときだけ動かす（テストからの import では動かさない）。node は実行するファイルの
// symlink を解決するので、比べる側も解決する
const isMain = () => {
  try {
    return Boolean(process.argv[1]) && import.meta.url === pathToFileURL(realpathSync(process.argv[1])).href;
  } catch {
    return false;
  }
};

if (isMain()) {
  const [provider, path] = process.argv.slice(2);
  let text = '';
  try {
    text = readFileSync(path, 'utf8');
  } catch {
    // 出力ファイルが無い（起動前の失敗など）
  }
  try {
    for (const l of summarize(provider ?? '', text)) console.log(l);
  } catch {
    console.log(formatLine(provider ?? '', []));
  }
}
