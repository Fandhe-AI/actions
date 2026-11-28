// ai-review の PR レビュー履歴の取得スクリプト（読み取り専用）。
//
// PR の全レビュースレッド（resolve 済み・本 reviewer を含む AI 自身の旧指摘・人や他の
// エージェントのスレッドを含む）を GraphQL で取得し、レビューへ渡す履歴 JSON に整形する。
// 巡ごとに自分の旧指摘を自動 resolve する仕組みの下で、レビューが前の巡の判断を知らずに
// 同じ論点を出し直す（前回の修正で足したコードへ次の指摘を出す）ループを防ぐための入力になる。
//
// - workflow（review ジョブの履歴収集ステップ）と手元の CLI で同じスクリプトを使う
// - 書き込みはしない（GraphQL の query のみ）。出力先は標準出力または --out のファイル
// - 履歴の本文は PR 参加者が書ける untrusted データである。本スクリプトは本文を加工せず
//   （マーカー除去と切り詰めのみ）、レビュー側が非信頼データとして扱う
// - 件数・文字数に上限を設ける。スレッドは新しい側から取得し、上限を超えたら古いものから
//   落とす（取得できなかった・落としたスレッドがあれば truncated: true）。文字数の上限は、
//   実際に出力する形（整形後の JSON 全体。files[] を含む）で数える。箇所ごとの巡の数は
//   取得できたスレッド全件（切り詰め前）で数える
// - total_threads は API が返すスレッドの実数、fetched_threads は取得できた数、
//   included_threads は出力した数
// - スレッドの状態（is_resolved / resolved_by）も本文と同じく PR 参加者が作れる untrusted
//   データである（PR 作者は自分でスレッドを作って resolve できる）。resolve 済みは決着を
//   意味しない（本 reviewer は自分の旧指摘を毎巡 resolve する）。レビュー側は、状態を
//   指摘を出さない根拠にしない
// - 整形は純関数（buildHistory ほか）に分けてあり、単体テストは
//   collect-review-history.test.mjs（node --test）
//
// 使い方:
//   node collect-review-history.mjs --repo <owner/repo> --pr <N> [--out <file>] [--fail-open]
// トークンは GH_TOKEN / GITHUB_TOKEN、無ければ `gh auth token`。
// GraphQL の URL は GITHUB_GRAPHQL_URL（GitHub Actions が設定する。GHES 向け）で上書きできる。
// 終了コード: 0 = 取得して出力した（--fail-open の取得失敗時は履歴なしの JSON を出力）
//             1 = 取得に失敗した（--fail-open なし）
//             2 = 使い方の誤り

