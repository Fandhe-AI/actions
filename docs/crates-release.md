# crates.io 公開の共通ワークフローの設計

組織内の Rust リポジトリが crates.io へ公開する処理を、本リポジトリの reusable workflow `crates-release` にまとめるための設計。ツリー #394 の Phase 1（#396）の後続 issue（#398〜#406）は本書を正本として実装する。実装は #399〜#406 で入れた。#399 で入力の検証・設定ガード・対象の解決（package ジョブの先頭）までが入った。

抽出元は fandhe-frontend の `.github/workflows/release.yml`（package / build / verify / publish の 4 ジョブ）と `tools/ci/release-*.sh`（設定ガード・rustup・ダイジェスト・検証ビルド・verify・publish）。以下で「抽出元」と書くときはこの 2 つを指す。

## 1. 決定事項

| 項目 | 決定 | 根拠 |
|---|---|---|
| 起動 | 呼び出し側は `workflow_dispatch` だけで起動する。タグの push による起動（移行前の fandhe-backend）はやめた | ユーザー判断（2026-12-06） |
| 承認 SHA | `expected_sha` は `mode: publish` で必須。`github.sha` と一致しなければ全ジョブを止める | ユーザー判断（2026-12-06） |
| 公開を許す ref | `mode: publish` は呼び出し側の default branch からだけ（共通側の `guard-inputs.sh` で固定。入力にしない）。environment の保護の確認は共通側に入れず、呼び出し側の guard を推奨する（§7.4） | #480（エージェントの既定案。issue の決定事項により owner の承認を待たずに進めた、元に戻せる技術判断） |
| 参照 | 呼び出し側は他の `Fandhe-AI/actions` の参照と同じく `@latest` で参照する。2026-12-06 に決めた「40 桁のコミット SHA で固定する」例外は撤回した（理由は §7.2） | ユーザー判断（2026-12-11）。2026-12-06 の SHA 固定の例外を撤回 |
| 認証 | OIDC（Trusted Publishing。`rust-lang/crates-io-auth-action`）とトークン（`CARGO_REGISTRY_TOKEN`）の両方に対応する。Phase 3（#418）で全呼び出し側を `auth: oidc` に移した（2026-12-07）。`auth: token` は移行用に残す（org secret の `CARGO_REGISTRY_TOKEN` は削除済み）。新規クレートの初回公開は共通ワークフローを通さない（§12.6） | ユーザー判断（2026-12-06） |
| action の固定 | 使う action はすべて 40 桁 SHA で固定する。可変参照の action は `GITHUB_PATH` / `GITHUB_ENV` で後続の cargo を差し替え、ダイジェストの照合や dry-run を偽装できるため（fandhe-frontend #3925 と同じ理由）。`Fandhe-AI/actions` の composite action（`rust-toolchain-setup` など）も使わない | #397 |
| 複数の workspace | 1 回の呼び出しで扱う workspace は 1 つ。workspace ごとに呼び出しを分け、順序・条件の推奨形を雛形 `release.multi-workspace.yml` と README で固める。workflow は変えない（§9.1） | #479（エージェントの既定案。issue の決定事項により owner の承認を待たずに進めた、元に戻せる技術判断） |
| Cargo.lock の無いリポジトリ | 非対応。`workspace-dir` に `Cargo.lock` が無ければ全ジョブの設定の検査で固定文で失敗する（§4.2・§6.7） | #477（エージェントの既定案。issue の決定事項により owner の承認を待たずに進めた、元に戻せる技術判断） |
| 複数クレート | パッケージ化と dry-run は cargo の複数パッケージの機能を使い、アップロードはスクリプトが依存順に 1 件ずつ行う（§6） | 本書 |

固定する action の SHA は抽出元の release.yml と同じ版にする。本リポジトリの他の workflow は `actions/checkout` v6.0.3 を使っているが、本ワークフローは抽出元と揃えるため v7.0.1 にする（意図した差）。

| action | 版 | SHA |
|---|---|---|
| `actions/checkout` | v7.0.1 | `3d3c42e5aac5ba805825da76410c181273ba90b1` |
| `rust-lang/crates-io-auth-action` | v1.0.6 | `3268eb413133e2960fa4ae0e963ca76380c54cd9` |

どちらも軽量タグで、タグの指すオブジェクトがそのままコミットであることを `gh api repos/<owner>/<repo>/git/ref/tags/<tag>` で確かめた（2026-12-06）。

## 2. 置き場所

```text
.github/workflows/
├── crates-release.yml        # 本体（on: workflow_call）
└── crates-release-test.yml   # fixture に対して mode: dry-run-only で本体を呼ぶテスト（#405）
crates-release/
├── README.md                 # 利用者向け（README 規約に従う）
├── scripts/                  # 各ジョブが呼ぶスクリプト（§5）
├── templates/
│   ├── release.yml           # 呼び出し側の雛形
│   └── release.multi-workspace.yml  # 複数 workspace の呼び出し側の雛形（§9.1）
└── tests/
    ├── test.sh               # スクリプトのテスト（cargo・curl・sleep・timeout・rustup はスタブ。cases-*.inc に分割。#405）
    └── fixture/              # 2 クレートの小さな workspace（Cargo.lock・rust-toolchain.toml〔channel = "stable"〕を含む。公開しない名前。#405）
```

スクリプトは呼ばれる側の `job.workflow_repository` / `job.workflow_sha` から取得する（secret-scan と同じ方式。§4.1）。呼び出し側の checkout には置かず、`${RUNNER_TEMP}/crates-release/tools` に置く。

## 3. 呼び出し側の形と入力

### 3.1 呼び出し側（雛形の骨子）

雛形の正は `crates-release/templates/release.yml`。ファイル名は Trusted Publishing の登録に使うので `release.yml` にする（§7.3）。

```yaml
name: release

on:
  workflow_dispatch:
    inputs:
      crate:
        type: choice
        required: true
        options: [<公開するクレート名>]
      version:
        type: string
        required: true
      mode:
        type: choice
        required: true
        default: dry-run-only
        options: [dry-run-only, publish]
      expected_sha:
        type: string
        required: false
        default: ""

permissions: {}

# reusable workflow のトップレベルの concurrency は効かないため、呼び出し側で直列化する
concurrency:
  group: crates-release
  cancel-in-progress: false

jobs:
  release:
    permissions: # この権限がそのまま publish ジョブの権限になる（§7.5）
      contents: read
      id-token: write # auth: oidc のときだけ。auth: token では contents: read だけにする
    uses: Fandhe-AI/actions/.github/workflows/crates-release.yml@latest
    with:
      crates: ${{ inputs.crate }}
      version: ${{ inputs.version }}
      mode: ${{ inputs.mode }}
      expected_sha: ${{ inputs.expected_sha }}
      auth: oidc
      # crates.io の owner を全員書く（空白・改行区切り。team は github:<org>:<team>）。auth: oidc の publish では必須（§7.7）
      crates-io-owners: <crates.io の owner の login>
    # auth: token のときだけ渡す。secrets: inherit は使わない（§7.6）
    # secrets:
    #   CARGO_REGISTRY_TOKEN: ${{ secrets.CARGO_REGISTRY_TOKEN }}
```

`@latest` は main への push ごとに付け替わる（`.github/workflows/move-latest-tag.yml`）。呼び出し側に SHA の更新は要らない。tools（スクリプト）は `job.workflow_sha` から取得するので、`@latest` で呼んでも、解決されたコミットの workflow とスクリプトで動く（§4.1 の 1）。

### 3.2 入力

`workflow_call` は `choice` 型を持たないので、`mode`・`auth` などの列挙も文字列で受け、呼ばれる側で検証する（§3.4）。

| 名前 | 型 | 必須 | 既定 | 説明 |
|---|---|---|---|---|
| `crates` | string | ※ | `""` | 公開するパッケージ名。空白・改行区切りで 1 件以上。`workspace: true` と同時には指定しない |
| `workspace` | boolean | ※ | `false` | `true` なら `workspace-dir` の workspace のメンバーのうち crates.io へ公開できるもの全部を対象にする（`cargo publish --workspace` 相当） |
| `version` | string | 必須 | - | 公開する版。対象の全パッケージの `Cargo.toml` の `version` と一致すること |
| `mode` | string | 必須 | - | `dry-run-only`（検証だけ）または `publish` |
| `expected_sha` | string | - | `""` | 承認したコミットの 40 桁の SHA（小文字 16 進）。`mode: publish` では必須。`dry-run-only` でも指定すれば照合する |
| `auth` | string | 必須 | - | `oidc` または `token`。既定を置かず、呼び出し側に明示させる |
| `crates-io-owners` | string | - | `""` | 期待する crates.io の owner（空白・改行区切り、1〜10 件）。user は GitHub login、team は `github:<org>:<team>`。publish の前に、対象クレートの全 owner がこの集合に含まれることを照合する（§7.7）。`mode: publish` かつ `auth: oidc` では必須。実値は呼び出し側が決める |
| `environment` | string | - | `crates-io-release` | publish ジョブの environment 名（呼び出し側リポジトリの environment として解決される。§7.4） |
| `workspace-dir` | string | - | `.` | Cargo の workspace のルートのディレクトリ（checkout のルートからの相対パス）。`Cargo.lock` をコミットしておく（§6.7）。cargo はこのディレクトリで実行する |
| `cargo-config-sha256` | string | - | `""` | `.cargo/config.toml` の扱い。`""` は内容を照合しない、`absent` は存在してはならない、64 桁の 16 進はその sha256 と一致すること、`<dir>=<64 桁の 16 進>` の列は祖先の複数ディレクトリの設定をそれぞれ固定する（§4.2） |
| `rust-toolchain-sha256` | string | - | `""` | `rust-toolchain.toml` の扱い。値の意味・書き方は `cargo-config-sha256` と同じ |
| `build-setup-script` | string | - | `""` | 検証ビルドの前提（apt パッケージ・環境変数・ディスクの確保など）を整える呼び出し側のスクリプト（checkout のルートからの相対パス）。build と verify のジョブだけで実行する（§4.3） |
| `build-check-script` | string | - | `""` | build ジョブで検証ビルドの後に実行する呼び出し側のスクリプト（ビルドした実行ファイルの smoke など） |
| `build-runners` | string | - | `["ubuntu-latest"]` | build ジョブの runner の JSON 配列。matrix として全 runner で検証ビルドする（例: `["ubuntu-latest","macos-latest"]`） |
| `build-timeout-minutes` | number | - | `30` | build ジョブの上限（分）。10 以上 360 以下 |
| `verify-timeout-minutes` | number | - | `30` | verify ジョブの上限（分）。10 以上 360 以下 |
| `publish-timeout-minutes` | number | - | `55` | publish ジョブの上限（分）。55 以上 360 以下（§6.5） |
| `rate-limit-retries` | number | - | `12` | crates.io が 429 を返したときに 1 クレートあたり再試行する回数の上限。0 以上 20 以下 |
| `rate-limit-wait-seconds` | number | - | `300` | 429 の後の待ち時間（秒）。30 以上 900 以下 |

※ `crates` と `workspace: true` のどちらか一方だけを指定する。両方・どちらも無しは失敗にする。

### 3.3 secrets と出力

| secret | 必須 | 説明 |
|---|---|---|
| `CARGO_REGISTRY_TOKEN` | `auth: token` のときだけ | crates.io の API トークン。publish ジョブの公開のステップだけで使う（§7.6） |

| 出力 | 説明 |
|---|---|
| `crates-json` | package ジョブが確定した公開対象。公開順の JSON 配列 `[{"name": …, "version": …, "sha256": …}]`。呼び出し側の後続ジョブ（公開後の smoke など）が使う |

### 3.4 入力の検証規則

検証は各ジョブの先頭の `guard-inputs.sh`（§5）が行う。入力は `env:` 経由でだけ受け取り、`run:` に式を展開しない。`::error::` の行には固定文と検証済みの値（パッケージ名・版）だけを出す。

| 入力 | 規則 |
|---|---|
| `crates` | 各名前が `^[A-Za-z][A-Za-z0-9_-]{0,63}$`。重複は失敗。50 件まで。workspace のメンバーであり、`publish` が crates.io を許す（`cargo metadata` の `publish` が `null` か `crates-io` を含む）ことは package・build・verify の `resolve` で確かめる |
| `workspace: true` | 解決した対象が 0 件なら失敗 |
| `version` | 単一行の `^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?(\+[0-9A-Za-z.-]+)?$`。bash の `[[ =~ ]]` の全体一致で判定する（`echo` から `grep -E` へ渡す行単位の判定は複数行を通すので使わない。fandhe-db の穴） |
| `mode` | `dry-run-only` / `publish` の完全一致。`publish` は `github.event_name == workflow_dispatch` のときだけ許す（呼び出し側は workflow_dispatch のみ、の判断の機械的な強制。`dry-run-only` は #405 のテスト用ワークフローが `pull_request` から呼ぶため強制しない）。`publish` はさらに `github.ref` が `refs/heads/<github.event.repository.default_branch>` と完全一致することを要する（空・default branch が `^[A-Za-z0-9._/-]{1,255}$` に合わないときも失敗。`dry-run-only` では見ない。ref・branch 名の値はログに出さない。#480） |
| `expected_sha` | 空か `^[0-9a-f]{40}$`。`mode: publish` で空なら失敗。空でなければ `github.sha`（呼び出し側の run が解決したコミット）と一致すること |
| `auth` | `oidc` / `token` の完全一致。publish ジョブでは `auth: token` なのに secret が空なら失敗。`auth: oidc` で secret が渡されていれば notice を出す（失敗にはしない） |
| `crates-io-owners` | 空白・改行区切りで 1〜10 件。各要素は user が `^[A-Za-z0-9](-?[A-Za-z0-9]){0,38}$`、team が `^github:[A-Za-z0-9-]{1,39}:[A-Za-z0-9_-]{1,100}$`。小文字にしたあとの重複は失敗。`mode: publish` かつ `auth: oidc` で空なら失敗。それ以外で空なら検査しない（`auth: token` は照合を飛ばし notice を出す）。不正な値そのものはログに出さない |
| `environment` | `^[A-Za-z0-9._-]{1,255}$` |
| `workspace-dir`・`build-setup-script`・`build-check-script` | `^[A-Za-z0-9._/-]+$`、先頭が `/` でも `-` でもない、`..` の区間を含まない。checkout の後に、各区間がシンボリックリンクでないこと、ディレクトリ／通常ファイルであることを確かめる。`workspace-dir` は `Cargo.toml` と `Cargo.lock`（どちらも通常ファイル。§6.7）を持つこと。`guard-inputs.sh` は checkout 前なので形式だけを検査し、symlink・種別の検査は checkout 後に `config-guard.sh`（前段）と `run-caller-script.sh` で行う |
| `cargo-config-sha256`・`rust-toolchain-sha256` | `""`・`absent`・`^[0-9a-f]{64}$`、または `<dir>=<64 桁の 16 進>` を空白・改行で 1〜16 件並べた列（`<dir>` は相対パスの正規形で重複不可。違反は `lib.sh` の `pin_parse` が固定文で失敗にする） |
| `build-runners` | JSON の配列で、要素は `^[A-Za-z0-9._-]+$` の文字列、1〜4 件 |
| 数値の入力 | 上の表の範囲の整数 |

## 4. ジョブ構成

| ジョブ | needs | 条件 | runner | 上限 | 権限 | environment | 出力 |
|---|---|---|---|---|---|---|---|
| package | - | 常に | `ubuntu-latest` | 20 分 | `contents: read` | - | `crates_json` |
| build | package | 常に | `build-runners` の matrix（fail-fast） | `build-timeout-minutes` | `contents: read` | - | なし |
| verify | - | 常に（package と並行） | `ubuntu-latest` | `verify-timeout-minutes` | `contents: read` | - | なし |
| precheck | package | `inputs.mode == 'dry-run-only'`（publish の認証より前の検査を dry-run で流す。§4.8） | `ubuntu-latest` | 30 分 | `contents: read` | - | なし |
| publish | package・build・verify | `inputs.mode == 'publish'` | `ubuntu-latest` | `publish-timeout-minutes` | 宣言しない（呼び出し側のジョブの権限。§7.5） | `inputs.environment` | なし |

