# rust-base-ci

Rust リポジトリのベースライン品質ゲート（`cargo fmt` / `cargo clippy` / `cargo test` /
`cargo deny`）を共通化する reusable workflow。

`Fandhe-AI/local-llm-server`・`Fandhe-AI/rust-ai-library` の `ci.yml` がほぼ同型
（Cargo.toml 有無を各ステップの `if:` で判定する自己修復方式、`cargo-deny` を毎回
ソースからインストール）で重複していたものを集約した。

- **runner は `runner-label` 入力で呼び出し元から指定する**。public リポジトリは
  GitHub ホステッド（`ubuntu-latest` 等）、private リポジトリは self-hosted（既定の `gha-pool`）という
  組織方針の両方から利用できる
- **`Cargo.toml` 不在リポジトリでは安全に skip する**（ジョブは `success` のまま終了し
  CI を落とさない）。`cargo deny` は `deny.toml` も揃っている場合のみ実行する
- rustup セットアップは [`rust-toolchain-setup`](../rust-toolchain-setup/) に委譲し、
  **バージョン固定・冪等・runner のグローバル状態を汚さない**方針を 1 箇所へ集約している。
  `cargo-deny` はバージョン固定・冪等のインライン導入とし、**呼び出し側の
  `rust-toolchain.toml` とは独立した stable ツールチェーンでビルドする**
  （`cargo-deny` の MSRV が呼び出し側の固定チャネルより新しい場合の失敗を避けるため）
- 使用する外部 action はすべてコミット SHA 固定
- cache はオプトイン（`cache: true`）。workspace が永続する self-hosted runner では
  通常不要なため既定は無効。対象は `clippy` / `test` / `deny` ジョブで、`fmt` ジョブは
  cache を持たない。有効時、`clippy` / `test` ジョブは `CARGO_INCREMENTAL=0` を
  設定し incremental 成果物をそもそも生成しない。さらに cache を保存する run では
  cargo 実行ステップ直後・cache 保存前に workspace メンバー成果物を prune する
  （詳細は「cache の構成」節）。保存は `cache-save` 入力で止められ、main だけで保存して
  PR は restore のみにできる（保存しない run では prune も省く）
- 差分実行はオプトイン（`skip-globs` / `affected-mode`。既定では動かず、実行するコマンドも従来と同じ）。
  PR の変更が skip してよいパスだけなら `fmt` / `clippy` / `test` の cargo の step を skip し（ジョブは `success`。
  `deny` は skip しない）、
  `affected-mode: 'on'` なら `test` を変更した crate とその逆依存に絞る（「差分実行」節）

## ジョブ構成

| ジョブ | 実行内容 | 実行条件 |
|---|---|---|
| `fmt` | `cargo fmt --all --check` | `Cargo.toml` が存在する |
| `clippy` | `cargo clippy --workspace --all-targets --all-features -- -D warnings` | `Cargo.toml` が存在する |
| `test` | `cargo test --workspace --all-features`（`affected-mode: 'on'` で範囲を絞れたときだけ `cargo test --locked --manifest-path Cargo.toml -p <crate>... --all-features`） | `Cargo.toml` が存在する |
| `deny` | `cargo deny --locked check <deny-checks>` | `Cargo.toml` と `deny.toml` が存在する |
| `rust-base-ci-complete` | 上記 4 ジョブが全て `success` であることを fail-closed 判定 | 常に実行（`always()`） |

`rust-base-ci-complete` は `runner-label` が `macos-*` / `windows-*` のとき `ubuntu-latest` で動く
（`result` を見るだけなので、その OS の同時実行枠と待ち行列を使わない）。それ以外は `runner-label` で動く。

`skip-globs` を指定した PR で変更がすべて skip 対象のときは、`fmt` / `clippy` / `test` の
cargo の step（toolchain のセットアップ・cache を含む）を skip し、ジョブは `success` で終わる。
`deny` は常に実行する（「差分実行」節）。

ジョブ単位の有効/無効入力は設けていない。ジョブを `skipped` にすると
`rust-base-ci-complete` の fail-closed 判定（`result != success` で失敗）に引っかかるため。
ジョブ構成を増やす場合は呼び出し側に独自ジョブを追加する。

## 前提条件

1. **runner に正常動作する rustup が導入済みであること**。本 workflow が内部で使う
   `rust-toolchain-setup` は **v1.1.0 以降、rustup が未導入・破損している場合に
   ネットワーク導入せず fail-closed でエラー終了する**（`Fandhe-AI/actions#86`）。
   GitHub ホステッドランナー（`ubuntu-latest` 等）は rustup 同梱のため追加作業は不要。
   self-hosted runner は **runner イメージ側で rustup を用意する**

   > **挙動差分（v1.1.0 未満からの更新時）**: 従来は rustup 不在時に
   > `curl https://sh.rustup.rs | sh` で自動導入していたが、pin できないリモート
   > コードをジョブ権限で実行する供給網リスク（OWASP A08 相当）のため既定で行わない。
   > **rustup を持たない self-hosted runner を使っている呼び出し側は、この更新で
   > ジョブが失敗するようになる**。恒久対応は runner イメージへの rustup 導入。
   > どうしても runner 上で導入する必要がある場合のみ、`rust-toolchain-setup` の
   > `allow-network-install: 'true'` を明示する（本 workflow は透過していないため、
   > 必要なら呼び出し側で本 workflow を使わず action を直接呼ぶ）
