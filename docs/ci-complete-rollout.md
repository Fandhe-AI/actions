# 集約ジョブ（ci-complete）の展開

Fandhe-AI の archived でない repo を棚卸しし、集約ジョブ `ci-complete` を入れる難しさで分類して、
展開の順の案を残す。この repo は public なので、private repo は名前・連番・並び順を一切書かず、
分類別の件数だけを載せる。

## 1. 目的と方針

- 各 repo の必須チェックを、集約ジョブ 1 件（`ci-complete`）に寄せる。仕組みは `ci-complete/README.md` を参照
- 適用は **repo ごとに 1 件ずつ**行う。順序は「ci.yml へ導入 → 実 PR で動作を確認 → ruleset の必須チェックを置き換え」。
  org 全体への一括適用はしない
- 5 節までは棚卸しと順序の案、6 節は repo ごとの展開手順、7 節は確認票
- 集計は読み取りだけで行った。ruleset・branch protection・repo 設定は一切変えていない

## 2. 棚卸し

### 2.1 集計の条件

- 集計日: 2026-12-06（JST）
- 対象: `gh repo list Fandhe-AI --no-archived` の 147 件（public 32 件、private 115 件）。
  空 repo（default branch が無い）を 4 件含む
- 取得した値は default branch について `.github/workflows` 配下の YAML（`on` の構造を解析する。コメントや
  `workflow_call` 本体の語は数えない）と、ruleset・classic branch protection の必須チェック

| 列 | 定義 |
|---|---|
| PR の workflow 数 | `on` に `pull_request` または `pull_request_target` を含む workflow の本数（`workflow_call` だけのものは数えない） |
| paths 絞り | 上の workflow のうち、`paths` / `paths-ignore` を持つものの本数 |
| 必須チェック 件数 | default branch に効く ruleset の `required_status_checks` の context の件数 |
| classic | classic branch protection の必須チェックの有無（ruleset には含まれないため別に取る） |
| ai-review | workflow が `ai-review*.yml` の reusable workflow を呼ぶか（旧名 `codex-review` の参照は「codex-review（旧）」と書く） |
| rust-base-ci | workflow が `rust-base-ci.yml` を呼ぶか |
| runner | 全ジョブの `runs-on`（reusable は `runner-label`）から、GitHub ホステッド / self-hosted / 混在 / 判定不能 に分ける。式（`${{ }}`）で決まるものは判定不能 |

「なし」と「取得失敗」は区別する。HTTP 404（`.github/workflows` が無い、保護が無い）は「なし」、
403・5xx・rate limit・YAML の解析失敗は「取得失敗」と書く。今回の集計は取得失敗が 0 件だった。

制約と注意:

- 必須チェックは ruleset（`rules/branches`）の分と classic protection の有無の両方を見ている。
  classic で保護された repo は分類 E に入れ、必須チェック 0 件の易しい repo と取り違えない
- private repo の ruleset は Free の org では効かない（`docs/free-org.md`）。private の必須チェック件数は
  「設定されている件数」であり、強制されているとは限らない
- runner の列は `runs-on` と、reusable workflow への入力（`runner-label` / `runner` / `post-feedback-runner`）から決める。
  入力で指定しない `ai-review` は provider が codex / claude / gemini / antigravity なら self-hosted、`ai-review-multi` は
  self-hosted の review ジョブを含むとして数える（`docs/runner-policy.md` の ai-review 例外）。そのため ai-review を使う repo は、
  ほかに GitHub ホステッドのジョブがあれば「混在」になる。self-hosted が 1 つでも見えたら、`linux` / `x64` 等の補助ラベルや式は無視する
- runner が「判定不能」なのは、`runs-on` が式、または既定を解決できない reusable workflow（ai-review 以外で runner 入力なし）を
  呼ぶ repo。分類 E の条件（混在・self-hosted）は判定できた範囲だけで当てはめている。判定不能の repo は展開前に個別に確かめる

### 2.2 public repo の表

repo 名の順。分類は 3 節の規則で機械的に決めた。

| repo | PR の workflow 数 | paths 絞り | 必須チェック 件数 | classic | ai-review | rust-base-ci | runner | 分類 |
|---|---|---|---|---|---|---|---|---|
| actions | 12 | 10 本 | 9 | なし | あり | なし | 混在 | E |
| agent-cli-skills | 2 | なし | 15 | なし | あり | なし | 混在 | E |
| agent-reference-skills | 2 | なし | 11 | なし | あり | なし | 混在 | E |
| agent-specialist-skills | 2 | なし | 11 | なし | あり | なし | 混在 | E |
| agent-util-skills | 2 | なし | 11 | なし | あり | なし | 混在 | E |
| fandhe-ai | 2 | なし | 16 | なし | あり | あり | 混在 | E |
| fandhe-auth | 3 | なし | 15 | なし | あり | なし | 混在 | E |
| fandhe-backend | 3 | 1 本 | 27 | なし | あり | なし | 判定不能 | E |
| fandhe-browser | 2 | なし | 25 | なし | あり | なし | 混在 | E |
| fandhe-container | 3 | 1 本 | 21 | なし | あり | あり | 混在 | E |
| fandhe-db | 3 | なし | 41 | なし | あり | あり | 混在 | E |
| fandhe-edge-model | 3 | なし | 29 | なし | あり | あり | 混在 | E |
| fandhe-frontend | 5 | なし | 35 | なし | あり | なし | 混在 | E |
| fandhe-multi-platform | 2 | なし | 16 | なし | あり | なし | 混在 | E |
| fandhe-multi-platform-example | 0 | なし | 0 | なし | なし | なし | 判定不能 | A |
| fandhe-silicon | 2 | なし | 13 | なし | あり | なし | 混在 | E |
| fandhe-workshop | 2 | なし | 28 | なし | あり | なし | 混在 | E |
| shared-config-biome | 0 | なし | 0 | なし | なし | なし | 判定不能 | A |
| shared-config-commitlint | 0 | なし | 0 | なし | なし | なし | 判定不能 | A |
| shared-config-knip | 0 | なし | 0 | なし | なし | なし | 判定不能 | A |
| shared-config-playwright | 0 | なし | 0 | なし | なし | なし | 判定不能 | A |
| shared-config-storybook | 0 | なし | 0 | なし | なし | なし | 判定不能 | A |
| shared-config-syncpack | 0 | なし | 0 | なし | なし | なし | 判定不能 | A |
| shared-config-typedoc | 0 | なし | 0 | なし | なし | なし | 判定不能 | A |
| shared-config-typescript | 0 | なし | 0 | なし | なし | なし | 判定不能 | A |
| shared-config-vitest | 0 | なし | 0 | なし | なし | なし | 判定不能 | A |
| template-articles | 1 | なし | 4 | なし | あり | なし | 混在 | E |
| template-dev | 2 | なし | 4 | なし | あり | なし | 混在 | E |
| template-frontend-react_router | 1 | なし | 11 | なし | なし | なし | 判定不能 | E |
| template-ideas | 2 | なし | 9 | なし | あり | あり | 混在 | E |
| template-skills | 2 | なし | 7 | なし | あり | なし | 混在 | E |
| testtodo-app-frontend | 2 | 1 本 | 0 | なし | なし | なし | GitHub ホステッド | D |

