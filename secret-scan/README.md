# secret-scan

秘密情報（API キー・秘密鍵・認証情報入りの接続文字列・`.env` など）の混入を検査する。commit の全ファイルの全行を走査し、ログには規則ごとの件数だけを出す（値・ファイルのパス・コミットの件名は出さない）。検査を完了できないときは失敗にする（fail-closed）。

- **reusable workflow**（`.github/workflows/secret-scan.yml`）: PR の head とマージ結果を走査する。利用側は雛形 [`templates/secret-scan.yml`](templates/secret-scan.yml) を置くだけで使える。通常はこちらを使う。
- **Composite Action**（`secret-scan/action.yml`）: 自分のジョブで checkout 済みのリポジトリを走査する。

検出器は Fandhe-AI/fandhe-auth の `scripts/hooks/secret-scan.sh` の 7 規則を移植したもの。外部の action・gitleaks などの第三者ツールには依存せず、bash と git だけで動く。

| 規則 ID | 検出するもの |
|---|---|
| `env-file` | `.env` 系ファイル（`.env.example` / `.env.sample` / `.env.template` は雛形として除外） |
| `vendor-token` | ベンダー固有トークンの形式（`sk-`・`ghp_`・`github_pat_`・`AKIA`・`xox?-`・`AIza` で始まる長い値）。前の文字によらず検出する（`abc`・`x_` などに続けた値も拾う）。`sk-` は一致したトークンが `-` 区切りの短い語（各区間 1〜15 文字で、英小文字だけ・数字だけのどちらか）だけから成るとき（`ta` + `sk-548-…` のようなファイル名の途中）に限って除く。この式は ai-review の公開前の照合（`.github/workflows/ai-review.yml`）と同じで、一致はテストで確かめる |
| `private-key` | 秘密鍵のヘッダー（RSA・EC・DSA・OPENSSH・PGP・ENCRYPTED を含む） |
| `jwt` | JWT の形の文字列（ヘッダとペイロードが `eyJ` で始まる） |
| `jwk-private` | JWK の秘密成分 `"d"` に base64url の長い値を入れた形 |
| `credential-url` | `scheme` の後に `user:pass` 形式の認証情報が付く接続文字列（パスワード部が `$` で始まる変数の参照は除く） |
| `assignment` | api key・secret・token・password・passphrase・recovery code の語への、引用符付きの長い値（16 文字以上）の代入（`"${VAR}"` のような参照は除く） |

## 前提条件

- 本リポジトリ（`Fandhe-AI/actions`）が public であること。reusable workflow は検出器を本リポジトリから匿名で取得する。
- runner に `bash`（3.2 以降）と `git`（2.31 以降）があること。GitHub ホステッドの `ubuntu-latest` / `macos-latest` はそのまま使える。
- org の secrets / variables は使わない。GitHub Free の org の repo（public・private とも）でも同じ雛形で動く。private の repo では、ジョブのトークン（`GITHUB_TOKEN`）に `contents: read` が要る（雛形で付与する）。
- runner は [`docs/runner-policy.md`](../docs/runner-policy.md) に従う（既定値のままで合致する）。private の repo の既定は `gha-pool`（汎用のセルフホストランナーのプール用ラベル）で、self-hosted runner を repo または org に登録し、`gha-pool` を付けておく。Free の org で使う場合も、ランナーに `gha-pool` を付けるか、`runner-label` で別のラベルを渡す。既定のまま、`gha-pool` の付いたランナーが 1 台も無い org で使うと、ジョブは割り当て先がなく待ち続ける（すぐには失敗にならず、24 時間を超えると失敗する）。ラベルを絞るときは `runner-label` で指定する。

## セットアップ

### 1. 雛形を置く（reusable workflow）

[`templates/secret-scan.yml`](templates/secret-scan.yml) を利用側の `.github/workflows/secret-scan.yml` に置く。Secrets の登録は要らない。

```yaml
name: secret scan

on:
  pull_request:

# reusable workflow のトップレベル concurrency は機能しないため呼び出し側で設定する
concurrency:
  group: secret-scan-${{ github.ref }}
  cancel-in-progress: true

permissions:
  contents: read

jobs:
  secret-scan:
    uses: Fandhe-AI/actions/.github/workflows/secret-scan.yml@latest
    permissions:
      contents: read
    with:
      exclude: |
        .agents/skills/**
```