- workflow のトップレベルには `permissions` を置かない。package・build・verify・precheck は各ジョブで `contents: read` だけを宣言し、publish は宣言を持たずに呼び出し側のジョブの権限を使う（§7.5）。トップレベルに置くと、宣言を持たない publish は呼び出し側ではなくそれを引き継ぐ（`permissions: {}` なら ID トークンを要求できなくなる）。ID トークンを要求できるのは publish だけ（precheck は `contents: read` を明示するので、呼び出し側が `id-token: write` を渡していても届かない）。
- package・precheck・publish は `ubuntu-latest` に固定する。使い捨ての VM であること（前の run の状態が残らない）と GNU coreutils（`sha256sum`・`timeout`）を前提にするため。build と verify はビルドコードを動かすジョブで、runner は入力で選べる（verify は ubuntu 固定、build は matrix）。組織の 7 リポジトリはすべて public で、GitHub ホステッドの方針（[runner-policy.md](runner-policy.md)）と合う。private リポジトリでの self-hosted の利用は対象外とする。
- ビルドコード（依存の `build.rs`・proc-macro）と呼び出し側のスクリプトを動かすのは build と verify だけで（precheck は `cargo package --no-verify` だけで、これらを動かさない）、どちらもジョブ出力を持たず、`GITHUB_OUTPUT` に書かない。publish が照合に使う値は package ジョブの出力だけ。
- `CARGO_TARGET_DIR` は各ステップの `env` で `${{ runner.temp }}/crates-release-<用途>-target` にする（`runner` はジョブの `env` では使えない）。呼び出し側のビルドと共有しない。target のキャッシュは使わない。

### 4.1 全ジョブの先頭

各ジョブは次の順で始める。

1. **tools の取得**: `job.workflow_repository` と `job.workflow_sha` を形式検証（`^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$`・`^[0-9a-f]{40}$`）し、`${RUNNER_TEMP}/crates-release` を作り直してから、`git init` → `git fetch --depth=1 <server>/<repo>.git <sha>`（匿名、`core.hooksPath=/dev/null`・`transfer.fsckObjects=true`、`GIT_CONFIG_GLOBAL=/dev/null`）→ `checkout --detach FETCH_HEAD` → `rev-parse HEAD` が SHA と一致することを確かめる。secret-scan の「Fetch the detector」と同じ形で、入力を使わない固定の `run:` にする。ログに `tools: <repo>@<sha>` を 1 行出す。
2. **入力と承認 SHA の検証**: `guard-inputs.sh`（§3.4）。checkout より前に走る。
3. **checkout**: `actions/checkout`（SHA 固定）で `ref: ${{ github.sha }}`・`submodules: false`・`persist-credentials: false`。
4. **設定の検査**: `config-guard.sh`（§4.2）。rustup・cargo を呼ぶより前。
5. **Rust の準備**: `rustup-setup.sh`。runner の rustup を直接呼び（`rustup show`）、rustup が無ければ導入せずに失敗する。有効な channel が `stable` のときは `rustup toolchain install stable --profile minimal` で最新へ揃え（イメージ同梱の stable は版が runner ごとに違い、package のダイジェストが食い違うため）、`cargo --version` をログに出す。
6. **対象の解決**: `resolve.sh`。`cargo metadata --format-version 1 --locked --no-deps` の直後に、`workspace_root` が `workspace-dir` と一致すること（§6.7）とメンバー側の設定（§4.2）を検査し、対象を解決し、公開順を決め、`${RUNNER_TEMP}/crates-release/plan.json` に書く。同じジョブの後続のステップだけが読む（ビルドコードより前に書き終える）。

公開順は、対象のパッケージ同士の依存（`path` を持つ依存のうち、normal・build と、版の指定がある dev）で作るトポロジカル順で、同順位は名前の辞書順にする。循環があれば失敗する。対象の全パッケージの `version` が入力の `version` と一致しなければ失敗する（`cargo pkgid` の照合は verify でも行う）。解決した対象が 2 件以上なら（`workspace: true` で解決した場合を含む）、`cargo --version` が 1.91 以上であることを確かめる（§6。複数パッケージの公開は 1.90 で安定化し、検証ビルドが workspace の target ディレクトリを使うのは 1.91 から）。件数は解決の後にしか分からないので、この確認は `rustup-setup.sh` ではなくここで行う。

### 4.2 設定の検査（`config-guard.sh`）

抽出元の `release-config-guard.sh` を一般化する。抽出元は `crates/` の存在と 2 つのファイルの sha256 を直書きしていたが、共通側では入力で受ける。

- `workspace-dir` から checkout のルートまでの各ディレクトリについて、`.cargo` がシンボリックリンクでないこと、レガシーの `.cargo/config`・`rust-toolchain` が無いことを確かめる（cargo と rustup は実行ディレクトリから親へ設定を探すため）。
- `.cargo/config.toml` と `rust-toolchain.toml` は、上のディレクトリのどこかにあれば通常ファイルであること（シンボリックリンクは失敗）。入力が `absent` なら、どこにも無いこと。64 桁の値なら、ちょうど 1 か所にあり、その sha256 が一致すること。`""` なら内容は照合しない。
- 祖先の複数ディレクトリに設定ファイルがあるときは、`<dir>=<sha256>` を空白・改行で並べる（`<dir>` は checkout のルートからの相対パスで、ルートは `.`。ファイル名は書かない）。次のすべてを満たすこと: (1) 各 `<dir>` は `workspace-dir` かその祖先である、(2) 設定ファイルがあるディレクトリはすべて pin に含まれる、(3) pin したディレクトリにファイルがある、(4) sha256 が一致する。1 件目の違反で失敗し、ログにはパス名ではなくエントリの番号を出す。既存の単一値の挙動と文言は変えない。`rust-toolchain-sha256` も同じ形式にする。理由は、2 つの入力の意味を揃えて利用者が覚える規則を 1 つにすること、同じコードを通すので実装とテストの負担が小さいこと、pin に無い場所のファイルは失敗するので fail-closed のままであること。
- `workspace-dir/Cargo.lock` が通常ファイルであること（無い・シンボリックリンク・ディレクトリは固定文で失敗。§6.7）。
- cargo も rustup も呼ばない。

`workspace-dir` より下の検査（抽出元の `crates/` 配下の検査の一般化）は、メンバーの一覧が要るため `resolve.sh`（§4.1 の 6）が `cargo metadata` の直後、対象の解決より前に行う。

- 全メンバー（`workspace_members`。公開対象に限らない）について、メンバーのディレクトリ（`manifest_path` のディレクトリを物理パスにしたもの）とその配下に `rust-toolchain`・`rust-toolchain.toml`・`.cargo` があれば失敗する。除くのは `workspace-dir` 直下の `target/`・`.git/` と、メンバーの配下で `Cargo.toml` を持つ入れ子のディレクトリ（別のパッケージで、メンバーの .crate に入らない。それ自身がメンバーなら別に検査する）。
- メンバーと `workspace-dir` の間のディレクトリ（両端を除く）は、直下に `rust-toolchain`・`rust-toolchain.toml`・`.cargo` があれば失敗する（配下は見ない）。
- メンバーのディレクトリが `workspace-dir` の外（symlink で外を指す場合を含む）なら失敗する。
- `workspace-dir` 自身の直下は上の検査と sha256 の照合の対象で、この検査では拒否しない（`workspace-dir: .` のときのルートの `.cargo/config.toml` と `rust-toolchain.toml` は pin できる。ルートがパッケージでも同じ）。
- メンバーでも祖先でもないディレクトリ（`npx skills add` が置くスキルのサンプル、`exclude` した別の workspace など）は見ない。cargo と rustup は実行ディレクトリとその祖先からしか設定を探さず（Cargo のドキュメントは、workspace のルートから実行したときメンバーの設定ファイルを読まないと明記している）、本 workflow が起動する cargo と rustup はすべて `workspace-dir` で動くため（呼び出し側のスクリプトは別。§4.3 のとおり公開するコードと同じ信頼の範囲）、そこにある設定はビルドにも公開物にも効かない。
- `cargo metadata` を設定の検査より先に動かしても、そのとき読まれうる設定（`workspace-dir` とその祖先）は上の前段で検査済みなので、未検査の設定で cargo が動くことはない。

.crate の中身（展開した木）に対する `.cargo`・`rust-toolchain` の検査は置かない。.crate に入るのはメンバーのディレクトリの配下（入れ子のパッケージを除く）と、`readme`・`license-file` で指した 1 ファイルずつで、前者は上の検査の範囲に収まる。どちらにしても、展開した木は build の `cargo build --manifest-path` で読まれるが、作業ディレクトリは `workspace-dir` なので展開先の設定は読まれない。

照合しない場合、`.cargo/config.toml` の `build.rustc-wrapper` などや `rust-toolchain.toml` の `path` で、呼び出し側の設定が package・publish ジョブでもコードを動かせる。呼び出し側の設定は公開するコードと同じく呼び出し側の承認 SHA の一部なので信頼の範囲は変わらないが、pin しておくと変更が release.yml の差分として見える。雛形では pin を推奨する。

### 4.3 呼び出し側のスクリプト

`build-setup-script` と `build-check-script` は呼び出し側の承認 SHA の checkout にあるファイルで、公開するコードと同じ信頼の範囲にある。

| スクリプト | 実行するジョブ・位置 | 受け取る環境変数 |
|---|---|---|
| `build-setup-script` | build: ダイジェスト照合と展開の後、検証ビルドの直前。verify: `--list` の後、dry-run の直前 | `CRATES_RELEASE_PHASE`（`build` / `verify`）・`CRATES_RELEASE_PACKAGES`（空白区切りの検証済みの名前）・`RUNNER_OS` |
| `build-check-script` | build: 検証ビルドの後（ジョブの最後） | 上に加えて `CRATES_RELEASE_TARGET_DIR`（検証ビルドの step の `CARGO_TARGET_DIR`。1 件の `cargo build` も 2 件以上の `cargo package` の検証も、成果物はこの下の `debug/` に出る。§6.3） |

- package と publish では実行しない（両ジョブで実行してよいのは cargo の `metadata`・`pkgid`・`package --no-verify`・`publish --no-verify` と、curl・jq・coreutils だけ）。
- `bash -- <path>` で、作業ディレクトリは checkout のルートにして呼ぶ。スクリプトは `GITHUB_ENV` に書いて後続のステップの環境変数（`LLVM_OBJDUMP` など）を足してよい。後続はビルドのステップだけなので、ガードや照合を欺く経路にはならない。
- パスの検証（§3.4）に通らなければ失敗する。指定が空なら何もしない。
- verify の dry-run（`cargo publish --dry-run`）は作業ツリーが dirty だと失敗しうるので、`build-setup-script` は追跡・未追跡ファイルを増やさないこと。

### 4.4 package

公開物（.crate）のダイジェストを、ビルドコードを動かさないジョブで確定する（抽出元 #3943 の設計）。

| 順 | ステップ | 内容 |
|---|---|---|
| 1〜6 | 先頭 | §4.1 |
| 7 | パッケージのダイジェスト | `package-digest.sh emit`。`cargo package --no-verify --locked -p <対象…>` を 1 回で実行し（2 件以上でも 1 回。cargo が依存順にパッケージ化する）、`${CARGO_TARGET_DIR}/package/` が事前に無いこと・.crate の件数が対象数と等しいこと・各 `<name>-<version>.crate` が通常ファイル（symlink でない）であることを、ファイル名の完全一致で確かめて sha256 を求め（glob で名前を探さない。`foo` と `foo-bar` が衝突するため）、公開順の JSON をジョブ出力 `crates_json` に書く。`CARGO_TARGET_DIR` は digest 用（`crates-release-digest-target`）。ログに `crates-release-sha256 <name> <version> <sha256>` を 1 件ずつ出す |

### 4.5 build

package ジョブのダイジェストと照合した .crate を検証ビルドする。

| 順 | ステップ | 内容 |
|---|---|---|
| 1〜6 | 先頭 | §4.1 |
| 7 | ダイジェスト照合と展開 | `package-digest.sh extract`。`crates_json` を厳密に検証し（要素の形式・件数・`plan.json` との一致）、§4.4 と同じコマンドで .crate を作り直して全件の sha256 を照合する。1 件のときは、一致したファイルを `${RUNNER_TEMP}/crates-release/extract` に展開し、展開先を読み取り専用にする（展開先が既にあれば止める）。2 件以上のときは展開しない（§6.3）。`CARGO_TARGET_DIR` は package と同じ digest 用 |
| 8 | 準備 | `build-setup-script`（指定時） |
| 9 | 検証ビルド | `build.sh`。1 件: 展開したパッケージを `cargo build --locked --manifest-path <展開先>/Cargo.toml` でビルドする（作業ディレクトリは `workspace-dir`）。2 件以上: `cargo package --locked -p <対象…>`（検証あり）を実行する（理由は §6.3）。`CARGO_TARGET_DIR` は 7 とは別の build 用（`crates-release-build-target`。7 の `package/` と検証ありの `cargo package` が衝突しないため） |
| 10 | 確認 | `build-check-script`（指定時） |

sha256 は Linux では `sha256sum`、macOS では `shasum -a 256` で求める（`lib.sh` で吸収）。ジョブの最後の Clean up は、展開先が読み取り専用なので `chmod -R u+w` してから `rm -rf` する。

### 4.6 verify

ガードと、`cargo package --list`・dry-run を行う。package を待たずに並行して走り、ジョブ出力を持たない。

| 順 | ステップ | 内容 |
|---|---|---|
| 1〜6 | 先頭 | §4.1 |
| 7 | 版の一致 | `verify.sh cargo-version`。対象ごとに `cargo pkgid -p <name> --locked` の版が入力と一致すること |
| 8 | 公開状況 | `verify.sh published`。sparse index（`https://index.crates.io/<index-path>`）で対象ごとに版の有無を見る（当該版の行がちょうど 1 件なら公開済み、0 件なら未公開、2 件以上なら失敗）。1 件のとき、公開済みなら失敗する。2 件以上のとき、全件が公開済みなら失敗し、一部が公開済みなら notice を出して未公開のものを dry-run の対象にする（再開の扱いは §6.4。公開済みのものの cksum の照合は publish ジョブが行う）。未公開の名前は公開順に `${RUNNER_TEMP}/crates-release/unpublished`（1 行 1 名。同じジョブの後続のステップだけが読む。`plan.json` は変えない）へ書く |
| 9 | 同梱ファイル | `verify.sh list`。対象ごとの `cargo package --list -p <name> --locked` を Step Summary にだけ記録する（制御文字は `?`、バッククォートは `'` に置換する。ファイル名は workflow command として解釈されうるのでログには出さず、件数だけを出す） |
| 10 | 準備 | `build-setup-script`（指定時） |
| 11 | dry-run | `verify.sh dry-run`。未公開の対象に `cargo publish --dry-run --locked -p <対象…>` を 1 回で実行する。ジョブの最後に置く |

index path は crates.io の規則（1〜2 文字は `<len>/<name>`、3 文字は `3/<先頭 1 文字>/<name>`、4 文字以上は `<先頭 2 文字>/<次の 2 文字>/<name>`）で計算する。名前は小文字にしてから計算する。HTTP 404 は未公開、2xx は本文を jq で解析（解析できなければ失敗）、それ以外と curl の失敗は失敗にする。

### 4.7 publish