棚卸し時点の値。`actions` は 2026-12-07 に `ci-complete`・`validate manifests`・`ai-review / ai-review-gate`・`Cursor Bugbot` の 4 件へ置き換え済み（#445・`required-checks-migration.md`）。

#### 2.2.1 public repo の必須チェック context

- `actions`（9 件。棚卸し時点。2026-12-07 に 4 件へ置き換え済み〔#445〕）: `Cursor Bugbot`、`ai-review / ai-review-gate`、`ai-review / antigravity / post_feedback`、`ai-review / antigravity / preflight`、`ai-review / antigravity / review`、`ai-review / codex / post_feedback`、`ai-review / codex / preflight`、`ai-review / codex / review`、`validate manifests`
- `agent-cli-skills`（15 件）: `Cursor Bugbot`、`JS unit tests`、`JS unit tests shard 1/3`、`JS unit tests shard 2/3`、`JS unit tests shard 3/3`、`Python unit tests`、`Skill structure check`、`codex / post_feedback`、`codex / preflight`、`codex / review`、`lint-docs / commitlint`、`lint-docs / editorconfig-checker`、`lint-docs / lint-docs-complete`、`lint-docs / markdownlint`、`lint-docs / yamllint`
- `agent-reference-skills`（11 件）: `Cursor Bugbot`、`Skill structure check`、`Skill tests (node:test)`、`codex / post_feedback`、`codex / preflight`、`codex / review`、`lint-docs / commitlint`、`lint-docs / editorconfig-checker`、`lint-docs / lint-docs-complete`、`lint-docs / markdownlint`、`lint-docs / yamllint`
- `agent-specialist-skills`（11 件）: `Cursor Bugbot`、`Skill structure check`、`Skill tests (node:test)`、`codex / post_feedback`、`codex / preflight`、`codex / review`、`lint-docs / commitlint`、`lint-docs / editorconfig-checker`、`lint-docs / lint-docs-complete`、`lint-docs / markdownlint`、`lint-docs / yamllint`
- `agent-util-skills`（11 件）: `Cursor Bugbot`、`Skill structure check`、`Skill tests`、`codex / post_feedback`、`codex / preflight`、`codex / review`、`lint-docs / commitlint`、`lint-docs / editorconfig-checker`、`lint-docs / lint-docs-complete`、`lint-docs / markdownlint`、`lint-docs / yamllint`
- `fandhe-ai`（16 件）: `Cursor Bugbot`、`cargo build (linux / aarch64-apple-darwin)`、`cargo build / test (CUDA toolkit 非搭載検証)`、`ci-complete`、`codex / post_feedback`、`codex / preflight`、`codex / review`、`forbidden dependencies check`、`guardrail 2 層検証（REQ-4/REQ-5）`、`rust-ci / cargo clippy`、`rust-ci / cargo deny check`、`rust-ci / cargo fmt --check`、`rust-ci / cargo test`、`rust-ci / rust-base-ci-complete`、`workflow runner policy check`、`検証ゲート（build/test/clippy）`
- `fandhe-auth`（15 件）: `Cursor Bugbot`、`PR title (Conventional Commits)`、`ci-complete`、`codex / post_feedback`、`codex / preflight`、`codex / review`、`deps audit frame (tool install only; checks wired in TASK-680)`、`hook script tests (macOS bash 3.2)`、`hook script tests (macos-latest)`、`hook script tests (ubuntu-latest)`、`make build + make test`、`make check (editorconfig-checker + shellcheck)`、`make it-db-ci (DB integration frame)`、`make lint (rustfmt + clippy + crate-deps)`、`secret scan (tracked files)`
- `fandhe-backend`（27 件）: `Cursor Bugbot`、`WebRTC rebind e2e（standalone crate、#507）`、`actionlint（ワークフロー静的検証）`、`cargo audit / cargo deny (all feature configs)`、`cargo clippy (macos-latest)`、`cargo clippy (ubuntu-latest)`、`cargo clippy (windows-latest)`、`cargo doc`、`cargo fmt --check (macos-latest)`、`cargo fmt --check (ubuntu-latest)`、`cargo fmt --check (windows-latest)`、`cargo llvm-cov（コア行カバレッジ 80% ゲート）`、`cargo test (macos-latest)`、`cargo test (ubuntu-latest)`、`cargo test (windows-latest)`、`ci-complete`、`codex / post_feedback`、`codex / preflight`、`codex / review`、`docs サイトのビルド検証（生成・リンク検査）`、`fuzz smoke（cargo-fuzz、nightly pinned）`、`macOS ジョブの要否判定`、`openapi 2 段階ビルド（gen-openapi --check → cargo build）`、`openapi-typescript 連携パイプライン（schema.d.ts 鮮度検証 → tsc --noEmit）`、`pay-for-what-you-use 検証（cargo tree/geiger・バイナリサイズ）`、`unsafe 追加の検知トリアージ`、`決定的マイクロベンチ（alloc カウンタ、#615）`
- `fandhe-browser`（25 件）: `Cursor Bugbot`、`changes`、`codex / post_feedback`、`codex / preflight`、`codex / review`、`cross-target-check`、`harness-macos`、`harness-ubuntu`、`harness-windows`、`lint-docs`、`rust-features-macos`、`rust-features-ubuntu`、`rust-features-ubuntu-boa`、`rust-features-ubuntu-engines`、`rust-features-windows-boa`、`rust-features-windows-default`、`rust-features-windows-engines`、`rust-lint`、`rust-test-macos`、`rust-test-ubuntu`、`rust-test-ubuntu-engines`、`rust-test-windows`、`servo-host-macos`、`servo-host-ubuntu`、`servo-host-windows`
- `fandhe-container`（21 件）: `Cursor Bugbot`、`bench-regression`、`ci-complete`、`codex / post_feedback`、`codex / preflight`、`codex / review`、`cross-target-check`、`lint-docs / commitlint`、`lint-docs / editorconfig-checker`、`lint-docs / lint-docs-complete`、`lint-docs / markdownlint`、`lint-docs / yamllint`、`platform-ci (ubuntu-latest)`、`platform-ci (ubuntu-latest, cargo-test)`、`platform-ci (ubuntu-latest, integration)`、`platform-ci (ubuntu-latest, real-machine)`、`rust-ci (ubuntu-latest) / cargo clippy`、`rust-ci (ubuntu-latest) / cargo deny check`、`rust-ci (ubuntu-latest) / cargo fmt --check`、`rust-ci (ubuntu-latest) / cargo test`、`rust-ci (ubuntu-latest) / rust-base-ci-complete`
- `fandhe-db`（41 件）: `Cursor Bugbot`、`change-log-oracle`、`change-log-oracle (shard 1)`、`change-log-oracle (shard 2)`、`codex / post_feedback`、`codex / preflight`、`codex / review`、`core-api-check`、`crash-test`、`crash-test-cross-table`、`crash-test-gin-index`、`crash-test-interrupt`、`crash-test-partitioned-dml`、`crash-test-sequence`、`crash-test-temp-table`、`crash-test-unique-index`、`crash-test-view-write`、`cross-check`、`detect-apple`、`detect-changes`、`lint-docs / commitlint`、`lint-docs / editorconfig-checker`、`lint-docs / lint-docs-complete`、`lint-docs / markdownlint`、`lint-docs / yamllint`、`rejection-pin-check`、`rust-ci / cargo clippy`、`rust-ci / cargo deny check`、`rust-ci / cargo fmt --check`、`rust-ci / cargo test`、`rust-ci / rust-base-ci-complete`、`scripts-test`、`simd-codegen-check`、`skip-guard`、`sort-determinism-check`、`test-bundles`、`test-bundles (clippy)`、`test-bundles (engine)`、`test-bundles (wire-server)`、`test-default-build`、`tmp-leak-check`
- `fandhe-edge-model`（29 件）: `Cursor Bugbot`、`ci-complete`、`codex / post_feedback`、`codex / preflight`、`codex / review`、`lint-docs / commitlint`、`lint-docs / editorconfig-checker`、`lint-docs / lint-docs-complete`、`lint-docs / markdownlint`、`lint-docs / yamllint`、`python-ci`、`rust-ci (macos-latest) / cargo clippy`、`rust-ci (macos-latest) / cargo deny check`、`rust-ci (macos-latest) / cargo fmt --check`、`rust-ci (macos-latest) / cargo test`、`rust-ci (macos-latest) / rust-base-ci-complete`、`rust-ci (ubuntu-latest) / cargo clippy`、`rust-ci (ubuntu-latest) / cargo deny check`、`rust-ci (ubuntu-latest) / cargo fmt --check`、`rust-ci (ubuntu-latest) / cargo test`、`rust-ci (ubuntu-latest) / rust-base-ci-complete`、`rust-ci (windows-latest) / cargo clippy`、`rust-ci (windows-latest) / cargo deny check`、`rust-ci (windows-latest) / cargo fmt --check`、`rust-ci (windows-latest) / cargo test`、`rust-ci (windows-latest) / rust-base-ci-complete`、`rust-ci-default-features (macos-latest)`、`rust-ci-default-features (ubuntu-latest)`、`rust-ci-default-features (windows-latest)`
- `fandhe-frontend`（35 件）: `Browser tests (wasm-pack --headless --chrome)`、`Cursor Bugbot`、`Docker image size (REQ-9)`、`Forbid unsafe in core crates (+ wasm-full deny boundary)`、`NPM static asset gate (REQ-12)`、`Perf browser harness smoke (wasm-pack --headless --chrome)`、`REQ-1 raw_html() 検出（clippy disallowed_methods, issue #157）`、`REQ-10 rebuild latency (5s limit)`、`REQ-11 fandhe-frontend-wasm-full bundle gzip size (200KB limit)`、`REQ-3 dependency graph limits (60 packages / depth 6, core zero-dep)`、`REQ-8/REQ-11 glue JS effective LOC limit (10 lines, issues #62/#156)`、`Rust tests: fandhe-frontend-docs-site (issue #2299)`、`Rust workspace tests`、`TASK-4.4 templates/default 型不正コード機械的検出の受け入れ基準検証`、`WASM XSS escape regression (wasm-pack --headless --chrome)`、`check-dep-versions: workspace 内 path+version 併記依存の version 追随検知（issue #657）`、`check-version-bump: published crate source changes require a version bump (issue #638)`、`ci-complete`、`codex / post_feedback`、`codex / preflight`、`codex / review`、`fandhe-frontend-dist-server embedded mode (force-embed)`、`fw gate --project . self-apply: lint_wasm32 (issue #400/#2306)`、`fw gate --project . self-apply: test (issue #400/#2306)`、`fw gate --project . self-apply: type/escape/url/lint/policy (issue #400/#2306)`、`fw new --template app: wasm ビルド込み CSR 完全実体の e2e 検証（issue #411）`、`nodejs target smoke test (fandhe-frontend-wasm-thin, issue #297)`、`rustfmt check (cargo fmt --check, issue #1227)`、`wasm-full feature matrix: baseline (no-default / default / all-features, issue #2328)`、`wasm-full feature matrix: readonly RadioGroup guard without keynav (issue #2328)`、`wasm-full feature matrix: scope features (issue #2328)`、`wasm-full feature matrix: wiring features (issue #2328)`、`wasm32 target clippy (-D warnings, issue #1160)`、`windows target compile check (cfg(not(unix)) branches, PR #1301)`、`x86_64 musl startup smoke (REQ-9)`
- `fandhe-multi-platform`（16 件）: `Cursor Bugbot`、`android NDK/Gradle 導入`、`android クロスビルド`、`android クロスビルド (arm64-v8a)`、`android クロスビルド (armeabi-v7a)`、`android クロスビルド (x86_64)`、`capabilities 対応表の検査`、`cargo clippy`、`cargo clippy (apple)`、`cargo fmt --check`、`cargo test`、`changes`、`ci-complete`、`codex / post_feedback`、`codex / preflight`、`codex / review`
- `fandhe-silicon`（13 件）: `Cursor Bugbot`、`PR title (Conventional Commits)`、`ci-complete`、`codex / post_feedback`、`codex / preflight`、`codex / review`、`hook script tests (macos-latest)`、`hook script tests (ubuntu-latest)`、`make check (editorconfig-checker + shellcheck)`、`make deny (cargo-deny)`、`make verify (fmt + clippy + test)`、`make verify + build-profiles (macos-latest)`、`wasm32 build + size + node (ubuntu-24.04-arm)`
- `fandhe-workshop`（28 件）: `Cursor Bugbot`、`PR title (Conventional Commits)`、`browser test (Chromium)`、`browser test (Chromium, shard 1/4)`、`browser test (Chromium, shard 2/4)`、`browser test (Chromium, shard 3/4)`、`browser test (Chromium, shard 4/4)`、`browser test (Chromium, solo 1)`、`browser test (Chromium, solo 2)`、`browser test (Chromium, solo 3)`、`browser test (Chromium, solo 4)`、`browser test (Chromium, solo 5)`、`browser test (Chromium, solo 6)`、`browser test (Chromium, solo 7)`、`browser test results (Chromium)`、`changes (test-hooks macOS)`、`ci-complete`、`codex / post_feedback`、`codex / preflight`、`codex / review`、`hook script tests (macos-latest)`、`hook script tests (ubuntu-latest)`、`make check (editorconfig-checker + shellcheck)`、`rust build + test (--workspace)`、`rust lint (fmt + clippy + check-deps)`、`rust pack checks (check-*-pack)`、`rust test (core)`、`rust test (others)`
- `template-articles`（4 件）: `Cursor Bugbot`、`codex / post_feedback`、`codex / preflight`、`codex / review`
- `template-dev`（4 件）: `ci-complete`、`codex / post_feedback`、`codex / preflight`、`codex / review`
- `template-frontend-react_router`（11 件）: `Biome (reviewdog)`、`Biome lint & format`、`Build`、`Commitlint`、`E2E Test (Playwright)`、`EditorConfig`、`Knip (unused code)`、`Storybook build`、`Syncpack (dependency consistency)`、`Test`、`TypeScript type check`
- `template-ideas`（9 件）: `Cursor Bugbot`、`codex / post_feedback`、`codex / preflight`、`codex / review`、`rust-ci / cargo clippy`、`rust-ci / cargo deny check`、`rust-ci / cargo fmt --check`、`rust-ci / cargo test`、`rust-ci / rust-base-ci-complete`
- `template-skills`（7 件）: `Cursor Bugbot`、`Skill structure check`、`Skill tests (node:test)`、`codex / post_feedback`、`codex / preflight`、`codex / review`、`lint-docs / lint-docs-complete`

