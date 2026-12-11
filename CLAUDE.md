# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## リポジトリ概要

Fandhe-AI Organization 向けの再利用可能な GitHub Composite Actions・reusable workflow を
管理するリポジトリ。

## アーキテクチャ

- **Composite Action**: 各アクションは独自のディレクトリに `action.yml` + `README.md` の
  ペアで構成。bash + `gh` CLI のみで実装（Docker/Node.js 不使用）
- **Reusable workflow**（`.github/workflows/`）: 複数ジョブ・runner 選択・permissions 分離を
  要するものは `on: workflow_call` の reusable workflow として提供する（第 1 号: codex-review〔2026-10-14 削除〕。
  現行の PR レビュー workflow は provider 非依存化した ai-review）。付随ファイル（既定設定・
  prompt 等）と README は Composite Action と同様に専用ディレクトリ（例: `ai-review/`）へ置く。
  Composite Action の「Docker/Node.js 不使用」規約は reusable workflow には適用しない
  （例: ai-review は `actions/setup-node` + npm でジョブ内に CLI を導入する）が、
  action / CLI のバージョンは SHA・バージョン固定とする
- 入力値は `env:` 経由でシェル変数に渡す（`${{ inputs.* }}` を直接 `run:` に埋め込まない）

## アクション一覧