| 順 | ステップ | 上限 | 内容 |
|---|---|---|---|
| 1〜2 | 先頭 | - | §4.1 の 1・2。あわせて開始時刻を `${RUNNER_TEMP}/crates-release-started` に書く。続けて `auth: oidc` のときだけ `id-token-guard.sh` で ID トークンを要求できること（`ACTIONS_ID_TOKEN_REQUEST_URL`・`ACTIONS_ID_TOKEN_REQUEST_TOKEN` が空でないこと）を確かめ、無ければ固定文で失敗する（§7.5） |
| 3 | checkout | 3 分 | §4.1 の 3 |
| 4 | 設定の検査 | - | §4.1 の 4 |
| 5 | Rust の準備 | 5 分 | §4.1 の 5 |
| 6 | 対象の解決 | 2 分 | §4.1 の 6 |
| 7 | 公開状況とダイジェストの照合 | 10 分 | `publish.sh precheck`。`crates_json` を検証し、§4.4 と同じコマンドで作り直した .crate の sha256 を全件照合する。index で公開済みのもの（当該版の行がちょうど 1 件）は、index の `cksum` が package ジョブの値と一致すれば「済み」として飛ばす。一致しなければ失敗する（§6.4）。当該版の行が 2 件以上なら、cksum によらず失敗する。全件が済みなら失敗する。curl・jq・timeout の存在もここで確かめる。公開状況の確認より前に、全対象（index で公開済みのものも含む）の crates.io の owner を照合する（§7.7）。順は package-digest の照合 → owner の照合 → index の確認で、いずれも認証より前 |
| 8 | 認証の時刻 | - | `auth: oidc` のとき、現在時刻を `${RUNNER_TEMP}/crates-release/auth-started` に書く |
| 9 | 認証 | 2 分 | `auth: oidc` のときだけ `rust-lang/crates-io-auth-action`（SHA 固定）。トークンは `steps.auth.outputs.token`。post で失効する。30 分を超える公開では、公開のステップの中で `oidc-token.sh` が取り直す（§6.6） |
| 10 | 公開 | なし | `publish.sh publish`。§6.2 の手順で公開し、index の cksum で事後照合する。`auth` ごとに 2 つのステップ（`Publish (oidc)`・`Publish (token)`）に分け、`if` で片方だけが動く。複数件は公開順に 1 件ずつ、公開済み（cksum 一致）は飛ばし、1 件ごとに package/ を消して作り直す。429 は `rate-limit-*` で有界に再試行する。`auth: oidc` で期限が近ければ `cargo publish` の直前にトークンを取り直す（§6.6） |

公開のステップの `env` で、oidc 用は `CARGO_REGISTRY_TOKEN: ${{ steps.auth.outputs.token }}`、token 用は `CARGO_REGISTRY_TOKEN: ${{ secrets.CARGO_REGISTRY_TOKEN }}` を渡す。1 ステップの三項式（`inputs.auth == 'oidc' && steps.auth.outputs.token || secrets.…`）にしないのは、oidc でトークンが空のときに secret へフォールバックしないようにするため（oidc のステップには secret を渡さない）。トークンを持つのはこのどちらかのステップだけ。スクリプトは開始直後にトークンをシェル変数へ移して `unset CARGO_REGISTRY_TOKEN` し、`cargo publish` の起動のときだけ `CARGO_REGISTRY_TOKEN="${token}" timeout … cargo publish …` で渡す（curl・jq・`cargo package` には渡さない）。`cargo publish` の出力は一時ファイルに受け、非表示文字と `::` を無害化してから表示する。

publish ジョブでは呼び出し側のスクリプトを動かさず、ビルドコードも動かさない（`--no-verify`）。

### 4.8 precheck（dry-run だけ）

`mode: dry-run-only` のとき、publish ジョブの認証より前（`publish.sh precheck`）を実 cargo で流すためのジョブ（#541）。publish ジョブは dry-run では `if` で skipped になるので、precheck は dry-run で一度も通らなかった。`workspace-dir` が `.` 以外のとき `publish.sh precheck` が `cd: servo-host: No such file or directory` で失敗する不具合（#537）を、dry-run が全部 success のまま見逃し、本体だけ公開されてホストが出ない版が残った（fandhe-browser 0.2.0、[run 48638238728](https://github.com/Fandhe-AI/fandhe-browser/actions/runs/48638238728)）のが動機。

| 順 | ステップ | 内容 |
|---|---|---|
| 1〜6 | 先頭 | §4.1（tools の取得・入力の検証・checkout・設定の検査・Rust の準備・対象の解決）。publish の 1〜2 にある開始時刻の記録と `id-token-guard.sh` は持たない |
| 7 | precheck | `publish.sh precheck`（§4.7 の 7 と同じスクリプト・同じ env。`CARGO_TARGET_DIR` は `crates-release-precheck-target`）。`crates_json` の検証とダイジェストの再照合、owner の照合（§7.7）、index の確認。`to-publish` を書くが、このジョブの中だけで使われ捨てられる |

- `needs: package`（`crates_json` を受け取るため）。build・verify を待たず並行して動く。`mode: publish` では skipped で、precheck は publish ジョブの中だけで走る（二重に走らない）。publish の `needs` には入れない。
- 認証・公開の経路を持ち込まない: `environment`・`secrets`・`Authenticate`・`id-token-guard.sh`・`publish.sh publish` を持たず、トークンも ID トークンも受け取らない。`permissions` は `contents: read` だけを宣言する（呼び出し側が `id-token: write` を渡していても、このジョブには届かない）。
- `publish.sh precheck` が行うのは認証なしの読み取りだけ（`cargo package --no-verify --locked`・crates.io の owners API と sparse index への GET）。書き込みの API は無い。ネットワークは verify の `published` と同じ crates.io への読み取りで、owners API の呼び出しだけが dry-run にとって新しい。
- publish と同じ判定を dry-run でも行うので、publish で止まる設定は dry-run で先に止まる。例: `auth: oidc` で `crates-io-owners` が空、ダイジェストの不一致、owner の不一致、公開済みの cksum が package ジョブの値と違う、`workspace-dir` に `cd` できない。呼び出し側の雛形（`templates/release.yml`）は `crates-io-owners` を常に渡すので、雛形どおりなら追加の入力は要らない。
- 例外は 1 つだけ。`auth: oidc` で対象のクレートが crates.io に無いとき、dry-run の precheck は `publish.sh` に `CR_PRECHECK_MODE: dry-run` を渡し、この指定があるときに限り失敗にせず `::notice::` にして続行する（exit 0。その crate の owner の照合を飛ばしたことと、クレート名を出す）。dry-run が成功した run は、新しいクレートの初回公開（§12.6）の根拠に使われるため、ここで dry-run を赤にしない。package・build・verify は crates.io にクレートが無くても通る（verify の `published` は index の 404 を未公開として扱い、owner も見ない）ので、初回公開の手順は dry-run の success で成り立つ。公開（`mode: publish`）は従来どおり publish の precheck が止める。
- `CR_PRECHECK_MODE` を渡すのはこのジョブの precheck のステップだけで、publish ジョブには渡さない（静的検査 R10 が固定する）。値は空か `dry-run` だけで、それ以外は `publish.sh precheck` が失敗する。`publish.sh publish` は読まない。publish ジョブ（`mode: publish`）の挙動は変わらず、上の例外も従来どおり認証より前に失敗する。ダイジェストの不一致・公開済みの cksum の不一致・owner の不一致・`crates-io-owners` が空（oidc）・`cd` の失敗・全件が公開済み（verify の `published` も同じ条件で失敗するため、precheck だけ通しても run は赤のまま）などは、dry-run でも失敗のまま。
- 時間の上限はジョブが 30 分。ステップの上限は publish と同じ（checkout 3 分・Rust の準備 5 分・対象の解決 2 分・precheck 10 分）。
- 静的な検査は `cases-workflow.inc` の `check_publish_structure` の R1〜R10（§5）。実 cargo では `crates-release-test.yml` の `dry-run`（`workspace-dir: crates-release/tests/fixture`）が通す。

## 5. スクリプト

置き場所は `crates-release/scripts/`。各スクリプトは `set -euo pipefail`、作業ディレクトリは `workspace-dir`（`config-guard.sh` と呼び出し側のスクリプトの起動だけ checkout のルート）。ジョブの YAML の `run:` は固定の 1 行でスクリプトを呼び、式を展開しない（例外は §4.1 の 1 の tools の取得）。

| ファイル | サブコマンド | ジョブ | 役割 | 抽出元 |
|---|---|---|---|---|
| `lib.sh` | - | 全部 | 共通関数（`fail`（固定文で `::error::`）・`require_cmd`・`sha256_of`・`index_path`・`index_has_version`（index の参照。404 と当該版の行が 0 件を未公開とし、ちょうど 1 件のときだけその cksum を返す。2 件以上・他の失敗・解析不能は失敗）・`plan.json` の読み取り（`plan_load`）・`owners_parse`（`crates-io-owners` の検証）・`pin_parse`（複数ディレクトリの sha256 pin の検証。§4.2）・`crates_io_owners_check`（owners API の照合。§7.7）。書くのは `resolve.sh`） | 各スクリプトの重複部分 |
| `guard-inputs.sh` | - | 全部 | 入力の検証と承認 SHA の照合（§3.4。checkout より前に走る） | release.yml の inline の承認 SHA の検証・`release-verify.sh version-format` |
| `id-token-guard.sh` | - | publish | `auth: oidc` で ID トークンを要求できないとき（呼び出し側のジョブに `id-token: write` が無い）、認証より前に固定文で失敗する（§7.5）。`auth: token` では何もしない | 新規 |
| `config-guard.sh` | - | 全部 | `workspace-dir` から checkout のルートまでの Cargo と rustup の設定の検査（§4.2。先頭で `workspace-dir` の symlink・種別の検査も行う） | `release-config-guard.sh` |
| `rustup-setup.sh` | - | 全部 | rustup の確認と `rustup show` | `release-rustup-setup.sh` |
| `resolve.sh` | - | 全部 | メンバー側の設定の検査（§4.2）・対象の解決・公開可否・版の一致・公開順・2 件以上のときの cargo の版（§4.1） | 新規（fandhe-db の `cargo metadata` による解決・fandhe-browser の公開順） |
| `package-digest.sh` | `emit` / `extract` / `check`（`check` は `extract` と同じ照合だけで展開しない） | package / build / publish / precheck | パッケージ化とダイジェスト（§4.4・§4.5・§4.7・§4.8） | `release-package-digest.sh` |
| `build.sh` | - | build | 検証ビルド（§4.5） | `release-package-build.sh` |
| `run-caller-script.sh` | `setup` / `check` | build / verify | 呼び出し側のスクリプトの検証と起動（§4.3） | 新規 |
| `verify.sh` | `cargo-version` / `published` / `list` / `dry-run` | verify | 公開前の検証（§4.6） | `release-verify.sh` |
| `publish.sh` | `precheck` / `publish` | publish（`precheck` は dry-run の precheck ジョブも） | 公開状況の照合と、依存順の公開・429 の再試行・事後照合（§4.7・§4.8・§6） | `release-publish.sh`・fandhe-browser の `scripts/release.sh publish` |

テスト（#405）は 2 層ある。(1) `crates-release/tests/test.sh`: cargo・curl・sleep・timeout・rustup を `$ROOT/bin` のスタブに差し替え、各サブコマンドの成功と失敗・ログに値が出ないこと・workflow の静的な不変条件（SHA 固定・トップレベルに `permissions` が無い・publish は `permissions` を宣言しない・他のジョブは `contents: read` だけ・`id-token` の宣言が無い等。publish ジョブの構造は次の段落）を確かめる。index の応答はスタブの curl が `$STUB_INDEX_DIR` のファイルから返す（本番スクリプトにテスト用の変数は入れない）。(2) `.github/workflows/crates-release-test.yml`: `scripts-test`（ubuntu・macOS の `/bin/bash` 3.2。macOS は main への push だけで、PR では ubuntu だけ。`dry-run` の `build-runners` も同じ）と、fixture に対して本体を `mode: dry-run-only`・`auth: token` で呼ぶ `dry-run`（publish は skipped で、OIDC・environment には触れない。代わりに precheck ジョブが `publish.sh precheck` を実 cargo で通し、`workspace-dir` が `.` 以外の経路も確かめる〔§4.8〕。呼び出し側の権限は `contents: read` だけで、`id-token: write` なしで run を開始できることも確かめる）。

publish ジョブの構造（#482）と precheck ジョブの構造（#541）。`dry-run` の run では publish が skipped になり、次の約束事が壊れても CI は気づかない（precheck は dry-run で動くが、認証・権限を持たない約束は動かして確かめられない）。そのため `crates-release/tests/cases-workflow.inc` の `check_publish_structure` が、workflow を行単位（コメント行を除く）で照合して固定する。`yq` などは足さず、現在と違う書き方は失敗に倒す（書き方を変えたら検査も直す）。各検査には、1 か所だけ壊した複製で失敗することを確かめる負のケースを付ける（改変が空振りしたときも失敗にする）。

| 検査 | 固定する内容 |
|---|---|
| P1・P2・P3 | publish の `needs: [package, build, verify]`・`if: inputs.mode == 'publish'`・`environment: ${{ inputs.environment }}`（行全体の一致。付け足しや別の形式は失敗） |
| S1・S2 | `Validate inputs` → `Check id-token permission` → `Checkout` → `Check digest and published`（precheck）→ `Authenticate` → `Publish` の順。ステップは名前でなく内容（`guard-inputs.sh`・`id-token-guard.sh`・`crates-io-auth-action`・`publish.sh` の呼び出し）で特定し、出現数を数える（認証の action と `id-token-guard.sh` はファイル全体で 1 回） |
| S3 | `Validate inputs` と precheck は `if` と `continue-on-error` を持たない。`Check id-token permission` は `if: inputs.auth == 'oidc'` だけ |
| C1 | `Authenticate`・`Publish (oidc)` は `if: inputs.auth == 'oidc'`、`Publish (token)` は `if: inputs.auth == 'token'` |
| D1・D2・D3 | oidc のステップは `steps.auth.outputs.token` だけ、token のステップは `secrets.CARGO_REGISTRY_TOKEN` だけを持ち、互いを参照しない。`secrets` の参照と `CARGO_REGISTRY_TOKEN` の env は、この 2 つのステップの外に無い（§7.6） |
| K1 | 全ジョブの checkout が `ref: ${{ github.sha }}` と `persist-credentials: false` を持つ（4 つ以上） |
| O1・O2 | build は `needs: package`。package の `crates_json` の output と、build・precheck・両 Publish での `needs.package.outputs.crates_json` の受け取り |
| R1・R2・R3 | precheck ジョブの `needs: package`・`if: inputs.mode == 'dry-run-only'`・`environment` が無いこと（行全体の一致） |
| R4・R5 | precheck の `permissions` が `contents: read` の 1 行だけで、precheck の中に `secrets`・`id-token`・`steps.auth`・`CARGO_REGISTRY_TOKEN`・`crates-io-auth-action`・`id-token-guard.sh`・`publish.sh" publish` が無い |
| R6・R7 | precheck のステップの順が `Validate inputs` → `Checkout` → `Check config` → `Set up Rust` → `Resolve targets` → `Precheck (dry-run)`。`Validate inputs` と `Precheck (dry-run)` は `if` と `continue-on-error` を持たない |
| R8・R9 | precheck の `CR_CRATES_JSON`・`CR_AUTH`・`CR_WORKSPACE_DIR`・`CARGO_TARGET_DIR`（`runner.temp` 配下の絶対パス）・`CR_PRECHECK_MODE: dry-run` の渡し方。`publish.sh" precheck` を呼ぶステップがファイル全体で publish と precheck の 2 つ |
| R10 | `CR_PRECHECK_MODE` がファイル全体で 1 行（precheck ジョブの precheck のステップ）だけで、publish ジョブ（と verify）には無い |

