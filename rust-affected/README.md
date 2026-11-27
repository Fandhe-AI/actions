# rust-affected

PR で変更した crate とその逆依存だけを `cargo test` の範囲にする Composite Action。

`changed-paths` の `code-files` と `cargo metadata --no-deps` から、再テストする crate を `-p a -p b` の形で返します。
再テストするのは、変更した crate から normal / build 依存を逆向きにたどった閉包と、その閉包を dev 依存で直接使う crate です。
判定できないときは必ず全体実行（空の `cargo-scope`、つまり `--workspace`）に倒します。テストすべき crate を落とすことを
最も重い誤りとして扱います。job も matrix も増やさず、既存の cargo の job の中で `--workspace` だけを差し替えます。

既定は `mode: observe` です。判定を `observed-scope` とログに出すだけで、`cargo-scope` は常に空（全体実行）です。
判定が妥当なことを確かめてから `mode: 'on'` に切り替えます（セットアップの 3）。

## 前提条件

- **main では常に全体実行すること**。PR で範囲を絞り、main への push で `--workspace` を実行する運用が前提です
  （push では `changed-paths` が一覧を返さないので `no-code-files`、一覧があっても PR 以外のイベントは
  `not-pull-request` で全体実行になります）。範囲の外の依存の feature の差などは main の
  全体実行が拾います（「feature-args の扱い」）。main の全体実行が無い repo では使わないでください
- `changed-paths` と同じ checkout の前提（`HEAD` が `github.sha` のテストマージコミットで、`HEAD^1..HEAD` が読める）。
  `actions/checkout` を **`fetch-depth: 2`** で実行し、`ref` と `path` は既定のままにします。差分は `changed-paths` の一覧を
  信じきらず、同じ基準で自分でも求めて照合します（`code-files-mismatch`）
- workspace の `Cargo.lock` を commit していて、cargo が書いた形のままであること（手で整形したものは毎回 `lockfile-invalid`）。
  `cargo test` には **`--locked`** を付けます（古い `Cargo.lock` はテストのときに失敗として現れます）
- cargo・git・jq（1.6・1.7・1.8 で確認）と基本コマンドが入っていること。rustup の既定の toolchain（`rustup default` か
  `RUSTUP_TOOLCHAIN`）が要ります。判定の cargo はリポジトリの外（`/`）で起動するので、リポジトリの `rust-toolchain.toml` は
  使いません。self-hosted では `rust-toolchain-setup@latest` を checkout の後、この action の前に置きます
  （`allow-network-install` は付けません。`--default-toolchain none` で導入した直後は既定の toolchain が無く、
  毎回 `metadata-failed` になります）
- bash 3.2 以降。Windows は対象外です（cargo の返すパスの形が違い、常に全体実行）
- Secrets と追加の permissions は不要です（`contents: read` で動作します）

## セットアップ

### 1. observe で入れる

```yaml
name: CI

on:
  pull_request:
    branches: [main]
  push:
    branches: [main] # main は常に全体実行（not-pull-request）

permissions:
  contents: read

jobs:
  test:
    # public repo の例。private repo は self-hosted にする（docs/runner-policy.md）
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@df4cb1c069e1874edd31b4311f1884172cec0e10 # v6.0.3
        with:
          fetch-depth: 2 # テストマージコミットの HEAD^1..HEAD を読む
          persist-credentials: false

      - name: Detect changed paths
        id: paths
        uses: Fandhe-AI/actions/changed-paths@latest
        with:
          skip-globs: |
            .claude/**
            CLAUDE.md
            AGENTS.md

      # PR のコードを実行する step より前に置く（注意事項の「信頼境界」）
      - name: Detect affected crates
        id: affected
        if: steps.paths.outputs.run != 'false'
        uses: Fandhe-AI/actions/rust-affected@latest
        with:
          code-files: ${{ steps.paths.outputs.code-files }}
          mode: 'observe'
          feature-args: '--all-features' # cargo test に渡すものと同じ文字列

      - name: cargo test
        if: steps.paths.outputs.run != 'false'
        shell: bash
        env:
          CARGO_SCOPE: ${{ steps.affected.outputs.cargo-scope }}
        run: |
          set -euo pipefail
          read -r -a scope <<< "${CARGO_SCOPE:---workspace}"
          cargo test --locked "${scope[@]}" --all-features
```

