# Fandhe-AI/actions

Fandhe-AI Organization 向けの再利用可能な GitHub Composite Actions・reusable workflow。

## アクション一覧

| アクション | 説明 |
|---|---|
| [cargo-tool-install](cargo-tool-install/) | cargo ツールをバージョン固定・冪等に導入する（配布バイナリ + SHA256 検証） |
| [wasm-tool-install](wasm-tool-install/) | `wasm-bindgen-cli` / `wasm-pack` をバージョン固定・SHA256 検証・atomic install で冪等に導入する |
| [rust-toolchain-setup](rust-toolchain-setup/) | self-hosted runner 上で rustup を自己修復し、`rust-toolchain.toml` にツールチェーンを同期する |
| [post-comment](post-comment/) | Issue または PR にコメントを投稿する |
| [idempotent-issue](idempotent-issue/) | ラベルを冪等に作成し、同一検索条件の open Issue が存在しない場合のみ Issue を起票する |
| [changed-paths](changed-paths/) | PR の変更が skip してよいパスだけかを判定する（判定できないときは実行側に倒す） |
| [rust-affected](rust-affected/) | PR で変更した crate とその逆依存だけを `cargo test` の範囲にする（`changed-paths` と組み合わせる。判定できないときは全体実行に倒す。既定は observe） |
| [ci-complete](ci-complete/) | 集約ジョブで `toJSON(needs)` を判定する（success と `allow-skipped` に挙げた skipped だけ合格。それ以外は不合格。雛形 `ci-complete/templates/ci.yml`） |
| [main-red-issue](main-red-issue/) | main の CI の最新の run が成功以外なら Issue を起票し、成功なら close する（`workflow_run` で呼ぶ） |
| [project-sync](project-sync/) | Issue/PR の状態変更を GitHub Project (V2) の Status フィールドに自動同期する |
| [submodule-update](submodule-update/) | git submodule を最新に追従させ、変更があれば PR を自動作成する |
| [skills-update](skills-update/) | `npx skills` で導入したエージェントスキルを最新に更新し、変更があれば PR を自動作成する |
| [ai-review](ai-review/) | 複数 AI provider（Codex / Claude / Gemini / Antigravity / Grok / OpenAI 互換 API）による PR 自動レビュー（reusable workflow。複数モデル同時レビュー対応〔`ai-review-multi.yml` を 1 つ呼ぶと codex・antigravity・local LLM のレビューと集約の判定が揃う。local LLM は完走して P0/P1 を出したときだけ判定を落とし、それ以外は未実施として通す〕、runner/認証を provider ごとに切替、P0/P1 検出時に CI 失敗） |
| [rust-base-ci](rust-base-ci/) | Rust のベースライン品質ゲート（`cargo fmt` / `clippy` / `test` / `deny`。reusable workflow。runner は inputs で指定、`Cargo.toml` 不在時は安全に skip。`skip-globs` / `affected-mode` で差分実行（既定は無効）） |
| [pages-deploy](pages-deploy/) | GitHub Pages への deploy（reusable workflow。呼び出し側 build ジョブの dist を artifact で受け取り、Pages artifact 変換〜deploy まで担う） |
| [update-external](update-external/) | 外部ソース（submodule 参照 / エージェントスキル）の定期更新（reusable workflow。PAT 未設定時は fail-closed、runner・submodule 更新の要否・auto-merge は呼び出し元指定。古い日次更新 PR の自動 close はオプトイン。下流は wrapper 1 ファイルのみ持つ） |
| [lint-docs](lint-docs/) | ドキュメント／設定ファイル系 lint（reusable workflow。markdownlint・editorconfig-checker・yamllint・commitlint を個別に切替可能、reviewdog 対応は opt-in、`changed-only` で PR の markdownlint を変更ファイルだけに絞れる、runner は呼び出し元指定。required status check 向けの集約ジョブ `lint-docs-complete` 付き） |
| [crates-release](crates-release/) | crates.io 公開の共通 workflow（reusable workflow。package → build → verify → publish〔dry-run では publish の代わりに認証なしの precheck〕、複数クレートを依存順に公開、OIDC とトークンの両対応。呼び出し側も `@latest` で参照する。雛形 `crates-release/templates/release.yml`） |
| [secret-scan](secret-scan/) | 秘密情報の混入検査（reusable workflow と Composite Action。PR の head とマージ結果の全ファイルを 7 規則で走査し、ログには規則ごとの件数だけを出す〔値・パス・件名は出さない〕。陰性対照付き・取得の失敗や走査 0 件は fail-closed。org の secrets / variables 不要。雛形 `secret-scan/templates/secret-scan.yml`） |

## ドキュメント