2. **呼び出し側リポジトリに `rust-toolchain.toml` が存在すること**。
   `rust-toolchain-setup` は `rust-toolchain.toml` を単一真実源として toolchain を
   同期するため、不在の runner では既定ツールチェーンが決まらず `cargo` が失敗する
   （移行元 `ci.yml` の `--default-toolchain stable` からの挙動差分）
3. `cargo deny` を有効にする場合、リポジトリルートに `deny.toml` が存在すること
   （不在時は `deny` ジョブが `success` のまま skip される）。`cargo-deny` 本体は
   `rust-toolchain.toml` の固定チャネルではなく、runner の **stable**
   でビルドされる（`cargo-deny` 0.20.x の MSRV は 1.88.0 であり、呼び出し側がそれより
   古いチャネルを固定していてもインストールが失敗しないようにするため）。導入済みの stable は
   更新せずそのまま使い、無いときだけ導入する。導入済みの stable が MSRV より古いと
   `deny` ジョブは失敗するので、runner の stable を更新する（self-hosted はイメージの作り直し）。
   `cargo deny check` 自体は呼び出し側の `rust-toolchain.toml` の toolchain で実行される
4. runner が利用可能であること。private リポジトリは既定の `gha-pool`（汎用のセルフホスト
   ランナーのプール用ラベル。セルフホストランナーに `gha-pool` を付けておく）、public リポジトリは
   GitHub ホステッド（`ubuntu-latest` 等）を `runner-label` で指定する。Free の org で使う場合も、
   ランナーに `gha-pool` を付けるか、`runner-label` で別のラベルを渡す。既定のまま、`gha-pool` の付いたランナーが 1 台も無い org で使うと、ジョブは割り当て先がなく待ち続ける（すぐには失敗にならず、24 時間を超えると失敗する）
5. 本リポジトリ（`Fandhe-AI/actions`）は public のため、workflow 共有（提供側）の設定は
   不要。ただし利用側の org / リポジトリの **Settings → Actions → General** で外部
   Action / workflow の利用が制限されている場合は許可が必要

## セットアップ

呼び出し側リポジトリに `.github/workflows/ci.yml` を置く:

```yaml
name: CI

on:
  pull_request:
    branches: [main]
  push:
    branches: [main]

permissions:
  contents: read

# reusable workflow のトップレベル concurrency は機能しないため呼び出し側で設定する
concurrency:
  group: ci-${{ github.workflow }}-${{ github.ref }}
  cancel-in-progress: true

jobs:
  rust-ci:
    # reusable workflow は呼び出し側が付与した以上の権限を持てないため、
    # 共通側ジョブが必要とする権限をここでも付与する
    permissions:
      contents: read
    uses: Fandhe-AI/actions/.github/workflows/rust-base-ci.yml@latest
    with:
      runner-label: gha-pool
```

参照は `@latest` のまま使う（`latest` は main へ自動追従する。後述の「参照バージョン」節）。

### public リポジトリ（GitHub ホステッド）から呼ぶ場合

```yaml
jobs:
  rust-ci:
    permissions:
      contents: read
    uses: Fandhe-AI/actions/.github/workflows/rust-base-ci.yml@latest
    with:
      runner-label: ubuntu-latest
      # ホステッド runner は毎回まっさらなため cache が効く。clippy / test では
      # CARGO_INCREMENTAL=0 により incremental 成果物を生成しないためキャッシュが肥大化しない
      cache: true
      # 保存は main の push だけで行い、PR は main の cache を restore するだけにする
      # （PR スコープの重複 blob で 10 GB の容量を消費しない。「cache の構成」節参照）
      cache-save: ${{ github.ref == 'refs/heads/main' }}
```

### 移行元リポジトリ相当の指定

| リポジトリ | 指定 |
|---|---|
| `local-llm-server` | `deny-checks: advisories licenses sources`（既定のまま）・`test-timeout-minutes: 30`（既定のまま） |
| `rust-ai-library` | `deny-checks: licenses sources`・`test-timeout-minutes: 45` |

```yaml
# rust-ai-library の場合
with:
  runner-label: self-hosted
  deny-checks: licenses sources
  test-timeout-minutes: 45
```

`rust-ai-library` の `build` / `build-no-cuda-toolkit` / `deps-forbidden` のような
リポジトリ固有ジョブは呼び出し側の `ci.yml` に残す。

## Inputs

