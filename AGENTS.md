# AGENTS.md

## 文書の位置づけ

本リポジトリで作業するすべての AI エージェント・人間レビュアーが共通で用いるレビュー観点集。
AI による PR 自動レビュー（`.github/workflows/ai-review-self.yml`。本リポジトリ自身の
ai-review-multi reusable workflow を呼び出す self wrapper）は、PR の base コミットの本ファイルを
レビュー基準として読む。運用ガイドの正は `CLAUDE.md`、実装規約の詳細は `.claude/rules/`
（`coding-actions.md` / `security.md`）と `docs/`（`runner-policy.md`）・
`ai-review/docs/`（`runner-exception.md`）を参照し、本書は重複させずレビュー判定基準に絞る。

本リポジトリは **Fandhe-AI Organization 全体の CI 基盤（Composite Action・reusable
workflow）**であり、消費側リポジトリは `@latest` で本リポジトリを参照する。ここでの欠陥・
権限過剰・インジェクション経路は組織内すべての CI へ伝播するため、通常のリポジトリより
厳しい基準でレビューする。

## 優先度の定義

| 優先度 | 意味 | 扱い |
|--------|------|------|
| P0 | マージブロック。消費側 CI への脆弱性・資格情報漏えいの伝播に直結 | 修正までマージ不可 |
| P1 | 強く推奨。実装規約・runner 方針・README 規約への違反 | 原則修正してからマージ |
| P2 | 提案。可読性・保守性・ドキュメント整備の改善 | 任意（コメントのみ） |

### 受容済み残留リスク（オーナー判断）の扱い

セキュリティ上の残留リスクに関する指摘は**抑止しない**。該当する欠陥・弱体化は
従来どおり finding として必ず報告する。そのうえで、以下の**すべて**を満たす指摘に
限り、priority を **P2（advisory・非ブロック）**として報告し、detail に README の
受容記載への参照を含める（受容するかどうか・マージするかどうかの最終判断は、
CI をブロックせず人間のオーナーに委ねる）:

1. 対象コンポーネントの README（複数のコンポーネントにまたがる本リポジトリの必須チェックの
   構成は、リポジトリ直下の `README.md`）に「受容済み残留リスク」としてオーナー判断（日付付き）で
   明文化されており、その記載が**マージ前から PR の base コミットに存在し**、当該リスクと
   設計を**具体的に特定している**（包括的・白紙委任的な事前承認は根拠にならない）。
   当該 PR 自身が追記・改変した受容記載は根拠にしない（PR による自己承認の防止。
   受容を新設・拡張する場合は README 改訂の PR を先にレビュー・マージする）
2. 判定不能時に安全側へ倒す fail-closed 構造そのものは維持されている
   （fail-open 化は従来どおり P0。例外は「リポジトリ固有の観点」の「ai-review の local-llm の
   結果が出ないときは『未実施』として通し、参考モードでは止めない設計」の項と、「ai-review の provider を変数で
   1 つだけ一時的に外す設計」の項と、「ai-review のブロック対象の priority を変数で変える設計」の項〔変数でブロック対象から
   外した P1〜P3 の指摘で止めないこと。誤った値は従来どおり安全側〕で、オーナーが名指しで定めたもの）
3. リスクを行使できる主体が「対象リポジトリへ push できる主体」に限定される
   （fork PR・外部者へ攻撃面が広がる変更は対象外で、従来どおり P0。例外は「リポジトリ
   固有の観点」の「必須チェックを通常の pull_request の run で効かせる設計」の項と、
   「`gha-light-public` を ai-review の gate などと軽量のジョブで共有する設計」の項〔行使できる主体を、
   許可リストの public リポジトリへ PR を作れる collaborator と Dependabot まで広げる。外部の fork PR は含まない〕で、
   オーナーが名指しで定めたもの）

受容記載と実装の乖離・受容範囲を超える弱体化・上記条件を欠く指摘は従来どおり
P0/P1 とする。受容記載そのものの妥当性への懸念も P2 で報告してよい。
個別の受容済みリスクは「リポジトリ固有の観点」に列挙する。

## 1. セキュリティ観点（重点）

- **テンプレート式インジェクション（P0）**: `${{ inputs.* }}` / `${{ github.event.* }}` 等を
  `run:` 本文・workflow command 行へ直接埋め込まない。必ず `env:` 経由でシェル変数へ渡し
  `"${VAR}"` で参照する（`.claude/rules/security.md`）。ユーザー由来の値を `::notice::` 等の
  workflow command 行と同一行に展開する変更も P0