スクリプトの層では、`cases-release.inc` が dry-run の precheck ジョブと同じ条件（`CARGO_REGISTRY_TOKEN`・`ACTIONS_ID_TOKEN_REQUEST_*` が無い環境、`workspace-dir` が `a/b`、`auth` が oidc・token）で `publish.sh precheck` を流し、通ること・`cargo publish` を呼ばないこと・トークンが cargo に渡らないこと・書き込みの要求をしないことを確かめる。あわせて `CR_PRECHECK_MODE=dry-run` の指定ありで「crates.io に無いクレート（oidc）」が通ること、指定なしでは従来どおり失敗すること、指定があっても全件が公開済み・ダイジェスト・cksum・owner の不一致・`crates-io-owners` が空・`cd` の失敗・不明な値は失敗すること、`publish.sh publish` が指定の影響を受けないことを確かめる。

固定しないもの。`Record auth time` の `if`（期限の計算の補助で、公開の安全性に影響しない）、verify の `needs`（package と並列に動く設計で、publish の `needs` に 3 つ全部があれば足りる）、既存の検査（SHA 固定・`permissions`）への負のケース（本 issue の範囲外）。

## 6. 複数クレートの公開

### 6.1 比較

| 観点 | A: cargo の複数パッケージ公開（`cargo publish --workspace` / `-p … -p …`） | B: スクリプトが依存順に 1 件ずつ `cargo publish -p <name>` |
|---|---|---|
| 依存順 | cargo が決める | `resolve.sh` が決める |
| 未公開の依存を含む検証 | 可能。cargo が手元で作った .crate を registry に重ねて解決する（PR #15636 の説明、§6.3 で確認） | 1 件ずつの dry-run はできない（依存が registry に無い）。dry-run だけ A の方式を使えばよい |
| 途中で失敗したとき | 非アトミック。公開済みと未公開が混じる（Cargo 1.90 の CHANGELOG） | 同じく非アトミック。ただしどこまで公開したかをスクリプトが把握し、Step Summary に残せる |
| 再開 | 選んだ中に公開済みの版があると止まる。飛ばす機能は cargo#13397（open、2026-12-06 時点）で未実装 | index を見て公開済みを飛ばせる |
| 429（レート制限） | cargo が失敗して終わる | 待って有界に再試行できる（fandhe-browser の先例） |
| 事後照合 | 全件の公開後にまとめて見るしかない | 1 件ごとに index の cksum を照合し、不一致なら次を公開しない |
| OIDC の 30 分 | 長い待ちを挟めない | 残り時間を見て、足りなければトークンを取り直す。取り直せなければ公開を始めない（§6.5・§6.6） |
| Cargo の版 | 1.90 以上 | 公開は版を問わない（dry-run とパッケージ化で 2 件以上なら 1.91 以上。§4.1 の 6） |

### 6.2 決定

パッケージ化（package・build・publish の照合）と dry-run（verify）は A を使い、アップロードは B にする。

1. package ジョブは `cargo package --no-verify --locked -p <全対象>` を 1 回で実行してダイジェストを確定する。
2. verify ジョブは未公開の対象に `cargo publish --dry-run --locked -p <対象…>` を 1 回で実行する。
3. publish ジョブは公開順に次を繰り返す。
   1. index を見て、公開済みで cksum が一致すれば飛ばす（不一致なら失敗。§6.4）。当該版の行が 2 件以上なら失敗する。
   2. `timeout --kill-after=10s 300s cargo package --no-verify --locked -p <name>` で、このクレートだけを作り直し、package ジョブの値と一致することを確かめる。一致しない・時間切れなら、このクレートを公開せずに止める。依存先は前の周回で公開して index の cksum を照合済みなので、単独でも解決できる。
   3. 時間の予算（§6.5）を確かめ、足りなければ公開を始めずに止める。作り直しの後、`cargo publish` の直前に確かめるので、作り直しにかかった時間も予算に入る。
   4. `timeout --kill-after=30s 600s cargo publish -p <name> --locked --no-verify`。出力を一時ファイルにも残す。
   5. 出力に `status 429 Too Many Requests` か `failed to get a 200 OK response, got 429` があり、index に版が無ければ、`rate-limit-wait-seconds` 待って 2. から再試行する（`rate-limit-retries` 回まで。待つ前にも予算を確かめる）。
   6. index の当該版の `cksum` を 20 秒間隔で最大 15 回取得し、package ジョブの値と照合する。照合するのは当該版の行がちょうど 1 件のときだけで、0 件なら次の回へ進み、2 件以上なら待たずに失敗する（先頭の行が一致していても成功にしない）。一致すれば次へ。現れない・不一致なら失敗して残りを公開しない（文言は §8）。

1 件のときもこの手順で動き、抽出元の publish ジョブと同じ照合（認証の前の照合・公開・事後照合）になる。

理由:

- 再開と 429 の再試行は受け入れ条件で、A では満たせない（cargo#13397 が未実装）。B は #404 で実装済み: 公開済み（cksum 一致）は precheck と各周回の再確認で飛ばし、不一致は公開前に失敗する。`cargo publish` も `package/` を作るため、各周回の作り直しの前に必ず消す。429 は整形前の出力で判定し、index に版が無いときだけ、待つ前に予算を確かめて再試行する。
- 1 件ごとの事後照合で、不一致や未確認の公開の後に次のクレートを重ねない。公開は取り消せないので、止める位置を細かくする。
- dry-run とパッケージ化は、未公開の依存を含む検証ができる A しか選択肢が無い。

### 6.3 ローカルで確かめたこと

cargo 1.100.1（2026-12-06）で、`b` が `a` に依存する 2 クレートの workspace（どちらも crates.io に無い名前）を作って確かめた。

| 確認 | 結果 |
|---|---|
| `cargo package --no-verify --locked -p a -p b` | 成功。`-p` の順を入れ替えても各 .crate の sha256 は同じ。ファイルの mtime を変えても同じ |
| `cargo package --no-verify --locked -p b`（`a` が未公開） | 失敗（`no matching package named a found`） |
| `b` の .crate に入る `Cargo.lock` | `a` を `source = "registry+https://github.com/rust-lang/crates.io-index"`、`checksum` = `a` の .crate の sha256 で記録する |
| `a` の .crate を置いた local-registry を crates.io の代わりにして `cargo package --no-verify --locked -p b` | 成功し、sha256 は 1 行目の `b` と一致した（§6.2 の 3.2 の根拠） |
| `b` の .crate を workspace の外に展開して `cargo build --locked` | 失敗（`a` を registry に見つけられない）。`[patch]` で `a` を差し替えると `--locked` で失敗する |
| `cargo publish --dry-run --locked -p b -p a` | 成功。`a`、`b` の順にパッケージ化・検証ビルドし、アップロードを中止する |
| `cargo package --locked -p a -p b`（検証あり） | 成功。.crate の sha256 は `--no-verify` と同じ。検証ビルドの成果物は `CARGO_TARGET_DIR/debug/` に出る（Cargo 1.91 の「Always reuse the workspace's target-dir during the package verification」と一致） |

このため、2 件以上の build ジョブは抽出元の「照合した .crate そのものを展開してビルドする」をそのまま使えない。build ジョブでは、全件のダイジェストを照合してから `cargo package --locked -p <対象…>`（検証あり）で cargo が作り直した .crate を検証ビルドする。保証は「照合した .crate と同じ入力から作り直したものをビルドした」までに弱まる（抽出元の verify の dry-run と同じ限界）。1 件のときは抽出元と同じ保証のまま。照合した .crate を crates.io の他の依存と合わせて解決する方法（local-registry に全依存を集めるなど）は、必要になったら別 issue で検討する。

### 6.4 再開

- 同じ run の「Re-run failed jobs」で publish ジョブだけを再実行すると、package ジョブの出力（ダイジェスト）がそのまま使われ、公開済みの分は飛ばされる。OIDC のトークンも取り直す。これを再開の標準の手順にする。再実行のたびに environment の承認（required reviewers がある場合）が求められる見込みで、承認の回数は「最初の run 1 回 + 止まって再実行した回数」になる（未確認、§10）。止まるのは、取り直せない・ジョブの上限に達した・429 の上限などのときだけ（期限切れだけでは止まらない。§6.6）。
- 新しい run で再開してもよい。package ジョブが作り直したダイジェストと index の cksum が一致する公開済みのクレートは飛ばす（同じコミット・同じツールチェーンなら一致する。.crate は `.cargo_vcs_info.json` にコミットの SHA を含むので、一致すれば同じコミットから作ったものでもある。fandhe-browser の `.cargo_vcs_info.json` の照合を包む）。
- 公開済みで cksum が一致しないものがあれば失敗する（別のコミット・別のツールチェーンで作られたもの）。所有者が判断する。
- 1 件の公開で、その版が既に公開済みなら verify が失敗する（抽出元と同じ）。
- `Cargo.lock` が無いと、作り直しのダイジェストが依存の解決の時刻で変わり、この一致を保てない。そのため `Cargo.lock` を必須にしている（§6.7）。

### 6.5 時間の予算

1 件のアップロードと事後照合の最悪の所要時間を W = 600 + 30（`cargo publish` の上限と KILL までの猶予）+ 730（事後照合 15 × 30 + 14 × 20）= 1360 秒とする。その前の単独の作り直し（§6.2 の 3.2）は 300 + 10 秒で打ち切る。

- **ジョブの上限**: 作り直しの後、`cargo publish` の直前（§6.2 の 3.3）と 429 の待ちの前に、`現在 + W + 240 ≤ 開始時刻 + publish-timeout-minutes × 60` を確かめる（429 の待ちの前は `現在 + 待ち時間 + 310 + W + 240`）。作り直しの途中でジョブの上限に達しても、アップロードは始まっていないので公開は起きない。満たさなければ公開を始めずに止める（失敗。済み・未着手を Step Summary に出し、再開の手順を案内する）。
- **公開より前のステップ**: checkout 3 分・Rust の準備 5 分・解決 2 分・照合 10 分・認証 2 分の上限で合計 1320 秒。1 件なら 1320 + 310（作り直し）+ 1360 + 240 = 3230 秒（53 分 50 秒）。抽出元の 45 分（照合 5 分・解決なし・作り直しなし）より大きいので、`publish-timeout-minutes` の既定と下限を 55 分にする。複数件は呼び出し側が件数に応じて上げる（上限 360 分）。
- **OIDC のトークン**: crates.io のトークンは 30 分有効。`auth-started` から 1800 秒の時点を期限とし、作り直しの後、`cargo publish` の直前に `現在 + 630 + 60 ≤ 期限` を確かめ、満たすときだけ `cargo publish` を始める（トークンを使うのはアップロードの開始時だけで、作り直しと事後照合は使わない）。満たさなければ**取り直す**（§6.6）。取り直し 1 回の上限は、ID トークンの要求 30 秒 + 交換 30 秒 + 旧トークンの失効 30 秒 = 90 秒（curl の `--max-time`）。取り直した後にもう一度確かめ、満たさなければ止める。取り直せないとき（§6.6）は、公開を始めずに止め、「Re-run failed jobs で再開する」と案内する。取り直しの回数の上限は、公開する件数 ×（429 の再試行の上限 + 1）。
- **判定の順序**: `cargo publish` の直前は、OIDC（取り直しを含む）→ ジョブの上限の順に確かめる。取り直しにかかった時間をジョブの上限の判定に入れるため。
- **件数の上限**: OIDC の 30 分では決まらず、ジョブの上限（55〜360 分）だけで決まる。`publish-timeout-minutes` の目安は、最悪値で `1320 + 件数 × (310 + 1360 + 90) + 240` 秒。通常は 1 件ずつ数分で済むので、ずっと短い。
- **429**: 待ちの前にも上の確認をする。ただし OIDC は、取り直せないときだけ待ちの前に止める（`現在 + 待ち + 310 + 690 ≤ 期限` を満たさないとき）。取り直せるときは止めず、待ちの後の `cargo publish` の直前で取り直す。crates.io の新規クレートの制限（fandhe-browser のコメントでは burst 5 件・以後 10 分に 1 件）に当たるのは、共通ワークフローの外で所有者が手元から行う初回公開（§12.6。Trusted Publishing は既存のクレートにしか登録できない）。共通ワークフローの 429 の再試行が主に相手にするのは既存クレートの新しい版の制限で、その値は未確認（§10）。

### 6.6 OIDC の期限をまたぐ公開

1 回の認証で公開できるのは 30 分に収まる件数までで、fandhe-backend（15 件）・fandhe-ai（9 件）・fandhe-browser（8 件）の一括公開では、止まって再実行する回数が増える。目的は止まる回数を減らすことで、安全性の修正ではない。次の 2 つの性質は保つ: 公開済みで cksum が一致するクレートは飛ばす。fail-closed であること。