- PR ごとに head とマージ結果（`refs/pull/<N>/merge`）を走査する。両者が同じ commit なら 1 回だけ走査する。
- `on.pull_request` に `paths` / `branches` の絞りを付けない。絞ると check が報告されない PR ができ、必須チェックにしたときにマージできなくなる。
- main への push でも走査するなら `on.push.branches` を足す（push では `github.sha` を 1 回走査する）。使えるイベントは `pull_request`・`push`・`merge_group`・`schedule`・`workflow_dispatch`。それ以外（`pull_request_target`・`issue_comment`・`workflow_run` など）は `github.sha` が PR の内容を指さないので失敗にする。

### 2. 必須チェックに登録する

check 名は `<呼び出し側の job id> / secret scan` になる。雛形のままなら **`secret-scan / secret scan`** を repo のルールセット（またはブランチ保護）の required status checks に登録する。job id を変えたら登録名も変える。

### 3. 自分のジョブで使う（Composite Action）

checkout 済みのリポジトリを走査する。`actions/checkout` はコミットの件名をログに出すので、件名を公開ログに出したくない repo では reusable workflow を使う。

```yaml
steps:
  - uses: actions/checkout@df4cb1c069e1874edd31b4311f1884172cec0e10 # v6.0.3
    with:
      persist-credentials: false
  - uses: Fandhe-AI/actions/secret-scan@latest
    with:
      revisions: HEAD
      exclude: |
        .agents/skills/**
```

### 4. 手元で走査する

ログに出さない手元の端末では、`--show-paths` で該当ファイルのパスも出せる（値は出さない）。

```bash
bash secret-scan/scripts/secret-scan.sh --repo <リポジトリ> --show-paths HEAD
```

## Inputs

### reusable workflow（`.github/workflows/secret-scan.yml`）

| 名前 | 必須 | デフォルト | 説明 |
|---|---|---|---|
| `runner-label` | No | `''` | 走査ジョブの runner。空なら可視性で決める（private: `gha-pool` / public: `ubuntu-latest`。可視性が分からないイベントは `gha-pool`）。`[` で始まる値は JSON の配列として `runs-on` へ渡す |
| `exclude` | No | `''` | 本文の走査から外すパスの一覧（改行区切りの glob の pathspec） |
| `timeout-minutes` | No | `15` | 走査ジョブの timeout（分） |

Secrets・Outputs は無い。ジョブの permissions は `contents: read`。

### Composite Action（`secret-scan/action.yml`）

| 名前 | 必須 | デフォルト | 説明 |
|---|---|---|---|
| `path` | No | `.` | 走査する git リポジトリのパス（作業ツリーは見ず、commit のオブジェクトだけを読む） |
| `revisions` | No | `HEAD` | 走査する commit（改行区切り）。同じ commit に解決されるものは 1 回だけ走査する |
| `exclude` | No | `''` | 本文の走査から外すパスの一覧（改行区切りの glob の pathspec） |

### 除外（`exclude`）の書き方

- 1 行 1 件の glob の pathspec（git の `:(top,exclude,glob)` として渡す）。`*` は `/` をまたがず、`**` はまたぐ。前後の空白、空行、`#` で始まる行は無視する。
  - 例: `.agents/skills/**`（ディレクトリの下全部）、`**/*.lock`（すべての `.lock`）、`docs/vendor`（そのディレクトリ）
- `:` または `!` で始まる行は誤用として失敗にする（pathspec の magic・否定は使えない）。
- 除外は本文の走査だけに効く。`.env` 系ファイルの名前の検査は、除外より前に全パスへ掛かる。
- 除外した結果、走査するファイルが 0 件になると失敗にする。

## 参照バージョン（`@latest`）

本リポジトリの他の部品と同じく、可変タグ `@latest`（main へ自動追従）で参照する。SHA 固定・`@main` は使わない。reusable workflow は、呼び出された版（`job.workflow_sha`）と同じ commit の検出器を使う。

## テスト

`secret-scan/tests/test.sh` が、一時ディレクトリに作ったリポジトリで検出・非検出・除外・ログに値やパスが出ないこと・取得の失敗の exit 2・陰性対照を検査する。`secret-scan-test.yml` が `secret-scan/` の変更を含む PR で ubuntu（bash 5）で実行し、`main-full-check.yml` が main への push で ubuntu と macOS（`/bin/bash` 3.2）で実行する。