| ディレクトリ | 形態 | 用途 |
|---|---|---|
| `cargo-tool-install/` | Composite Action | cargo ツールのバージョン固定（`--locked`）・冪等インストール |
| `wasm-tool-install/` | Composite Action | `wasm-bindgen-cli` / `wasm-pack` のバージョン固定 + SHA256 検証 + atomic install（rename）による冪等導入 |
| `rust-toolchain-setup/` | Composite Action | self-hosted runner 上での rustup 自己修復と `rust-toolchain.toml` へのツールチェーン同期（`components` で追加コンポーネントを冪等インストール。先頭で github.com 向け stale credential（`http.extraheader`、スコープ付き・host 非限定とも）を空値でリセットするだけのジョブ専用オーバーレイ（元 config を `[include]` で取り込む）を `GIT_CONFIG_GLOBAL` で以降のステップにのみ適用し、runner ホストの実 global config・extraheader の値そのものには一切触れずに公開 repo への匿名 fetch の 401 混入を防ぐガードを既定有効で実施） |
| `post-comment/` | Composite Action | Issue/PR へのコメント投稿（`gh issue comment`） |
| `idempotent-issue/` | Composite Action | ラベル冪等作成 → 重複検索 → 未存在時のみ Issue 起票（`gh label create` / `gh issue list` / `gh issue create`） |
| `changed-paths/` | Composite Action | PR の変更が skip 対象のパスだけかを判定（`run` / `reason` / `code-files`。判定不能は全体実行） |
| `rust-affected/` | Composite Action | PR で変更した crate とその逆依存だけを `cargo test` の範囲にする（`changed-paths` の `code-files` を入力に `cargo-scope` / `observed-scope` / `reason`。`mode` は既定 `observe`、`on` で範囲を絞る。判定不能は全体実行） |
| `ci-complete/` | Composite Action | 集約ジョブで `toJSON(needs)` を判定する（success、または `allow-skipped` に挙げた skipped だけ合格。0 件・未知の値・needs に無い許可 ID は不合格。集約ジョブは `if: always()` 必須。雛形 `ci-complete/templates/ci.yml`）。本リポジトリでは `ci.yml` の `ci-complete` を必須チェックにしている（「必須チェック」節） |
| `main-red-issue/` | Composite Action | main（`branch` 入力で変更可）の CI の最新の push run が赤なら管理対象の Issue を 1 件、緑なら 0 件にする（`workflow_run` で呼ぶ。観測 → 書き込み 1 件を目標を満たすまで繰り返し、確かめられなければ失敗。管理対象はラベル `main-red:<workflow_id>`・作成者・本文の目印で判定） |
| `project-sync/` | Composite Action | Issue/PR の状態変更を GitHub Project (V2) の Status に自動同期 |
| `submodule-update/` | Composite Action | git submodule を最新に追従させ、変更があれば PR を自動作成 |
| `skills-update/` | Composite Action | `npx skills` 導入のエージェントスキルを最新に更新し、変更があれば PR を自動作成 |
| `ai-review/` | Reusable workflow | 複数 AI provider（codex/claude/gemini/antigravity/grok/OpenAI 互換 API）による PR 自動レビュー（provider 切替・複数モデル同時レビュー・runner/認証の provider ごと切替・2 段 fail-closed gate・多層防御・既定で write 以上の actor（と dependabot）のみ実行。workflow 本体は `.github/workflows/ai-review.yml`。複数モデル同時レビューは `.github/workflows/ai-review-multi.yml` を 1 つ呼ぶ形が推奨〔中で codex・antigravity・local-llm を `fixed-home-dir`（ランナー内の決まったパス。local-llm は設定ファイル方式）で呼び、fail-closed の集約の判定 `ai-review-gate` を持つ。gate の `needs` は codex・antigravity で、local-llm は `needs` に入れない。local-llm は codex・antigravity と並行に走り、既定（止めるモード。2026-12-11 の 2 回目の決定）では gate のステップが待ちの開始から最大 30 分待って読み、最後まで完走して P0/P1 を出したときだけ gate を落とす（時間切れ・接続不可・未完了などは未実施として通す）。org の Actions 変数 `AI_REVIEW_LOCAL_LLM_MODE=advisory` で参考モード（gate は待たず止めない。local-llm の `review` も P0/P1 で赤にしない）にできる。provider の追加は actions 側だけで、ランナーを用意してからマージ〕。テンプレートは `ai-review.single.yml` / `ai-review.multi.yml`（multi を呼ぶ）/ `ai-review.per-provider.yml`（provider ごとのジョブを並べる））。本リポジトリの必須は `ai-review / ai-review-gate`（provider ごとの check は必須にしない） |
| `rust-base-ci/` | Reusable workflow | Rust のベースライン品質ゲート（`fmt` / `clippy` / `test` / `deny` + fail-closed 集約ジョブ。runner は `runner-label` 入力で指定、`Cargo.toml` 不在時は success のまま skip。cache 有効時は incremental 抑止、cache を保存する run では保存前に workspace メンバー成果物を prune。`skip-globs` で skip 対象のパスだけの PR は fmt / clippy / test の cargo の step を skip（ジョブは success。deny は skip しない）、`affected-mode` で test を変更した crate とその逆依存に絞る（いずれも既定は無効）。workflow 本体は `.github/workflows/rust-base-ci.yml`） |
| `crates-release/` | Reusable workflow | crates.io 公開の共通 workflow（package → build → verify → publish〔dry-run では publish の代わりに認証なしの precheck〕。複数クレートを依存順に公開、OIDC〔Trusted Publishing〕とトークンの両対応、`expected_sha` で承認したコミットを固定。呼び出し側は `@latest` ではなく 40 桁 SHA で固定。雛形 `crates-release/templates/release.yml`〔複数 workspace は `release.multi-workspace.yml`〕、設計は `docs/crates-release.md`。workflow 本体は `.github/workflows/crates-release.yml`） |
| `pages-deploy/` | Reusable workflow | GitHub Pages への deploy（呼び出し側 build ジョブの dist を汎用 artifact で受け取り、Pages artifact 変換〜deploy まで共通側で実行。workflow 本体は `.github/workflows/pages-deploy.yml`） |
| `lint-docs/` | Reusable workflow | ドキュメント／設定ファイル系 lint（markdownlint・editorconfig-checker・yamllint・commitlint を独立ジョブ + boolean input で個別に切替。reviewdog は opt-in、`changed-only` で PR の markdownlint を変更ファイルだけに絞れる（既定 false）、runner は `runner-label` で呼び出し元指定。workflow 本体は `.github/workflows/lint-docs.yml`） |
| `update-external/` | Reusable workflow | 外部ソース（submodule 参照 / エージェントスキル）の定期更新（PAT 未設定時の fail-closed ガード・`persist-credentials: false`・`source-token` 明示・`auto-merge-immediate-fallback: 'false'` 固定。runner・submodule 要否・auto-merge は input で呼び出し元指定。workflow 本体は `.github/workflows/update-external.yml`、自己適用 wrapper は `update-external-self.yml`） |
| `secret-scan/` | Reusable workflow + Composite Action | 秘密情報の混入検査（fandhe-auth の 7 規則を移植した bash + git の検出器。reusable workflow は検出器を `job.workflow_sha` から取り、PR の head とマージ結果をオブジェクトだけ取得して走査。ログは規則ごとの件数だけ〔値・パス・件名なし〕。陰性対照・取得の失敗や走査 0 件は exit 2。除外は `exclude` 入力の glob pathspec。workflow 本体は `.github/workflows/secret-scan.yml`、雛形は `secret-scan/templates/secret-scan.yml`） |