| ドキュメント | 説明 |
|---|---|
| [docs/runner-policy.md](docs/runner-policy.md) | 組織 runner 方針（public は GitHub ホステッド / private は self-hosted、対象リポジトリ一覧、ai-review（旧 codex-review）例外、rust-cache 利用時の注意） |
| [docs/free-org.md](docs/free-org.md) | Free の org で使うための設定一覧（部品ごとの repo variables / secrets・`runs-on` の inputs・Actions の許可ポリシー・セルフホストランナーの登録先と、Free の制約。机上の確認） |
| [docs/manifest-validation.md](docs/manifest-validation.md) | manifest の検証（`@latest` に入る前に action / workflow の manifest を検査する必須 workflow の仕組み、検証しないこと、必須化の設定・検証器の更新・不具合時の手順） |
| [docs/required-checks-migration.md](docs/required-checks-migration.md) | main-protection の必須チェックを `ci-complete` などの 4 件へ置き換える手順・戻し・strict の判断材料・確認票（2026-12-07 に置き換え済み） |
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
付け替え直後の読み取りが反映より先に届いて古い値を返すことがあるため、一致しなければ 3 秒間隔で
最大 20 回（待ちは合計約 1 分）まで読み直し、超えたら失敗します。古い値と別の値は区別しません
（付け替え前の読み取り自体が古いことがあり、履歴を書き換えた後は旧 SHA が先端の祖先でもなくなるため、
区別を誤ると正常な付け替えを落とす）。そのため、外から `latest` が動かされた場合も約 1 分後の失敗に
なります。失敗時は期待値（先端 SHA）と最後に読んだ値（検証済みの値、または「読めず」）を出します。
先端との関係は出しません（診断のためだけに外部呼び出しの時間の上限・回収の仕組みを持たないため。
関係は人が compare で見られます）。gh の呼び出しが失敗したとき（出力が残っていても）や
空・不正な応答は「読めなかった回」として再読みします。付け替え前の SHA は比較に使いませんが、
タグの存在確認（200 なら PATCH、404 なら POST）の GET は必要で、200 / 404 以外ならその失敗で付け替えず
に失敗します。上限回数（1〜100）と間隔（0〜30 秒、待ちの合計は 120 秒以下）は環境変数で変えられます
（判定は `move-latest-tag/move-latest-tag.sh`、テストは `move-latest-tag/tests/`）。

`@latest` は可変であり、main の更新が即座に全利用側へ反映されます（SHA 固定が持っていた
変更の隔離は失われます）。これは pin の手動更新コストを避けるための組織方針としての選択です。
**第三者の action（`actions/checkout` 等）は従来どおりコミット SHA で固定します。**

`crates-release` の呼び出し側も例外なく `@latest` で参照します。2026-12-06 に設けた 40 桁のコミット SHA で固定する
例外は、2026-12-11 にオーナー判断で撤回しました（`CLAUDE.md` と `docs/crates-release.md` §7.2）。

## 前提条件

- 本リポジトリは public のため、Action 共有（提供側）の設定は不要。ただし利用側の org / リポジトリの **Settings → Actions → General** で外部 Action の利用が制限されている場合は許可が必要
- 各アクションに必要なトークン権限は個別の README を参照

## 新しいアクションの追加

1. ディレクトリを作成（lowercase + hyphen: `action-name/`）
2. `action.yml` と `README.md` を配置
3. Composite Action（bash + `gh` CLI）で実装
4. 複数ジョブ・runner 選択・permissions 分離が必要な場合は reusable workflow
   （`.github/workflows/<name>.yml` + `<name>/` に付随ファイルと README）として実装

## 受容済み残留リスク

### 必須チェックを通常の pull_request の run で効かせる設計（オーナー判断 2026-12-02）

**設計**: 本リポジトリの必須チェック（ruleset `main-protection` の `required_status_checks`。`validate manifests`〔`.github/workflows/validate-manifests.yml`〕と、秘密情報の混入検査〔`.github/workflows/secret-scan.yml` を呼ぶ workflow の check。Fandhe-AI/actions#347 で追加〕）は、組織の ruleset の `workflows` ルール（workflow を commit SHA で固定して必須にする）ではなく、PR の版の workflow が動く通常の `pull_request` の run で効かせる。組織の ruleset は GitHub Free の組織では使えないので、将来の Free の組織でも同じ構成で動かせるようにするため。

**受容するリスク**:

1. 本リポジトリへの書き込み権限を持つ同じ組織のメンバーは、PR で workflow や検査の入力（`validate-manifests.yml` の検証器の取得先・`on:`、`secret-scan` の `exclude` など）を書き換え、その PR の同じ名前の check を合格にできる（PR の版の workflow と入力がその PR の検査に使われる）。これを受容する。
2. 外部の fork からの PR は、組織の Actions 設定（fork の PR の workflow の実行承認を `all_external_contributors`）により、書き込み権限を持つメンバーが承認するまで workflow が動かない。マージにも書き込み権限が要る。承認者は、workflow と検査の入力の変更を確認してから承認する。承認者の見落としは受容する（外部の fork の作者が回避用の変更を作り、承認者がそれを見落とした場合の検査の回避を含む）。リスクの行使には、push できる主体の操作（承認・マージ）が要る（外部の fork の経路の受容は、`AGENTS.md`「リポジトリ固有の観点」の本設計の項で、この節が挙げる必須チェックに限った条件 3 の例外として定める）。