| 名前 | 必須 | デフォルト | 説明 |
|---|---|---|---|
| `runner-label` | - | `gha-pool` | ジョブを実行する runner ラベル（public は `ubuntu-latest` 等。`macos-*` / `windows-*` のとき集約ジョブだけは `ubuntu-latest`）。`gha-pool` は汎用のセルフホストランナーのプール用ラベルで、付いたランナーが無いと待ち続ける。配列は渡せない |
| `deny-checks` | - | `advisories licenses sources` | `cargo deny check` に渡すチェック名（空白区切り）。`advisories` / `bans` / `licenses` / `sources` のみ許容し、それ以外は fail-closed で拒否 |
| `cargo-deny-version` | - | `0.20.2` | `cargo-deny` の固定バージョン（インストール後に厳密一致で検証する） |
| `cache` | - | `false` | cargo レジストリ・`target` の cache を有効にする（オプトイン。`clippy` / `test` / `deny` が対象で、`fmt` は cache を持たない）。有効時、`clippy` / `test` は `CARGO_INCREMENTAL=0` を設定し incremental 成果物を生成せず、cache を保存する run では保存前に workspace メンバー成果物を prune する（キー版セグメント `v5`。key に rustc の版を含み、旧版へはフォールバックしない。「cache の構成」節参照） |
| `cache-key-prefix` | - | `rust-base-ci` | cache key の接頭辞（runner 共有時の衝突回避用） |
| `cache-save` | - | `true` | `cache: true` のとき cache を保存するか（`false` で restore のみ）。main だけで保存する場合は `${{ github.ref == 'refs/heads/main' }}` を渡す（「cache の構成」節参照） |
| `fmt-timeout-minutes` | - | `10` | `fmt` ジョブの timeout（分） |
| `clippy-timeout-minutes` | - | `30` | `clippy` ジョブの timeout（分） |
| `test-timeout-minutes` | - | `30` | `test` ジョブの timeout（分） |
| `deny-timeout-minutes` | - | `20` | `deny` ジョブの timeout（分） |
| `skip-globs` | - | `''` | 改行区切りの glob（[`changed-paths`](../changed-paths/) の `skip-globs`）。PR の変更がすべて一致したときだけ、`fmt` / `clippy` / `test` の cargo の step を skip する（ジョブは `success`。`deny` は skip しない）。Rust のビルドとテストが読むパスを入れない。空なら判定しない（「差分実行」節） |
| `always-run-globs` | - | `''` | 改行区切りの glob（`changed-paths` の `always-run-globs`）。1 件でも一致すれば全体実行。`skip-globs` が空のときは使わない |
| `affected-mode` | - | `off` | `test` ジョブの範囲の絞り込み（[`rust-affected`](../rust-affected/)）。`off`（判定しない）・`observe`（判定をログに出すだけ）・`on`（範囲を絞れたときだけ `--workspace` を `-p` の並びに置き換える）。完全一致だけを受け付け、それ以外は `test` ジョブを失敗させる（大文字小文字だけが違う `off` は `off` として扱う）。`skip-globs` が空なら `off` として扱う。YAML では `'on'` のように引用符で囲む |

コマンドの自由記述入力（`fmt-args` / `clippy-args` 等）は意図的に設けていない。移行元
2 リポジトリでコマンドに差分が無く、`run:` 内での非クォート展開（単語分割）という
シェル注入面だけが増えるため。

`rust-affected` の `extra-edges` / `sibling-roots` に当たる入力（`affected-extra-edges` /
`affected-sibling-roots`）は設けていない。`rust-affected` 側でこの 2 つの入力の意味を保留にしており
（#314、`rust-affected/README.md` の「全体実行になる条件」）、使う repo が出るまで作らないため。

## 差分実行（`skip-globs` / `affected-mode`）

既定（`skip-globs: ''`・`affected-mode: off`）では `changed-paths` も `rust-affected` も動かず、
実行するコマンドと各 step の実行条件は従来と同じ（checkout の `fetch-depth` も既定と同じ 1）。

### skip（`skip-globs` / `always-run-globs`）

`skip-globs` を指定すると、`fmt` / `clippy` / `test` の各ジョブが checkout の直後に
`changed-paths` で判定し、`run` が `false` のとき（PR の変更がすべて `skip-globs` に一致）だけ、判定より後の
step（toolchain のセットアップ・cache・cargo）を skip して、固定の文言の `::notice::` を出す。

- **ジョブは skip しない**。各ジョブが `success` で終わるので、必須 check の context は報告され、
  `rust-base-ci-complete` の判定も変わらない。判定用のジョブを分けて `needs` で受ける形にしないのは、
  判定のジョブが失敗・skip したときに後続のジョブが `skipped` になり、必須 check では `skipped` が
  成功扱いになる（fail-open）ため。判定はジョブごとの step で行い、`changed-paths` の step が失敗したら
  そのジョブも失敗する（fail-closed）