## 必須チェック（main-protection）

本リポジトリの ruleset `main-protection` の必須チェックは次の 3 件（2026-12-07 に #445 で置き換え済み。GET で確認した値）:

| context | integration_id | 発行元 |
|---|---|---|
| `ci-complete` | 15368 | `.github/workflows/ci.yml` |
| `validate manifests` | 15368 | `validate-manifests.yml` |
| `ai-review / ai-review-gate` | 15368 | `ai-review-self.yml`（呼び先は `ai-review-multi.yml`） |

- `strict_required_status_checks_policy` は **true**（#445 の決定）。`@latest` で main に追従する利用側へ、古い base で通った変更や壊れた参照が届くのを PR の段階で止めるため。並列ランの再実行が増えることは受け入れる
- ruleset を変えるのは組織のオーナーだけ。エージェントは変更しない。手順と戻しは `docs/required-checks-migration.md`
- 必須チェックの job 名を変えない（check が出なくなり全 PR が止まる）。個別のテストの check（`<job ID> / …`）は必須にしない

### テスト用 workflow の規約

- `*-test.yml` は `on: workflow_call` だけにする。`pull_request` を直接付けない
- PR では `ci.yml` の `changes` が `.github/ci/select-tests.sh` の MAP で走らせるテストを選んで呼ぶ。main への push では `main-full-check.yml` が全部を呼ぶ
- 部品のテストを足すときは 4 か所を揃える: MAP・`changes` の outputs・呼び出しジョブ・`ci-complete` の needs
- `validate-manifests.yml` は `ci.yml` から呼ばない（check 名が変わり、必須の `validate manifests` が出なくなる）
- PR では ubuntu だけで走らせる。macOS の matrix は `os: ${{ fromJSON(github.event_name == 'pull_request' && '["ubuntu-latest"]' || '["ubuntu-latest","macos-latest"]') }}` で切り替え、main への push（`main-full-check.yml`）だけで走らせる（2026-12-08 の組織の CI 方針。赤は `main-red-notify.yml` が Issue にする）。`main-full-check.yml` の `cancel-in-progress` は false

### implement-issue-tree の args（aggregateChecks）

集約ジョブで必須チェックを置き換えた本リポジトリでは、args に `aggregateChecks` を足す。個別のテストの check を `externalChecks` などで待たせない。

```json
"aggregateChecks": [
  {"name":"ci-complete","path":".github/workflows/ci.yml","sha":"<blob sha>"},
  {"name":"ai-review / ai-review-gate","path":".github/workflows/ai-review-self.yml","sha":"<blob sha>"}
]
```