既に `ci-complete` という名前の context を持つ repo がある。repo ごとに独自の集約ジョブを持っているため、
展開時は名前の衝突と中身（`ci-complete/README.md` の判定規則との差）を先に確かめる。

### 2.3 private repo の集計

repo ごとの行は載せない。分類別の件数だけを示す。

| 分類 | 件数 |
|---|---|
| A | 89 |
| B | 0 |
| C | 0 |
| D | 0 |
| E | 26 |
| 取得失敗 | 0 |
| 合計 | 115 |

### 2.4 件数の照合

- public 32 行 + private 115 件 = 147 件
- 参考: 空 repo: 4 / codex-review（旧）参照: 0 / classic 取得失敗: 0 / 他の取得失敗: 0

public の表の行数が public の件数と、private の分類別の合計が private の件数と、その和が総数と、それぞれ一致する。
取得失敗の repo も件数に入れている。

## 3. 難しさの分類

集めた列から、上から順に当てはめて決める。

| 分類 | 条件 | 意味 |
|---|---|---|
| A: 対象外 | 空 repo、または PR の workflow が 0 本 | 集約する対象が無い。workflow ができたときに雛形から入れる |
| B: 易 | PR の workflow が 1 本、必須チェック 0〜1 件（paths 絞り・ai-review・rust-base-ci・E の条件なし） | 雛形の取り込みと必須チェック 1 件の置き換えで済む |
| C: 中 | B・D・E のどれでもない（PR の workflow が 2 本以上、または必須チェック 2〜4 件） | 複数の workflow を `workflow_call` に変えて 1 つの ci.yml から呼ぶ |
| D: やや難 | paths 絞りあり、または rust-base-ci の利用あり（E でない） | paths を `changed-paths` / `allow-skipped` に置き換える設計が要る（rust-base-ci の `skip-globs` / `affected-mode` を含む） |
| E: 難 | ai-review の利用あり、必須チェック 5 件以上、runner が混在・self-hosted、classic protection の必須チェックあり、のどれか | 別系統の必須チェック（`ai-review / ai-review-gate` など）を残す判断、runner の確認、ruleset への移行が要る |
| 取得失敗 | 分類に要る項目のどれかが取得失敗 | 再取得してから分類する |