- **アクション参照（P0 / 対象は第三者のみ）**: 本リポジトリ内で `uses:` する
  **第三者の** action・reusable workflow はコミット SHA 固定とする（`@main` / タグ参照への
  緩和は P0）。CLI・npm パッケージのバージョンも固定する（可動 latest の導入は P1）。
  **`Fandhe-AI/actions`（自リポジトリ）への参照は例外で、可変タグ `@latest` を使う**
  （オーナー判断。pin の手動更新コストを避けるための組織方針であり、`@latest` への
  統一を指摘しない）。`latest` は `.github/workflows/move-latest-tag.yml` が main への
  push ごとに付け替える。`crates-release.yml` の呼び出し側も `@latest` で、例外は無い（2026-12-06 の
  40 桁 SHA 固定の例外は 2026-12-11 のオーナー判断で撤回。`docs/crates-release.md` §7.2）
- **権限最小化（P0/P1）**: ジョブ・ステップの `permissions` は必要最小限を明示する。
  `write` 権限の追加・`GITHUB_TOKEN` で足りる箇所への PAT 要求・secrets の注入範囲拡大は
  根拠なしなら P0、根拠付きでも要精査（P1）
- **fork PR・信頼境界（P0）**: `pull_request_target` 等 secrets が露出するトリガーの追加、
  ai-review の fork PR 実行拒否・fail-closed 検証（sudo 不在検証・2 段 gate 等）の
  弱体化は P0。レビュー制御ファイルを PR の checkout（改変可能側）から読む構成への
  後退（base 参照化の解除）も P0
- **トークンの後始末（P0）**: remote URL・git config へトークンを埋め込む処理は
  `trap ... EXIT` で確実に復元する。トークンをログ（`echo` / `set -x`）へ出さない
- **runner 方針の準拠（P1）**: `docs/runner-policy.md`（public = GitHub ホステッド /
  private = self-hosted、ai-review の review ジョブのみ self-hosted 例外。本 org の public の軽量のジョブは §3 の条件で
  `gha-light-public` 可〔2026-12-10〕）に反する
  runner 既定値・例外拡大は、方針文書の更新を伴わない限り P1

## 2. アーキテクチャ・設計整合の観点

- **形態の選択（P1）**: 単一ジョブ・単純ステップ列は Composite Action（`<name>/action.yml` +
  `README.md`、bash + `gh` CLI のみ・Docker/Node.js ランタイム不使用）、複数ジョブ・
  runner 選択・permissions 分離を要するものは reusable workflow
  （`.github/workflows/*.yml` + 付随ファイルは `<name>/` ディレクトリ）とする。
  この区分に反する実装は指摘する
- **bash 実装規約（P1）**: 各 `run:` は `shell: bash` 明示 + `set -euo pipefail`。
  ステップ間の値渡しは `$GITHUB_OUTPUT`（複数行は heredoc デリミタ）。配列は
  `"${arr[@]}"` 展開で空配列でも `set -u` で落ちないこと（`coding-actions.md`）
- **fail-closed 設計（P1）**: 前提ツール・入力の欠如は無言 skip ではなく明示エラーとする
  （意図的な skip は rust-base-ci の `Cargo.toml` 不在時 success skip のように README へ
  仕様として明記する）。既存の fail-closed 分岐を fail-open 化する変更は P0
- **既存アクションとの一貫性（P2）**: 命名・ディレクトリ構造・inputs の命名規約
  （`runner-label` 等の既存語彙）を既存アクションに揃える

## 3. 再利用・アセット化の観点（重点）

- **組織汎用性（P1）**: 特定の消費側リポジトリ名・固有パス・固有ブランチ名を action /
  workflow 本体へハードコードしない。リポジトリ差は inputs（デフォルト値付き）で吸収する
- **後方互換性（P1）**: 既存 inputs / outputs / secrets の改名・削除・意味変更は破壊的変更。
  消費側は `@latest` で参照し、`latest` は main への push で先端へ移るため、マージすると
  全消費側へ即時に影響する。PR に影響範囲（消費側リポジトリと必要な追随変更）を明記する。
  互換の追加（デフォルト値付き input の追加）を優先する