| 案 | 判断 | 理由 |
|---|---|---|
| (a) スクリプトの中でトークンを取り直す | **採る** | トークンを持つステップが増えず（§7.6）、workflow を変えない。最初のトークンは今までどおり実績のある SHA 固定の action が取る |
| (b-1) 認証と公開のステップの組を workflow に静的に複数並べる | 採らない | トークンを持つステップが増える（§7.6 に反する）。組の数が静的な上限になる。先の組のトークンはジョブの終わりの post まで有効なまま残る |
| (b-2) publish を複数のジョブに分ける | 採らない | ジョブの数は静的にしか書けず、matrix の順序と打ち切りに頼ることになる。各ジョブで checkout・rustup・照合など約 1320 秒の前段を繰り返す。required reviewers のある environment は、ジョブが順に待ちに入るたびに承認が要る見込み（未確認、§10）。workflow の大きな変更が要る |
| (c) 止めて再実行する運用のまま | 採らない（(a) が取り直せないときのフォールバックとして残す） | 実測してから決める案だが、OIDC での実公開はまだ無く、この issue の作業でも `mode: publish` は実行しないので実測できない。見込み件数では再実行と環境の再承認が複数回になる |
| (a') 最初のトークンもスクリプトで取り、action をやめる | 採らない | 実績のある固定 action の経路（件数が少ない場合の大半）を変える。テスト・文書（§4.7・§7.3）の変更が大きい。必要になれば別 issue にする |

**取り直しの手順**（`oidc-token.sh`。`publish.sh` から source する）。次の 1 件の `cargo publish` の直前に、残りが足りないと分かったときだけ行う。

1. 旧い自前のトークンがあれば失効させる（同時に有効な自前のトークンは 1 つまで）。
2. `auth-started` を現在時刻へ書き換える（要求の前に書く。保守側）。
3. runner の `ACTIONS_ID_TOKEN_REQUEST_URL` に `&audience=crates.io` を付け、`Authorization: bearer <ACTIONS_ID_TOKEN_REQUEST_TOKEN>` で GET し、応答の `.value`（JWT）を取る。
4. `POST https://crates.io/api/v1/trusted_publishing/tokens`、本文 `{"jwt": …}` で crates.io のトークンに交換する。応答の `.token` を、英数字・`-`・`_` の 16〜255 文字に限って受ける（`::` や改行を含む値は拒む）。
5. 取れたらすぐ `::add-mask::` を出し、以後の `cargo publish` にそのトークンを渡す。終了時（成功・失敗とも）と次の取り直しの前に、`DELETE`（同じエンドポイント、`Authorization: Bearer`）で失効させる。失効に失敗しても警告して続ける（30 分で切れる）。ジョブが強制終了されて失効できなかった場合も同じ。

action が取ったトークンは失効させない（post が `DELETE` し、失敗すると例外になりジョブが失敗しうるため）。

**取り直せないとき**は今の fail-closed の動きに戻る: ID トークンを要求する変数が無い・形式が不正、要求や交換の失敗、取り直しの上限。いずれも公開を始めずに止まり、Re-run failed jobs を案内する。secret へのフォールバックはしない。`auth: token` では取り直さない。

出典: 交換と失効のやり方は、固定している `rust-lang/crates-io-auth-action`（`3268eb413133e2960fa4ae0e963ca76380c54cd9`、v1.0.6）の `src/main.ts`・`src/post.ts`・`src/utils.ts`・`src/registry_url.ts` を読んで合わせた。ID トークンの要求方法は GitHub の OIDC の文書（Authorization の bearer と `audience` の付与）に、応答の `.value` は `@actions/core` の `getIDToken` の実装に基づく（実機は未確認、§10）。

### 6.7 Cargo.lock を持たないリポジトリ

`Cargo.lock` をコミットしないリポジトリ（ライブラリ中心の運用）は**非対応**にする。`workspace-dir` に通常ファイルの `Cargo.lock` が無ければ、全ジョブの設定の検査（§4.2）が rustup・cargo を呼ぶ前、publish では認証より前に固定文で失敗する。

#### 実測（cargo 1.100.1。fixture から `Cargo.lock` を消して実行）

| コマンド（スクリプト） | `Cargo.lock` が無いときの結果 |
|---|---|
| `cargo metadata --format-version 1 --locked --no-deps`（`resolve.sh`） | 成功。lockfile は作らない |
| `cargo package --no-verify --locked -p …`（`package-digest.sh`） | 成功。その場で依存を解決し、.crate に `Cargo.lock` を入れる。workspace には残らない |
| 外部依存（`itoa = "1"`）を足した同コマンド | 成功。.crate の `Cargo.lock` にはその時点の最新版が入る。**ダイジェストは index の状態で変わる** |
| `cargo package --list --locked` / `cargo publish --dry-run --locked`（`verify.sh`） | 成功 |
| `cargo pkgid -p <name> --locked`（`verify.sh cargo-version`） | 失敗（`a Cargo.lock must exist for this command`） |
| `cargo build --locked`（workspace 内） | 失敗（`cannot create the lock file … because --locked was passed`） |

`build.sh` の 2 つのコマンドと本物の `cargo publish` は未実測（未確認）。

対策前の挙動は、package ジョブが緑になり（依存の解決が時刻で変わるダイジェストを出す）、並行する verify ジョブが `cargo pkgid failed` という分かりにくい文で失敗するものだった。publish は needs で止まるので公開は起きないが、最初のステップで固定文にはなっていなかった。

#### 比較と決定

| 観点 | A: 非対応（先頭で固定文。採用） | B: package ジョブで lockfile を作って後続へ渡す |
|---|---|---|
| ダイジェストの再現性 | 承認した SHA の `Cargo.lock` で決まる | 依存の解決が実行時の index で変わる。package → build / verify → publish の間（environment の承認待ち・Re-run failed jobs）に依存の新版が出ると、作り直した .crate のダイジェストが一致しない（§6.4）。避けるには lockfile の中身を出力で全ジョブへ渡して照合する必要があり、verify は package と並行なので needs の構成から変わる |
| 信頼モデル（§7.1） | 依存の版は `expected_sha` で固定される | 依存の版が承認 SHA に入らず、公開時点の最新が入る。build / verify で未レビューの build.rs・proc-macro が動く |
| 変更量 | 検査 1 か所・テスト・文書 | ジョブ構成・出力・照合の追加 |
| 呼び出し側の負担 | `cargo generate-lockfile` して `Cargo.lock` をコミットする（1 回） | なし |

B は §7.1 の「公開するコード・`Cargo.lock` は `expected_sha` で固定する」前提を崩し、§6.4 の再開の一致も保てないので採らない。A は元に戻せる。必要になれば B を別の issue で、lockfile の内容を出力で全ジョブへ渡して照合する設計から検討する。

#### 検査

- `config-guard.sh`: `workspace-dir/Cargo.lock` が無ければ `Cargo.lock is not found in workspace-dir (…)`、あるが通常ファイルでない（symlink・ディレクトリ）なら `workspace-dir/Cargo.lock must be a regular file`。symlink を拒むのは checkout の外のファイルを読ませないため。
- `resolve.sh`: `cargo metadata` の `workspace_root` を物理パスにしたものが `workspace-dir` と一致しなければ `workspace-dir must be the root of the Cargo workspace` で失敗する。Cargo は lockfile を workspace のルートから読むので、`workspace-dir` が祖先の workspace のメンバーだと、検査した `Cargo.lock` は使われない。これまでも、メンバーが `workspace-dir` の外なら失敗していた（§4.2）。新たに止まるのは、祖先の仮想 workspace の全メンバーが `workspace-dir` の配下にある構成だけ。

呼び出し側は、移行の前に `cargo generate-lockfile` で `Cargo.lock` を作ってコミットする。呼び出し側は `@latest` で参照するので、この変更は本リポジトリへのマージ後の次の run から効く。

## 7. 信頼モデル

### 7.1 何を信頼するか

| 対象 | 取得元 | 固定のしかた |
|---|---|---|
| 本ワークフロー | `Fandhe-AI/actions` | 呼び出し側の `uses:` の `@latest`（解決されたコミットが `job.workflow_sha`） |
| スクリプト | 同上 | `job.workflow_sha`（`@latest` が解決されたコミット。本ワークフローと同じ） |
| `actions/checkout`・`crates-io-auth-action` | 第三者 | 本ワークフローの中の 40 桁の SHA |
| 公開するコード・`Cargo.lock`（必須。§6.7）・設定・呼び出し側のスクリプト | 呼び出し側 | `expected_sha` = `github.sha` |
| ツールチェーン | rustup（runner に導入済み） | 呼び出し側の `rust-toolchain.toml`（任意で sha256 を固定） |

### 7.2 呼び出し側の参照（`@latest`。SHA 固定の例外は 2026-12-11 に撤回）

決定: ユーザー判断（2026-12-11）。2026-12-06 の「呼び出し側は 40 桁のコミット SHA で固定する」例外を撤回した。理由は「Fandhe-AI org のものは安全とする」。`Fandhe-AI/actions` への参照は例外なく `@latest`（組織の方針。2026-08-18）に揃える。

- 撤回した例外の理由は、crates.io の Trusted Publishing が、どの reusable workflow が動いたか（`job_workflow_ref`）を見ないこと（§7.3）だった。`@latest` では、本リポジトリの main に入った変更が、各リポジトリの `id-token: write` と environment の下で、次の公開からそのまま動く。誤りでも侵害でも、全リポジトリの全クレートの公開物を差し替えられる。この事実は変わらず、本リポジトリの main への変更が公開に直接効くことを、org の中のものは安全とする判断で受け入れた。
- tools（スクリプト）は `job.workflow_sha` から取得する（§4.1 の 1）。`@latest` で呼んでも、`latest` タグが解決されたコミットの workflow とスクリプトが組で動き、片方だけ別の版になることは無い。
- 互換のない変更は呼び出し側の次の公開から効く。入力の改名・削除・意味の変更は、本リポジトリの PR に消費側と必要な追随変更を書く（`AGENTS.md` §3 の「後方互換性」）。
- 呼び出し側に残る防御は、`expected_sha`（承認したコミットの照合。§3.4）、environment の保護ルール（承認者・ブランチの制限。§7.4）、呼び出し側のリポジトリへの書き込み権限である。
- 第三者の action（`actions/checkout`・`crates-io-auth-action`）の 40 桁 SHA での固定は変えない（§1 の「action の固定」）。

参照の方針は次の文書に書いた（#406 で例外を書き、2026-12-11 に撤回の形へ直した）。

- `CLAUDE.md` の「利用側の参照方法」
- `AGENTS.md` §1 の「アクション参照」（AI レビューの基準）
- `.claude/rules/coding-actions.md` の「利用側の参照」

### 7.3 Trusted Publishing が照合するもの

crates.io の実装（[`trustpub/tokens/exchange`](https://github.com/rust-lang/crates.io/blob/main/src/controllers/trustpub/tokens/exchange/mod.rs)、`crates_io_trustpub/src/github/{claims.rs,workflows.rs}`）を読んだ結果:

- `repository`（owner/name、大小を区別しない）と `repository_owner_id`
- `workflow_ref` から取り出したファイル名だけ（`([^/]+\.(yml|yaml))(@.+)`）
- `environment`（crates.io 側の設定に environment があるときだけ一致を要求する）
- `job_workflow_ref` は見ない。`workflow_run`・`pull_request_target` のイベントは拒否する

reusable workflow の中のジョブでも、`repository` と `workflow_ref` は呼び出し側のもの（GitHub の [OIDC with reusable workflows](https://docs.github.com/en/actions/how-tos/secure-your-work/security-harden-deployments/oidc-with-reusable-workflows)）。したがって登録は「呼び出し側のリポジトリ・`release.yml`・environment 名」で、本ワークフローのファイルは登録しない。実機では未確認（§10）。

帰結として、crates.io から見ると呼び出し側の `release.yml` を書き換えられる者は誰でも公開できる。呼び出し側のリポジトリへの書き込み権限と environment の保護ルール（承認者・ブランチの制限）が防御で、本リポジトリ側の変更は `@latest` により次の公開からそのまま効く（§7.2。org の中のものは安全とする判断）。

### 7.4 environment

- `environment:` は呼ばれる側の publish ジョブに書く（呼び出し側のジョブは `environment` を書けない）。GitHub の文書: 「To use an environment secret in a reusable workflow, set `environment` on the job in the reusable workflow.」「The job that calls the reusable workflow can't use the `environment` keyword.」
- environment は呼び出し側のリポジトリの environment として解決され、その保護ルール（required reviewers・deployment branch policy）と environment secret が効く見込み。文書に明記は無く、未確認（§10）。
- `mode: dry-run-only` では publish ジョブ自体が skip され、environment に触れない。dry-run で動く precheck ジョブ（§4.8）も `environment` を持たない。
- ブランチの制限（fandhe-browser・fandhe-ai の「main からだけ公開」）は、共通側で `mode: publish` を呼び出し側の default branch の ref に固定し（`guard-inputs.sh`。入力にはしない）、environment の deployment branch policy と二重にする。`expected_sha` がコミットを固定し、ref の固定と branch policy が起動元のブランチを決める。固定の検査は最初のジョブの Validate inputs で走るので、承認者への依頼より前・認証より前に固定文で失敗する。

**#480 の検討（実行 ref の制限と environment の保護の確認）**

| 対象 | 共通側に入れるか | 手段 | 要る権限 | 理由 |
|---|---|---|---|---|
| 実行 ref の制限 | 入れる | `guard-inputs.sh` で `github.ref` を default branch と完全一致で照合 | 追加なし（コンテキストの値だけで API を呼ばない） | 設定ミス（branch policy が外れた・広がった）と、他ブランチからの dispatch を共通側で止められる。入力にしないのは、呼び出し側が広げられる面を増やさないため（全リポジトリの policy は `main` だけで、他の ref から公開する要件が無い。入力は後から後方互換で足せる）。文字列 `refs/heads/main` の固定にしないのは、default branch の名前が違うリポジトリにも合わせるため |
| environment の保護（required reviewers・branch policy）の確認 | 入れない（今回） | 呼び出し側の別 guard ジョブ（`crates-release/README.md` 参照） | `GET environments/{name}` と `GET environments/{name}/deployment-branch-policies` に `actions: read`（文書の権限表と fandhe-browser の guard の実例による見込み） | 下の 4 点 |

- ref の制限の限界: 呼び出し側の `release.yml` を書き換えられる者は、共通側を呼ばずに公開できる（§7.3 の帰結は変わらない）。防げるのは設定ミスと、書き込み権限を持たない経路からの起動。
- 確認を見送る理由: (1) `actions: read` を足すには呼び出し側の `uses:` のジョブの権限を増やす必要があり、§7.5 の最小権限と各リポジトリの契約テストとぶつかる（publish ジョブは呼び出し側の権限をそのまま使う）。(2) `contents: read` だけで読めるかは未確認（§10）。(3) 書き込み権限を持つ者は共通側の呼び出しを外せるので、共通側で確かめても防げるのは保護ルールを外す設定ミスの検出までで、呼び出し側の別ジョブでも同じ価値が得られる。(4) 匿名の API では読まない: 公開 repo の environment は匿名で 200 が返ることを 2026-12-07 に確認したが、IP ごとに 60 回/時の上限があり GitHub ホステッド runner は IP を共有する。fail-closed なら偽陽性の失敗、fail-open なら確認として意味がなく、private repo では読めない。
- 代わりに、呼び出し側に `contents: read` と `actions: read` だけを持つ guard ジョブを置き、`uses:` のジョブを `needs: guard` にすることを推奨する（`actions: read` は guard にだけ付け、publish ジョブの権限は増やさない）。ひな形は fandhe-browser の `release.yml` の guard ジョブと `scripts/release.sh`。例は `crates-release/README.md` で、branch policy のルールが default branch の名前ちょうど 1 件であることまで確かめる（`*` などへ広げた設定や「Protected branches only」は失敗にする）。
- 再検討の条件: `contents: read` だけの `GITHUB_TOKEN` で読めると §10 の手順で確かめられたら、別 issue で package ジョブへの組み込みを検討する。

### 7.5 権限

- 呼び出し側の `uses:` のジョブの permissions は `auth` で分ける。`auth: oidc` は `contents: read` と `id-token: write`、`auth: token` は `contents: read` だけ。それ以外の権限は付けない。呼ばれる側は権限を上げられない（「The `GITHUB_TOKEN` permissions passed from the caller workflow can be only downgraded (not elevated) by the called workflow.」）。
- publish ジョブは permissions を宣言せず、呼び出し側のジョブの権限をそのまま使う。package・build・verify・precheck は `contents: read` だけを宣言する。workflow のトップレベルには `permissions` を置かない（置くと publish はそれを引き継ぐ）。dry-run で動く precheck は、publish の認証より前の検査だけを流すジョブで、`contents: read` の明示により呼び出し側が渡した `id-token: write` も受け取らない（§4.8）。
- publish が `id-token: write` を静的に宣言していたときは、呼び出し側が `id-token: write` を持たないと、ジョブの条件（`if`）に関係なく run の開始時に失敗した（`startup_failure`。`mode: dry-run-only` で publish が skipped になる run でも同じ）。fandhe-db の `auth: token` の dry-run（[run 47641183997](https://github.com/Fandhe-AI/fandhe-db/actions/runs/47641183997)）で確認済み。これが宣言をやめた理由。
- 宣言を持たないジョブの権限: 呼ばれる側のジョブの権限は、呼び出し側のジョブの権限から始まり、呼ばれる側の workflow のトップレベル、ジョブの順に調整される（[Workflow syntax の「How permissions are calculated for a workflow job」](https://docs.github.com/en/actions/reference/workflows-and-actions/workflow-syntax#how-permissions-are-calculated-for-a-workflow-job)と[Reusing workflow configurations](https://docs.github.com/en/actions/reference/workflows-and-actions/reusable-workflows)）。呼ばれる側でトップレベルもジョブも宣言しないときに呼び出し側の権限がそのまま使われることは、文書に直接の記述が無いため実機で確かめた（使い捨てのブランチで、宣言を持たない呼ばれる側のジョブが、呼び出し側が `id-token: write` を渡せば ID トークンを取得でき、`contents: read` だけなら要求用の環境変数が空、呼ばれる側のトップレベルが `permissions: {}` なら呼び出し側が渡しても空になることを観測した）。
- `auth: oidc` なのに呼び出し側が `id-token: write` を渡さないときは、publish ジョブの先頭で `id-token-guard.sh` が固定文で失敗する（認証・公開より前）。`publish.sh publish` も空のトークンでは失敗するので、二重に止まる。
- `auth: token` で呼び出し側が余計な権限（`id-token: write`・`contents: write` 等）を渡しても、公開の挙動は変わらない。publish ジョブで `GITHUB_TOKEN` を使うのは `actions/checkout`（`persist-credentials: false`）だけで、認証のステップ（`crates-io-auth-action`）は `auth: oidc` のときだけ動く。ただし渡された権限は publish ジョブの全ステップ（rustup・cargo を含む）から使える状態になるので、呼び出し側は自分の契約テストで permissions を固定する（例: fandhe-frontend の `workflow_release_caller_contract.rs`）。共通側が publish の権限の上限を持たないことは、`crates-release/README.md`「publish ジョブの権限の受容済み残留リスク」節（2026-12-06 オーナー判断）で受容済み。

### 7.6 トークン

- `auth: token` のトークンは secret `CARGO_REGISTRY_TOKEN` で受ける。呼び出し側は明示的に 1 つだけ渡し、`secrets: inherit` は使わない（全 secret を渡さないため）。
- environment secret（fandhe-db）を使う場合、呼び出し側のジョブは environment を持たないので secret を渡せない。publish ジョブの `environment` によって呼ばれる側で environment secret が読める見込みだが、`on.workflow_call.secrets` で宣言した同名の secret との関係（呼び出し側が渡さないときに environment secret が入るか）は未確認（§10）。
- どちらの方式でも、トークンを持つのは公開のステップだけで、`cargo publish` の起動時だけに渡す（§4.7）。ログに出さない。
- `auth: oidc` でスクリプトが取り直すトークン（§6.6）も、公開のステップの中だけで扱う。ID トークンを要求するための `ACTIONS_ID_TOKEN_REQUEST_*` は開始直後にシェル変数へ移して `unset` し、`cargo`・index の curl の環境に渡さない。トークン・JWT は argv に載せず、0600 の一時ファイル（`mktemp`）経由で curl に渡して直後に消す。取れた crates.io のトークンは直ちに `::add-mask::` で伏せ、応答の本文は表示せず（HTTP コードと固定文だけ）、終了時と次の取り直しの前に失効させる。action のトークンは post が失効させる。

### 7.7 crates.io の owner の照合

経路: Trusted Publishing は repository・`workflow_ref` のファイル名・environment しか見ず（§7.3）、owner を確かめない。こちらにまだ無いクレート名を第三者が先に取り、その自分のクレートへこちらの repository・`release.yml`・`crates-io-release` を Trusted Publisher として登録すると、こちらの `auth: oidc` の公開がそのクレートへ通ってしまう。`auth: token` なら owner でないクレートへの公開は crates.io が 403 で止める。

防御（`publish.sh precheck`、`Authenticate` より前）:

- 対象の全クレートについて `GET https://crates.io/api/v1/crates/<name>/owners` を認証なしで引く（`--proto '=https' --tlsv1.2`・リダイレクトを追わない・30 秒）。index で公開済みのクレートも照合する（`index_has_version` は「クレートが無い」と「当該版が無い」を区別せず、後者が通常のリリースなので、判定は index に頼らない）。
- 応答の `users` が 1 件以上で、全員の `kind` と `login`（小文字）が `crates-io-owners` の集合に含まれるときだけ一致。期待の owner が 1 人いればよい、という判定にはしない（先取りしたクレートに共同 owner として足されるだけで通るため）。期待の一部が owner に居なくてもよい。
- fail-closed: 取得の失敗・5xx・429 は 3 回まで（間に 2 秒）再試行して失敗。その他の 4xx・3xx・空の本文・形式不正・`users` が空は即失敗。クレート間は 1 秒空ける（最大 50 件で約 50 秒。ステップの上限 10 分に収まる）。
- 404（crates.io に無い）: `auth: oidc` は失敗（初回公開は共通ワークフローを通さず所有者が手元から行う。§12.6、§12.3 の「登録は既存クレートにだけ」という前提が崩れても、oidc で存在しない名前へ公開する状況は先取りされうる時間帯なので、どちらでも止まる）。`auth: token` は notice を出して進む（先取りされても token の公開は 403 で止まる）。
  - dry-run の precheck（§4.8）だけは、`CR_PRECHECK_MODE=dry-run` のとき、この失敗を notice（その crate の owner の照合を飛ばしたこと）にして続行する。初回公開の前に dry-run の success を根拠にできるようにするため。公開（`mode: publish`）は従来どおり止まる。
- `auth: oidc` で `crates-io-owners` が空なら、全ジョブの先頭（`guard-inputs.sh`）と precheck で失敗する。`auth: token` で空なら照合を飛ばし notice を出す。
- ログ: `::error::` は固定文だけ。応答の本文と login（第三者が制御できる値）は出さず、期待外の owner は件数だけを出す。検証済みのクレート名は別の行に出す。ステップにトークンは無く、API は認証なしで呼ぶ。
- 通ったとき: 全件の処理が終わったところで `owners verified: N crate(s)` を 1 行出す。N は owners API で照合して一致したクレートの数で、crates.io に無くて飛ばしたクレート（dry-run の oidc と token の 404）は数えない（全件を飛ばせば 0）。`auth: token` で `crates-io-owners` が空のときは照合そのものを飛ばすので、この行は出さず notice だけを出す。失敗したときも出さない。件数だけで、owner の値は出さない。dry-run・publish のログで、照合を通ったことを直接読める。

残留リスク: login の改名と再取得（期待値の login を別人が取る）・照合から公開までの間の owner の変更（precheck は認証の直前だが、公開ループの途中で再照合しない）・crates.io の API 自体を信頼していること（TLS が前提）。dry-run でも precheck ジョブ（§4.8）が同じ owner の照合を認証なしで流す。

保守: owner を追加・変更したら `crates-io-owners` も同じ PR で更新する。1 人でも外れると publish が止まる。

## 8. エラー時の振る舞い

`::error::` は固定文で、値（パッケージ名・版・ダイジェスト）は検証済みのものだけを使う。ダイジェストは秘密ではないので、不一致のときは別の行に期待値と実際の値を出す。

| 状況 | ジョブ | 振る舞い |
|---|---|---|
| 入力の形式が違う・`expected_sha` が無い／一致しない | 全部 | 先頭で失敗。checkout もしない |
| tools の取得に失敗 | 全部 | 失敗（fail-closed） |
| 設定の検査に失敗 | 全部 | rustup・cargo を呼ばずに失敗 |
| `workspace-dir` に `Cargo.lock` が無い・通常ファイルでない（§6.7） | 全部 | rustup・cargo を呼ばずに失敗（設定の検査） |
| rustup が無い | 全部 | 失敗。rustup は導入しない |
| `workspace-dir` が Cargo の workspace のルートでない（§6.7） | 全部 | 対象の解決で失敗 |
| 対象が workspace に無い・公開できない・版が違う・依存が循環・2 件以上で cargo が 1.91 未満 | 全部 | 失敗 |
| .crate が 1 件に定まらない | package / build / publish | 失敗 |
| ダイジェストの不一致 | build / publish の照合 | 失敗。ツールチェーンや cargo の差の可能性を出す。publish では認証より前 |
| 1 件の対象が公開済み | verify | 失敗 |
| 全件が公開済み | verify / publish | 失敗 |
| 公開済みで cksum が一致しない | publish の照合 | 認証より前に失敗 |
| owner が `crates-io-owners` に含まれない | publish の照合 | 認証より前に失敗（件数だけ出す。§7.7） |
| owners API の取得の失敗・形式不正・`users` が空 | publish の照合 | 認証より前に失敗（取得失敗は 3 回まで再試行） |
| `auth: oidc` で対象が crates.io に無い（owners API が 404） | publish の照合 | 認証より前に失敗。初回公開は手元から（§12.6）。dry-run の precheck（§4.8）だけは、その crate の owner の照合を飛ばした notice を出して続行する |
| index の取得の失敗・想定外の HTTP・JSON の解析不能 | verify / publish の照合 | 失敗（「未公開」とみなさない） |
| index に当該版の行が 2 件以上ある（cksum が同じでも） | verify / publish の照合・事後照合 | 待たずに失敗（「公開済み」とも「未公開」ともみなさない）。事後照合では「未確認。所有者が crates.io と index を確かめる」として残りを公開しない |
| OIDC のトークンを取り直せない（変数が無い・要求や交換の失敗・形式の不正・取り直しの上限。§6.6） | publish | 公開を始めずに失敗（`the OIDC token could not be renewed` など）。応答の本文は出さない。済み・未着手を Step Summary に出し、再開を案内する |
| 予算が足りない（§6.5） | publish | 公開を始めずに失敗。済み・未着手を Step Summary に出し、再開を案内する |
| 単独の作り直しのダイジェストが違う・時間切れ（§6.2 の 3.2） | publish | そのクレートを公開せずに失敗 |
| 429 | publish | 待って再試行。上限か予算を超えたら失敗 |
| `cargo publish` が失敗・時間切れ | publish | 事後照合へ進む。cksum が一致すれば「照合済みで公開済み。同じ版を再公開しない」として失敗、版が現れなければ「公開されたかは未確認。所有者が crates.io と index を確かめる」として失敗 |
| 事後照合で cksum が一致しない | publish | 「取り消せない。所有者が yank を判断する」として失敗。残りは公開しない |
| すべて公開し照合が一致 | publish | 成功。公開したクレートと cksum を Step Summary に出す |

## 9. 各リポジトリの差分の吸収

Phase 2（#407）で各リポジトリが移る形。どのリポジトリも `release.yml` を呼び出し側として書き直し、既存の release 系ファイルは消す。この表は Phase 2 の移行時点の記録で、表中の `auth: token`（backend・db など）は Phase 3（#421）で `auth: oidc` に切り替わった（backend の行の「Phase 3 で OIDC」もその意味）。

| リポジトリ | 現状 | 共通側での形 |
|---|---|---|
| fandhe-frontend（#408） | 1 件ずつ（choice 14 件）。OIDC。設定 2 ファイルの sha256 を直書き。契約テスト（`workflow_release_expected_sha_contract.rs` など）が release.yml とスクリプトを全文固定 | `crates: ${{ inputs.crate }}`・`auth: oidc`・`cargo-config-sha256`・`rust-toolchain-sha256` に現在の値。依存順の注意（headless-ui → pre-styled-ui など）は 1 件ずつの運用のまま、または `crates` に複数を並べて 1 回にできる。契約テストは呼び出し側の内容（SHA・入力）の固定へ縮める。dist-server の WASM の前提は従来どおり対象外（必要なら `build-setup-script`） |
| fandhe-backend（#412） | タグの push と dispatch。fmt・clippy・test・deny・audit の後に `cargo publish --workspace`。environment に required reviewers。org secret | dispatch だけにする。`workspace: true`・`auth: token`（Phase 3 で OIDC）。fmt などの品質検査は共通側に入れず、呼び出し側の前段のジョブにして `release` ジョブの `needs` にする。required reviewers はそのまま効く（§7.4 の確認が前提） |
| fandhe-ai（#413） | `release.yml`（1 件）と `release-all.yml`（`-p` で 9 件一括）の 2 ファイル。`concurrency: crates-io-release` で相互排他。org secret。`::error::` に入力を展開している | `release.yml` 1 本にまとめ、choice に `all` を足す。`crates` には式で、`inputs.crate` が `all` なら 9 件を空白区切りで並べた文字列、それ以外なら `inputs.crate` を渡す。`release-all.yml` は消す（Trusted Publishing の登録は `release.yml` だけにする）。入力の展開の問題は共通側の検証で無くなる |
| fandhe-browser（#414） | `all` と 9 件。本体の workspace 8 件と別 workspace の Servo ホスト。ubuntu と macOS の検証、Servo の前提（apt・libclang・bubblewrap・`LLVM_OBJDUMP`・ディスクの確保）、公開後の `cargo install` の smoke、required reviewers の API 検査、429 の再試行、`.cargo_vcs_info.json` の照合による再開 | 呼び出し側に 2 つのジョブ: 本体（`workspace-dir: .`）と Servo ホスト（`workspace-dir: servo-host`。祖先のルートと `servo-host` の 2 か所に `.cargo/config.toml` があるので、`cargo-config-sha256` に `.=<sha256>` と `servo-host=<sha256>` の 2 エントリを並べて固定する）。どちらも `build-runners: '["ubuntu-latest","macos-latest"]'`、`build-setup-script` に `RUNNER_OS` で ubuntu / macos を分ける薄い wrapper（`scripts/release-host-env.sh` を呼ぶ）、`build-check-script` に `--selftest` と `release-smoke.sh`。公開後の smoke（smoke-macos・smoke-ubuntu）は呼び出し側のジョブのまま `needs` で後ろに置く。required reviewers の検査は呼び出し側の前段のジョブに残す。429 と再開は共通側（§6.4・§6.5）。`publish-timeout-minutes` は件数に合わせて上げる。推奨形は §9.1 と雛形 `release.multi-workspace.yml` |
| fandhe-db（#415） | 2 件と `all`（`--workspace`）。environment secret。版の形式検証が `echo` から `grep -Eq` へ渡す行単位の判定（複数行を通す） | `crates` か `workspace: true`。`auth: token`。environment secret の扱いは §7.6 の確認の結果に従う。版の検証は共通側で直る。`expected_sha` が新たに必須になる |
| fandhe-container（#416）・fandhe-edge-model（#417） | 雛形だけ（inputs はコメントアウト）。全パッケージが `publish = false`。実行履歴なし | 雛形を置き換える。公開できるパッケージが無いうちは `workspace: true` で実行しても resolve で失敗する（fail-closed） |

### 9.1 複数の workspace を持つリポジトリ（#479）

fandhe-browser は本体の workspace（`.`、8 crate）と別 workspace のホスト（`servo-host`、1 crate）を持つ。`resolve.sh`・`package-digest.sh`・`verify.sh`・`publish.sh`・`config-guard.sh` は 1 つの `CR_WORKSPACE_DIR` を前提にしている。

| 案 | 概要 | 判断 | 理由 |
|---|---|---|---|
| A | `workspace-dir` を複数受け、1 つのジョブ群で workspace ごとに回す | 採らない | 下の 4 点 |
| B | 呼ばれる側で workspace を `strategy.matrix` にする | 採らない | 脚の順序が保証されない。ジョブ出力（`crates_json`）が脚の間で上書きされる。environment の承認が脚ごとに要る見込み |
| C | 呼び出しを workspace ごとに分け、順序・条件の推奨形を雛形と README で固める | **採る** | 公開の経路（取り消せない）を変えずに、呼び出し側が書く量と誤りを減らせる |
| D | C に加え workflow の出力（`crates-json` など）を足して順序づけに使う | 今回は採らない | 順序づけは `needs.<job>.result` で足りる。出力は公開後の smoke などの別の用途で、必要になったら §3.3 のとおり別 issue で足す |

A を採らない理由:

1. workspace ごとに違う値が多い（対象の選択・設定の pin・`publish-timeout-minutes`）。受ける入力が構造化され、`guard-inputs.sh` の検証の面が大きく広がる。
2. `crates_json` に workspace のキーを足し、上記 5 つのスクリプトをすべてループにする必要がある。公開の経路の大きな改修になり、publish ジョブの構造の固定（#482）の前提も崩す。#477・#478 とも同じ箇所でぶつかる。
3. cargo の複数パッケージの機能（§6.3）は workspace をまたげない。workspace 間に registry 経由の依存があれば、A でも後ろの dry-run は前の公開まで通らない。A は検証の限界を解かない。
4. 利点は承認が 1 回で済む・前段の重複が無い・呼び出し側の `if` が要らないことだが、運用の手間の削減であって安全性の改善ではない。

workspace ごとの扱い:

| 項目 | C（分ける。現状の挙動） | A にした場合の論点 |
|---|---|---|
| 設定ファイルの固定 | 呼び出しごとに `cargo-config-sha256`・`rust-toolchain-sha256` を指定する。照合するのは `workspace-dir` とその祖先で、`servo-host/.cargo/config.toml` とルートの両方が効く側は `<dir>=<sha256>` の列で複数ディレクトリを pin できる（§4.2） | workspace ごとに pin の組が要る |
| `CARGO_TARGET_DIR` | 呼び出しごとに別のジョブ・別の VM で、各ステップが `${{ runner.temp }}/crates-release-<用途>-target` を使う。workspace 間で共有されない | 同じジョブで順に回すと共有する。下位ディレクトリか消去の設計が要る |
| ダイジェストの受け渡し | 呼び出しごとの package の `crates_json` を同じ呼び出しの build・publish が照合する。別の呼び出しの値は混ざらない | workspace のキーが要る。対応を取り違えると fail-open になりうる |
| OIDC の 30 分 | 呼び出しごとの publish ジョブが独立に認証する。取り直し（§6.6）と予算（§6.5）は呼び出しごとの件数で決まる | 1 回の認証が全 workspace にまたがる。予算は合計件数 |
| Re-run failed jobs | 呼び出しごとに失敗した publish を再実行し、公開済みで cksum が一致するものは飛ばす（§6.4）。前の呼び出しの失敗で後ろが skipped の run では、後ろの呼び出しも再実行される見込み（未確認。§10） | 1 つの publish ジョブで全 workspace を再開する |
| environment の承認 | publish ジョブごとに求められる見込み。2 呼び出しなら 1 run で最低 2 回（未確認。§10） | 1 回 |

呼び出し側が持たなくてよい範囲と持つ範囲は `crates-release/README.md` の「（任意）複数の workspace を公開する」に書く。持つ範囲は guard ジョブ・呼び出しの順序と `if`・`concurrency`・permissions・workspace ごとの pin と時間の予算・公開後の smoke・workspace 間の依存があるときの公開順。

再検討の条件: 承認の回数や前段の重複が実際の運用で問題になったとき（fandhe-browser の最初の OIDC の公開で実測する）。workspace 間に registry 経由の依存を持つリポジトリが現れたとき。

## 10. 未確認の前提

| 前提 | 根拠の現状 | 確かめ方 |
|---|---|---|
| reusable workflow の中のジョブの OIDC トークンで、`repository`・`workflow_ref` が呼び出し側のものになり、crates.io の照合が呼び出し側の `release.yml` で通る | GitHub の文書と crates.io の実装を読んだ。実機は未確認 | (1) 公開しない確認: 呼び出し側（または本リポジトリの使い捨てのブランチ）から、`id-token: write` と `environment` を持つジョブの reusable workflow を呼び、ID トークンを取得して claim（`repository`・`workflow_ref`・`job_workflow_ref`・`environment`）だけをデコードして表示する（トークン自体は出さない）。(2) 最終確認: Phase 2 の fandhe-frontend（#408、OIDC 登録済み）の最初の `mode: publish`。照合が通らなければ認証のステップで止まり、アップロードは起きない |
| environment が呼び出し側のリポジトリの environment として解決され、保護ルール（required reviewers・branch policy）が効く | 文書に明記が無い | 上の (1) のジョブで、deployment が呼び出し側のリポジトリに作られること、branch policy で許可していないブランチからの起動が止まることを見る |
| environment secret が、呼び出し側が渡さなくても publish ジョブで読める（`on.workflow_call.secrets` の宣言との関係を含む） | 文書は「environment を呼ばれる側のジョブに書く」とだけ書く | 上の (1) の形のジョブで、environment secret のダミー値について `secrets.X != ''` の真偽だけを出す。fandhe-db（#415）の移行前に行う |
| `github.event.repository.default_branch` が、workflow_dispatch から呼ばれた reusable workflow の中で空でない | workflow_dispatch のイベントの payload には `repository` が入り、reusable workflow の `github.*` は呼び出し側のもの（§7.3 と同じ前提）。実機は未確認 | 最初の `mode: publish`。空なら認証より前に固定文（`could not determine the default branch`）で止まる（fail-closed）。`mode: dry-run-only` は見ないので影響しない |
| `contents: read` だけの `GITHUB_TOKEN` で `GET /repos/{owner}/{repo}/environments/{name}` が読める | 文書の権限表では `actions: read` の欄。実機は未確認 | 公開しない使い捨てのジョブ（permissions は `contents: read` だけ、publish なし）で HTTP ステータスだけを出す |
| `job.workflow_sha` が、`uses: ...@latest` で解決されたコミット（その時点の `latest` タグの指す先）と一致する | secret-scan・ai-review が同じ方式で動いている。2026-12-11 までは呼び出し側が SHA で固定しており、`@latest` の呼び出しでの実測は無い | `@latest` に切り替えた後の最初の dry-run で、ログの `tools: <repo>@<sha>` を、そのときの `latest` タグのコミット（`gh api repos/Fandhe-AI/actions/git/ref/tags/latest`）と比べる |
| owners API（`/api/v1/crates/<name>/owners`）の応答が `users[].kind`（`user` / `team`）と `login` を持つ | 2026-12-07 に公開クレートへの 1 回の GET で形を見た記憶に基づく。この実装ではネットワーク確認をしていない（組織のクレート名は外へ出さない） | 公開の有名クレートで GET し、`kind`・`login` を確かめる |
| 公開済みの依存を crates.io から解決して単独で作り直した .crate が、複数パッケージで作ったものと一致する | local-registry で一致を確認（§6.3）。本物の crates.io の sparse index では未確認 | Phase 2 の最初の複数件の公開（fandhe-ai か fandhe-browser）。不一致ならそのクレートの公開前に止まる（§6.2 の 3.2）。#405 では対象外（local-registry の組み立てが大きいため）|
| macOS の runner で作った .crate の sha256 が Linux のものと一致する | 未確認（tar のヘッダの差がありうる） | #405 の fixture のテストで `build-runners` に `macos-latest` を入れる。不一致なら build ジョブが失敗するので、macOS では照合の対象を変える設計に直す |
| 既存クレートの新しい版の公開のレート制限の値 | 新規クレートの値は fandhe-browser のコメントの引用だけ。新しい版の値は未調査 | crates.io の `rate_limiter.rs` の `PublishUpdate` 相当の既定値を読む（#404 の実装時に原典を確認できず、未確認のまま。Phase 2 の初回の複数件の公開で実測する） |
| 同じジョブで 2 回目以降の ID トークンの要求と交換を crates.io が受け付ける（§6.6） | 固定 action の原典を読んだだけ。実機は未確認 | 最初の OIDC での複数件の公開（30 分を超える件数）。拒まれれば取り直せずに止まる（fail-closed） |
| environment の承認がジョブごと・再実行ごとに要る（§6.4・§6.6） | Reviewing deployments の文書に明記が無い | 最初の OIDC での複数件の公開と Re-run failed jobs で、承認の回数を数える |
| ID トークンの要求の応答の `.value` に JWT が入る | `@actions/core` の `getIDToken` の実装に基づく。実機は未確認 | 公開しない確認（上の (1)）で、取得に成功し 3 区間の JWT の形であることを確かめる |
| 公開直後に依存先を registry から解決して、単独で作り直せる（index の反映後にキャッシュの影響がない） | 未確認。#404 の実装は 1 件ごとに照合し、不一致ならそのクレートの公開前に止まる | Phase 2 の最初の複数件の公開 |
| 同じコミット・同じツールチェーンなら新しい run の package ジョブでも同じダイジェストになる（§6.4） | 抽出元の運用（初回公開の手順でログの値を照合している）と §6.3 の mtime の確認 | #405 のテストで、同じ fixture を 2 回 checkout して比べる |
| `rustup show` が `rust-toolchain.toml` のツールチェーンを導入する | 抽出元が `ubuntu-latest` で動いている。rustup の版による挙動の差は未調査 | #405 の fixture に `rust-toolchain.toml` を置き、ログで導入されたツールチェーンを見る |
| 前の呼び出しが失敗して後ろが skipped の run で、Re-run failed jobs が後ろの呼び出し（reusable workflow の中のジョブ）も再実行する（§9.1） | 未確認 | 最初の複数 workspace の公開で、失敗後の再実行を見る |
| environment の承認が呼び出しごとの publish ジョブで求められ、2 呼び出しなら 1 run で 2 回になる（§9.1） | 未確認 | 同上で承認の回数を数える |
| `needs` の上流が skipped のとき、`!failure() && !cancelled()` で後ろのジョブが進む（§9.1 の雛形の `if`） | GitHub の式の仕様の理解。実機は未確認 | fandhe-browser を `@latest` に切り替えた後の dry-run と最初の publish |

## 11. 後続の issue との対応

| issue | 本書の該当箇所 |
|---|---|
| #399 入力の検証・承認 SHA・設定ガード | §3、§4.1、§4.2、`guard-inputs.sh`・`config-guard.sh`・`rustup-setup.sh`・`resolve.sh` |
| #400 package と build | §4.4、§4.5、§4.3、§6.3 |
| #401 verify | §4.6 |
| #403 単一クレートの publish | §4.7、§6.2（1 件のとき）、§6.5、§7 |
| #404 複数クレート（実装済み） | §6 |
| #481 OIDC の期限をまたぐ公開（取り直し） | §4.7、§6.4、§6.5、§6.6、§7.6、§8、§10 |
| #405 テスト | §5 の末尾、§10 の確かめ方 |
| #482 publish ジョブの構造を固定する静的な検査 | §5 の末尾、`tests/cases-workflow.inc` |
| #406 README・雛形・CLAUDE.md | §3.1、§7.2 の規約の更新、§7.3 の登録値 |
| #480 ref の制限・environment の保護の確認の検討 | §1、§3.4、§7.4、§10 |
| #484 crates.io の owner の照合 | §3.1、§3.2、§3.4、§4.7、§5、§7.7、§8、§10、§12.3、§12.6、`publish.sh`・`guard-inputs.sh` |
| #479 複数の workspace の扱い | §1、§9.1、`templates/release.multi-workspace.yml` |
| #477 Cargo.lock の無いリポジトリ | §1、§4.1、§4.2、§6.4、§6.7、§7.1、§8 |
| #478 設定ファイルの pin を複数のディレクトリで行う（`<dir>=<sha256>` の列） | §3.2、§3.4、§4.2、§9.1、`config-guard.sh` |
| #407 以降（Phase 2） | §9 |
| #419〜#421 Trusted Publishing の登録と OIDC への切り替え（Phase 3。完了） | §12 |
| #476 token 前提・移行前の記述を OIDC 移行後の運用に合わせる | §1、§6.5、§7.7、§8、§9、§12（§12.6 の初回公開の手順を含む） |

## 12. Trusted Publishing の登録

Phase 3（#418）で、所有者が crates.io の画面で Trusted Publishing を登録し（#420）、token 認証だった 4 リポジトリ（fandhe-backend・fandhe-ai・fandhe-browser・fandhe-db）を `auth: oidc` に切り替えた（#421。2026-12-07 に完了）。本節はその登録値・対象クレート・手順・確かめ方をまとめる。照合の仕組みは §7.3 で、reusable workflow 経由での照合は実機未確認のまま（§10）。

### 12.1 登録値

登録はクレートごとに行い、値はリポジトリごとに次のとおり。owner は全リポジトリで `Fandhe-AI`。

| リポジトリ | Repository owner | Repository name | Workflow filename | Environment name | 呼び出し側の `release.yml`（default branch） | environment `crates-io-release` の現状 | #420 での扱い |
|---|---|---|---|---|---|---|---|
| fandhe-backend | `Fandhe-AI` | `fandhe-backend` | `release.yml` | `crates-io-release` | `crates-release.yml` を呼ぶジョブが 1 つ。`environment: crates-io-release`・`auth: oidc` | あり。required reviewers あり。branch policy は `main`（branch）だけ | 登録する |
| fandhe-ai | `Fandhe-AI` | `fandhe-ai` | `release.yml` | `crates-io-release` | `crates-release.yml` を呼ぶジョブが 1 つ。`environment: crates-io-release`・`auth: oidc` | あり。required reviewers あり。branch policy は `main` | 登録する |
| fandhe-browser | `Fandhe-AI` | `fandhe-browser` | `release.yml` | `crates-io-release` | `crates-release.yml` を呼ぶジョブが 2 つ（本体 `workspace-dir: .` と Servo ホスト `workspace-dir: servo-host`）。どちらも `environment: crates-io-release`・`auth: oidc` | あり。required reviewers あり。branch policy は `main` | 登録する（servo-host のクレートも同じ値） |
| fandhe-db | `Fandhe-AI` | `fandhe-db` | `release.yml` | `crates-io-release` | `crates-release.yml` を呼ぶジョブが 1 つ。`environment: crates-io-release`・`auth: oidc` | あり。required reviewers あり。branch policy は `main`（branch）だけ | 登録する |
| fandhe-frontend | `Fandhe-AI` | `fandhe-frontend` | `release.yml` | `crates-io-release` | `crates-release.yml` を呼ぶジョブが 1 つ。`environment: crates-io-release`・`auth: oidc` | あり。required reviewers なし（`release.yml` のコメントで #3922 の判断とされる）。branch policy は `main` | 登録済みの確認だけ（§12.5） |

fandhe-container・fandhe-edge-model は公開対象が 0 件（§12.2）なので対象なし。

確かめたこと（2026-12-07）:

- 5 リポジトリの `environments/crates-io-release/deployment-branch-policies` を GET し、どれも `main`（branch）の 1 件だけだったこと、`release.yml` が `auth: oidc` であること（fandhe-browser は 2 ジョブとも）を確かめた。§12.1 の初版（#419、移行前）では backend が `main` と `v*`（tag）、db が branch policy なしだった。
- 各リポジトリの `.github/workflows/release.yml` が `Fandhe-AI/actions/.github/workflows/crates-release.yml@69747d9afa096e65ef66671f8a962e554e3c26f6` を呼び、`with.environment` に `crates-io-release` を明示している（commit は §12.2 の表）。Workflow filename に書くのはこの呼び出し側のファイル名で、共通側の `crates-release.yml` ではない（§7.3）。
- 共通側（`69747d9` と本書の版の両方）の `environment` 入力の既定は `crates-io-release` で、publish ジョブは `environment: ${{ inputs.environment }}` で動く。
- environment の現状は `gh api repos/Fandhe-AI/<repo>/environments` と `gh api repos/Fandhe-AI/<repo>/environments/crates-io-release/deployment-branch-policies` で見た。

environment について:

- crates.io は、登録に Environment name があるときだけ OIDC トークンの `environment` との一致を求める（§7.3）。画面では「Environment name (optional)」だが、空にしない。空だと environment の保護ルールを通らないジョブからの公開も照合を通る。
- 呼び出し側に `crates-io-release` が無いリポジトリは、登録の前に所有者が required reviewers と `main` 限定の deployment branch policy 付きで作る（存在しない environment をジョブが参照すると、GitHub が保護ルールの無い environment を自動で作る）。2026-12-07 の時点では対象の 4 リポジトリすべてにある。
- 4 リポジトリの required reviewers はどれも `prevent_self_review: false`（起動した本人が承認できる）。§7.3 のとおり防御は environment の保護ルールなので、自己承認を許すかも所有者が判断する。

### 12.2 対象クレート

各リポジトリの default branch を shallow clone し、`cargo metadata --no-deps --format-version 1` の workspace のメンバーのうち、crates.io へ公開できるもの（`publish` が `null` か `crates-io` を含む。§3.4 の判定と同じ）を対象にする。今回の出力の `publish` はすべて `null` か `[]`（= `publish = false`）で、`[]` のものを除いた。fandhe-browser は別 workspace の `servo-host/` も同じ方法で取った。

```bash
repo=fandhe-backend   # 対象のリポジトリ
branch=$(gh api "repos/Fandhe-AI/${repo}" --jq .default_branch)
git clone --depth 1 --branch "${branch}" "https://github.com/Fandhe-AI/${repo}.git" "${repo}"
git -C "${repo}" rev-parse HEAD
(cd "${repo}" && cargo metadata --no-deps --format-version 1) \
  | jq -r '.packages[] | select(.publish == null or (.publish | index("crates-io"))) | .name' \
  | LC_ALL=C sort
# fandhe-browser は servo-host でも実行する: (cd fandhe-browser/servo-host && cargo metadata --no-deps --format-version 1) | jq ...
```

2026-12-07 の結果（表は上のコマンドの出力から作った）:

| リポジトリ | default branch の commit | workspace | 件数 | クレート（名前順） |
|---|---|---|---|---|
| fandhe-backend | `b7fa9d8a21d4638b785c84e0f118c66e9e22a6ac` | `.` | 15 | `fandhe-backend-core`、`fandhe-backend-http`、`fandhe-backend-plugin-compression`、`fandhe-backend-plugin-cors`、`fandhe-backend-plugin-csrf`、`fandhe-backend-plugin-graphql`、`fandhe-backend-plugin-hub-wiring`、`fandhe-backend-plugin-jwt`、`fandhe-backend-plugin-openapi`、`fandhe-backend-plugin-static`、`fandhe-backend-plugin-tracing`、`fandhe-backend-plugin-webrtc`、`fandhe-backend-plugin-webrtc-proxy`、`fandhe-backend-plugin-websocket`、`fandhe-backend-routes` |
| fandhe-ai | `f8b6da641369093f03421e25f7c17f7c025e95ab` | `.` | 9 | `fandhe-ai`、`fandhe-ai-autodiff`、`fandhe-ai-backend-cpu`、`fandhe-ai-backend-cuda`、`fandhe-ai-backend-metal`、`fandhe-ai-backend-rocm`、`fandhe-ai-hf-hub`、`fandhe-ai-onnx-interop`、`fandhe-ai-tensor-core` |
| fandhe-browser | `2c30f0372f4ed664f746ee00311a39321e7186cd` | `.` | 8 | `fandhe-browser-ai`、`fandhe-browser-cdp`、`fandhe-browser-cli`、`fandhe-browser-core`、`fandhe-browser-js`、`fandhe-browser-mcp`、`fandhe-browser-profile`、`fandhe-browser-render` |
| fandhe-browser | `2c30f0372f4ed664f746ee00311a39321e7186cd` | `servo-host` | 1 | `fandhe-browser-servo-host` |
| fandhe-db | `573857ab4082da7ea63395cb31a8a4da31f9b493` | `.` | 2 | `fandhe-db-engine`、`fandhe-db-wire-server` |
| fandhe-frontend | `365614de09b4e897e5ffdf01de02b4e9b5e54743` | `.` | 14 | `fandhe-animation`、`fandhe-frontend-animation`、`fandhe-frontend-app`、`fandhe-frontend-cli`、`fandhe-frontend-core`、`fandhe-frontend-dist-server`、`fandhe-frontend-headless-ui`、`fandhe-frontend-interactive`、`fandhe-frontend-pre-styled-ui`、`fandhe-frontend-server`、`fandhe-frontend-wasm-client`、`fandhe-frontend-wasm-full`、`fandhe-frontend-wasm-thin`、`fandhe-frontend-wireframe-ui` |

- fandhe-container（`ea99f2005f05386b3b3967210fdca2150762af54`）・fandhe-edge-model（`b1e399c7c3e4d701d3805a2aa1ccc0235f1d2497`）は、同じコマンドで 0 件（全パッケージが `publish = false`）のため対象なし。
- 各一覧は、その `release.yml` の `crate` の `options:`（`all` を除く）と一致する（fandhe-browser は 1 本の `options:` が 2 つの workspace の和 8 + 1 件と一致）。fandhe-backend は `options: [all]`（`workspace: true`）だけで、workspace の公開できるメンバー全部が対象になる。
- 全クレートが crates.io に既にある（sparse index の `https://index.crates.io/<2 文字>/<2 文字>/<名前>` が 200）ので、すべて登録できる。
- default branch が進んだら、上のコマンドで作り直す。新しく足したクレートは §12.6 の手順で初回公開と登録を行う。

### 12.3 crates.io の画面での登録手順

前提（crates.io の文書と実装）:

- 登録できるのは crates.io に既にあるクレートだけ。新規クレートの初回公開は、所有者が手元から短期の API トークンで行い（共通ワークフローは通さない）、その後に登録する（§12.6）。
- 登録する人は、そのクレートの owner（GitHub のチームではなくユーザーとしての owner）で、crates.io のアカウントのメールアドレスが確認済みであること。crates.io には GitHub でログインする（Repository owner の ID を GitHub から引くため）。

- この前提（Trusted Publishing の登録は既存クレートにだけ）は、本変更の実装時に一次資料で再確認していない（未確認）。崩れていても §7.7 の防御は fail-closed のまま（oidc の 404 は失敗）。
- 照合の対象は §7.7 の `crates-io-owners`。登録の前後で owner を変えたら、呼び出し側の入力も更新する。

手順（クレートごとに繰り返す）:

1. crates.io に GitHub でログインし、クレートのページの Settings を開く（`https://crates.io/crates/<クレート名>/settings`）。
2. 「Trusted Publishing」の節の「Add」を押す。「Add a new Trusted Publisher」の画面になる。
3. 次のとおり入れる。
   - Publisher: `GitHub`
   - Repository owner: `Fandhe-AI`
   - Repository name: §12.1 のリポジトリ名（`actions` ではない）
   - Workflow filename: `release.yml`。入れると画面が `https://raw.githubusercontent.com/Fandhe-AI/<repo>/HEAD/.github/workflows/release.yml` の有無を確かめ、あれば「Workflow file found at …」と出る（見つからなくても警告だけで、登録は止まらない）
   - Environment name (optional): `crates-io-release`（空にしない。§12.1）
4. 「Add」を押す。Settings の画面に戻り、Trusted Publishing の表に行が増える。
5. 「Require trusted publishing for all new versions」は、そのクレートの OIDC での公開が通ったことを確かめるまで付けない（有効化は #489 で所有者が行う）。付けると API トークンでの公開が拒否される（設定は crates.io のクレートごと）。トークンと Trusted Publishing は移行中は両方使える（crates.io の文書）。

### 12.4 登録できたことの確かめ方

登録値の確認（公開しない）:

- Settings の Trusted Publishing の表の行に、`Repository: Fandhe-AI/<repo>`、`Owner ID: 153402380`（`gh api orgs/Fandhe-AI --jq .id` の値）、`Workflow: release.yml`、`Environment: crates-io-release` が出ていること。Environment の表示が無ければ、Environment name を入れずに登録している。
- 同じクレートに、§12.1 の値と違う登録（Environment の無いもの・別の Workflow filename・別のリポジトリ）が残っていないこと。crates.io は登録のどれか 1 つと合えば通すので、余計な登録は environment の保護を迂回する経路になる（1 クレートの登録は 5 件まで）。
- 登録すると、crates.io はそのクレートのユーザーとしての owner のうち、確認済みのメールアドレスを持つ者へ通知を送る（`trustpub/github_configs/create.rs`）。
- API でも見られる: `GET https://crates.io/api/v1/trusted_publishing/github_configs?crate=<クレート名>`。owner としての認証（ブラウザのセッションか、endpoint scope `trusted-publishing` を持つ API トークン。旧形式のトークンは拒否される）が要る。応答の `github_configs[]` の `repository_owner`・`repository_owner_id`・`repository_name`・`workflow_filename`・`environment` を見る。この API は crates.io の実装（`trustpub/github_configs/list.rs`）で読んだだけで、本書の作成では呼んでいない。

照合が通ることの確認:

- 上の確認は登録の値を見るだけで、OIDC トークンの照合が通るかは分からない。今の構成で crates.io とのトークンの交換が起きるのは、`mode: publish` の publish ジョブの認証のステップだけで、公開しないで照合だけを試す手順は無い（交換だけを試すには `release.yml` を変えたブランチから environment を通す必要があり、`main` 限定の branch policy があるリポジトリでは通らない。本書ではこの手順を採らない）。
- そのため、各リポジトリが `auth: oidc` に切り替わった後の最初の `mode: publish` で確かめる（新しいクレートも同じ）。照合が通らなければ認証のステップ（`crates-io-auth-action`）で止まり、アップロードは起きない（§10）。照合が通ればそのままアップロードまで進むので、最初の `mode: publish` は実際に出す版で行う。
- 実機での確認の状況は §10 を参照（§12.5）。

公開した後の確認:

- 公開した版の `https://crates.io/api/v1/crates/<クレート名>/<版>`（認証不要）の `version.trustpub_data` が `null` でなく、`provider: "github"`・`repository: "Fandhe-AI/<repo>"`・`run_id`（その公開の run）・`sha` を持てば、Trusted Publishing で公開された。トークンで公開した版は `null`（例: fandhe-backend-core 0.6.1・fandhe-db-engine 0.2.0）。
- クレートごとの設定は `https://crates.io/api/v1/crates/<クレート名>` の `crate.trustpub_only` で見られる（「Require trusted publishing for all new versions」の値）。2026-12-07 の時点で、対象の 4 リポジトリの 35 件はすべて `false`。

### 12.5 fandhe-frontend（登録済みの確認）

fandhe-frontend は既に `auth: oidc` で運用している。#420 では §12.4 の画面（または API）で、§12.2 の 14 件すべてに §12.1 の値の登録があり、余計な登録が無いことを確かめるだけにする。

公開データで分かること（2026-12-07、上の公開 API）:

- 14 件すべてで `crate.trustpub_only` が `true`。トークンでは公開できず、登録が無いクレートは公開できない状態。
- 13 件は最新版の `trustpub_data.repository` が `Fandhe-AI/fandhe-frontend`。fandhe-animation だけは公開済みの版（0.1.0・0.2.0）の `trustpub_data` がどちらも `null` で、公開データからは登録を確かめられない。画面で確かめる（`trustpub_only` が `true` で登録が無ければ、Settings に「Trusted publishing is required but no publishers are configured」と出る）。
- これらの公開は、fandhe-frontend が共通ワークフローの呼び出しに移る前（#4152、2026-12-06）の `release.yml` で行われた。reusable workflow 経由での照合（§10）の確認にはならない。

### 12.6 新しいクレートの初回公開

新しいクレートの初回公開の手順はここだけに書く。README と他の節はここを指す。

前提:

- 共通ワークフローは、`auth: oidc` の publish で crates.io に無いクレートを owners API の 404 で止める（§7.7）。そのため初回公開は共通ワークフローを通さず、所有者が手元から行う。
- `workspace: true` の呼び出し側（例: fandhe-backend）で公開できるメンバーを足すと、初回公開が済むまで次の `mode: publish` が precheck で止まる（fail-closed）。

手順:

1. 公開するコミット: default branch の承認済みコミットを、手元のクリーンな checkout（新しい clone か worktree）から公開する。コミット済みの `Cargo.lock` を使い（`--locked`）、先に `cargo publish --dry-run -p <名前> --locked` を通す。
2. トークンの作成: 所有者が crates.io の Account Settings の API Tokens で新しいトークンを作る。endpoint scope は新規公開だけ、crate scope は新しいクレート名だけに限り、有効期限は最短（当日〜翌日）にする。scope の正確な名前と、未作成のクレート名を crate scope に指定できるかは、本書の作成時に一次資料で確かめられなかった（未確認）。作成画面の表示に従う。
3. トークンの渡し方: `cargo login` でディスクに保存しない。`read -rs` などで変数に入れ（シェル履歴に値を残さない）、`cargo publish` を起動するコマンドだけに環境変数 `CARGO_REGISTRY_TOKEN` として渡す。ログ・画面共有・コミットに出さない。
4. 公開: `cargo publish -p <名前> --locked`。依存順に 1 件ずつ公開する。新規クレートの制限（§6.5。burst 5 件・以後 10 分に 1 件）の 429 に当たったら、待ってから再実行する。
5. 失効: 公開を確かめたら（sparse index か crates.io の画面）、期限を待たずに crates.io の画面ですぐ revoke する。失敗して中断したときも同じく revoke する。
6. owner: 初回公開した本人が owner になる。追加の owner（GitHub team など）が要るときは、画面か owner の変更だけを許す短期トークンで足し、同じように失効させる（scope の名前は手順 2 と同じく未確認）。呼び出し側の `crates-io-owners` が新しいクレートの全 owner を含むことを確かめる（§7.7）。
7. 登録: §12.3 の手順で Trusted Publishing を登録し、§12.4 で確かめる。
8. 呼び出し側の PR: `release.yml` の `crate` の `options:`（使っている場合）と、必要なら `crates-io-owners` を更新する。以後の版は共通ワークフローの `auth: oidc` で公開する。

補足:

- 初回にトークンで公開した版は `trustpub_data` が `null` になる（§12.4）。
- 「Require trusted publishing for all new versions」は、最初の OIDC の公開を確かめてから付ける（§12.3 の手順 5、#489）。

## 出典

- Cargo CHANGELOG の Cargo 1.90「Stabilize multi-package publishing … Note that `cargo publish` is still non-atomic at this time.」（[CHANGELOG](https://doc.rust-lang.org/cargo/CHANGELOG.html)、[rust-lang/cargo#15636](https://github.com/rust-lang/cargo/pull/15636)）
- Cargo CHANGELOG の Cargo 1.91「cargo-package: Always reuse the workspace's target-dir during the package verification.」（[rust-lang/cargo#15783](https://github.com/rust-lang/cargo/pull/15783)）
- 公開済みのパッケージを飛ばす機能: [rust-lang/cargo#13397](https://github.com/rust-lang/cargo/issues/13397)（2026-12-06 時点で open）
- [cargo publish](https://doc.rust-lang.org/cargo/commands/cargo-publish.html)・[cargo package](https://doc.rust-lang.org/cargo/commands/cargo-package.html) のコマンドの説明（複数パッケージの依存順・重ね合わせの記述は無い）
- [Reuse workflows](https://docs.github.com/en/actions/how-tos/reuse-automations/reuse-workflows)、[OIDC with reusable workflows](https://docs.github.com/en/actions/how-tos/secure-your-work/security-harden-deployments/oidc-with-reusable-workflows)
- crates.io の Trusted Publishing の実装: [`src/controllers/trustpub/tokens/exchange/mod.rs`](https://github.com/rust-lang/crates.io/blob/main/src/controllers/trustpub/tokens/exchange/mod.rs)
- crates.io の [Trusted Publishing](https://crates.io/docs/trusted-publishing)（2026-12-07 に閲覧。前提・Settings → Trusted Publishing の手順・GitHub の各欄・30 分のトークン・移行中はトークンと併用できること）。画面の欄の名前と確認の表示は crates.io の 465f56a の [`new-trusted-publisher/+page.svelte`](https://github.com/rust-lang/crates.io/blob/465f56ae188f5b0ee032fb25e94c0b701cc0043d/svelte/src/routes/crates/%5Bcrate_id%5D/settings/new-trusted-publisher/%2Bpage.svelte)・[`settings/+page.svelte`](https://github.com/rust-lang/crates.io/blob/465f56ae188f5b0ee032fb25e94c0b701cc0043d/svelte/src/routes/crates/%5Bcrate_id%5D/settings/%2Bpage.svelte) で読んだ
- 登録・一覧の API（465f56a）: [`trustpub/github_configs/create.rs`](https://github.com/rust-lang/crates.io/blob/465f56ae188f5b0ee032fb25e94c0b701cc0043d/src/controllers/trustpub/github_configs/create.rs)（owner であること・確認済みのメールアドレス・owner への通知）、[`trustpub/github_configs/list.rs`](https://github.com/rust-lang/crates.io/blob/465f56ae188f5b0ee032fb25e94c0b701cc0043d/src/controllers/trustpub/github_configs/list.rs)（`?crate=` の一覧と認証）
