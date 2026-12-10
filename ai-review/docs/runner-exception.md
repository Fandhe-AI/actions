# runner 例外の適用ガイド（ai-review）

ホステッドランナー既定（public）のリポジトリが `ai-review` を導入するときの
**適用条件・手順・範囲**をまとめる。

例外そのものの定義と根拠は
[`../../docs/runner-policy.md` の「3. 例外: ai-review」](../../docs/runner-policy.md#3-例外-ai-review)
にある。本ドキュメントは根拠を再掲せず、**適用の実務**だけを扱う。

要約: public リポジトリでも、**ai-review の agentic reviewer（`codex` / `claude` /
`gemini`）の review ジョブ、および local LLM（`openai-compatible` を LAN 内 runner から LAN 内の
接続先〔multi の local-llm はゲートウェイ〕へ向ける構成）の review ジョブに限り**、self-hosted な sudo なし専用 runner を使ってよい。API
provider（`grok` / クラウドの OpenAI 互換 endpoint）は GitHub ホステッドで成立するため
例外は不要。それ以外のジョブ・それ以外の workflow は、可視性どおり GitHub ホステッドを使う
（ai-review の `preflight` / `post_feedback` / `ai-review-gate` と、条件を満たす軽量のジョブは、本 org の `gha-light-public`（public 専用・資格情報を持たない軽量のセルフホストランナー）を条件どおりに明示する場合を除く。`docs/runner-policy.md` §3）。

## 1. 適用条件（誰が担保するか）

例外が安全に成立する条件は 3 者に分かれる。消費側リポジトリが自力で満たせるのは 3 番目だけで、
1・2 が未達なら例外を適用してはいけない。

### 1-1. workflow が強制する（呼び出し側の作業は不要）

`.github/workflows/ai-review.yml` が fail-closed で検証するため、消費側で書く必要はない。

| 条件 | 強制方法 |
|---|---|
| fork からの PR では review ジョブを実行しない | `github.event.pull_request.head.repo.full_name == github.repository` を `preflight` の `if` で判定（以降のジョブも連鎖的に起動しない） |
| write 未満の主体（許可 bot を除く）が起こしたイベントでは実行しない | `preflight` の先頭で `github.actor` の権限を権限 API で判定し、write 以上でも許可 bot（既定 `dependabot[bot]`）でもなければ失敗（`collaborators-only`、既定有効。判定不能時も失敗） |
| runner が未準備の間は実行しない | 資格情報（home-dir 用の Actions variable / secret `API_KEY`）が空なら job を skip（設定が唯一の有効化操作）。例外として `fixed-home-dir: true`（`ai-review-multi.yml` からの呼び出し用）では、変数が無くても workflow に固定したランナー内の決まったパス（codex: `/opt/codex` / gemini: `/opt/gemini` / antigravity: `/opt/antigravity` / openai-compatible: `/opt/llm/llm.json`〔設定ファイル方式。読み取り専用の mount・group / other の権限なしを確かめる〕）を使い、パスがランナーに無ければ skip せず失敗する。そのため multi に provider を足す前に、その provider のランナーを用意する |
| ジョブユーザーが passwordless sudo を持たない（agentic のみ） | `sudo -n true` が通ったら `::error::` で即座に失敗 |
| PR の内容がレビュー基準を書き換えない | prompt / schema / `AGENTS.md` 等を PR の checkout ではなく **base コミット**から読む |
| local LLM もツールを一切持たない | `openai-compatible` provider はファイル読み取り・コマンド実行の経路自体が無く、PR コードを実行しない |

### 1-2. runner / org 管理者が担保する

workflow からは検証できないため、runner 構築・org 設定の側で満たす。手順は
[`self-hosted-runner.md`](self-hosted-runner.md) を参照。

- runner group の共有範囲を**信頼できるリポジトリに限定**する（public リポジトリを追加する
  場合も、そのリポジトリの write 権限保有者を信頼できることが前提）
- ジョブ実行ユーザーを非 root・sudo 非導入（または sudoers 非登録）にする
- home-dir（`CODEX_HOME` / `CLAUDE_CONFIG_DIR` / `GEMINI_CLI_HOME`）の権限を絞る
  （ディレクトリ `700`、認証ファイル `600`）。パスワード同等として扱う。local LLM の設定ファイル
  （`llm.json`）も同じ扱いで、読み取り専用で mount する
- 専用の用途ラベルで登録し、レビュー以外のジョブと混ぜない
- `docker.sock` をマウントしない

### 1-3. 呼び出し側リポジトリが担保する

- `post-feedback-runner` を明示的に渡すか、既定値（public では `ubuntu-latest`）のまま
  使う（public リポジトリの既定値が最初から `ubuntu-latest` になるため、
  **明示指定は不要**）。本 org では、`post-feedback-runner`（と multi の `gate-runner`）に
  `gha-light-public`（public リポジトリ専用のグループの、資格情報を持たない軽量のセルフホストランナー）を
  渡してもよい（条件: リポジトリの PR の作成が `collaborators_only`・リポジトリがグループの許可リストに入っていること。`docs/runner-policy.md` §3）
- 資格情報（home-dir 用の Actions variable、または secret `API_KEY`）を設定する（`ai-review-multi.yml` を
  呼ぶ構成では不要。資格情報はランナー内の決まったパスから読む）
- `uses:` は `@latest` で参照する（`latest` は main へ自動追従する）

## 2. public リポジトリ向け wrapper

ai-review の `preflight` / `post_feedback`（と multi の `ai-review-gate`）の既定 runner は、private なら `gha-light`（資格情報を持たない軽量のセルフホストランナーのラベル）・
public なら `ubuntu-latest` に自動で切り替わる（`github.event.repository.private` を見て
分岐する）。したがって **public リポジトリでも
`post-feedback-runner` の明示指定は不要**。`runner`（review ジョブ）だけが provider 名と
同名ラベルの既定になる。

```yaml
name: AI PR review

on:
  pull_request:
    types: [opened, synchronize, reopened]
    branches: [main]

concurrency:
  group: ai-review-${{ github.ref }}
  cancel-in-progress: true

permissions:
  contents: read

jobs:
  codex:
    uses: Fandhe-AI/actions/.github/workflows/ai-review.yml@latest
    permissions:
      contents: read
      pull-requests: write
    with:
      provider: codex
      # runner は既定 `codex`（例外の対象）のままでよい。post-feedback-runner は
      # public リポジトリでは既定で ubuntu-latest になるため明示不要
```

複数モデルでの同時レビュー（`ai-review-multi.yml` を 1 つ呼ぶ構成）も同じで、利用側の wrapper は
`uses: Fandhe-AI/actions/.github/workflows/ai-review-multi.yml@latest` と
`permissions`（`contents: read`・`pull-requests: write`）だけを書けばよい（テンプレート
`ai-review/templates/ai-review.multi.yml`）。中の各 provider の `review` は provider 名のラベルの
self-hosted、`preflight` / `post_feedback` と集約の判定 `ai-review-gate` は public なら `ubuntu-latest` に
なる。

ジョブごとの runner の対応:

| ジョブ | runner | 理由 |
|---|---|---|
| `review`（`runner`） | self-hosted な sudo なし専用ラベル（既定は provider 名） | **例外の対象**。agentic の home-dir 認証・local LLM の LAN 到達性はホステッドでは成立しない |
| `preflight` / `post_feedback`（`post-feedback-runner`） | 既定で可視性どおり自動切替（public は `ubuntu-latest`。本 org では `gha-light-public` を明示してよい） | 資格情報に触れないため上記の例外の対象外。既定値のままで方針に合致する（`gha-light-public` の明示は別の限定的な許可。`docs/runner-policy.md` §3） |
| `ai-review-gate`（multi の集約の判定。`gate-runner`） | 同上 | 同上 |

## 3. 例外が及ばない範囲

この例外は **ai-review の agentic reviewer・local LLM の review ジョブのみ**に閉じる。
以下は例外の根拠にならない。

- API provider（`grok`、クラウドの `openai-compatible` endpoint）の review ジョブを
  self-hosted にすること（GitHub ホステッドで成立するため例外不要）
- `pages-deploy` をはじめ、本リポジトリの他の reusable workflow を public リポジトリで
  self-hosted にすること
- ai-review の `preflight` / `post_feedback` ジョブ、multi の `ai-review-gate` を self-hosted にすること
  （本 org の `gha-light-public`（public 専用・資格情報を持たない軽量のセルフホストランナー）を条件どおりに明示する場合を除く。`docs/runner-policy.md` §3）
- 「ai-review が self-hosted なのだから他の CI も揃えたい」という同一化
- 例外を根拠に、専用プールへレビュー以外のジョブを流すこと
  （軽量のジョブの `gha-light-public` は、この例外ではなく `docs/runner-policy.md` §3 の別の許可。専用プールとは別のランナー）

fork からの PR は review ジョブが skip される。public リポジトリでは fork PR が主要な
経路になりうるため、gate（P0/P1 でのジョブ失敗）を required status check にする場合は
skip の扱いを branch protection 側で設計すること。

## 4. 消費側の規約から参照する

消費側リポジトリの CI 規約には、方針を書き写さず**参照だけ**を置く。書き写すと本リポジトリ
側の更新から取り残される。

```markdown
## runner 方針

- 本リポジトリは public のため、GitHub ホステッド（`ubuntu-latest`）を既定とする。
- 唯一の例外は `ai-review` の agentic reviewer・local LLM の review ジョブ（self-hosted な
  sudo なし専用 runner）。適用条件・wrapper の書き方・例外が及ばない範囲は
  [Fandhe-AI/actions `ai-review/docs/runner-exception.md`](https://github.com/Fandhe-AI/actions/blob/main/ai-review/docs/runner-exception.md)
  に従う（組織方針の原典は同リポジトリ `docs/runner-policy.md`）。
- 上記以外のジョブで `runs-on: self-hosted` を書かない。必要が生じたら
  `docs/runner-policy.md` の更新から始める。
```

## 関連

- [`../../docs/runner-policy.md`](../../docs/runner-policy.md) — 組織 runner 方針（原典）
- [`../README.md`](../README.md) — 導入手順・provider 一覧・Inputs
- [`self-hosted-runner.md`](self-hosted-runner.md) — runner 構築手順
- [`../../pages-deploy/README.md`](../../pages-deploy/README.md) — 同じく `runner-label` の既定が `gha-pool`（セルフホスト）