## 4. 展開順の案と理由

今回の集計では、public に B と C が無く、private にも B〜D が無い（private は A と E だけ）。
このため、易しい順の標準形（B → C → D → E）をそのままは使えず、E の中を件数で分けて進める。

1. **public の D（`testtodo-app-frontend`）**
   - 理由: 必須チェック 0 件・GitHub ホステッド・ai-review なしで、戻すのが最も易しい。paths 絞り（`changed-paths` /
     `allow-skipped`）の置き換え設計を、影響の小さい repo で先に確かめられる。fork PR を含めて公開の PR で追える
2. **public の E のうち必須チェックが少ない repo（表の件数が 11 件以下）**
   - 対象: `template-dev`・`template-articles`・`template-skills`・`template-ideas`・`template-frontend-react_router`・
     `agent-reference-skills`・`agent-specialist-skills`・`agent-util-skills`
   - 理由: ai-review の gate（`ai-review / ai-review-gate` など）を ci-complete と別系統で残す 4 件構成を、小さい repo で確かめる。
     `template-dev` は既に `ci-complete` の context を持つので、衝突と判定規則の差を最初に洗い出せる。
     `template-ideas` は rust-base-ci を使うので Rust の確認にも使える
3. **public の E のうち残り（必須チェックが 12 件以上の 12 repo。うち 20 件以上が 7 repo）**
   - 理由: 2 で固めた構成を、workflow の本数・OS の組み合わせが多い repo に当てはめる。
     matrix のジョブ名が必須チェックに直接入っているため、集約ジョブへ寄せる効果が最も大きい一方、置き換えの漏れも起きやすい
4. **private の E（件数は 2.3 節）**
   - 理由: self-hosted runner（`gha-pool`）上で `jq` が使えることの確認が要る。private の ruleset が Free では効かない
     制約（`docs/free-org.md`）も確かめてから進める。public の E で構成が固まった後に行う
5. **A（public・private とも）は展開しない**
   - 理由: 集約する対象が無い。新しく workflow を作るときに、雛形から入れる

この repo（`actions`）は Phase 1 で先行して置き換えるため、順序には含めない。

パイロットの候補（Rust の repo と private の repo を 1 件ずつ以上、という条件に合うもの）:

- Rust の public: `template-ideas`（rust-base-ci を使う。必須チェックは 9 件で、public の Rust のうち最小）
- private: 今回の集計に private の B〜D は無いので、E のうち必須チェックが最も少ない 1 件から選ぶ。
  どの repo かは 5 節の手順を手元で実行して決める（この文書には書かない）

## 5. 手元で同じ集計を出す手順

読み取りだけで動く。repo 名は表に書いたものを、private は各自が `gh repo list` で得たものを使う。
出力先は `mktemp -d` が返すディレクトリにし、**結果（特に private の行）はコミットしない**。
必要なもの: `gh`（org の repo を読める権限）・`python3`（PyYAML）。