**誤認しないための注記**: fork の PR では ai-review の `preflight` が起動せず（`.github/workflows/ai-review.yml` の `preflight` の `if`）、後続の job も skipped になる。集約の判定は fork の PR を対象外として通す（`.github/workflows/ai-review-multi.yml` の `ai-review-gate`）ので、必須の `ai-review / ai-review-gate` は fork の PR を止めない。fork の PR を止めているのは、上の実行承認とマージの権限である。

**受容の範囲外**（従来どおり P0/P1）: 外部の fork の PR が承認なしに workflow を動かせる構成への変更（実行承認の設定を緩める前提の設計など）、`pull_request_target` など secrets が露出するトリガーの追加、検査の fail-closed 構造（取得の失敗・検査対象 0 件を失敗にする等）の fail-open 化、必須チェックの job 名を変えて check が出なくなる変更。

**現状の注記（2026-12-07、#445 の置き換え後）**: 必須チェックは `ci-complete`・`validate manifests`・`ai-review / ai-review-gate` の 3 件（strict は true）。本リポジトリには `secret-scan.yml` を PR で呼ぶ workflow が無く、秘密情報の混入検査の check は必須チェックに含まれない。上の設計の記述は 2026-12-02 の判断時のもの。`ci-complete`（`ci.yml`）も PR の版の workflow で動く check である。この注記は受容の範囲を広げない。`ci-complete` などをこの受容に含めるかはオーナーが判断する。

**見直しの条件（オーナー判断 2026-12-22、#351）**: 上の「受容するリスク」2（外部の fork の経路）は、次のどれかに当たるときに、オーナーが見直す。

- 本リポジトリの PR の作成の制限（`collaborators_only`）を外すとき、または外部の貢献の受け入れを始めるとき
- fork の PR の workflow の実行承認（`all_external_contributors`）を緩めるとき（緩める変更そのものは、上の「受容の範囲外」のとおり受容しない）
- 承認者の見落としが実際に起きたとき

2026-12-22 時点では、本リポジトリの PR の作成は `collaborators_only` で、外部の人は fork から PR を作れない。この項は受容の範囲を広げない。

### `gha-light-public` を ai-review の gate などと軽量のジョブで共有する設計（オーナー判断 2026-12-10）

**設計**: 本 org の public リポジトリ用の軽量のセルフホストランナー（ラベル `gha-light-public`。資格情報を持たない・非 root・
sudo なし・Docker なし・内部のネットワークへ届かない、ジョブごとに作り直すコンテナ〔2026-12-13 から〕）を、ai-review の `preflight` / `post_feedback` /
`ai-review-gate` と、`docs/runner-policy.md` §3 の条件を満たす軽量のジョブ（PR のコードを checkout して動かすものを含む）で
共有する。ランナーグループのワークフロー制限は外し（2026-12-10）、public リポジトリだけを許可する。前提は、public リポジトリの
PR の作成が `collaborators_only` であること（外部の人の fork PR が来ない）。GitHub ホステッドの同時実行の枠（org で 60）を空けるため。

**受容するリスク**:

1. ランナーはジョブを 1 つ受けると終わり、コンテナ（ランナー本体・作業領域）ごと捨てられる（2026-12-13 から。それまでの
   2026-12-10〜12 は常駐で、前のジョブの残したものが後のジョブ〔別の public リポジトリのジョブ・ai-review の gate を含む〕に届きえた）。
   前のジョブ（collaborator のブランチ・Dependabot の PR・main の push のコード）の残したものは、後のジョブには届かない。
   残るのは、ジョブが同じジョブの中で自分のランナーの資格情報（そのランナー 1 本・1 ジョブ限り）と自分の `GITHUB_TOKEN`
   （そのジョブの `permissions` の範囲）を読めることと、同じ VM で同時に動くジョブとカーネル・Docker・回線を共有すること。これを受容する。
2. リスクを行使できるのは、許可リストの public リポジトリへ PR を作れる主体（collaborator と Dependabot。依存の更新の内容を含む）に限られる。
   本リポジトリへ push できる主体より広いので、`AGENTS.md`「受容済み残留リスクの扱い」の条件 3 の例外として、オーナーが名指しで定める
   （外部の fork PR は含まない。`collaborators_only` が前提）。

**受容の範囲外**（従来どおり P0/P1）: `collaborators_only` でない public リポジトリをグループに入れること、private リポジトリの
ジョブを載せること、資格情報（`GITHUB_TOKEN` 以外の secrets）を受け取るジョブや、パッケージの公開・Pages のデプロイ・`latest` タグの
付け替えのような影響の大きい書き込みのジョブを載せること、ai-review の review ジョブ（provider の専用ランナー）を同じランナーへ
移すこと、ジョブをまたいでランナーを使い回す方式（常駐）へ戻すこと、gate の fail-closed 構造そのものの弱体化。
