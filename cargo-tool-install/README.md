# cargo-tool-install

cargo ツール（バイナリ crate）をバージョン固定・冪等に導入する Composite Action。

`<コマンド> --version` の出力からバージョンを取り出して指定バージョンと**厳密一致**で比較し、
導入済み・版一致なら何もしません。未導入または版不一致のときは次の順で導入します。

1. [`prebuilt.tsv`](prebuilt.tsv) に (tool, version, OS-arch) の行があれば、配布元の release asset を取得して
   **SHA256 を検証**し、展開します。取得・検証・展開のどれが失敗してもジョブは失敗します
   （ソースビルドへは落としません）
2. 行が無ければ `cargo install --locked` でビルドします

どちらも `~/.local/share/cargo-tool-install/<tool>/<version>-<platform>/` に置き、そのディレクトリを PATH の先頭へ
足します（後続のステップに効きます）。**共有の `CARGO_HOME/bin` は書き換えません**（runner の `/opt/cargo` は
リポジトリ間で共有され、版の違う呼び出し元が上書きし合うため）。導入後にもバージョンを再検証し、
期待値と一致しなければエラーで失敗します（fail-closed）。

## 前提条件

- runner に Rust ツールチェーン（`cargo`）が導入済みであること
- 配布バイナリは github.com、ソースビルドは crates.io へアクセスできること（導入が要るときのみ）
- ソースビルドになる組を GitHub ホステッドランナーで使うと毎回ビルドするため、定義の追加かキャッシュを検討する

## セットアップ

Secrets は不要です。ワークフローのステップに以下を追加します：

```yaml
steps:
  - name: Ensure cargo-nextest 0.9.137
    uses: Fandhe-AI/actions/cargo-tool-install@latest
    with:
      tool: cargo-nextest
      version: '0.9.137'
```

### 使用例（fandhe-backend の既存パターンの置き換え）

fandhe-backend の CI（ci.yml / release.yml / bench-schedule.yml）にある
「`<tool> --version` を確認して未導入・版不一致なら `cargo install --locked` する」
ステップは、以下のように置き換えられます：

```yaml
# cargo サブコマンド型（cargo nextest / cargo deny / cargo audit /
# cargo geiger / cargo llvm-cov / cargo fuzz）。
# binary-name 省略時は tool と同名のバイナリとみなし、`cargo-` 始まりは
# 自動的に `cargo <sub> --version` 形式でバージョン確認する。
- name: Ensure cargo-nextest 0.9.137
  uses: Fandhe-AI/actions/cargo-tool-install@latest
  with:
    tool: cargo-nextest
    version: '0.9.137'

- name: Ensure cargo-deny 0.19.8
  uses: Fandhe-AI/actions/cargo-tool-install@latest
  with:
    tool: cargo-deny
    version: '0.19.8'

- name: Ensure cargo-audit 0.22.2
  uses: Fandhe-AI/actions/cargo-tool-install@latest
  with:
    tool: cargo-audit
    version: '0.22.2'

- name: Ensure cargo-geiger 0.13.0
  uses: Fandhe-AI/actions/cargo-tool-install@latest
  with:
    tool: cargo-geiger
    version: '0.13.0'

- name: Ensure cargo-llvm-cov 0.8.7
  uses: Fandhe-AI/actions/cargo-tool-install@latest
  with:
    tool: cargo-llvm-cov
    version: '0.8.7'

- name: Ensure cargo-fuzz 0.13.2
  uses: Fandhe-AI/actions/cargo-tool-install@latest
  with:
    tool: cargo-fuzz
    version: '0.13.2'

# スタンドアロンバイナリ型（コマンド名 = crate 名）
- name: Ensure oha 1.15.0
  uses: Fandhe-AI/actions/cargo-tool-install@latest
  with:
    tool: oha
    version: '1.15.0'
```

crate 名とコマンド名が異なるツールは `binary-name` で明示します：

```yaml
# 例: crate 名 ripgrep のコマンド名は rg
- name: Ensure ripgrep 14.1.1
  uses: Fandhe-AI/actions/cargo-tool-install@latest
  with:
    tool: ripgrep
    version: '14.1.1'
    binary-name: rg
```

## Inputs

| 名前 | 必須 | デフォルト | 説明 |
|---|---|---|---|
| `tool` | Yes | - | crates.io のクレート名（例: `cargo-nextest`, `oha`） |
| `version` | Yes | - | 固定するバージョン（semver 形式、厳密一致で判定） |
| `binary-name` | No | `tool` と同じ | 導入後に呼び出すコマンド名。`cargo-` 始まりはサブコマンド形式（`cargo <name> --version`）で確認する |
| `build-toolchain` | No | 空（呼び出し側の toolchain） | ソースビルドになるときに使う toolchain（例: `stable`。無ければ導入し、導入済みは更新しない） |

## Outputs

| 名前 | 説明 |
|---|---|
| `install-dir` | PATH に足した版ごとのディレクトリ（導入済みでスキップしたときは空） |

## 参照バージョン（`@latest`）

`Fandhe-AI/actions` は可変タグ `@latest` で参照する。`latest` は main への push ごとに
`.github/workflows/move-latest-tag.yml` が付け替えるため、呼び出し側で参照を更新する作業は不要である。
第三者の action（`actions/checkout` 等）は従来どおりコミット SHA で固定する。

## 注意事項

- **配布バイナリの定義を足すとき**: 配布元の release asset を取得して SHA256 を計算し、release API の `digest`
  （あれば）と一致することを確かめてから `prebuilt.tsv` に行を足す
- **サプライチェーン**: 配布バイナリは表に固定した URL と SHA256、ソースビルドは crates.io の固定版
  （`--locked`）から取得する。版を上げるときは changelog・依存差分を確認する
- **厳密一致判定**: バージョン比較は前方一致ではなく厳密一致。`1.15` のような部分指定はできない
- **crates.io に存在しないバージョン**: 定義の無い版はビルドするので、存在しない版は `cargo install` が失敗する
- **`CARGO_HOME/bin` に依存しない**: 導入先は `CARGO_HOME/bin` ではないため、`~/.cargo/bin/<tool>` を直接参照・
  cache する呼び出し側は、コマンド名（PATH 経由）か `install-dir` output を使う

## テスト

```bash
bash cargo-tool-install/tests/test.sh "$(command -v bash)" cargo-tool-install/install.sh
```

通信もビルドもしない。`.github/workflows/rust-base-ci-test.yml` が実行する。