```bash
out=$(mktemp -d)
# 下の 2 つのスクリプトを $out/inventory.py と $out/summarize.py に保存してから実行する
python3 -I "$out/inventory.py" Fandhe-AI "$out"      # $out/rows.json を作る
python3 -I "$out/summarize.py" "$out"                # public の表・private の件数・照合を出す
# 終わったら $out を削除する
```

取得に使うのは GET と GraphQL の query だけ。ruleset・branch protection・設定は変えない。
1 回の実行で repo ごとに GraphQL を 1 回、REST を 2 回呼ぶ。

`inventory.py`:

```python
# usage: python3 -I inventory.py <org> <outdir>
# 読み取りだけ（gh api の GET と GraphQL query）。結果は <outdir>/rows.json に書く。
import json, subprocess, sys, time, re
from concurrent.futures import ThreadPoolExecutor
import yaml

ORG, OUT = sys.argv[1], sys.argv[2]
FAIL = "取得失敗"
HOSTED = re.compile(r"^(ubuntu|macos|windows)-")
SELF = ("self-hosted", "gha-pool")
Q = """query($o:String!,$n:String!){repository(owner:$o,name:$n){
 object(expression:"HEAD:.github/workflows"){... on Tree{entries{name type
 object{... on Blob{text isTruncated}}}}}}}"""


def gh(args, tries=4):
    for i in range(tries):
        p = subprocess.run(["gh"] + args, capture_output=True, text=True)
        if p.returncode == 0:
            return 200, p.stdout
        err = p.stderr + p.stdout
        m = re.search(r"HTTP (\d{3})", err)
        code = int(m.group(1)) if m else 0
        if code == 404:
            return 404, ""
        if code == 403 and "rate limit" not in err.lower():
            return 403, ""
        time.sleep(5 * (i + 1))
    return 0, ""


def classify_runner(v):
    out = set()
    for x in (v if isinstance(v, list) else [v]):
        if isinstance(x, dict):
            x = x.get("labels", x.get("group", ""))
        for s in (x if isinstance(x, list) else [x]):
            s = str(s)
            if "${{" in s:
                out.add("?")
            elif any(k in s for k in SELF):
                out.add("self")
            elif HOSTED.match(s):
                out.add("hosted")
            else:
                out.add("?")
    return out


def analyze(text):
    d = yaml.safe_load(text)
    if not isinstance(d, dict):
        raise ValueError("not a mapping")
    on = d.get("on", d.get(True))  # YAML 1.1 では on が True になる
    if isinstance(on, str):
        evs, cfg = [on], {}
    elif isinstance(on, list):
        evs, cfg = on, {}
    elif isinstance(on, dict):
        evs, cfg = list(on), on
    else:
        evs, cfg = [], {}
    pr = [e for e in evs if e in ("pull_request", "pull_request_target")]
    paths = any(isinstance(cfg.get(e), dict) and
                ("paths" in cfg[e] or "paths-ignore" in cfg[e]) for e in pr)
    kinds, ai, rust, old = set(), False, False, False
    for j in (d.get("jobs") or {}).values():
        if not isinstance(j, dict):
            continue
        u = str(j.get("uses", ""))
        if u.startswith("Fandhe-AI/actions/.github/workflows/ai-review"):
            ai = True
        if u.startswith("Fandhe-AI/actions/.github/workflows/codex-review"):
            old = True
        if u.startswith("Fandhe-AI/actions/.github/workflows/rust-base-ci.yml"):
            rust = True
        if "runs-on" in j:
            kinds |= classify_runner(j["runs-on"])
        if u:
            w = j.get("with") if isinstance(j.get("with"), dict) else {}
            given = [k for k in ("runner-label", "runner", "post-feedback-runner")
                     if str(w.get(k, "")) != ""]
            for k in given:
                kinds |= classify_runner(w[k])
            # runner を入力で指定しない reusable workflow は、呼び出し先の既定で決まる。
            # ai-review は provider が codex/claude/gemini/antigravity なら self-hosted（同名ラベル）、
            # ai-review-multi は codex・antigravity を self-hosted で回す。
            # 既定を解決できない reusable job は判定不能（"?"）に倒す。
            if "runner" not in given and "runner-label" not in given:
                if u.startswith("Fandhe-AI/actions/.github/workflows/ai-review-multi"):
                    kinds.add("self")
                elif u.startswith("Fandhe-AI/actions/.github/workflows/ai-review"):
                    kinds.add("self" if w.get("provider") in
                              ("codex", "claude", "gemini", "antigravity") else "?")
                else:
                    kinds.add("?")
    if "self" in kinds:
        kinds.discard("?")  # linux / x64 等の補助ラベルや式があっても、self-hosted が見えたらそちらへ倒す
    return bool(pr), paths, ai, rust, old, kinds


def collect(r):
    name = r["name"]
    default = (r.get("defaultBranchRef") or {}).get("name")
    row = {"repo": name, "visibility": r["visibility"].lower(), "empty": False}
    if r["isEmpty"] or not default:
        row["empty"] = True
        return row
    st, out = gh(["api", "graphql", "-f", f"query={Q}", "-f", f"o={ORG}", "-f", f"n={name}"])
    wf = FAIL
    if st == 200:
        try:
            obj = json.loads(out)["data"]["repository"]["object"]
            ents = [e for e in (obj or {}).get("entries", []) if e["type"] == "blob"
                    and e["name"].endswith((".yml", ".yaml")) and e["object"]]
            n = paths = 0
            ai = rust = old = bad = False
            kinds = set()
            for e in ents:
                if e["object"].get("isTruncated"):
                    bad = True
                    continue
                try:
                    p, pa, a, ru, o, k = analyze(e["object"]["text"])
                except Exception:
                    bad = True
                    continue
                if p:
                    n += 1
                    paths += pa
                ai |= a
                rust |= ru
                old |= o
                kinds |= k
            if "self" in kinds:
                kinds.discard("?")
            if not bad:
                wf = {"prs": n, "paths": paths, "ai": ai, "rust": rust, "old": old,
                      "runner": ("判定不能" if not kinds or "?" in kinds else
                                 "混在" if len(kinds) > 1 else
                                 "self-hosted" if "self" in kinds else "GitHub ホステッド")}
        except Exception:
            wf = FAIL
    row["wf"] = wf
    st, out = gh(["api", f"repos/{ORG}/{name}/rules/branches/{default}"])
    rc = FAIL
    if st == 404:
        rc = []  # ruleset なし = 必須チェックなし
    elif st == 200:
        try:
            rc = sorted({c["context"] for x in json.loads(out)
                         if x.get("type") == "required_status_checks"
                         for c in x["parameters"]["required_status_checks"]})
        except Exception:
            rc = FAIL
    row["required"] = rc
    st, out = gh(["api", f"repos/{ORG}/{name}/branches/{default}/protection/required_status_checks"])
    if st == 404:
        row["classic"] = "なし"
    elif st == 200:
        j = json.loads(out)
        row["classic"] = "あり" if j.get("contexts") or j.get("checks") else "なし"
    else:
        row["classic"] = FAIL
    return row


def level(r):
    if r["empty"]:
        return "A"
    w, rc = r["wf"], r["required"]
    if FAIL in (w, rc, r["classic"]):
        return FAIL
    if w["prs"] == 0:
        return "A"
    if w["ai"] or w["old"] or len(rc) >= 5 or w["runner"] in ("混在", "self-hosted") or r["classic"] == "あり":
        return "E"
    if w["paths"] or w["rust"]:
        return "D"
    if w["prs"] == 1 and len(rc) <= 1:
        return "B"
    return "C"


repos = json.loads(subprocess.run(
    ["gh", "repo", "list", ORG, "--no-archived", "--limit", "1000",
     "--json", "name,visibility,isEmpty,defaultBranchRef"],
    capture_output=True, text=True, check=True).stdout)
with ThreadPoolExecutor(4) as ex:
    rows = list(ex.map(collect, repos))
for r in rows:
    r["class"] = level(r)
rows.sort(key=lambda r: r["repo"])
json.dump(rows, open(f"{OUT}/rows.json", "w"), ensure_ascii=False, indent=1)
```