- **README 規約（P1）**: 各アクションの README は統一構造（概要 / 前提条件 /
  セットアップ / Inputs テーブル / SHA の更新方法 / 注意事項）に従う（`CLAUDE.md`）。
  inputs 追加時の Inputs テーブル未更新は P1
- **消費側から参照される docs の整合（P1）**: `docs/runner-policy.md` /
  `ai-review/docs/runner-exception.md`（旧 `docs/codex-review-runner-exception.md`。
  移動後の旧パスはリンク切れ防止のための案内 stub のみ残置）は消費側リポジトリの規約から
  参照される組織横断文書。挙動変更とこれら文書の記述が乖離する PR は指摘する
- **セットアップ手順の完結性（P2）**: 新規アクションは README のワークフロー例だけで
  導入が完結すること（Secrets 登録手順・SHA 取得コマンドを含む）

## リポジトリ固有の観点

- **ai-review の多層防御（P0）**: prompt / schema / AGENTS.md の base 参照
  抽出、`project_doc_max_bytes=0`（codex）等の自動読込無効化、`review_completed` の
  fail-closed 判定など、レビュー実行の自己参照攻撃対策を弱める変更はブロックする。
  ai-review 固有の多層防御を弱める変更も同様にブロック対象とする: 作業ツリー正規化
  （prompt/schema/AGENTS.md 等の base 版への揃え、GEMINI.md の全削除、各 CLI 設定
  ディレクトリ・`.env` の除去）、claude の `--restricted --safe-mode`、gemini の
  `--admin-policy`（読み取り系以外の全拒否）とそれを無効化するシステムポリシーの
  fail-closed 検証、home-dir・API 送信先を PR が書き換えられる input だけで決めない解決
  （home-dir は Actions variable、または `fixed-home-dir: true` のときに限り workflow に固定した
  provider ごとの決まったパス〔input で選べるのは使うかどうかだけ〕、grok 送信先は固定、openai-compatible 送信先は
  許可リスト完全一致）、API モードの nonce 区切り（プロンプト
  インジェクション対策）、`normalize-output.mjs` による出力契約の検証
