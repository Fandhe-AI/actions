# submodule-update

git submodule を最新に追従させ、変更があれば PR を自動作成する Composite Action。

`schedule:` (cron) と組み合わせて毎日実行することで、submodule の更新を検知して自動的に PR を起票します。

## 前提条件

- 呼び出しワークフローで `actions/checkout@v4` を `submodules: recursive` 付きで実行済みであること
- push と PR 作成に必要なトークンを用意
  - 同一リポジトリかつ submodule が public で、**生成 PR の CI 発火・auto-merge が不要**な場合: `GITHUB_TOKEN` (ワークフロー側で `contents: write` / `pull-requests: write` permission を付与)
  - private submodule を含む、または組織外リポジトリにアクセスする場合: fine-grained PAT (contents: write / pull-requests: write)
  - **生成 PR で後続 CI を走らせたい / 必須チェック付きで auto-merge したい場合**: `GITHUB_TOKEN` ではなく fine-grained PAT もしくは GitHub App トークン（`GITHUB_TOKEN` 起因の PR は後続 workflow をトリガーしない GitHub 仕様のため。後述の[注意事項](#注意事項)参照）

## セットアップ

### 1. Secrets を登録

リポジトリの Settings → Secrets and variables → Actions に以下を追加（PAT 利用時のみ）:

| Secret 名 | 値 |
|---|---|
| `SUBMODULE_PAT` | fine-grained PAT（private submodule 利用時） |

### 2. ワークフローファイルを作成

#### 例1: 毎日 09:47 JST に submodule を更新

```yaml
name: Update submodules

on:
  schedule:
    # 時刻は repo ごとにずらす（0 分ちょうどの混雑帯と、複数 repo の一斉起動を避ける）。
    # skills-update と併用するときは分も分ける
    - cron: '47 0 * * *'   # 00:47 UTC = 09:47 JST
  workflow_dispatch:

jobs:
  update:
    runs-on: ubuntu-latest
    permissions:
      contents: write
      pull-requests: write
    steps:
      - uses: actions/checkout@<SHA> # v6
        with:
          submodules: recursive
          token: ${{ secrets.SUBMODULE_PAT }}
      - uses: Fandhe-AI/actions/submodule-update@latest
        with:
          token: ${{ secrets.SUBMODULE_PAT }}
```

#### 例2: submodule の追従ブランチを `develop` に指定

```yaml
- uses: Fandhe-AI/actions/submodule-update@latest
  with:
    token: ${{ secrets.SUBMODULE_PAT }}
    submodule-branch: develop
    branch-prefix: chore/submodule-develop
    pr-labels: 'dependencies,automated'
```

#### 例3: 特定 submodule のみを更新

```yaml
- uses: Fandhe-AI/actions/submodule-update@latest
  with:
    token: ${{ secrets.SUBMODULE_PAT }}
    submodule-path: vendor/shared-lib
    base-branch: main
```

#### 例3b: `update = none` の submodule を更新（`force-checkout`）

`.gitmodules` に `update = none` が設定された submodule は、通常 `git submodule update` が
skip するため gitlink が進まず PR も作られない。`force-checkout: 'true'` で `--checkout` を付け、
`update` 設定を上書きして更新する。

```yaml
- uses: Fandhe-AI/actions/submodule-update@latest
  with:
    token: ${{ secrets.SUBMODULE_PAT }}
    submodule-path: docs/spec
    force-checkout: 'true'
```

#### 例4: 自動マージを有効化（`vars` で制御）

PR 作成後、条件を満たせば自動的にマージできます。ON/OFF と allowlist は repository
variables で制御し、ワークフロー側はそれを渡すだけで済みます。

> **重要**: `auto-merge` を使うなら `token` に `GITHUB_TOKEN` を渡さないでください。
> `GITHUB_TOKEN` で作成した PR は後続 workflow（CI）を発火しないため、必須チェック付き
> auto-merge がキューに残り続けるか、未検証のまま merge されます（[注意事項](#注意事項)参照）。
> fine-grained PAT または GitHub App トークンを使ってください。

```yaml
- name: Update submodules and open PR
  uses: Fandhe-AI/actions/submodule-update@latest
  with:
    token: ${{ secrets.SUBMODULE_PAT }}
    base-branch: main
    auto-merge: ${{ vars.SUBMODULE_AUTO_MERGE }}
    auto-merge-allowlist: ${{ vars.SUBMODULE_AUTO_MERGE_ALLOWLIST }}
    auto-merge-strategy: squash
```

#### 例5: GitHub App トークンで CI を発火させつつ auto-merge

`actions/create-github-app-token` で発行した App トークンを使うと、生成 PR が後続 CI を
発火するため、必須ステータスチェック付きの auto-merge を正しくキューできます。

```yaml
jobs:
  update:
    runs-on: ubuntu-latest
    permissions:
      contents: write
      pull-requests: write
    steps:
      - uses: actions/create-github-app-token@<SHA>
        id: app-token
        with:
          app-id: ${{ vars.AUTOMATION_APP_ID }}
          private-key: ${{ secrets.AUTOMATION_APP_PRIVATE_KEY }}
      - uses: actions/checkout@<SHA> # v6
        with:
          submodules: recursive
          token: ${{ steps.app-token.outputs.token }}
      - uses: Fandhe-AI/actions/submodule-update@latest
        with:
          token: ${{ steps.app-token.outputs.token }}
          auto-merge: ${{ vars.SUBMODULE_AUTO_MERGE }}
          auto-merge-allowlist: ${{ vars.SUBMODULE_AUTO_MERGE_ALLOWLIST }}
```

repository variables（Settings → Secrets and variables → Actions → Variables）:

| Variable 名 | 例 | 説明 |
|---|---|---|
| `SUBMODULE_AUTO_MERGE` | （未設定）/ `false` | **未設定なら自動マージ有効**。無効化したいときだけ `false` 等を設定 |
| `SUBMODULE_AUTO_MERGE_ALLOWLIST` | `docs/**` | 自動マージを許可する submodule path（未指定なら全許可） |

> **注意（空＝有効 / 既定＝無効 の非対称）**: `auto-merge` input は既存互換のため
> 既定値が `'false'`（＝input を一切渡さなければ自動マージしない）ですが、空文字を
> 渡した場合は「有効」に倒します。これは consumer が `${{ vars.SUBMODULE_AUTO_MERGE }}`
> を渡し、**variable 未設定（空文字）＝有効** としたいためです。
> 自動マージを使わないなら `auto-merge` input を渡さないでください。

## Inputs

| 名前 | 必須 | デフォルト | 説明 |
|---|---|---|---|
| `token` | Yes | - | push と PR 作成に使うトークン (contents: write, pull-requests: write)。**生成 PR で CI を発火 / auto-merge する場合は `GITHUB_TOKEN` 不可**、fine-grained PAT または GitHub App トークンを渡す |
| `base-branch` | No | `main` | PR の向き先ブランチ |
| `branch-prefix` | No | `chore/submodule-update` | 自動生成するブランチ名の prefix。最終ブランチ名は `{prefix}-{YYYYMMDD}` (UTC) |
| `submodule-path` | No | `` (全 submodule) | 更新対象の submodule パス |
| `submodule-branch` | No | `` (`.gitmodules` 準拠) | submodule で追従するブランチ名。指定時は対象 submodule の `.gitmodules` 設定を一時的に上書き |
| `force-checkout` | No | `false` | `.gitmodules` の `update`（none / rebase / merge）を上書きし checkout で更新する。`git submodule update` の 2 か所（init と update）に `--checkout` が付き、`submodule-path` 指定時は init も対象パスのみに限定される。`true` / `false` のみ（大文字小文字・前後空白は無視。`tr ue` のように値の途中に空白を含むものは不正）。空文字を含むそれ以外の値は `::error::` で失敗する |
| `commit-message` | No | `chore: submodule を最新に更新` | コミットメッセージ |
| `pr-title` | No | `chore: submodule を最新に更新` | PR タイトル |
| `pr-body` | No | 自動生成 | PR 本文。空時は変更サマリを自動挿入 |
| `pr-labels` | No | `` | PR に付与するラベル (カンマ区切り) |
| `git-user-name` | No | `github-actions[bot]` | コミット作成者名 |
| `git-user-email` | No | `41898282+github-actions[bot]@users.noreply.github.com` | コミット作成者メール |
| `auto-merge` | No | `false` | 自動マージの ON/OFF。`''`(空)/`true`/`yes`/`on`/`1`/`enabled` → 有効、`false`/`no`/`off`/`0`/`disabled` → 無効、解釈不能値は安全側で無効。**input 既定は `false` だが空文字は「有効」**（上記の非対称を参照） |
| `auto-merge-allowlist` | No | `` (全許可) | 自動マージを許可する submodule path。改行/カンマ区切り、各エントリは biome scanner 準拠 glob（下記） |
| `auto-merge-strategy` | No | `squash` | マージ戦略 (`squash`/`rebase`/`merge`) |
| `auto-merge-immediate-fallback` | No | `true` | `gh pr merge --auto` が `allow_auto_merge:false` で失敗した時に即時マージへフォールバックするか |

## Outputs

| 名前 | 説明 |
|---|---|
| `has-changes` | submodule に更新があったかどうか (`true`/`false`) |
| `branch-name` | 自動生成したブランチ名 |
| `pr-url` | 作成または更新した PR の URL |
| `merged` | auto-merge を実行（有効化 or 即時マージ）したかどうか (`true`/`false`) |
| `auto-merge-skipped-reason` | スキップ時の理由。`disabled` / `unparseable-switch` / `unknown-paths` / `not-allowlisted` のいずれか |

## allowlist の glob 仕様（biome scanner 準拠）

[biome scanner](https://biomejs.dev/reference/configuration/#interaction-with-the-scanner) のセマンティクスに準拠します。判定対象は **action が bump した submodule path**（PR の変更ファイルからの逆算ではなく、内部で保持した正確なパス）です。

- `*` … パスセパレータ `/` を**跨がない**任意文字列
- `**` … セパレータを**跨ぐ**任意文字列
- `?` … セパレータ以外の 1 文字
- 先頭 `!` … negation（除外）。後続パターンで再包含も可
- **順次評価・last-match-wins**: 最後にマッチしたパターンで決まる。どのパターンにもマッチしなければ**不許可**

| パターン | 意味 |
|---|---|
| （未指定） | 全 submodule を許可 |
| `vendor/*` | `vendor/` 直下の submodule を許可（さらに深い階層は不可） |
| `docs/**` | `docs/` 配下を再帰的に許可 |
| `**,!vendor/**` | `vendor/` 以外を全許可 |
| `**,!docs/**,docs/spec` | `docs/` 配下を除外しつつ `docs/spec` だけ再許可（例外の例外） |

判定は **PR 単位**で行われ、今回 bump した submodule が**すべて** allowlist を通った時だけマージします。1 つでも対象外なら手動レビュー（マージしない）。allowlist 指定済みなのに bump path を特定できない場合も安全側で手動レビューになります。

## 参照バージョン（`@latest`）

`Fandhe-AI/actions` は可変タグ `@latest` で参照する。`latest` は main への push ごとに
`.github/workflows/move-latest-tag.yml` が付け替えるため、呼び出し側で参照を更新する作業は不要である。
第三者の action（`actions/checkout` 等）は従来どおりコミット SHA で固定する。

## 注意事項

- ブランチ名は `{branch-prefix}-{YYYYMMDD}` 形式で **自動生成** (UTC 日付)。同日中の再実行では `--force-with-lease` で既存ブランチを上書きし、既存 PR を更新します。日をまたぐと新しい PR が起票されます
- `submodule-branch` は `.gitmodules` の `branch` 設定を **ワークフロー実行中のみ一時的に上書き** します。`.gitmodules` 自体は PR にコミットされません (`.gitmodules` の永続変更が必要な場合は別途手動コミットしてください)
- `force-checkout: 'true'` で `submodule-path` を指定しない場合、`update = none` の submodule が **すべて** 更新対象になります
- `update = none` を「自動更新から外す（pin 固定）」目的で使っているリポジトリでは `force-checkout` を有効にしないでください
- private submodule を含む場合は `GITHUB_TOKEN` では不足するため、fine-grained PAT が必要です (`actions/checkout` と本 Action の両方に同じトークンを渡してください)
- `force-checkout: 'true'` のとき、submodule の init / update は本 Action の `token` で github.com へ認証します。`update = none` の submodule は `actions/checkout` が取得しないうえ、checkout（v6）が保存する資格情報は親リポジトリの gitdir にしか効かないため、checkout の資格情報だけでは private submodule の clone が `could not read Username` で失敗するからです。認証ヘッダーは `GIT_CONFIG_COUNT` 系の環境変数で該当ステップ内にだけ渡し、github.com 向けの既存 `http.extraheader`（stale な global 値を含む）はそのステップ内でリセットされます。`token` には submodule リポジトリの `contents: read` も必要です
- `base-branch` に branch protection がある場合、PR マージには追加のレビュー設定が必要
- 同名ブランチに人間が直接 push している場合、`--force-with-lease` が失敗する可能性があります。自動更新専用のブランチ prefix を維持してください
- **`GITHUB_TOKEN` で作成した PR は後続 workflow（`pull_request` トリガーの CI 等）を発火しません**（GitHub の再帰防止仕様）。このため `token: ${{ secrets.GITHUB_TOKEN }}` のまま `auto-merge` を使うと、(1) branch protection で必須ステータスチェックを要求している場合はチェックが永遠に走らず auto-merge した PR がキューに残り続ける、(2) 必須チェックが無い場合は CI 未実行のまま merge される、という不具合が起きます。**生成 PR で CI を走らせたい / 必須チェック付きで auto-merge したい場合は、fine-grained PAT もしくは `actions/create-github-app-token` で発行した GitHub App トークンを渡してください**（例5 参照）。本 Action は `auto-merge` 有効時に `GITHUB_TOKEN`（API ログインが `github-actions[bot]`）を検出すると `::warning::` を出します
- **auto-merge に渡す token は fine-grained PAT（`contents: write` + `pull-requests: write` のみ）または GitHub App トークンを推奨**します。`gh pr merge --auto` を使うにはリポジトリの "Allow auto-merge" 設定が必要です（無効でも `auto-merge-immediate-fallback: true` なら即時マージにフォールバックします）
- `auto-merge-immediate-fallback`（既定 `true`）が有効な場合、`--auto` が使えない環境では**必須チェックやレビューの完了を待たずに即時マージ**します。レビューや CI を必須にしたい場合は `base-branch` に branch protection（required status checks / required reviews）を設定するか、`auto-merge-immediate-fallback: false` を指定してください
- `auto-merge` の既定値は `false`（input を渡さなければ従来どおり自動マージしない）ですが、**空文字を渡すと「有効」** に解釈されます。`${{ vars.SUBMODULE_AUTO_MERGE }}` を渡して「variable 未設定＝有効」とする運用を想定した非対称です