- **判定できないときは全体実行**（`changed-paths` の仕様）。push・`merge_group`・schedule など PR 以外の
  イベントは常に全体実行なので、main への push では全検査が動く。`skip-globs` を指定した PR の run だけ
  checkout を `fetch-depth: 2` にする（`changed-paths` がテストマージコミットの親を読むため）。
  `persist-credentials: false` は変えない
- **`deny` は skip しない**。依存の監査の step には skip の条件を付けない（`changed-paths/README.md` の注意事項）。
  advisory は PR の変更と無関係に増えるため、skip 対象のパスだけの PR でも `cargo deny check` を実行する
  （`deny` ジョブは `skip-globs` の有無によらず従来と同じ）
- `Cargo.toml` / `deny.toml` の有無の判定（不在なら success のまま skip）は従来どおり残る
- 費用: `changed-paths` は git だけで動き API は呼ばないが、3 ジョブがそれぞれ depth 2 の checkout と、
  追跡しているファイルすべての作業ツリーとの照合（大きな repo では数秒）を行う

呼び出し側の条件（`changed-paths/README.md` と `rust-affected/README.md` の要約。詳細は各 README）:

- **`skip-globs` に Rust のビルドとテストが読むパスを入れない**: どの階層の `*.rs`（`build.rs` を含む）・
  `Cargo.toml`・`Cargo.lock`・`.cargo/**`・`rust-toolchain`・`rust-toolchain.toml`、テストやビルドが読む
  ファイル（fixture・`include_str!` で読むもの）、`deny.toml`、`rustfmt.toml`・`clippy.toml` など。
  変更がすべて一致すると全ジョブが skip され、`rust-affected` の検査も働かない
- **必須 check にするなら base への追従を必須にする**（ruleset の strict か merge queue。merge queue なら
  `on` に `merge_group:` を足す）。必須にするブランチは 1 本にし、`on.pull_request.branches` も同じ 1 本に
  絞る（`changed-paths/README.md` のセットアップ 3 と注意事項の「PR の向き先」）
- 判定は「うっかり全体を skip する事故を防ぐ」もので、PR の作成者は workflow や glob を書き換えられる
  （`changed-paths/README.md` の「信頼境界」）

### 範囲の絞り込み（`affected-mode`）

`test` ジョブだけに効く。`observe` / `on` のとき、`rust-toolchain-setup` の後・cache の restore と
`cargo test` より前に `rust-affected` を `manifest-path: Cargo.toml`・`feature-args: --all-features` で
呼ぶ（`cargo test` と同じ manifest と feature の引数。呼び出し側の契約）。

| `affected-mode` | 実行するコマンド |
|---|---|
| `off`（既定） | `rust-affected` を動かさず、`cargo test --workspace --all-features` |
| `observe` | 判定をログ（`rust-affected: reason=... observed-scope=[...]`）に出すだけで、`cargo test --workspace --all-features` |
| `on` | 範囲を絞れたとき（`cargo-scope` が空でない）だけ `cargo test --locked --manifest-path Cargo.toml -p a -p b --all-features`。判定できないとき（`cargo-scope` が空）は `cargo test --workspace --all-features` |
| それ以外 | `test` ジョブを失敗させる（`On`・前後の空白・空を含む。大文字小文字だけが違う `off` は除く） |

- 全体実行の step のコマンドは変えず、範囲を絞れたときだけ別の step が代わりに動く（2 つの step の
  実行条件は `cargo-scope` の空・非空で排他）
- 範囲を絞った step は、`--workspace` を `cargo-scope` に置き換えたうえで、`rust-affected` の前提に合わせて
  `--locked` と、判定と同じ `--manifest-path Cargo.toml` を付ける
- **`--locked` は範囲を絞った実行だけに付く**。全体実行のコマンド（既定・main・範囲を絞れなかった PR）は
  既定の挙動を変えないため `--locked` を足さない。そのため `Cargo.lock` が古い repo では、範囲を絞った PR の
  実行だけが失敗し、全体実行は通る
- 置き換えてよい形（パッケージの選択が `--workspace` だけで、`--exclude`・`-p`・`--all`・名前付きの target を
  使わない）であることは、本 workflow の `cargo test` のコマンドで満たしている
- 不正な値を全体実行にせず失敗させるのは、`deny-checks` と同じく入力の誤りを明示エラーにするため
  （`affected-mode: On` の誤りが黙って全体実行のまま残らないように）。ただし式の比較は大文字小文字を
  区別しないので、`OFF` のように大文字小文字だけが違う `off` は `off` として扱われる
- `skip-globs` が空なら `off` として扱う（`changed-paths` が動かず変更の一覧が無いので、判定しても
  常に全体実行になる）。このとき `::notice::` を出す
- `rust-affected` の判定は、PR 以外のイベント・jq が無い runner・Windows・既定の toolchain（`rustup default`）が
  無い runner などでは常に全体実行になる（`rust-affected/README.md` の前提条件）
- **main の全体実行が前提**: 範囲の外での回帰（範囲の外の依存の feature の差・依存グラフに現れない入力など）は
  main の push の全体実行で見つける（マージの後）。main の全体実行が無い repo では `on` にしない