`summarize.py`:

```python
# usage: python3 -I summarize.py <outdir>   （<outdir>/rows.json を読んで Markdown を標準出力へ）
import json, sys
from collections import Counter

rows = json.load(open(f"{sys.argv[1]}/rows.json"))
FAIL = "取得失敗"
pub = [r for r in rows if r["visibility"] == "public"]
pri = [r for r in rows if r["visibility"] == "private"]


def cell(r):
    if r["empty"]:
        return ["空 repo"] + ["-"] * 6
    w, rc = r["wf"], r["required"]
    if w == FAIL:
        wcols = [FAIL] * 5
    else:
        wcols = [str(w["prs"]), f'{w["paths"]} 本' if w["paths"] else "なし",
                 "codex-review（旧）" if w["old"] else "あり" if w["ai"] else "なし",
                 "あり" if w["rust"] else "なし", w["runner"]]
    n = FAIL if rc == FAIL else str(len(rc))
    return [wcols[0], wcols[1], n, r["classic"], wcols[2], wcols[3], wcols[4]]


print("## public")
print("| repo | PR の workflow 数 | paths 絞り | 必須チェック 件数 | classic | ai-review | rust-base-ci | runner | 分類 |")
print("|---|---|---|---|---|---|---|---|---|")
for r in pub:
    c = cell(r)
    print("| " + " | ".join([r["repo"]] + c + [r["class"]]) + " |")
print()
print("## public の必須チェック context")
for r in pub:
    req = r.get("required", [])
    if isinstance(req, list) and req:
        print(f'- `{r["repo"]}`（{len(req)} 件）: ' + "、".join(f"`{x}`" for x in req))
print()
print("## private")
cnt = Counter(r["class"] for r in pri)
for k in ["A", "B", "C", "D", "E", FAIL]:
    print(f"| {k} | {cnt.get(k, 0)} |")
print(f"| 合計 | {len(pri)} |")
print()
print("## 照合")
print(f"public {len(pub)} 行 + private {len(pri)} 件 = {len(rows)} 件")
print("空 repo:", sum(r["empty"] for r in rows),
      "/ codex-review（旧）参照:", sum(1 for r in rows if r.get("wf") not in (None, FAIL) and r["wf"]["old"]),
      "/ classic 取得失敗:", sum(1 for r in rows if r.get("classic") == FAIL),
      "/ 他の取得失敗:", sum(1 for r in rows if FAIL in (r.get("wf"), r.get("required"))))
```

## 6. repo ごとの展開手順

本 repo（`actions`）の移行（導入は #458、置き換えは `required-checks-migration.md`）を、repo 固有の値を
プレースホルダにして一般化したもの。`<owner>/<repo>`・`<ruleset id>`・`<default branch>` は repo ごとに置き換える。
private repo の名前・値・確認票はこの文書（public）に書かない。

### 6.0 進め方と役割

- 1 repo ずつ、次の順で進める: (1) ci.yml の導入 PR → (2) 実 PR で報告を確かめる → (3) ruleset の置き換え（人） → (4) 後片付けの PR
- (3) より前に (1) をマージする。逆にすると、まだ報告されない必須チェックを待って全 PR が止まり、
  bypass できる人がいない repo では誰もマージできない
- 必須チェックは **repo の ruleset** で設定する。org の ruleset は使わない（Free には無い。また implement-issue-tree の G0 は
  org から継承した ruleset を辞退するため、`ci-complete` をまだ持たない repo も止まる）
- ruleset の変更（PUT / POST / DELETE）は組織のオーナー（人）が行う。自動化・エージェントは書き込み系コマンドを実行しない
- 本 repo の値を固定した版は `required-checks-migration.md`

### 6.1 事前の調査（読み取りだけ）

1. 対象 repo の分類（3 節）と 2 節の表の行を確かめる
2. 今の必須チェックを調べる。

   ```bash
   gh api repos/<owner>/<repo>/rulesets
   gh api repos/<owner>/<repo>/rulesets/<ruleset id> --jq '.rules[]|select(.type=="required_status_checks")|.parameters'
   gh api repos/<owner>/<repo>/rules/branches/<default branch>
   gh api repos/<owner>/<repo>/branches/<default branch>/protection/required_status_checks   # 404 は classic の保護なし
   ```

3. 各必須 context が、どの workflow のどの job 名から出ているかの対応表を作る（列: `発行元 workflow`・`job 名`・
   `置き換え後: 残す / 外す / 足す`。形は `required-checks-migration.md` 1 節）
4. PR で走る workflow ごとに、`on`（`pull_request` / `pull_request_target`・paths・types・branches）・`concurrency`・
   `permissions`・使う secrets を一覧にする
5. `name: ci-complete` の job が既にないかを確かめる（同名の context が 2 件報告されないように。
   4 節のとおり `template-dev` は既に `ci-complete` の context を持つ）
6. private repo の self-hosted runner で `jq` が使えるかを確かめる（`ci-complete` の前提）。private repo は Free では
   ruleset が効かない可能性がある（`free-org.md` の「推測」）。確認票の備考に記録する
7. 分岐を決める。

   | 分岐 | 状態 | 6.5 の手順 |
   |---|---|---|
   | a | repo の ruleset に `required_status_checks` がある | 置き換え |
   | b | ruleset はあるが必須チェックの rule が無い | rule を足す |
   | c | ruleset が無い | 新しく作る |
   | d | 必須チェックが classic branch protection にある | この手順は ruleset だけを扱う。ruleset へ移すかを先に決め、決まるまで進めない（確認票に記録） |