import { execFileSync } from 'node:child_process';
import { realpathSync, writeFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';

export const LIMITS = {
  maxThreads: 100,
  maxTotalChars: 60000, // 整形後の JSON 全体（files[] を含む）の文字数
  maxFiles: 100,
  firstCommentChars: 1500,
  replyChars: 500,
  maxReplies: 3,
  maxPages: 10, // 100 スレッド × 10 ページ（新しい側から取得）
};

// 本文末尾のマーカーだけで AI 指摘と判定する（本文中の任意位置の一致は信用しない。
// ai-review.yml の Collect unresolved review threads / post_feedback と同じ判定）
const AI_MARKER = /<!-- (?:ai-review-finding reviewer=([a-z0-9-]+)|codex-review-finding) -->\s*$/;
const AI_LOGINS = new Set(['github-actions', 'github-actions[bot]']);

export const aiMarker = comment => {
  if (!comment || !AI_LOGINS.has(comment.author?.login) || typeof comment.body !== 'string') return null;
  const m = AI_MARKER.exec(comment.body);
  if (!m) return null;
  return { reviewer: m[1] ?? 'codex' };
};

const clip = (text, max) => {
  const s = String(text ?? '').replace(AI_MARKER, '').trimEnd();
  return s.length > max ? `${s.slice(0, max)}…（${s.length - max} 文字省略）` : s;
};

// GraphQL の reviewThreads ノード 1 件 → 履歴のスレッド 1 件。
// 先頭コメントは firstComment（comments(first: 1)）、返信は lastComments（comments(last: 3)）
// から取る（コメントが多いスレッドでも最新の返信を落とさない）。総数は comments.totalCount
export const shapeThread = (node, limits = LIMITS) => {
  const first = node.firstComment?.nodes?.[0];
  const marker = aiMarker(first);
  const total = Math.max(node.comments?.totalCount ?? (first ? 1 : 0), first ? 1 : 0);
  const replyCount = total - 1;
  // lastComments の末尾 replyCount 件（最大 maxReplies 件）が返信。先頭コメントは含めない
  const last = node.lastComments?.nodes ?? [];
  const shown = replyCount > 0 ? last.slice(-Math.min(replyCount, limits.maxReplies, last.length)) : [];
  return {
    id: node.id,
    path: node.path ?? null,
    line: node.line ?? node.originalLine ?? null,
    is_resolved: node.isResolved === true,
    resolved_by: node.resolvedBy?.login ?? null,
    is_outdated: node.isOutdated === true,
    author: first?.author?.login ?? null,
    is_ai_finding: marker !== null,
    ai_reviewer: marker ? marker.reviewer : null,
    original_commit: first?.originalCommit?.oid ?? null,
    comment: clip(first?.body, limits.firstCommentChars),
    reply_count: replyCount,
    replies: shown.map(c => ({
      author: c.author?.login ?? null,
      is_ai_finding: aiMarker(c) !== null,
      comment: clip(c.body, limits.replyChars),
    })),
  };
};

// 箇所（path）ごとの集計。review_rounds は、その path に指摘が出たコミット（巡）の
// 種類数（originalCommit の重複を除いた数）
export const summarizeFiles = threads => {
  const byPath = new Map();
  for (const t of threads) {
    if (t.path === null) continue;
    let e = byPath.get(t.path);
    if (!e) {
      e = { path: t.path, commits: new Set(), threads: 0, resolved: 0, ai_findings: 0 };
      byPath.set(t.path, e);
    }
    e.threads += 1;
    if (t.is_resolved) e.resolved += 1;
    if (t.is_ai_finding) e.ai_findings += 1;
    if (t.original_commit) e.commits.add(t.original_commit);
  }
  return [...byPath.values()]
    .map(e => ({
      path: e.path,
      review_rounds: e.commits.size,
      threads: e.threads,
      resolved: e.resolved,
      ai_findings: e.ai_findings,
    }))
    .sort((a, b) => b.review_rounds - a.review_rounds || b.threads - a.threads || a.path.localeCompare(b.path));
};

const outSize = h => JSON.stringify(h, null, 2).length;

// 履歴 JSON 全体（実際に出力する整形後の形。files[] を含む）が件数と文字数の上限に収まるまで、
// 古いスレッドから落とす。最新の 1 件は必ず残す
const fitThreads = (head, threads, limits) => {
  let kept = threads.slice(-limits.maxThreads);
  while (kept.length > 1 && outSize({ ...head, threads: kept }) > limits.maxTotalChars) kept = kept.slice(1);
  return kept;
};

export const buildHistory = (nodes, { repo = null, pr = null, limits = LIMITS, totalCount = null, complete = true } = {}) => {
  const all = nodes.map(n => shapeThread(n, limits));
  const total = Math.max(totalCount ?? all.length, all.length);
  const allFiles = summarizeFiles(all);
  const files = allFiles.slice(0, limits.maxFiles);
  const head = {
    version: 1,
    repo,
    pr,
    total_threads: total,
    fetched_threads: all.length,
    included_threads: 0,
    truncated: false,
    files,
    files_truncated: files.length < allFiles.length,
  };
  const threads = fitThreads(head, all, limits);
  return {
    ...head,
    included_threads: threads.length,
    truncated: !complete || threads.length < total || files.length < allFiles.length,
    threads,
  };
};

export const emptyHistory = ({ repo = null, pr = null } = {}) => ({
  version: 1,
  repo,
  pr,
  total_threads: 0,
  fetched_threads: 0,
  included_threads: 0,
  truncated: false,
  files: [],
  files_truncated: false,
  threads: [],
});

// 新しい側から 100 件ずつ取る（last / before）。各スレッドは先頭コメント 1 件と最新 3 件を別々に取る
const QUERY = `query($owner: String!, $repo: String!, $number: Int!, $cursor: String) {
  repository(owner: $owner, name: $repo) {
    pullRequest(number: $number) {
      reviewThreads(last: 100, before: $cursor) {
        totalCount
        pageInfo { hasPreviousPage startCursor }
        nodes {
          id isResolved isOutdated path line originalLine
          resolvedBy { login }
          comments { totalCount }
          firstComment: comments(first: 1) {
            nodes { author { login } body originalCommit { oid } }
          }
          lastComments: comments(last: ${LIMITS.maxReplies}) {
            nodes { author { login } body }
          }
        }
      }
    }
  }
}`;

// 新しいスレッドから最大 maxPages ページ取得し、時系列順（古い → 新しい）に並べて返す。
// 上限で打ち切ったときは complete: false（取得できていない古いスレッドがある）
export const fetchThreadNodes = async ({ owner, repo, number, token, url, fetchImpl = fetch, maxPages = LIMITS.maxPages }) => {
  const pages = [];
  let cursor = null;
  let totalCount = null;
  let complete = false;
  for (let page = 0; page < maxPages; page += 1) {
    const res = await fetchImpl(url, {
      method: 'POST',
      headers: { authorization: `bearer ${token}`, 'content-type': 'application/json', 'user-agent': 'ai-review-collect-review-history' },
      body: JSON.stringify({ query: QUERY, variables: { owner, repo, number, cursor } }),
    });
    if (!res.ok) throw new Error(`GraphQL が HTTP ${res.status} を返した`);
    const json = await res.json();
    if (json.errors?.length) throw new Error(`GraphQL エラー: ${json.errors.map(e => e.message).join('; ')}`);
    const conn = json.data?.repository?.pullRequest?.reviewThreads;
    if (!conn) throw new Error('PR が見つからない（レスポンスの形が想定と違う）');
    totalCount = conn.totalCount ?? totalCount;
    pages.unshift(conn.nodes);
    if (!conn.pageInfo.hasPreviousPage) {
      complete = true;
      break;
    }
    cursor = conn.pageInfo.startCursor;
  }
  return { nodes: pages.flat(), totalCount, complete };
};

export const parseArgs = argv => {
  const o = { failOpen: false };
  for (let i = 0; i < argv.length; i += 1) {
    const a = argv[i];
    if (a === '--fail-open') o.failOpen = true;
    else if (a === '--repo' || a === '--pr' || a === '--out') {
      const v = argv[i + 1];
      if (v === undefined || v.startsWith('--')) throw new Error(`${a} に値がない`);
      o[a.slice(2)] = v;
      i += 1;
    } else throw new Error(`未知の引数: ${a}`);
  }
  const m = /^([A-Za-z0-9_.-]+)\/([A-Za-z0-9_.-]+)$/.exec(o.repo ?? '');
  if (!m) throw new Error('--repo は <owner/repo> 形式で指定する');
  if (!/^[1-9][0-9]{0,8}$/.test(o.pr ?? '')) throw new Error('--pr は正の整数で指定する');
  return { owner: m[1], repo: m[2], number: Number(o.pr), out: o.out ?? null, failOpen: o.failOpen };
};

const resolveToken = () => {
  const env = process.env.GH_TOKEN || process.env.GITHUB_TOKEN;
  if (env) return env;
  return execFileSync('gh', ['auth', 'token'], { encoding: 'utf8', stdio: ['ignore', 'pipe', 'ignore'] }).trim();
};

const main = async () => {
  let args;
  try {
    args = parseArgs(process.argv.slice(2));
  } catch (e) {
    console.error(`${e.message}\nusage: node collect-review-history.mjs --repo <owner/repo> --pr <N> [--out <file>] [--fail-open]`);
    process.exit(2);
  }
  const meta = { repo: `${args.owner}/${args.repo}`, pr: args.number };
  let history;
  try {
    const url = process.env.GITHUB_GRAPHQL_URL || 'https://api.github.com/graphql';
    const fetched = await fetchThreadNodes({ ...args, token: resolveToken(), url });
    history = buildHistory(fetched.nodes, { ...meta, totalCount: fetched.totalCount, complete: fetched.complete });
  } catch (e) {
    if (!args.failOpen) {
      console.error(`レビュー履歴の取得に失敗した: ${e.message}`);
      process.exit(1);
    }
    // workflow command として解釈されないよう改行を落とし、メッセージ本体だけを出す
    console.error(`::warning::レビュー履歴の取得に失敗したため、履歴なしでレビューを続行します: ${String(e.message).replace(/[\r\n]+/g, ' ')}`);
    history = emptyHistory(meta);
  }
  const text = JSON.stringify(history, null, 2);
  if (args.out) writeFileSync(args.out, text);
  else console.log(text);
  console.error(`レビュー履歴: ${history.included_threads}/${history.total_threads} スレッド${history.truncated ? '（上限で切り詰め・取得漏れあり）' : ''}`);
};

// 直接実行の判定。symlink 経由の起動でも一致するよう、両方を realpath にそろえて比べる
const isDirectRun = () => {
  try {
    return realpathSync(process.argv[1]) === realpathSync(fileURLToPath(import.meta.url));
  } catch {
    return false;
  }
};

// API provider 向けの予算判定。履歴は差分と合わせて maxDiffBytes に収める（api-review.mjs が使う）。
// 履歴だけを落として続行する（差分を削らない）。maxDiffBytes が無効（0 以下）なら制限しない
export const historyWithinBudget = (historyText, diffBytes, maxDiffBytes) => {
  if (historyText === null) return null;
  if (!Number.isFinite(maxDiffBytes) || maxDiffBytes <= 0) return historyText;
  return diffBytes + Buffer.byteLength(historyText) <= maxDiffBytes ? historyText : null;
};

if (isDirectRun()) await main();