差し替えるのは `--workspace` だけです。job の既存のフラグはその後ろにそのまま続けます。`cargo-scope` が空
（全体実行・observe・output の欠落）なら `--workspace` になります。`mode` は `'on'` のように引用符で囲んでください。

### 2. observe の結果を確かめる

PR の run のログに `rust-affected: reason=... cargo-scope=[] observed-scope=[-p a -p b] ...` の 1 行が出ます。
しばらくの PR で、次を確かめます。

- `observed-scope` が変更に対して妥当な範囲か（`reason` と `affected-count` / `member-count` も見る）
- main の全体実行で落ちたテストの crate が、その原因の PR の `observed-scope` に入っていたか
- main への push で全体実行（`no-code-files` か `not-pull-request`）になっているか

### 3. on に切り替える

`mode: 'on'` にすると、判定が `cargo-scope` にも入り、`cargo test` の範囲が絞られます。戻すときは `mode: 'observe'` に
します（`cargo-scope` は空になり、全体実行に戻ります）。

## Inputs

| 名前 | 必須 | デフォルト | 説明 |
|---|---|---|---|
| `code-files` | Yes | - | `changed-paths` の `code-files`（1 行 1 パスの一覧ファイル）。空なら全体実行（`no-code-files`） |
| `mode` | No | `observe` | `observe`（判定を `observed-scope` に出すだけで `cargo-scope` は常に空）か `on`（`cargo-scope` に出す）。完全一致だけを受け付け、それ以外（`On`・前後の空白・空を含む）は全体実行（`invalid-mode`） |
| `manifest-path` | No | `Cargo.toml` | 対象の workspace の `Cargo.toml`（リポジトリの中。作業ディレクトリからの相対か絶対）。member の manifest を指しても workspace 全体が対象です |
| `max-percent` | No | `70` | 影響を受ける crate がこの割合（%）以上なら全体実行（`max-percent`）。0〜100 の整数 |
| `feature-args` | No | （空） | `cargo test` に渡す feature の引数をそのまま。空か、ちょうど `--all-features` のときだけ範囲を絞ります（「feature-args の扱い」） |

## Outputs

| 名前 | 説明 |
|---|---|
| `cargo-scope` | `-p a -p b` の形（crate 名の昇順）。**空なら `--workspace`**。`mode` が `on` のときだけ値が入ります |
| `observed-scope` | `mode` によらない判定の scope（空は全体実行）。ログと比較のための値で、`cargo test` には `cargo-scope` を使います |
| `reason` | 判定の理由（下表の固定の語彙。ファイル名を含みません）。observe では `scoped` でも `cargo-scope` は空です |
| `affected-count` | 再テストする crate の数。範囲を求める前に全体実行と決めたときは空 |
| `member-count` | workspace の member の数（同上） |

値は検証した文字（crate 名の `A-Za-z0-9_-`、固定の語彙、数字）だけです。

### reason の一覧

`scoped` 以外はすべて全体実行（空の `cargo-scope`）です。