### 6.2 雛形の取り込み（導入 PR）

`ci-complete/README.md` のセットアップ節を前提に、`ci-complete/templates/ci.yml` を `.github/workflows/ci.yml` に置く
（既に `ci.yml` がある repo は、名前を変えるか中身を統合するかを決める）。`on.pull_request.branches` は必須にする
ブランチ 1 本にし、paths は付けない。既存の PR 向け workflow は次のように寄せる。

1. `on` を `workflow_call` だけにする（`pull_request` と paths を外す）。paths で絞っていた範囲は、
   `changes` ジョブの `changed-paths` の `skip-globs`（除外型）と `allow-skipped` に移す
2. `ci.yml` から `uses: ./.github/workflows/<file>.yml` と `if: needs.changes.outputs.<id> != 'false'` で呼ぶ。
   `== 'true'` は output が欠けたときに skip され fail-open になるので使わない。
   部品を足すときは 4 か所（`changes` の step・outputs・skipped の一覧・`ci-complete` の needs）を揃える
3. **check 名が変わる**。呼ばれた workflow の check は `<呼び出し側の job id> / <job 名>` になる。
   今の必須 context を出している workflow を寄せると、その context は報告されなくなる
4. 呼ばれる側の `permissions` は、呼び出し側の job が渡した範囲を超えられない。`id-token: write`・`pull-requests: write`
   などは呼び出し側の job に書く。secrets は `secrets:` で明示して渡す（`inherit` を使うかは repo で判断）
5. `pull_request_target` の workflow は寄せない（権限の文脈が違う）。別系統の必須チェックとして残すかを 6.1 の表で決める
6. 必須 context の名前を保ちたい workflow（本 repo の `validate manifests` など）は `ci.yml` から呼ばず、別系統として残す
7. **今の必須 context を出している workflow の移行期間の扱い**: 導入 PR ではその workflow の `pull_request` トリガーを残し、
   `ci.yml` からも呼ぶ（二重に走ることを受け入れる）。`pull_request` を外すのは置き換えの後の後片付け PR（6.5）。
   導入 PR で外すと旧 context が報告されず、導入 PR 自身も含めて全 PR がマージできなくなる
8. **concurrency の group 名**:
   - `ci.yml` の group（雛形は `ci-${{ github.ref }}`）と、呼ばれる workflow の group を同じ名前にしない（deadlock・取り消しの原因になる）
   - 呼ばれる workflow の中の `${{ github.workflow }}` は呼び出し側の名前に解決される。
     `${{ github.workflow }}-${{ github.ref }}` のような group は呼び出し側と同名になりうる
   - 移行期間に `pull_request` で単独でも動く workflow は、単独の run と `ci.yml` から呼ばれた run が
     同じ group を共有して互いに取り消し合わないようにする。呼ばれた側の `github.event_name` は呼び出し元を引き継ぐ
     ため、単独の run と呼ばれた run のどちらも `pull_request` になり、`event_name` では分けられない。
     呼ばれる側の concurrency を外して `ci.yml` 側だけで取り消す（本 repo もこの方法。#458）
   - 後片付けの後は、呼ばれる workflow は concurrency を持たない形に揃える
9. main への push は、雛形どおり `ci.yml` の `push` で全部を実行するか、本 repo のように別の workflow
   （`main-full-check.yml`）で全部を呼ぶかを決める。`pull_request` の `types` を `[opened, synchronize, reopened]` に
   絞る選択肢もある（本文の編集で重複実行しない代わりに、base の付け替えでは再実行されない）
10. 導入 PR の時点では ruleset を変えない

### 6.3 実 PR で `ci-complete` の報告を確かめる

次の PR で確かめ、番号を確認票に書く。

- 部品が走る PR（対象のパスを変える）
- 全部品が skip になる PR（対象外のパスだけを変える。`allow-skipped` の経路）
- 推奨: 部品をわざと失敗させる draft PR で、`ci-complete` が `failure` になること（fail-closed の確認。確かめたら閉じる）

```bash
gh api repos/<owner>/<repo>/commits/<head sha>/check-runs \
  --jq '.check_runs[]|select(.name=="ci-complete")|{app:.app.id,conclusion}'
```

`app` が 15368（GitHub Actions）、`conclusion` が期待どおり、`ci-complete` の行がちょうど 1 件であること
（2 件なら同名の job がある）。続けて、open PR の head に `ci-complete` があるかを確かめる。

```bash
gh pr list --repo <owner>/<repo> --state open --json number,headRefOid
```

無い PR は、置き換えの後、base の取り込みか push で再実行させるまでマージできない。
dependabot・fork の PR で、呼ばれる側の permissions（`id-token: write` など）が startup failure を起こさないかも確かめる。

### 6.4 aggregateChecks（implement-issue-tree を回す repo だけ）

- skills-update で aggregateChecks 対応の implement-issue-tree が届いていることを確かめる。
  届くまでは autoMerge が `client-only` で止まりうるので、置き換えを待つか手動マージで運用する。

  ```bash
  git grep -c aggregateChecks origin/<default branch> -- .agents/skills/implement-issue-tree/references/args-reference.md
  ```

  出力が 1 以上なら届いている
- args の宣言の形: `[{"name":"ci-complete","path":".github/workflows/ci.yml","sha":"<blob sha>"}]`。
  別系統の集約チェック（例: `ai-review / ai-review-gate`）を残す repo は、その workflow の宣言も足す（最大 10 件）
- sha は、人が「集約ジョブが needs に全ジョブを並べ、`if: always()` で判定している」と読んで確かめた版の
  `git rev-parse origin/<default branch>:.github/workflows/ci.yml`。文書には固定で書かない。workflow を変えたら読み直して書き直す
- 残るリスク: needs の網羅は機械では検証しない（人の確認が根拠）。呼び先の reusable workflow は宣言した sha では固定されない。
  `.github/workflows` を変える PR では除外が効かない。詳細は upstream の args-reference の aggregateChecks 節

### 6.5 ruleset の置き換えと戻し（人の作業）

`required-checks-migration.md` 3〜5 節を一般化したもの。

作業用の準備。リポジトリの外に作り、`set -x` は使わず、終わったら `rm -rf "$work"`。以降は同じシェルで続ける。

```bash
umask 077
work=$(mktemp -d)
repo=<owner>/<repo>
rid=<ruleset id>   # 分岐 c（ruleset が無い）では不要
branch=<default branch>
strict=true   # 本節末尾の「strict」の判断で true か false に決める。分岐 a・b・c すべての jq が使う
```

置き換え後の必須チェックは `$work/checks.json` に配列で書く。残す context の `integration_id` は GET で得た値をそのまま使い、
Any source（`integration_id` なし）にしない（同名の check での偽装を防ぐ）。