`on` へ移す手順:

1. `observe` で入れ、PR の run のログで `observed-scope` の妥当さを確かめる（`rust-affected/README.md` の
   セットアップ 2）
2. `cargo test --locked --workspace --all-features` が全体で通ることを確かめる（通らなければ `cargo update -w`
   などで `Cargo.lock` を最新にして commit する）。範囲を絞った実行だけが `--locked` を付けるため、
   古い `Cargo.lock` のまま `on` にすると、範囲を絞った PR だけが失敗する
3. `affected-mode: 'on'` にする（戻すときは `'observe'`）
- `cache: true` と併用する場合、範囲を絞った run の `target` も保存対象になる。PR から保存しないよう
  `cache-save: ${{ github.ref == 'refs/heads/main' }}` を渡す（「保存を main に限る」節）

```yaml
jobs:
  rust-ci:
    permissions:
      contents: read
    uses: Fandhe-AI/actions/.github/workflows/rust-base-ci.yml@latest
    with:
      runner-label: gha-pool
      # Rust のビルドとテストが読むパスを入れない（repo ごとに git grep で確かめる）
      skip-globs: |
        .claude/**
        .agents/**
        CLAUDE.md
        AGENTS.md
      always-run-globs: |
        .claude/hooks/**
      # まず observe で判定を確かめ、妥当なら 'on' にする（引用符で囲む）
      affected-mode: 'observe'
```

## cache の構成

`cache: true` のとき、`actions/cache` で以下を restore/save する。

| ジョブ | 対象パス | key |
|---|---|---|
| `clippy` / `test` | `~/.cargo/registry/index`・`~/.cargo/registry/cache`・`~/.cargo/git/db`・`target` | `<cache-key-prefix>-<os>-<job>-v5-<rustc の release>-<commit-hash 先頭 12 桁>-<Cargo.lock hash>` |
| `deny` | `~/.cargo/registry/index`・`~/.cargo/registry/cache`・`~/.cargo/git/db`（`target` は含まない） | `<cache-key-prefix>-<os>-deny-<Cargo.lock hash>` |
| `deny`（cargo-deny 本体） | `~/.cargo/bin/cargo-deny` | `<cache-key-prefix>-<os>-<arch>-<ImageOS>-cargo-deny-<cargo-deny-version>`（self-hosted で `ImageOS` が無い場合は `unknown`） |

`fmt` ジョブは `cache: true` でも cache を restore・保存しない。`cargo fmt` は
依存の取得もビルドもせず `~/.cargo/registry`・`target` を作らない。そのため以前の
`<cache-key-prefix>-<os>-fmt-<Cargo.lock hash>` は restore が毎回 miss し、
保存は対象パスが無く "Path Validation Error" の警告を出すだけだった
（`Fandhe-AI/fandhe-db` run 38121631475）。

`clippy` / `test` の key は `v5` で rustc の版（`rustc -vV` の `release` と `commit-hash` の先頭 12 桁）を含む。`rust-toolchain.toml` が
stable 追従の呼び出し側では runner イメージの更新で rustc が変わる。key に rustc が無いと、旧 rustc の
`target` に exact hit し続けて依存を毎回全再ビルドし、exact hit のため新しい blob も保存されない。
そのため toolchain のセットアップを restore より前に置き、取得した rustc の版で key を決める。
`restore-keys` は同じ rustc の `v5` だけを前方一致で拾い、`v4` / `v3` へはフォールバックしない。
`v4` → `v5` は Rust 1.100 の build-dir（`build/<pkg>/<hash>/`）に対応して prune の条件を変えた bump である。
`v4` の exact hit では保存前 prune も保存も走らず、旧条件で残った `build/<member>/` が rustc か `Cargo.lock` が
変わるまで残るため、キー空間ごと作り直す。旧 blob を復元しないので、bump 後の最初の run は 1 回だけ cold になる。

`<Cargo.lock hash>` はリポジトリ直下の `Cargo.lock` だけのハッシュ（`hashFiles('Cargo.lock')`）。
`**/Cargo.lock` だと workspace 外のサンプル・治具の `Cargo.lock` の変更でもキーが変わり、
同内容の blob が増えるため。

restore は `actions/cache/restore`、保存は `actions/cache/save` に分けている。保存ステップは
cargo 実行（`clippy` / `test` では保存前 prune）の後ろに置き、前段が失敗したときと primary key に
exact hit したときは保存しない（`actions/cache` の post 保存と同じ条件）。`cache-save: false` の
ときは保存ステップが skip され、restore だけを行う。`clippy` / `test` では保存するかを
`cache-save-decision` ステップで 1 回だけ判定し、保存前 prune と保存ステップがその出力を共有する
（保存しない run では prune も実行しない）。

### 保存を main に限る（`cache-save`）