| `reason` | 意味 |
|---|---|
| `scoped` | 範囲を絞った（`observed-scope` に `-p` の並び。`on` では `cargo-scope` にも） |
| `not-pull-request` | `pull_request` 以外のイベント |
| `no-code-files` | `code-files` が空（`changed-paths` が全体実行を返した） |
| `invalid-code-files` | 一覧のファイルが無い・通常ファイルでない・読めない・空・最後の行が改行で終わらない |
| `unsafe-path` | 一覧か差分のパスに、許可していない文字（`changed-paths` と同じ）か正規でない形がある |
| `unverified-diff` | `HEAD` がテストマージコミットだと確かめられない（`fetch-depth: 1` など） |
| `diff-failed` | 差分の取得か解析に失敗 |
| `code-files-mismatch` | 一覧に、テストマージコミットの差分に無いパスがある |
| `skipped-source` | `skip-globs` で除外された変更に Rust のソース（`*.rs`）がある |
| `manifest-changed` | どの階層の `Cargo.toml` の変更（root・member・member でないパッケージ・別の workspace） |
| `build-config-changed` | どの階層の `Cargo.lock`・`rust-toolchain`・`rust-toolchain.toml`・`.cargo`・`.gitattributes`・`.gitignore`、ルートの `.github/**`・`.gitmodules`・`.lfsconfig` の変更 |
| `special-file` | symlink・submodule・通常ファイルでないものの変更 |
| `symlinked-path` | manifest か member のパスに symlink がある |
| `unowned-link` | どの member にも属さない symlink の指す先が変わりうる |
| `dependency-override` | 依存の差し替えがある（`Cargo.toml` の `[patch]`・`[replace]`、cargo の設定の `[patch]`・`paths`・`include`） |
| `config-reference-changed` | cargo の設定が指すファイル（`rustc-wrapper`・`linker`・`runner` など）の変更 |
| `unreadable-config` | cargo の設定か `Cargo.toml` を、指す先を確かめられない書き方・大きさで書いている |
| `feature-args` | `feature-args` が空でも `--all-features` でもない |
| `invalid-max-percent` | `max-percent` が 0〜100 の整数でない |
| `invalid-manifest-path` | `manifest-path` が `Cargo.toml` でない・無い・リポジトリの外 |
| `missing-tool` | cargo・git・jq など必要なコマンドが無い |
| `repo-root-failed` | リポジトリのルートを求められない |
| `metadata-failed` | `cargo metadata` が失敗（既定の toolchain が無い・manifest を読めない版など） |
| `metadata-invalid` | `cargo metadata` の出力が想定した形でない |
| `lockfile-invalid` | `Cargo.lock` が無い・cargo が書いた形でない・member や依存が載っていない |
| `invalid-crate-name` | `-p` に渡せない crate 名がある |
| `ambiguous-crate-name` | member と同じ名前のパッケージがほかにある（`-p` が曖昧になる） |
| `unmapped-path` | どの member にも属さないパスの変更（workspace の外の path 依存先、別の workspace の中を含む） |
| `external-required-feature` | 範囲に入る member の `required-features` が、外部の crate の feature を指す |
| `max-percent` | 影響を受ける crate の割合が `max-percent` 以上 |
| `graph-failed` | 依存グラフの計算結果の形が違う |
| `internal-error` | 一時ファイルなど内部の失敗 |
| `invalid-mode` | `mode` が `observe` でも `on` でもない（判定しない） |
| `affected-failed` | 判定の script が 0 以外で終わったか、出力の形が違う |

## 全体実行になる条件

主な条件と `reason` です（全件は上の表）。判断に迷う入力はすべて全体実行です。

| 条件 | `reason` |
|---|---|
| PR 以外のイベント（push・schedule・`merge_group` など） | `not-pull-request` |
| `changed-paths` が全体実行を返した（`code-files` が空） | `no-code-files` |
| root の `Cargo.toml` の変更 | `manifest-changed` |
| `Cargo.lock`・`rust-toolchain*`・`.cargo/**`・`.github/**` の変更 | `build-config-changed` |
| member の `Cargo.toml` の変更 | `manifest-changed` |
| `[patch]`・`[replace]` がある（変更の有無によらない） | `dependency-override` |
| workspace の外にある path 依存先の変更・どの member にも属さないパスの変更 | `unmapped-path` |
| 影響を受ける crate が `max-percent` 以上 | `max-percent` |
| `mode` の誤り・判定の失敗 | `invalid-mode`・`affected-failed` |

`skip-globs` で除外された変更も、manifest・`Cargo.lock`・toolchain・cargo と git の設定・symlink と submodule・
Rust のソースなら全体実行にします。それ以外の除外された変更（文書など）は、テストが読まないという `skip-globs` の
宣言を信頼します。

workspace の外の path 依存を持つ member は、その先が変わったかによらず常に再テストします。repo の中に別の workspace
（`fuzz/` など）がある場合、その中の変更は `unmapped-path`（`Cargo.toml` は `manifest-changed`、`Cargo.lock` は
`build-config-changed`）で全体実行になります。別の workspace の変更を除外する入力（`sibling-roots`）と、依存グラフに
現れない入力を crate に対応づける入力（`extra-edges`）はまだありません。

## feature-args の扱い

`feature-args` には `cargo test` に渡す feature の引数をそのまま渡します。範囲を絞るのは、空か、ちょうど
`--all-features` のときだけです。`--features`・`-F`・`--no-default-features`、空白や改行を含むものは
`feature-args` で全体実行にします。

- `-p` で選ばない crate の feature を `--features` で指定すると、cargo がその実行を拒否します
- 保証は「範囲に入れた member 自身の feature の集合が `--workspace` のときと同じ」ことです（`required-features` と
  `cfg(feature)` のテストが選択から外れない）。そのために、その feature を増やしうる member と、`required-features` が
  `依存/feature` で指す依存先の member も範囲に足します。`--no-default-features` ではこの保証が成り立ちません
