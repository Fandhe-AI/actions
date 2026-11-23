# pages-deploy

GitHub Pages への deploy を共通化する reusable workflow。呼び出し側リポジトリの build ジョブが
生成したサイト成果物（dist）を artifact で受け取り、Pages 専用 artifact への変換
（`actions/upload-pages-artifact`）から `actions/deploy-pages` によるデプロイまでを担う。

- build ジョブは**呼び出し側に残す**設計: サイト生成は言語・SSG（Rust 製 SSG / Next.js 等）に
  依存しリポジトリごとに異なるため共通化しない。共通化するのは Pages 固有の deploy 部分のみ
- `permissions`（`pages: write` / `id-token: write`）・`environment: github-pages` は
  共通側の `deploy` ジョブでジョブレベル最小定義する（`prepare` ジョブは `permissions: {}`）
- 共通側は 2 ジョブ構成（`prepare`: download → 検証 → Pages artifact 化、`deploy`: `deploy-pages` のみ）。
  Pages artifact 名は attempt ごとに一意（`github-pages-<run_attempt>`）で、再実行の挙動は
  「注意事項」の「再実行と成果物の保持期間」を参照
- 使用する外部 action はすべてコミット SHA 固定
- 空サイト・パス不正を黙って公開しない fail-closed 検証を内蔵する

### 設計判断: artifact 連携方式

reusable workflow のジョブは呼び出し側ジョブと**ファイルシステムを共有しない**ため、dist の
受け渡しは artifact 経由が唯一の手段になる。候補は 2 案あり、本 workflow は案 B を採る。

| 案 | 呼び出し側の手数 | 評価 |
|---|---|---|
| A: 呼び出し側が `actions/upload-pages-artifact` を直接実行し、共通側は `deploy-pages` のみ | upload 1 ステップ | Pages 専用 action の SHA 固定・バージョン追随義務が全呼び出し側リポジトリに残り、共通化の利得が薄い |
| B（採用）: 呼び出し側は**汎用** `actions/upload-artifact` で dist を渡し、共通側が download → `upload-pages-artifact` → `deploy-pages` まで担う | upload 1 ステップ | 呼び出し側の手数は案 A と同じまま、Pages 固有の知識（専用 artifact 形式・action 群・permissions/environment 定義）とその SHA 固定運用を共通側 1 箇所へ集約できる |

呼び出し側のステップ数はどちらも 1 のため、「Pages の仕様・action バージョンの変更に呼び出し側が
追随不要になる」案 B が呼び出し側の実質的な手数最小になる。

## 前提条件

1. **呼び出し側リポジトリで GitHub Pages の Source が "GitHub Actions" に設定済み**であること
   （Settings → Pages → Source。未設定の場合 deploy ジョブのみが失敗する）。CLI で有効化する場合:

   ```bash
   gh api -X POST repos/<owner>/<repo>/pages -f build_type=workflow
   ```

2. self-hosted runner が利用可能であること（fandhe 系リポジトリは self-hosted 前提。
   `runner-label` 入力で専用プールも指定可能）
3. runner に `tar` がインストール済みであること（`actions/upload-pages-artifact` が内部で使用。
   Linux self-hosted プールでは通常常設）

## セットアップ

呼び出し側リポジトリの workflow に build ジョブ（既存のサイト生成処理 + 汎用 artifact の
upload）と、本 workflow を呼ぶ deploy ジョブを置く:

```yaml
name: docs-site

on:
  push:
    branches: [main]
  workflow_dispatch:

permissions:
  contents: read

# reusable workflow のトップレベル concurrency は機能しないため呼び出し側で設定する。
# Pages はデプロイ中断で中途半端な公開状態になりうるため cancel-in-progress: false を推奨
concurrency:
  group: docs-site-pages
  cancel-in-progress: false

jobs:
  build:
    runs-on: self-hosted
    timeout-minutes: 30
    steps:
      - uses: actions/checkout@df4cb1c069e1874edd31b4311f1884172cec0e10 # v6.0.3

      # リポジトリ固有のサイト生成（例: Rust 製 SSG）。dist の実在検証等の
      # sanity check もここで行うとよい
      - name: Build site
        run: cargo run -p my-docs-site -- --out "${RUNNER_TEMP}/dist"

      # dist を汎用 artifact として渡す（Pages 専用 action は共通側が実行する）
      - name: Upload dist
        uses: actions/upload-artifact@043fb46d1a93c77aae656e7c1c64a875d1fc6a0a # v7.0.1
        with:
          name: pages-dist
          path: ${{ runner.temp }}/dist
          if-no-files-found: error
          # .nojekyll・.well-known 等の dotfile を配信する場合は必須（既定 false では
          # upload 段階で脱落する。deploy 側の hidden files 対応は共通側が常時有効）
          include-hidden-files: true

  deploy:
    needs: build
    # reusable workflow は呼び出し側が付与した以上の権限を持てないため、
    # 共通側ジョブが必要とする 2 権限をここでも付与する
    permissions:
      pages: write
      id-token: write
    uses: Fandhe-AI/actions/.github/workflows/pages-deploy.yml@latest
    with:
      # upload-artifact は path 直下の内容を artifact ルートへ置くため、
      # 上記のように dist ディレクトリ自体を path に指定した場合は "." を指定する
      dist-dir: "."
```

`<SHA>` は本リポジトリのコミット SHA で固定する（`@main` 不可。SHA の更新方法は後述）。

## Inputs