- `sha` は、集約ジョブが needs に全ジョブを並べ `if: always()` で判定していると読んで確かめた版の値。`git rev-parse origin/main:.github/workflows/ci.yml` と `git rev-parse origin/main:.github/workflows/ai-review-self.yml` で取る。`ai-review-self.yml` は呼び先の `ai-review-multi.yml`・`ai-review.yml` まで読む。sha は文書に固定しない
- workflow が変わったら読み直して書き直す。`.github/workflows` 配下を変える PR では除外が効かず、`client-only` で自動マージが止まる（人がレビューしてマージする）
- 詳細は `docs/required-checks-migration.md` 2 節手順 4 と、`.agents/skills/implement-issue-tree/references/args-reference.md` の aggregateChecks 節
- 外部 App の必須チェックは現在無い（`externalChecks` は `[]`）。外部 App の check を必須にするときは `externalChecks` で別に宣言する（args-reference を参照。App の slug は推測で書かない）

## コミット規約

- **Conventional Commits** 形式: `type(scope): subject`
- type: `feat`, `fix`, `refactor`, `docs`, `chore`, `test`, `style`, `build`, `ci`, `perf`
- subject は日本語可
- Co-author: `Co-Authored-By: Claude <noreply@anthropic.com>`
- `--no-verify` 禁止

## 利用側の参照方法

可変タグ `@latest` で参照する（`latest` は main へ自動追従。SHA 固定・`@main` は使わない）:

```yaml
uses: Fandhe-AI/actions/post-comment@latest
```

reusable workflow も同様に `@latest` で参照する:

```yaml
uses: Fandhe-AI/actions/.github/workflows/pages-deploy.yml@latest
```

### 例外: crates-release は 40 桁 SHA で固定

`crates-release` の reusable workflow だけは `@latest` を使わず、40 桁のコミット SHA で固定する:

```yaml
uses: Fandhe-AI/actions/.github/workflows/crates-release.yml@<40 桁のコミット SHA>
```

理由: crates.io の Trusted Publishing は `job_workflow_ref` を照合しない。`@latest` だと本リポジトリの main の
変更が、各リポジトリの `id-token: write` と environment の下で次の公開からそのまま動き、全クレートの公開物を
差し替えられうる。SHA で固定すれば、変更は呼び出し側の PR（SHA の更新）を経てから効く。詳細は
`docs/crates-release.md` §7.2。

## README 規約

各アクションの README.md は以下の構造に統一:

1. タイトル・概要
2. 前提条件
3. セットアップ（Secrets 登録 → ワークフロー例）
4. Inputs テーブル（名前 / 必須 / デフォルト / 説明）
5. 参照バージョン（`@latest`。crates-release は 40 桁 SHA〔上の例外〕）
6. 注意事項

ドキュメントは日本語で記述する。

## 委譲方針（必読）

main コンテキストの消費を抑えるため、調査・実装・レビューは subagent へ委譲し、main は
計画・統合・最終判断に集中する。詳細は `.claude/rules/delegation.md` /
`.claude/rules/delegation-impl.md`。

### パスベース切り替え

| 対象 / フェーズ | 委譲先 Agent |
|---|---|
| `*/action.yml`・README の横断調査 | `explorer` |
| `*/action.yml` の新規作成・編集 | `action-builder` |
| `README.md` / `CLAUDE.md` / アクション別 README | `docs-writer` |
| 変更差分の品質レビュー | `reviewer` |
| セキュリティ監査（OWASP + Actions 特有） | `security-auditor` |

### model 配分

| 用途 | model |
|---|---|
| 複雑な横断判断・アーキテクチャ設計 | opus または fable（最上位 tier） |
| 調査・実装・レビュー・セキュリティ監査 | sonnet |
| 機械的集計・ドキュメント更新 | haiku |

## Sub-agents

| カテゴリ | subagent_type | model | 役割 |
|---|---|---|---|
| research | `explorer` | sonnet | action.yml / README の横断調査（読み取り専用） |
| implement | `action-builder` | sonnet | Composite Action の実装（bash + gh CLI、env 経由・SHA 固定） |
| implement | `docs-writer` | haiku | README / CLAUDE.md の作成・更新 |
| quality | `reviewer` | sonnet | 変更差分の品質・規約準拠レビュー |
| quality | `security-auditor` | sonnet | OWASP + GitHub Actions 特有のセキュリティ監査 |