- **受容済み残留リスク: レビュー skip のブランチ接頭辞判定**: codex-review の
  `skip-branch-prefixes`（旧 `skip-sync-pr-review`）が head branch 名の接頭辞のみで
  codex ジョブを skip する設計は、push できる主体が該当接頭辞のブランチで P0/P1 gate を
  回避できる残留リスクごとオーナー判断で受容済み
  （削除前の [`codex-review/README.md`](https://github.com/Fandhe-AI/actions/blob/0293b9a866d40d56e36a2758ef55cbfe816dfb55/codex-review/README.md)「受容済み残留リスク」節、2026-08-18 判断・
  2026-08-21 追記で変更ファイル集合の実測検証の撤去まで受容範囲を拡張）。
  ai-review の同名入力（`preflight` ジョブでの同じ接頭辞のみ判定。複数モデル構成の集約
  gate が全 reviewer の `skip-reason: branch-prefix` を明示的に受け取った場合に限り
  レビュー 0 件を許容する設計を含む）も、`ai-review/README.md`「`skip-branch-prefixes` の
  受容済み残留リスク」節（2026-09-24 判断）で同じ前提のもと受容済み。
  各節の記載が base に存在する限り、この設計およびその導入 PR への指摘は
  「受容済み残留リスクの扱い」に従い **P2（advisory・非ブロック）**として報告し、
  detail に同節への参照を含める（指摘自体は省略しない）。判定不能時にレビュー実行側へ
  倒す fail-closed 構造の毀損・fork PR への拡大・各 README の受容記載を伴わない
  類似 skip の新設は受容範囲外で、従来どおり P0
- **受容済み残留リスク: `gha-light-public` を ai-review の gate などと軽量のジョブで共有する設計**:
  本 org の public リポジトリ用の軽量ランナー（`gha-light-public`。2026-12-13 からジョブごとに作り直す）で、ai-review の `preflight` / `post_feedback` /
  `ai-review-gate` と `docs/runner-policy.md` §3 の条件を満たす軽量のジョブを共有する残留リスク（前のジョブの残したものは後のジョブへ
  届かない。残るのは、ジョブが自分のランナーの 1 ジョブ限りの資格情報を読めることと VM の共有）は、`README.md`「受容済み残留リスク」節（2026-12-10 判断。
  2026-12-13 に更新）で受容済み。同節の記載が base に
  存在する限り、この設計（と軽量のジョブを `gha-light-public` へ移す変更）への指摘は **P2（advisory・非ブロック）**とする。
  同節の「受容の範囲外」に当たるもの（`collaborators_only` でない repo・private repo・secrets を受けるジョブ・公開やデプロイ・
  review ジョブの同居・常駐への逆戻り・gate の fail-closed の弱体化）は従来どおり P0/P1。行使できる主体は条件 3 の例外として
  オーナーが名指しで定めた範囲（許可リストの public リポジトリの collaborator と Dependabot。外部の fork PR は含まない）
- **受容済み残留リスク: 必須チェックを通常の pull_request の run で効かせる設計**:
  `validate manifests` と秘密情報の混入検査（`secret-scan.yml` を呼ぶ workflow の check）を、
  組織の ruleset の SHA 固定ではなく `main-protection` の必須チェックとして PR の版の workflow の
  run で効かせる設計（書き込み権限を持つ同じ組織の
  メンバーが、PR で workflow や検査の入力〔`exclude` 等〕を書き換えて同じ名前の check を合格に
  できる残留リスクと、外部の fork の PR の workflow 実行を承認する者の見落としを含む）は、
  `README.md`「受容済み残留リスク」節（2026-12-02 判断）で受容済み
  （2026-12-07 時点の `main-protection` に秘密情報の混入検査の check は無い。現在の必須チェックは同節の現状の注記を参照）。
  **条件 3 の例外（この項に限る）**: 外部の fork の PR が workflow や検査の入力を書き換え、
  実行を承認したメンバーがそれを見落とした場合の、この repo の必須チェック（同節が挙げる
  `validate manifests` と秘密情報の混入検査）の回避も、オーナーが名指しで受容した
  （組織の Actions 設定 `all_external_contributors` により外部の fork の PR の workflow は
  メンバーの承認まで動かず、マージにも書き込み権限が要る）。この例外はほかの受容記載・
  ほかのコンポーネント・ほかの check に広げない。承認なしに外部の fork の PR の workflow が
  動く構成への変更は従来どおり P0。
  同節の記載が base に存在する限り、この設計およびその導入 PR への指摘は「受容済み残留リスクの扱い」
  に従い **P2（advisory・非ブロック）**として報告し、detail に同節への参照を含める。同節の
  「受容の範囲外」に当たる変更は従来どおり P0/P1。fork の PR では各 provider のジョブが実行されず、
  必須の `ai-review / ai-review-gate` は fork の PR として通過するので、`ai-review / ai-review-gate` を
  fork の PR を止める根拠にしない
- **受容済み残留リスク: crates-release の publish ジョブが権限を呼び出し側から引き継ぐ設計**:
  `.github/workflows/crates-release.yml` のトップレベルと publish ジョブに `permissions` を置かず、
  publish が呼び出し側の `uses:` の job の権限をそのまま使う設計（共通側が publish の権限の上限を
  持たず、呼び出し側が余計な権限を渡すと publish の全ステップがその権限の下で動く残留リスクを含む）は、
  `crates-release/README.md`「publish ジョブの権限の受容済み残留リスク」節（2026-12-06 判断）で受容済み。
  同節の記載が base に存在する限り、この設計およびその導入 PR への指摘は「受容済み残留リスクの扱い」
  に従い **P2（advisory・非ブロック）**として報告し、detail に同節への参照を含める。同節の
  「受容の範囲外」に当たる変更は従来どおり P0/P1
- **受容済み残留リスク: ai-review の local-llm の結果が出ないときは「未実施」として通し、参考モードでは止めない設計**:
  2026-12-11 の 2 回目のオーナー決定で、local-llm は codex・antigravity と並行に走らせ、gate が待って、完走して出した
  P0/P1 で止める形（止めるモード）を既定にした（同日 1 回目の決定の「既定で参考のレビュー」は、選べる参考モードとして
  残す）。根拠はユーザーの指示（並行に走らせ、時間内に届いた指摘で gate を error にする）で、止める指摘は P0/P1 だけ
  （codex・antigravity と同じ基準。2026-12-21 から、後の項「ai-review のブロック対象の priority を変数で変える設計」の
  変数で変えられる）、待つ時間は「local-llm の開始から 30 分まで」とユーザーが選んだ。受容する設計は次の
  2 つのモードで、org の Actions 変数 `AI_REVIEW_LOCAL_LLM_MODE`（repo の同名の変数による上書きを含む）で選ぶ:
  - 止めるモード（既定。`AI_REVIEW_LOCAL_LLM_MODE` が `advisory` 以外。未設定・`blocking`・誤記を含み、未設定・
    `blocking`・`advisory` 以外の値なら gate が警告を出す）: local-llm の job は `needs` を持たず、codex・antigravity と
    同時に始まる。`ai-review-multi.yml` の `ai-review-gate` は local-llm を `needs` に入れず、codex・antigravity が通った
    ときだけ、待ちのステップがその開始（codex・antigravity の終了後）から最大 30 分、同じ run の local-llm の結果を待ち、
    完走して出した P0/P1 で失敗する。未完了・失敗・時間切れ・取り消し・skipped・入力 `local-llm: false`・結果が読めない・
    待ちの上限までに結果が出ないときは「未実施」として通し、上限を過ぎてから出た P0/P1 では止めない
  - 参考モード（`AI_REVIEW_LOCAL_LLM_MODE` が `advisory` のときだけ）: gate は local-llm を待たず、local-llm の結果（完走して
    出した P0/P1 を含む）で失敗しない。local-llm の `review` ジョブは、`ai-review.yml` の「指摘で失敗させない」入力
    `advisory`（openai-compatible の設定ファイル方式かつ `inline-comments: false` の構成だけで使え、ほかの構成では
    `preflight` が失敗する）で P0/P1 では赤にしない（レビュー未完了・実行失敗は従来どおり赤）
  - どちらのモードでも結果の締切は渡さず、`review` の timeout と 1 回の要求の上限
    （`min(timeout-minutes × 60 − 120, 1680)` 秒）は変えない

  local-llm だけが見つけた P0/P1 が、止めるモードでは完走しなかった・待ちの上限を過ぎた PR（`llm` のランナーの割り当て
  待ちで開始が遅れた PR を含む）で、参考モードでは完走しても、マージ候補まで届く残留リスクを含む。この設計は
  `ai-review/README.md`
  「[local-llm の判定の受容済み残留リスク](ai-review/README.md#local-llm-の判定の受容済み残留リスク2026-12-08-オーナー決定)」節
  （2026-12-08・2026-12-11 判断。同節には 2026-12-10 判断の停止スイッチ `AI_REVIEW_LOCAL_LLM=off` とモデルの切り替えの受容もある）で受容済み。
  止めるモードを既定にする実装は後続の PR で行い、それまでは #540 の挙動（既定で参考モード）で動く（参考モードは受容の範囲内）。
  同節の記載が base に存在する限り、この設計およびその導入 PR への指摘は「受容済み残留リスクの扱い」
  に従い **P2（advisory・非ブロック）**として報告し、detail に同節への参照を含める。
  **条件 2 の例外（この項に限る）**: 判定不能時に通す local-llm の扱いと、参考モードで local-llm の結果（完走して
  出した P0/P1 を含む）で gate・local-llm の `review` を失敗させない扱いは、fail-open 化ではなくこの受容に含まれる。
  同節の「受容範囲外」に当たる変更（codex・antigravity を `needs` から外す・「未実施」で通す・P0/P1 で止めない扱いに
  する、local-llm 以外の provider に同じ扱いを広げる、指摘で `review` を失敗させない入力を local-llm の構成以外で
  使えるようにする、止めるモードで local-llm が待ちの上限までに完走して出した P0/P1 を通す、`advisory` 以外の値
  〔未設定・誤記を含む〕を参考モードとして扱う）は従来どおり P0。ただし、次項「ai-review の provider を変数で 1 つだけ
  一時的に外す設計」の変数で codex・antigravity のどちらか 1 つを一時的に判定から外すことは、次項の受容による。
  また、後の項「ai-review のブロック対象の priority を変数で変える設計」の変数で、codex・antigravity・local-llm の
  ブロック対象から P1〜P3 を外し、その priority の指摘で止めないことは、その項の受容による（P0 は外せない）
- **受容済み残留リスク: ai-review の provider を変数で 1 つだけ一時的に外す設計**:
  2026-12-11 のオーナー決定で、provider の枠切れ・障害のときに、オーナーが org の Actions 変数
  `AI_REVIEW_DISABLED_PROVIDERS`（repo の同名の変数による上書きを含む。値は run の作成時のもの）で codex・antigravity の
  どちらか 1 つだけを一時的に外せるようにする（非常用のスイッチ。少なくとも 1 つの外部レビュアーを必ず残す）。受容する設計:
  - 値が `codex` または `antigravity` の名前 1 つと一致する（式の `==`。大文字・小文字は問わない）ときだけ、その provider を
    `ai-review.yml` の `enabled: false` で呼び（`preflight`・`review`・`post_feedback` は skipped。ランナーを要求しない）、
    `ai-review-multi.yml` の `ai-review-gate` はその provider を判定から外して Summary に「無効化中」と出す。どの provider を
    外すかは job と gate が同じ式で決める（gate は両方の名前を含む値を失敗にする追加の検査を別に持つが、外す provider は
    増やさない）。`ai-review-gate` の `needs` は codex・antigravity のままで、残る provider は従来どおり「実行して
    通ったときだけ成功」
  - `ai-review.yml` の `enabled: false` を使える構成を、local-llm の構成に加えて、codex・antigravity の
    `fixed-home-dir: true` の構成へ広げる（直接の呼び出しでこの構成を使う場合も止められる）
  - 両方を外す値（名前に codex と antigravity の両方を含む）は gate を失敗にして理由を出す。名前 1 つと一致しない値（誤記・
    未知の名前・`local-llm`・空白やカンマを含む値など）では何も外さず、gate が警告を出す（値は出さない）。外した provider が
    レビューを実行していた・ジョブ結果が success・skipped 以外のときは gate を失敗にする
  - local-llm はこの変数の対象にせず、外部レビュアーにも数えない

  外している間は、外した provider だけが見つける P0/P1 がマージ候補まで届く残留リスクを含む。repo の admin は repo の
  変数で自分の repo の provider を 1 つ外せる（根拠は `AI_REVIEW_LOCAL_LLM` と同じ: 呼び出し側の wrapper・ruleset・
  必須チェックをもともと変えられ、新しく増える権限はない。行使できる主体は対象リポジトリへ push できる主体の中にとどまる。
  admin は write を含み、repo の Actions 変数を設定できるのは admin だけ）。外した provider の check は子ジョブ名のまま
  skipped で出て、利用側が必須にしていても満たすため、利用側の追随の変更は要らない。
  この設計は `ai-review/README.md`
  「[provider の一時無効化の受容済み残留リスク](ai-review/README.md#provider-の一時無効化の受容済み残留リスク2026-12-11-オーナー決定)」節
  （2026-12-11 判断）で受容済み。実装は後続の PR で行う。
  同節の記載が base に存在する限り、この設計およびその導入 PR への指摘は「受容済み残留リスクの扱い」
  に従い **P2（advisory・非ブロック）**として報告し、detail に同節への参照を含める。
  **条件 2 の扱い（この項に限る）**: 名前を明示した 1 つの provider を gate の判定から外すことは、fail-open 化ではなくこの
  受容に含まれる。判定不能のとき（誤記・未知の値・両方を外す値・外した provider の実行との不一致）は従来どおり安全側に
  倒す。同節の「受容範囲外」に当たる変更（両方を外す・外部レビュアーを 0 にする、名前 1 つと一致しない値で何かを外す、
  変数以外の条件〔入力・ブランチ・actor・ラベルなど〕で provider を外す、外した provider がレビューを実行したのに通す、
  fork の PR・外部者へ行使できる主体を広げる、`enabled: false` を上の構成以外へ広げる、local-llm を外部レビュアーとして
  数える）は従来どおり P0
- **受容済み残留リスク: ai-review のブロック対象の priority を変数で変える設計**:
  2026-12-21 のオーナー決定で、ai-review が `review` を失敗させる（ブロック対象の）priority を、org の Actions 変数で全 provider
  共通（`AI_REVIEW_BLOCK_PRIORITIES`）と provider ごと（`AI_REVIEW_CODEX_BLOCK_PRIORITIES`・`AI_REVIEW_ANTIGRAVITY_BLOCK_PRIORITIES`・
  `AI_REVIEW_LOCAL_LLM_BLOCK_PRIORITIES`）に変えられるようにする（repo の同名の変数による上書きを含む。値は run の作成時のもの）。
  受容する設計:
  - 優先順は provider の変数 > 共通の変数 > 入力 `block-priorities`（既定 `P0,P1`）。値が空の変数は無いものとして次の段へ進む。
    変数は入力より優先されるため、入力で P2 を足している repo（local-server の `P0,P1,P2` など）も、変数があればその値になる
  - provider の変数を使うのは、解決済みの `reviewer-id` と provider の組が multi の構成と同じとき（`codex`・`codex`、
    `antigravity`・`antigravity`、`local-llm`・`openai-compatible`）だけ。それ以外の `reviewer-id` は共通の変数だけを使う
  - 値は P0〜P3 のカンマ区切りで、**P0 は必ず含める**（P1〜P3 は自由に外せる・足せる）。空白やカンマだけの値・P0 を含まない値・
    不正な値は fail-closed で拒否し、既定の集合や次の段へ倒さない。検査は `ai-review.yml` の `preflight`（skip の判定より前）と
    「Gate on blocking findings」の両方で同じ内容で行う
  - **下げられるのは変数だけ**。入力 `block-priorities` の検査（P0・P1 は必須、足せるのは P2/P3 だけ）は変えず、変数は
    `ai-review.yml` が自分で読む（multi で組んで入力として渡さない）
  - 使った集合と出どころ（変数名、または入力）をログ・Summary・PR の総括に出す（P0〜P3・カンマと固定の名前以外は出さない）
  - multi の gate・参考モード・停止スイッチ `AI_REVIEW_LOCAL_LLM`・プロンプトの priority の定義は変えない（local-llm の
    状態マーカーの `blocking` は local-llm の基準で数えるので、止めるモードの gate も local-llm の基準に従う）

  ブロック対象から外した priority（P1〜P3）の指摘では `review` も gate も止まらず、マージ候補まで届く残留リスクを含む。
  repo の admin は repo の変数で自分の repo の基準を P0 まで下げられる（根拠は `AI_REVIEW_LOCAL_LLM` と同じ: 呼び出し側の
  wrapper・ruleset・必須チェックをもともと変えられ、新しく増える権限はない。行使できる主体は対象リポジトリへ push できる
  主体の中にとどまる）。codex・antigravity のインラインのスレッドは、ブロック対象から外した priority でも残る（スレッドの
  全解決を条件にしている repo では解決が要る。既知の制限で、指摘の対象にしない）。
  この設計は `ai-review/README.md`
  「[ブロック対象の priority の変数の受容済み残留リスク](ai-review/README.md#ブロック対象の-priority-の変数の受容済み残留リスク2026-12-21-オーナー決定)」節
  （2026-12-21 判断）で受容済み。実装は後続の PR で行う。
  同節の記載が base に存在する限り、この設計およびその導入 PR への指摘は「受容済み残留リスクの扱い」
  に従い **P2（advisory・非ブロック）**として報告し、detail に同節への参照を含める。
  **条件 2 の扱い（この項に限る）**: 変数でブロック対象から外した P1〜P3 の指摘で止めないことは、fail-open 化ではなくこの
  受容に含まれる。誤った値（空白やカンマだけ・P0 抜き・不正）は従来どおり安全側（失敗）に倒す（空文字列の変数は未設定と区別できないため、無いものとして次の段へ進む。これは受容の範囲内）。同節の「受容範囲外」に当たる変更
  （P0 を外せるようにする、空白やカンマだけ・P0 を含まない・不正な値を通す〔既定の集合や次の段へ倒すことを含む〕、入力 `block-priorities` で
  P1 を外せるようにする、multi などで変数を組んで入力として渡す、変数以外の条件〔入力・ブランチ・actor・ラベルなど〕で基準を
  下げる、`reviewer-id` と provider の組が合わない構成に provider の変数を効かせる、`preflight` の検査を外す、fork の PR・
  外部者へ行使できる主体を広げる）は従来どおり P0
- **YAML の検証（P2）**: action.yml / workflow YAML の変更は
  `python3 -c "import yaml; yaml.safe_load(...)"` 等での構文確認を経る。ステップ名に
  「: 」を含む場合のクォート漏れに注意
- **コミット規約（P2）**: 日本語 Conventional Commits。`--no-verify` の使用を促す・
  前提とする記述は P1