```json
[{"context":"ci-complete","integration_id":15368}]
```

**分岐 a（置き換え）**

1. 保存。変更前の ruleset を保存して sha256 を控える。

   ```bash
   gh api "repos/$repo/rulesets/$rid" > "$work/before.json"
   jq -e 'has("bypass_actors")' "$work/before.json"
   shasum -a 256 "$work/before.json"
   ```

   `jq -e` が失敗（admin 権限のない認証で bypass_actors が取れていない）なら中止する。PUT で bypass_actors を消さないため。
   6.1 の表と GET の内容が食い違うときも中止する。

2. 本文を作る。context は jq に直書きせず `checks.json` から渡す。`strict` は作業用の準備で代入した値を使う。

   ```bash
   jq --argjson strict "$strict" --slurpfile checks "$work/checks.json" '
     {name, target, enforcement, conditions, bypass_actors,
      rules: [ .rules[] | del(.id) ]}
     | .rules |= map(if .parameters == null then del(.parameters) else . end)
     | .rules |= map(
         if .type == "required_status_checks" then
           .parameters.strict_required_status_checks_policy = $strict
           | .parameters.required_status_checks = $checks[0]
         else . end)
   ' "$work/before.json" > "$work/after-body.json"
   ```

3. 差分を確かめる。変わるのが `required_status_checks` の配列（と strict）だけであること。

   ```bash
   jq 'del(.rules[]|select(.type=="required_status_checks"))' "$work/after-body.json" | jq -S . > "$work/a.json"
   jq '{name, target, enforcement, conditions, bypass_actors, rules: [.rules[]|del(.id)]}
       | .rules |= map(if .parameters == null then del(.parameters) else . end)
       | del(.rules[]|select(.type=="required_status_checks"))' "$work/before.json" | jq -S . > "$work/b.json"
   diff "$work/b.json" "$work/a.json" && echo "他の rule・条件に差なし"
   jq -S '.rules[]|select(.type=="required_status_checks")' "$work/after-body.json"
   ```

4. 1 回の PUT で差し替える（追加と削除を分けない）。

   ```bash
   gh api -X PUT "repos/$repo/rulesets/$rid" --input "$work/after-body.json"
   ```

5. 反映を確かめる。どちらの出力も意図どおりで、同じであること。

   ```bash
   gh api "repos/$repo/rulesets/$rid" --jq '.rules[]|select(.type=="required_status_checks")|.parameters'
   gh api "repos/$repo/rules/branches/$branch" --jq '.[]|select(.type=="required_status_checks")|.parameters'
   ```

6. 確認の PR。6.3 の skip する PR・しない PR を 1 件ずつマージできることを確かめる。
   autoMerge を回した場合は G0 の結果（通過したか、止まったときの reason と detail）を記録する。

**分岐 b（rule が無い）**: 手順 1・3〜6 は a と同じ。手順 2 の jq は、末尾へ rule を足す形にする。

```bash
jq --argjson strict "$strict" --slurpfile checks "$work/checks.json" '
  {name, target, enforcement, conditions, bypass_actors, rules: [ .rules[] | del(.id) ]}
  | .rules |= map(if .parameters == null then del(.parameters) else . end)
  | .rules += [{type:"required_status_checks",
                parameters:{strict_required_status_checks_policy:$strict,
                            required_status_checks:$checks[0]}}]
' "$work/before.json" > "$work/after-body.json"
```

手順 3 の `diff` は、`required_status_checks` の rule を両側で除くので、足した rule 以外に差がないことの確認になる。
戻しは下の手順で、保存した本文を PUT する。

**分岐 c（ruleset が無い）**: 必須チェックの rule だけを持つ ruleset を新しく作る。作った id を控える。

```bash
jq -n --argjson strict "$strict" --slurpfile checks "$work/checks.json" '
  {name:"main-protection", target:"branch", enforcement:"active",
   conditions:{ref_name:{include:["~DEFAULT_BRANCH"],exclude:[]}},
   rules:[{type:"required_status_checks",
           parameters:{strict_required_status_checks_policy:$strict,
                       required_status_checks:$checks[0]}}]}
' > "$work/create-body.json"
gh api -X POST "repos/$repo/rulesets" --input "$work/create-body.json"
```

戻しは `gh api -X DELETE "repos/$repo/rulesets/<作った id>"`。

**strict**: `required-checks-migration.md` 6 節の判断材料を見て、repo ごとに人が決め、理由を確認票に書く。

**戻しの手順（分岐 a・b）**: 戻す条件の例は、`ci-complete` が報告されず全 PR が止まった／G0 で想定外に止まり続ける／
誤った配列で保存した。戻しても `ci.yml` は動き続ける。

```bash
shasum -a 256 "$work/before.json"   # 控えた値と一致しなければ戻しに使わない
jq '{name, target, enforcement, conditions, bypass_actors, rules: [.rules[]|del(.id)]}
    | .rules |= map(if .parameters == null then del(.parameters) else . end)' \
  "$work/before.json" > "$work/restore-body.json"
gh api -X PUT "repos/$repo/rulesets/$rid" --input "$work/restore-body.json"
```

その後、手順 5 のコマンドで元どおりになったことを確かめる。

**後片付けの PR（置き換えの後）**: 6.2 の手順 7 で残した `pull_request` トリガーを外し、concurrency を整理する。
外した後の PR でも `ci-complete` が報告されることを 6.3 のコマンドで確かめる。

## 7. 確認票

- 記入先: 対象 repo の作業 Issue（またはその repo の展開の Issue）へのコメント。
  **private repo の確認票は本 repo（public）に書かない**。トークン・画面の写しは書かない
- 本 repo（`actions`）の確認票は `required-checks-migration.md` 7 節を使う（二重管理しない）

| 項目 | 記入 |
|---|---|
| repo 名 | |
| 分類（3 節）と分岐（6.1 の a〜d） | |
| 導入した PR の番号（ci.yml） | |
| 確認に使った PR の番号（部品が走る PR／全部 skip の PR／わざと失敗させる PR） | |
| 置き換えた日時（JST） | |
| 変更前の ruleset の id と sha256（分岐 c は「新規作成」と作った id） | |
| 置き換え前の必須チェック（context と integration_id） | |
| 置き換え後の必須チェック（GET の結果の context と integration_id） | |
| strict の値と理由 | |
| aggregateChecks に宣言した path・sha と確かめた日（implement-issue-tree を回さない repo は「対象外」） | |
| implement-issue-tree の autoMerge で G0 を通ったか（通過／不通過と reason・detail／未実施） | |
| 後片付けの PR の番号 | |
| 戻しをしたか（日時と理由） | |
| 備考（private で ruleset が効かない疑い・self-hosted の jq 確認など） | |