## Docs

`docs/` 配下（組織横断の方針。消費側リポジトリからも参照される）:

| ファイル | 内容 |
|---|---|
| `runner-policy.md` | 組織 runner 方針（public は GitHub ホステッド / private は self-hosted、対象リポジトリ一覧、ai-review（旧 codex-review）例外、rust-cache 利用時の注意） |
| `free-org.md` | Free の org で使うための設定一覧（部品ごとの repo variables / secrets・`runs-on` の inputs・Actions の許可ポリシー・セルフホストランナーの登録先と、Free の制約。机上の確認） |
| `crates-release.md` | crates.io 公開の共通 reusable workflow（`crates-release`）の設計（入力・ジョブ構成・複数クレートの公開方式・信頼モデル・各リポジトリの差分の吸収・未確認の前提）。ツリー #394 の正本。呼び出し側を 40 桁 SHA で固定する例外を含む |
| `ci-complete-rollout.md` | org の repo の棚卸し（public は repo ごと、private は分類別の件数）と、集約ジョブ `ci-complete` の展開順の案、repo ごとの展開手順（取り込み・報告の確認・ruleset の置き換えと戻し）と確認票 |
| `required-checks-migration.md` | 本リポジトリの main-protection の必須チェックを `ci-complete` などの 4 件へ置き換える手順・戻し・strict の判断材料・確認票（2026-12-07 に置き換え済み〔#445〕。strict は true） |
| `manifest-validation.md` | manifest の検証（`@latest` に入る前に action / workflow の manifest を検査する必須 workflow の仕組み、検証しないこと、必須化の設定・検証器の更新・不具合時の手順） |

`ai-review/docs/` 配下（ai-review 固有。旧 `docs/codex-review-runner-exception.md` の移動先を含む）:

| ファイル | 内容 |
|---|---|
| `runner-exception.md` | ai-review runner 例外の適用ガイド（適用条件の担保責任、public 向け wrapper、例外が及ばない範囲、消費側規約からの参照方法） |
| `self-hosted-runner.md` | self-hosted runner 構築手順（multi 用の決まったパス、provider 別要件、local LLM 接続〔multi 用の設定ファイル方式と直接の呼び出しの variable 方式〕） |

## Rules

`.claude/rules/` 配下:

| ファイル | 内容 |
|---|---|
| `delegation.md` | 調査・設計フェーズの委譲原則・パスベース切り替え |
| `delegation-impl.md` | 作成・編集フェーズの委譲マッピング |
| `coding-actions.md` | Composite Action コーディング規約（env 経由・SHA 固定・`set -euo pipefail`） |
| `security.md` | OWASP Top 10 + GitHub Actions 特有（command injection・トークン後始末） |
| `japanese-style.md` | 日本語出力スタイル |
| `conventional-commits.md` | Conventional Commits 詳細規約 |
| `github-actions.md` | GitHub Actions のキャッシュ方針（容量 10 GB・`rust-base-ci` の `cache` / `cache-save` 入力・key 設計を変えるときの互換性・効果の計測） |

## Current Skills

`skills-lock.json` で管理（`Fandhe-AI/agent-cli-skills` を `npx skills` で導入）。
更新は `skills-update` アクションまたは `npx skills update`。

- 作成系: `create-commit` / `create-pr` / `create-issue` / `create-issue-tree` / `create-plan`
- 実装系: `implement-issue` / `implement-issue-tree`
- レビュー系: `implement-review` / `implement-review-pr`
- ドキュメント/メンテ系: `update-docs` / `update-issue-tree` / `update-claude` / `init-claude`
- スキル運用: `contribute-skill` / `sync-skills-lock`
- リファレンス: `github-docs`

## hooks（settings.json）

- **SessionStart**: 日本語運用・委譲方針・Composite Action 規約・Conventional Commits
  （`--no-verify` 禁止）・セキュリティ監査のリマインダーを表示する