```bash
bash secret-scan/tests/test.sh "$(command -v bash)" secret-scan/scripts
```

## 注意事項

### ログに出すもの・出さないもの

- 出すもの: 固定の文言、規則 ID ごとの件数、走査したファイル数、走査した commit の SHA、検出器の commit。
- 出さないもの: 一致した行・値・値の一部・長さ、ファイルのパス、コミットの件名。git・シェルの生の診断（パスを含みうる）も捨てる。
- 検出されたら、手元の端末で `secret-scan.sh --show-paths <commit>` を実行してファイルを特定する（公開ログ・PR・Issue に出力を貼らない）。

### 終了コード

| 終了コード | 意味 |
|---|---|
| 0 | 検出なし |
| 1 | 検出あり（ジョブは失敗） |
| 2 | 検査を完了できない（検出器・走査対象の取得の失敗、commit にファイルが無い、除外で走査対象が 0 件、陰性対照の失敗、除外の書き方の誤り）。ジョブは失敗 |

### 陰性対照

走査の前に、実行時に組み立てたダミー（秘密鍵のヘッダーと `.env`）だけを入れた一時リポジトリを検出器に走査させ、ちょうどその 2 件を検出すること・ダミーの無い tree を通すことを確かめる（`scripts/canary.sh`）。検出器が壊れて常に合格する状態（fail-open）なら、走査の前に失敗する。

### トークンの扱い

- 走査対象は `actions/checkout` を使わず、オブジェクトだけを取得する（作業ツリーを展開しない）。
- public の repo は匿名で取得する。private の repo（または可視性が分からないイベント）は `GITHUB_TOKEN` で取得する。トークンは取得の step の環境変数と、その 1 回の git の環境変数の設定（`GIT_CONFIG_*`）にだけ置く。remote URL・`.git/config`・コマンドライン引数には書かず、走査の step と検出器には渡さない。

### 検出できないもの

- 規則表に無い形の値、圧縮・エンコード（base64 等）した値、複数行に分割した値。
- `assignment` は語の直後に区切り（引用符・`:`・`=`）が来る形だけを見る。`SECRET_KEY = "..."` のように語の後ろに別の語が続くキー名や、引用符の無い値は検出しない。
- `sk-` は、トークン全体が `-` 区切りの短い語（各区間 1〜15 文字で、英小文字だけ・数字だけのどちらか）だけから成る値を検出しない。キーを小文字化したり、短い区間に `-` で区切り直したりした値は通る（キーの実値ではなくなる）。
- コミット履歴（過去の commit・コミットメッセージ）と submodule の中。走査するのは指定した commit の tree だけ。
- 本ツールは保守的なヒューリスティックで、網羅的なスキャナの代替ではない。

### 誤検知

値をプレースホルダ（`<your-token>` など）や環境変数の参照（`${TOKEN}`）に書き換える。`sk-` で始まる語の並びのうち、英字と数字が混ざる区間（`oauth2`・`e2e` など）や 16 文字以上の区間を含むもの（例: そうした語を含むファイル名の途中の `sk-`）は、UUID 形・小文字 16 進のキーを検出するために検出側に倒している。外部から取り込んだ参考文書など、書き換えられないものは `exclude` で外す。

### 受容しているリスク

本リポジトリでの受容は、リポジトリ直下の [`README.md`](../README.md)「受容済み残留リスク」節（2026-12-02 オーナー判断）による。利用側の repo で必須チェックにするときも、同じ前提を確認する。

- 除外の一覧（`exclude`）と検査の呼び出しは呼び出し側の workflow にあり、pull_request では PR の版が使われる。書き込み権限を持つメンバーは、PR で `exclude` を広げたり job を差し替えたりして、その PR の同じ名前の check を合格にできる。
- 外部の fork の PR は、組織の Actions 設定（fork の PR の workflow の実行承認を `all_external_contributors`）により、メンバーが承認するまで workflow が動かない。承認者は workflow と `exclude` の変更を確認してから承認する。承認者の見落としは受容する。
- 検出器の版は `@latest`（main の先端）に従う。