PR の cache は `refs/pull/<N>/merge` スコープに保存され、他の PR や main からは読めない。
既定（`cache-save: true`）では `Cargo.lock` を変えた PR や、main の cache 保存より先に走った
PR が main と同内容の blob を PR ごとに重複保存し、リポジトリの cache 容量（10 GB）を消費する
（`Fandhe-AI/fandhe-container` の 2026-10-11 実測: 同一キーの `clippy` / `test` / `deny` の
blob（計約 255 MB）が main と PR 3 件で 4 重に保存され、PR スコープの blob が全体 5.4 GB の
約 6 割を占めた）。呼び出し側が `cache-save: ${{ github.ref == 'refs/heads/main' }}` を渡すと
main の push だけが保存し、PR は main の cache を restore（exact hit または restore-keys の
前方一致）するだけになる。トレードオフとして、`Cargo.lock` を変えた PR は 2 回目以降の push でも
自 PR の cache ではなく main の cache から部分復元する（同実測の PR 1 件では、main の cache からの
部分復元（clippy 33 秒・test 173 秒）と自 PR の cache からの部分復元（clippy 45 秒・test 186 秒）で
自 PR の cache による短縮は見られなかった。依存を大きく追加する PR では差が出得る）。

`deny` ジョブは `cargo-deny` のバイナリも cache する。導入は毎回ソースビルドで約 85 秒かかり
（同実測でジョブ 96 秒中 84 秒）、key は `Cargo.lock` に依存しないため PR・main で 1 つを共有する。
復元後は導入ステップのバージョン完全一致判定で導入がスキップされる。runner イメージ（`ImageOS`）を
key に含めるのは、新しいイメージの glibc でビルドしたバイナリが別イメージで動かない場合に、壊れた
blob への exact hit が続いて毎回ソースビルドへ戻るのを避けるため。

`restore-keys` は同じ prefix の前方一致。`clippy` / `test` は同じ rustc の `v5` だけを拾い、
旧版へはフォールバックしない（`deny` はバージョンセグメントを持たない）。

以下は `v3` までの版セグメントの経緯（現行は上記の `v5`）。

`clippy` / `test` の key に含まれていた `v3` は、保存前 prune（下記）を追加した縮小版
キャッシュへ切り替えた版セグメントである（`v2` は incremental 除外のみを行った #132 時点の
セグメント）。`cache: true` のとき、この 2 ジョブは `CARGO_INCREMENTAL=0` を設定して
`target/debug/incremental` をそもそも生成しない（保存後に除外するのではなく生成自体を
抑止する）。使い捨て runner では復元後の差分ビルドで incremental の恩恵が小さいため
導入したが、**`v2`（incremental 抑止のみ）の実 CI 計測では blob 縮小への寄与は確認できず**、イシュー #131 の生 du 値
ベースの推定（約9.6%）とは異なり、実測では blob は縮小せず 3165 MB → 3940 MB と増加した
（詳細・非後退判定: [`rust-base-ci/cache-before-after-2026-09-17.md`](./cache-before-after-2026-09-17.md)、
イシュー #134）。blob の縮小は `v3` の保存前 prune（下記）に依存する。

既存キーへの exact hit では `actions/cache` が保存をスキップし縮小版が永久に
保存されないため、`v3` セグメントで新しいキー空間に切り替えた。当時の `restore-keys` は
`v3` に加えて `v2` へもフォールバックしていた: `v2` の blob は incremental を含まず
（#132 で生成自体を抑止済み）、prune は保存前に走るため、`v2` を復元してビルド・prune
した上で `v3` として保存し直しても縮小の意味は損なわれない。そのため **`v2` → `v3` の
bump では cold run を挟まない**（`v2` から `v3` へフォールバックしない bump を行う場合は
旧キャッシュを復元しないため 1 回だけ cold になる）。`v2` の `restore-keys` 行は `v4` への
切り替え（#165）で削除した。`v3` の行は `v5` への切り替えで削除した。

`cache: false`（既定）では該当ステップがすべて skip され挙動は変わらない。

旧版キーの blob は 7 日間アクセスが無ければ自動 evict されるが、それまではリポジトリの
cache 容量（10 GB）を新版キーと合わせて消費する。即時に削除したい場合は呼び出し側で
`gh cache delete` を実行する。

### before/after 実測サマリ（#134）

`Fandhe-AI/fandhe-ai` の `rust-ci / cargo test`（exact hit ケース）での実測値。

| バージョン | blob サイズ | 復元 | test ジョブ合計 |
|---|---|---|---|
| v1（incremental 抑止なし・prune なし） | 3165 MB | 約67秒 | 約7分41秒（n=11 中央値） |
| v2（incremental 抑止のみ） | 3940 MB | 約3分10秒 | 9分04秒 |
| v3（+ 保存前 prune） | 未計測 | 未計測 | 未計測 |

v2 は全指標で v1 より後退している。v3 の非後退判定は保留（v3 の実 CI run が未発生のため。
詳細・仮説・補完手順は
[`rust-base-ci/cache-before-after-2026-09-17.md`](./cache-before-after-2026-09-17.md) を参照）。

