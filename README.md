# Fandhe-AI/actions

Fandhe-AI Organization 向けの再利用可能な GitHub Composite Actions・reusable workflow。

## アクション一覧

| アクション | 説明 |
|---|---|
| [cargo-tool-install](cargo-tool-install/) | cargo ツールをバージョン固定（`--locked`）・冪等にインストールする |
| [wasm-tool-install](wasm-tool-install/) | `wasm-bindgen-cli` / `wasm-pack` をバージョン固定・SHA256 検証・atomic install で冪等に導入する |
| [rust-toolchain-setup](rust-toolchain-setup/) | self-hosted runner 上で rustup を自己修復し、`rust-toolchain.toml` にツールチェーンを同期する |
| [post-comment](post-comment/) | Issue または PR にコメントを投稿する |
| [idempotent-issue](idempotent-issue/) | ラベルを冪等に作成し、同一検索条件の open Issue が存在しない場合のみ Issue を起票する |
| [changed-paths](changed-paths/) | PR の変更が skip してよいパスだけかを判定する（判定できないときは実行側に倒す） |
| [main-red-issue](main-red-issue/) | main の CI の最新の run が成功以外なら Issue を起票し、成功なら close する（`workflow_run` で呼ぶ） |
| [project-sync](project-sync/) | Issue/PR の状態変更を GitHub Project (V2) の Status フィールドに自動同期する |
| [submodule-update](submodule-update/) | git submodule を最新に追従させ、変更があれば PR を自動作成する |
| [skills-update](skills-update/) | `npx skills` で導入したエージェントスキルを最新に更新し、変更があれば PR を自動作成する |
| [ai-review](ai-review/) | 複数 AI provider（Codex / Claude / Gemini / Grok / OpenAI 互換 API）による PR 自動レビュー（reusable workflow。複数モデル同時レビュー対応、runner/認証を provider ごとに切替、P0/P1 検出時に CI 失敗） |
| [rust-base-ci](rust-base-ci/) | Rust のベースライン品質ゲート（`cargo fmt` / `clippy` / `test` / `deny`。reusable workflow。runner は inputs で指定、`Cargo.toml` 不在時は安全に skip） |
| [pages-deploy](pages-deploy/) | GitHub Pages への deploy（reusable workflow。呼び出し側 build ジョブの dist を artifact で受け取り、Pages artifact 変換〜deploy まで担う） |
| [update-external](update-external/) | 外部ソース（submodule 参照 / エージェントスキル）の定期更新（reusable workflow。PAT 未設定時は fail-closed、runner・submodule 更新の要否・auto-merge は呼び出し元指定。古い日次更新 PR の自動 close はオプトイン。下流は wrapper 1 ファイルのみ持つ） |
| [lint-docs](lint-docs/) | ドキュメント／設定ファイル系 lint（reusable workflow。markdownlint・editorconfig-checker・yamllint・commitlint を個別に切替可能、reviewdog 対応は opt-in、`changed-only` で PR の markdownlint を変更ファイルだけに絞れる、runner は呼び出し元指定。required status check 向けの集約ジョブ `lint-docs-complete` 付き） |

## ドキュメント

| ドキュメント | 説明 |
|---|---|
| [docs/runner-policy.md](docs/runner-policy.md) | 組織 runner 方針（public は GitHub ホステッド / private は self-hosted、対象リポジトリ一覧、ai-review（旧 codex-review）例外、rust-cache 利用時の注意） |
| [docs/manifest-validation.md](docs/manifest-validation.md) | manifest の検証（`@latest` に入る前に action / workflow の manifest を検査する必須 workflow の仕組み、検証しないこと、有効化・更新・不具合時の手順） |
| [ai-review/docs/runner-exception.md](ai-review/docs/runner-exception.md) | ai-review runner 例外の適用ガイド（適用条件の担保責任、public 向け wrapper、例外が及ばない範囲、消費側規約からの参照方法） |

## 使い方

本リポジトリの参照は可変タグ `@latest` に統一します。`latest` は main への push ごとに
`.github/workflows/move-latest-tag.yml` が付け替えるため、利用側で参照を更新する作業は不要です：

```yaml
steps:
  - uses: Fandhe-AI/actions/post-comment@latest
    with:
      issue-number: ${{ github.event.issue.number }}
      body: 'コメント本文'
      token: ${{ secrets.GITHUB_TOKEN }}
```

reusable workflow（`ai-review` / `pages-deploy` 等）も同様に `@latest` で
参照します：

```yaml
jobs:
  ai-review:
    uses: Fandhe-AI/actions/.github/workflows/ai-review.yml@latest
    with:
      provider: codex

  deploy:
    uses: Fandhe-AI/actions/.github/workflows/pages-deploy.yml@latest
```

付け替え後は `latest` を読み直して先端と一致することを検証します（成功は完全一致だけ）。
付け替え直後の読み取りが反映より先に届いて古い値を返すことがあるため、読み直した値がブランチ先端の
祖先（compare API が `ahead`）なら反映待ちとして 3 秒間隔で最大 20 回（待ちは合計約 1 分）まで
読み直し、超えたら失敗します。祖先でない値（`behind` / `diverged`）は、main の履歴を書き換えた後は
反映前の旧 SHA がこの状態になり得るため、連続 3 回続いたときだけ失敗にします（祖先の値が入ると
数え直す。別の何かが動かした場合は数秒で失敗）。gh の呼び出しが失敗したとき（出力が残っていても）、
空・不正な応答、矛盾した compare の応答は「読めなかった回」として再読みします。なお、誰かが
`latest` を先端の祖先へ巻き戻した場合は反映待ちと区別できず、約 1 分待ってから失敗になります。
上限回数（1〜100）と間隔（0〜30 秒、待ちの合計は 120 秒以下）は環境変数で変えられます
（判定は `move-latest-tag/move-latest-tag.sh`、テストは `move-latest-tag/tests/`）。

`@latest` は可変であり、main の更新が即座に全利用側へ反映されます（SHA 固定が持っていた
変更の隔離は失われます）。これは pin の手動更新コストを避けるための組織方針としての選択です。
**第三者の action（`actions/checkout` 等）は従来どおりコミット SHA で固定します。**

## 前提条件

- 本リポジトリは public のため、Action 共有（提供側）の設定は不要。ただし利用側の org / リポジトリの **Settings → Actions → General** で外部 Action の利用が制限されている場合は許可が必要
- 各アクションに必要なトークン権限は個別の README を参照

## 新しいアクションの追加

1. ディレクトリを作成（lowercase + hyphen: `action-name/`）
2. `action.yml` と `README.md` を配置
3. Composite Action（bash + `gh` CLI）で実装
4. 複数ジョブ・runner 選択・permissions 分離が必要な場合は reusable workflow
   （`.github/workflows/<name>.yml` + `<name>/` に付随ファイルと README）として実装