| 名前 | 必須 | デフォルト | 説明 |
|---|---|---|---|
| `dist-dir` | ○ | - | ダウンロードした artifact 内での公開ルートへの相対パス。artifact のルートがそのまま公開ルートなら `"."`。絶対パス・`..`/`.` セグメントは fail-closed で拒否 |
| `artifact-name` | - | `pages-dist` | 呼び出し側 build ジョブが `actions/upload-artifact` でアップロードした artifact 名。`github-pages-<数字>` の形は本 workflow の Pages artifact 名に使う**予約名**で、指定すると `prepare` が最初に失敗する |
| `pages-artifact-retention-days` | - | `1` | Pages artifact の保持日数（`upload-pages-artifact` の `retention-days`）。`deploy` の再実行が可能な期間の上限。environment の承認や待機タイマーを使う呼び出し側は、待機より長い値を指定する |
| `runner-label` | - | `self-hosted` | `prepare` / `deploy` 両ジョブを実行する runner ラベル |
| `timeout-minutes` | - | `10` | `prepare` / `deploy` 各ジョブの timeout（分） |

## 参照バージョン（`@latest`）

`Fandhe-AI/actions` は可変タグ `@latest` で参照する。`latest` は main への push ごとに
`.github/workflows/move-latest-tag.yml` が付け替えるため、呼び出し側で参照を更新する作業は不要である。
第三者の action（`actions/checkout` 等）は従来どおりコミット SHA で固定する。

本 workflow が内部で使う外部 action（`download-artifact` / `upload-pages-artifact` /
`deploy-pages`）の SHA を更新する場合は、タグの実コミット SHA を API で解決して使う
（値をでっち上げない）:

```bash
# 例: actions/deploy-pages の v5.0.0 タグのコミット SHA を解決
gh api repos/actions/deploy-pages/git/ref/tags/v5.0.0 --jq '.object'
# .object.type が "tag"（annotated tag）の場合はもう 1 段 dereference する
gh api repos/actions/deploy-pages/git/tags/<tag-object-sha> --jq '.object.sha'
```

## 注意事項

- **再実行と成果物の保持期間**: 本 workflow は `prepare`（Pages artifact を作成）と `deploy`
  （`deploy-pages` のみ）の 2 ジョブに分かれ、Pages artifact 名は `github-pages-<run_attempt>` で
  attempt ごとに異なる。`prepare` の job output で `deploy` へ名前を渡すため、失敗ジョブの再実行
  （Re-run failed jobs）で `deploy` だけが走る場合は元の attempt の成果物を再利用し、全ジョブ再実行
  （Re-run all jobs）では別名の成果物を作る。いずれも同名成果物の重複（`Multiple artifacts named`）
  は起きない。Pages artifact の保持期間は入力 `pages-artifact-retention-days`（既定 **1 日**）で、これを
  過ぎると成果物が消えるため `deploy` の再実行では復旧できない。その場合は新しい run を起こす
  （`workflow_dispatch` や push）。なお呼び出し側 build ジョブが上げる汎用 artifact（`pages-dist`）が
  同名で複数あっても、`actions/download-artifact` は最新のものを返す
  （`More than one artifact found for a single name, returning newest`）
- **2 ジョブ化の理由**: 同一ジョブで upload 直後に `deploy-pages` が成果物一覧を読むと、完了直後の
  一覧に成果物が含まれず失敗することがある（上流 `actions/deploy-pages#451`）。ジョブを分けて読み出しまでの
  間隔を空ける軽減策であり、上流の根本修正ではない
- **ジョブ名の変化**: 呼び出し側から見たチェック名は `<呼び出しジョブの name（未指定なら id）> / Prepare Pages artifact`
  と `<同> / Deploy to GitHub Pages` の 2 つになる（従来は後者のみで、後者の名前は変わらない）。
  **必須チェックの移行**: `<呼び出しジョブの name> / Deploy to GitHub Pages` だけを必須にしている
  呼び出し側は、`prepare` が失敗すると `deploy` がスキップされ、スキップは必須チェックを通過扱いに
  しうるため、失敗したのに通ってしまう。その場合は `<呼び出しジョブの name> / Prepare Pages artifact`
  も必須チェックに追加する
- **`concurrency` は呼び出し側で設定する**（reusable workflow のトップレベル concurrency は
  機能しない）。Pages のデプロイ中断は中途半端な公開状態を招くため
  `cancel-in-progress: false` を推奨
- **呼び出し側の `uses:` ジョブに `pages: write` / `id-token: write` の付与が必須**。
  reusable workflow 側の permissions 定義は呼び出し側が付与した権限を絞る方向にしか働かない
- `actions/upload-artifact` は path 直下の内容を artifact ルートへ置く（共通の親ディレクトリを
  strip する）。`dist-dir` は「artifact 内の」相対パスであり、runner 上のパスではない
- **dotfile（`.nojekyll`・`.well-known` 等）を配信するには upload 側・deploy 側の双方で
  hidden files を含める必要がある**。deploy 側（`upload-pages-artifact`）は本 workflow が
  `include-hidden-files: true` を常時有効にしているため、呼び出し側は `actions/upload-artifact`
  に `include-hidden-files: true` を指定するだけでよい（既定 false のままだと upload 段階で
  脱落しサイレントに未配信になる）。なお `.git` / `.github` は `upload-pages-artifact` が
  設定に関わらず常時除外する
- 同一 run 内で artifact 名が衝突しないよう、build ジョブを複数持つ場合は `artifact-name` を
  ジョブごとに変える
- Pages の Source 未設定・environment `github-pages` の保護ルール（deployment branch
  制限等）による失敗は本 workflow では検知・回避できない。呼び出し側リポジトリの設定を確認する