### 保存前 prune（`clippy` / `test`）

`cache: true` で cache を保存する run（`cache-save` が真で、primary key に exact hit して
いない run）のとき、`clippy` / `test` ジョブは `cargo clippy` / `cargo test`
実行直後・`actions/cache` の保存より前に、workspace メンバーの成果物を
`target/debug`（および `.cargo/config.toml` の `build.target` 指定時に生成される
`target/<triple>/debug`）から削除する（イシュー #133）。メンバー crate の成果物はソースが
変わるたびに必ず再ビルドされるためキャッシュに含める価値がなく、`target/debug/deps`
の肥大化（#131 計測で全体の約 81.5%、大半は統合テスト・ベンチバイナリ）の主因だった。

- **削除する**: `target/debug`（および `build.target` 指定時の `target/<triple>/debug`）
  配下の `examples/`・`incremental/`、`.fingerprint/<member>-<16hex>`・
  `build/<member>-<16hex>`（package 名でアンカー）、Rust 1.100 以降の build-dir が作る
  `build/<member>/`（`<member>/<hash>/` の下に成果物が入り、`deps/`・`.fingerprint/` は
  作られない。member 名のディレクトリごと削除する）、`deps/` 配下の
  `(lib)?<member|target名（`_`正規化）>-<16hex>(.拡張子)?`、直下の uplift された成果物
  （`(lib)?<member|target名>(.d|.rlib|.rmeta|.so|.a|.dylib)?` に一致するもの。lib crate の
  `libfoo.rlib` 等も対象に含む）。いずれも各 profile ディレクトリ配下のみが対象
- **残す**: 依存 crate の成果物（`deps/` の依存側 rlib 等）・`~/.cargo` 配下すべて
- 名前集合は `cargo metadata --no-deps --format-version 1` の
  `.packages[].name`（package 名）と `.packages[].targets[].name`（lib/bin/test/bench/
  example の target 名）の和集合から取得する。統合テスト・ベンチ・example バイナリは
  package 名ではなく target 名で命名されるため、package 名だけでは主要な肥大要因を
  取り逃す
- ハッシュ（`-[0-9a-f]{16}`）で末尾をアンカーした上で照合し、`<name>-*` のような glob は
  使わない。`foo` というメンバーが依存 `foo-utils-<hash>` を誤って削除しないようにする
  ため
- 削除は `target/debug`・`target/<triple>/debug`（`build.target` 指定時）の各
  profile ディレクトリ配下に厳密に限定する（`rm -rf` 前に prefix を検査し、
  `target` / 対象 profile ディレクトリが symlink なら中止）。`~/.cargo` には
  一切触れない
- `cache: true` で本 prune を使う場合、runner に `jq` が導入済みであること（GitHub
  ホステッドは同梱。self-hosted で `cache: true` にする場合は前提として用意する）
- **既知の限界**: メンバーに `build.rs` がある場合、`build/<member>-<hash>/` を消すため
  毎 run で build script が再実行される。メンバーの target 名が依存 crate 名と
  偶然一致する場合（例: 統合テスト名が依存名と同じ）はその依存も削除され再ビルドされる
  （正しさには影響しない）

## 参照バージョン（`@latest`）

`Fandhe-AI/actions` は可変タグ `@latest` で参照する。`latest` は main への push ごとに
`.github/workflows/move-latest-tag.yml` が付け替えるため、呼び出し側で参照を更新する作業は不要である。
第三者の action（`actions/checkout` 等）は従来どおりコミット SHA で固定する。

本 workflow が内部で参照する **本リポジトリ内の action**（`rust-toolchain-setup`）は、
相対参照（`uses: ./rust-toolchain-setup`）が**呼び出し側リポジトリのチェックアウト**を
指してしまうため使えず、`Fandhe-AI/actions/<action>@latest` 形式で参照している。
内部参照・呼び出し側の参照とも `latest` が main へ自動追従するため、更新作業は発生しない。

外部 action（`actions/checkout` / `actions/cache`）の SHA を更新する場合は、タグの実コミット
SHA を API で解決して使う（値をでっち上げない）:

```bash
gh api repos/actions/cache/git/ref/tags/v6.1.0 --jq '.object'
# .object.type が "tag"（annotated tag）の場合はもう 1 段 dereference する
gh api repos/actions/cache/git/tags/<tag-object-sha> --jq '.object.sha'
```

## テスト

`skip-globs` / `affected-mode` の部分は `rust-base-ci/tests/test.sh` で検査する。式（`if:` と `${{ }}`）は手元で
評価できないので、新しい step の実行条件が既定の input で必ず偽になる形か、既存の step に足した条件が既定で
必ず真になる形（skip された step の output は空）かを構造で確かめ、新しい step の `run` は取り出して偽の `cargo` で
実行する。`deny` ジョブの `cargo-deny` の導入の `run` は、偽の `rustup` と `cargo` で実行し、導入済みの stable を
更新しないことを確かめる。`rust-base-ci/` か本 workflow を変更した PR では `.github/workflows/rust-base-ci-test.yml` が、main への push では
`.github/workflows/main-full-check.yml` が、ubuntu（bash 5）と macOS（`/bin/bash` 3.2。macOS は main への push だけで、PR では ubuntu だけ）で実行する（必須チェックにはしない）。手元では次のように実行する。
3 つ目の引数に変更前の workflow を渡すと、新しい step と足した条件・`fetch-depth` を外した残りが変更前と
1 字も違わないこと（既定の input で実行する内容が同じこと）も確かめる（`deny` ジョブはこの比較の対象外）。