- **範囲の外の依存（member と外部の crate）の feature の差は対象外**です。cargo は選んだ crate だけで依存の feature を
  統合するので、依存先は `-p` と `--workspace` で違う feature の組でビルドされえます。その差で落ちるテストは main の
  全体実行が拾います。各 member が `-p` 単独でビルドできることも前提です

## 呼び出し側の契約

判定が読まないものでテストの結果を変えないでください。次は判定の対象外で、使うと範囲が狭すぎることがあります。

- **`cargo test` の `--config` で設定を差し替えない**。判定は設定ファイルに書いたものだけを読みます
  （`--config` で足した `[patch]` や `rustc-wrapper` は見えません）
- **ignore されたファイル（cargo の設定を含む）でテストとビルドの結果を変えない**。判定は追跡しているファイルの
  差分だけを見るので、ignore された設定や入力の変化は見えません（`target/` などのビルドの生成物は、前の step が
  作った環境と同じく信頼する環境として扱います）
- 環境変数（`RUSTFLAGS`・`RUSTC_WRAPPER`・`CARGO_BUILD_*`・`CARGO_TARGET_<triple>_*` など）と、同じ job の前の step が
  作った環境は信頼する環境として扱い、それがリポジトリの中のファイルを指していても、その変更は判定しません
- 依存グラフに現れない入力（他の crate のファイルの `include_str!` や `#[path]`、他の crate の fixture や実行ファイルを
  読むテスト、member の中にあるコード生成の入力など）は判定しません。そうした構成の repo では範囲が狭すぎることがあり、
  main の全体実行が拾います
- cargo の設定の `resolver.lockfile-path` で `Cargo.lock` を別の場所に置く repo では使いません

## 参照バージョン（`@latest`）

`Fandhe-AI/actions` は可変タグ `@latest` で参照する。`latest` は main への push ごとに
`.github/workflows/move-latest-tag.yml` が付け替えるため、呼び出し側で参照を更新する作業は不要である。
第三者の action（`actions/checkout` 等）は従来どおりコミット SHA で固定する。

## テスト

`rust-affected/tests/test.sh` で、判定（`affected.sh`）を偽の cargo の固定の JSON と実際の cargo workspace に対して、
action の本体（`action.sh`）を偽の判定と実際の判定に対して検査します。`rust-affected/` か `changed-paths/changed-paths.sh` を
変更した PR と main への push では、`.github/workflows/rust-affected-test.yml` が ubuntu（bash 5）と macOS（`/bin/bash` 3.2）で
実行します。手元では次のように実行します（cargo の無い環境では `RUST_AFFECTED_TEST_NO_CARGO=1` で cargo を使う検査を省けます）。

```bash
bash rust-affected/tests/test.sh "$(command -v bash)" rust-affected/affected.sh
```

## 注意事項

- **`if` は changed-paths と揃える**: `changed-paths` が `run=false` で test の step を skip するときは、この action も
  skip します。消費側は `!= 'false'` で判定してください
- **`continue-on-error` を付けない**: `$GITHUB_OUTPUT` に書けないときは step が失敗します。output が欠けた場合も
  `cargo-scope` は空なので、`${CARGO_SCOPE:---workspace}` は全体実行になります
- **`cargo-scope` はそのまま `cargo test` の引数にする**: 上の例のように `read -r -a` で配列にし、`"${scope[@]}"` で
  渡します。`--workspace` を足したり、`observed-scope` を代わりに使ったりしないでください
- **信頼境界**: `pull_request` の workflow と入力は PR のマージ結果から読まれます。この action はうっかりテストを
  落とす事故を防ぐもので、判定をマージ条件として信頼するには main の全体実行と併用してください。同じ job の前の step は
  信頼する前提です。**checkout の直後、PR のコードを実行する前に置いてください**。cargo を `/` で起動するので、
  ファイルシステムのルートに書き込める永続 runner では、前の job が `/` に残した `rust-toolchain` や `.cargo` も
  信頼する環境に含みます
- **cargo の起動**: `cargo metadata --no-deps --offline` を 1 回だけ実行し、依存グラフは jq で計算します。外部の crate の
  取得と rustc の起動はしません