```bash
bash rust-base-ci/tests/test.sh "$(command -v bash)" .github/workflows/rust-base-ci.yml
git show <変更前の commit>:.github/workflows/rust-base-ci.yml > /tmp/rust-base-ci.base.yml
bash rust-base-ci/tests/test.sh "$(command -v bash)" .github/workflows/rust-base-ci.yml /tmp/rust-base-ci.base.yml
```

step が実際に skip されてジョブが `success` で終わることは、GitHub の上で呼び出し側から動かして確かめる。

## 注意事項

- **`concurrency` は呼び出し側で設定する**（reusable workflow のトップレベル concurrency は
  機能しない）
- **required status check の名前は `<呼び出し側 job id> / rust-base-ci-complete`** になる
  （上記セットアップ例では `rust-ci / rust-base-ci-complete`）。ジョブ名ではなく
  呼び出し側の job id が接頭辞になる点に注意
- **`rust-base-ci-complete` は呼び出し側の独自ジョブを見ない**。呼び出し側にリポジトリ固有
  ジョブがある場合は、呼び出し側でも `needs` に `rust-ci` と独自ジョブを並べた集約ジョブを
  用意する（`bare needs` は `skipped` も success 扱いになるため、`always()` +
  `result` の明示検査で fail-closed にする）
- **`Cargo.toml` / `deny.toml` 不在時は skip して success で終わる**（fail-closed ではない）。
  これは workspace 作成前のリポジトリで CI を落とさないための自己修復方式であり、移行元
  `ci.yml` の挙動を踏襲している。存在を強制したい場合は呼び出し側で別途検査ジョブを置く
- 各ステップの `if:` でスキップ判定しているのは、`jobs.<id>.if` が Checkout 前
  （ワークスペース展開前）に評価され `hashFiles('Cargo.toml')` が常に空文字となり判定
  できないため。ジョブ単位の `if:` に変更してはならない
- **cache はホステッド runner 向けのオプトイン**。workspace と `~/.cargo` が永続する
  self-hosted runner では復元コストのほうが大きく、既定 (`false`) のままでよい
- `clippy` / `test` の cache key の版セグメントを bump した際、旧キーへフォールバック
  しない bump（`v2` 導入時の #132 相当）は対象ジョブが 1 回だけ cold になる。`v2` → `v3`
  （#133）・`v3` → `v4`（#165）のように旧キーへフォールバックする bump では cold にならない。
  `v4` → `v5` は旧 prune 条件の blob を復元しないためフォールバックせず、1 回だけ cold になる
  （「cache の構成」節参照）
- self-hosted runner で `cache: true` を使う場合、保存前 prune ステップに `jq` が必要
  （GitHub ホステッドは同梱。「cache の構成」節参照）
- **リポジトリの cache 容量上限（10 GB）による evict は `restore-keys` の前方一致
  フォールバックを機能させなくする**。呼び出し側リポジトリで本 workflow 以外にも
  大きな cache（`target-build-*` 等）を保存している場合、上限に張り付いて他ジョブの
  保存が旧 ref の cache を追い出し、想定した exact hit / prefix フォールバックが
  cold にフォールバックすることがある（実測: #134、
  [`rust-base-ci/cache-before-after-2026-09-17.md`](./cache-before-after-2026-09-17.md)）。
  呼び出し側全体の cache 使用量は `gh cache list -R <owner>/<repo>` で確認できる
- `cargo deny` は `--locked` 付きで実行するため、`Cargo.lock` が最新でない場合は失敗する
  （`Cargo.lock` の意図しない書き換え・runner 汚染を防ぐための意図的な挙動）
- checkout は `persist-credentials: false`・`submodules: false`（既定）で行う。submodule に
  ある Rust クレートを検査対象にしたい場合、本 workflow では対応していない
- **`deny` ジョブの advisory fetch は stale credential ガードで保護される**: `deny` ジョブは
  内部で `Fandhe-AI/actions/rust-toolchain-setup@latest` を利用しており、その先頭ステップが
  グローバル git config の `http.*.extraheader` を除去する（既定有効。詳細は
  `rust-toolchain-setup/README.md` を参照）。これにより永続 self-hosted runner のホスト側に
  残置した失効済み資格情報が、`cargo deny check advisories` が fetch する公開 repo
  （`RustSec/advisory-db`）への匿名 fetch に混入して 401 になる事象を防ぐ
