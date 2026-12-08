# lint-docs

ドキュメント／設定ファイル系の lint（markdownlint・editorconfig-checker・yamllint・
commitlint）を束ねた reusable workflow。各リポジトリで個別実装されていた lint ジョブ
（`local-server` の check-pr.yml、`team-hub` の ci.yml、`agent-*-skills` の `npx` 直呼び）を
1 箇所へ集約し、外部 action の SHA 固定とツールのバージョン追随を共通側で引き受ける。

- 各 lint は**独立ジョブ**で、boolean input により個別に有効／無効を切り替えられる
- **reviewdog は opt-in**（既定 `false`）。無効時は linter の終了コードでジョブを失敗させる
  通常の CI として振る舞い、`pull_request` 以外のイベントでも使える
- **runner は呼び出し元が指定**する（`runner-label`）。public（GitHub ホステッド）／
  private（self-hosted）の両文化圏から利用できる
- 使用する外部 action はすべてコミット SHA 固定。lint ツール本体のバージョンも
  既定値で固定し、`latest` を使わない（サプライチェーン対策）
- **完遂判定用の集約ジョブ `lint-docs-complete`** を持つ。branch protection / ruleset の
  required status check には本ジョブ（呼び出し側から見た名前は
  `<呼び出し側 job id> / lint-docs-complete`、例: `lint-docs / lint-docs-complete`）を
  1 件指定すればよい。各 lint ジョブは boolean input で個別に無効化されうるため
  `skipped` は成功扱い、`failure` / `cancelled` は fail-closed で失敗になる

## 前提条件

1. `runner-label` に指定した runner が利用可能であること（既定は `ubuntu-latest`。
   fandhe 系 private リポジトリでは `gha-pool`〔汎用のセルフホストランナーのプール用ラベル。
   ランナーに付けておく〕等を明示指定する）
2. runner に `node` / `python` のセットアップ用 action が動作する環境があること
   （本 workflow が `actions/setup-node` / `actions/setup-python` を実行する）
3. `reviewdog: true` で使う場合、呼び出し側の `uses:` ジョブに
   `pull-requests: write` を付与すること（後述）

各 linter の除外・ルール設定は**呼び出し側リポジトリの設定ファイル**を参照する:

| linter | 設定ファイル |
|---|---|
| markdownlint | `.markdownlint.yaml` / `.markdownlint.json` 等、除外は `.markdownlintignore` |
| editorconfig-checker | `.editorconfig` + `.editorconfig-checker.json` |
| yamllint | `.yamllint` / `.yamllint.yaml` / `.yamllint.yml`（自動探索。`yamllint-config` で明示も可） |
| commitlint | `commitlint.config.js` 等（**無くても動く**。既定で `@commitlint/config-conventional` を `--extends` する） |

## セットアップ

### 1. reviewdog なし（プレーン CI。違反でジョブが失敗する）

```yaml
name: lint

on:
  pull_request:

permissions:
  contents: read

# reusable workflow のトップレベル concurrency は機能しないため呼び出し側で設定する
concurrency:
  group: ${{ github.workflow }}-${{ github.event.pull_request.number || github.ref }}
  cancel-in-progress: true

jobs:
  lint-docs:
    permissions:
      contents: read
    uses: Fandhe-AI/actions/.github/workflows/lint-docs.yml@latest
```

### 2. reviewdog あり（PR にインラインコメント。self-hosted runner）

```yaml
jobs:
  lint-docs:
    permissions:
      contents: read
      # reviewdog: true のときのみ必要（PR へのコメント投稿に使う）
      pull-requests: write
    uses: Fandhe-AI/actions/.github/workflows/lint-docs.yml@latest
    with:
      runner-label: gha-pool
      reviewdog: true
```

### 3. push でも動かす場合（commitlint / reviewdog をイベントで切り替える）

`commitlint` と `reviewdog` は PR の情報（commit 範囲・レビューコメント先）を必要とするため
`pull_request` イベント専用で、それ以外のイベントでは **fail-closed でエラー**になる。
`on: [pull_request, push]` の wrapper では次のように切り替える:

```yaml
on:
  pull_request:
  push:
    branches: [main]

jobs:
  lint-docs:
    permissions:
      contents: read
      pull-requests: write
    uses: Fandhe-AI/actions/.github/workflows/lint-docs.yml@latest
    with:
      # push では commitlint / reviewdog を無効化する
      commitlint: ${{ github.event_name == 'pull_request' }}
      reviewdog: ${{ github.event_name == 'pull_request' }}
```

### 4. PR では変更した Markdown だけを検査する（`changed-only`）

Markdown が多いリポジトリで PR の markdownlint を短くする。変更していないファイルの違反は PR では
見つからないので、全件を検査する `push`（または `schedule`）の起動と組み合わせる:

```yaml
on:
  pull_request:
  push:
    branches: [main]

jobs:
  lint-docs:
    permissions:
      contents: read
    uses: Fandhe-AI/actions/.github/workflows/lint-docs.yml@latest
    with:
      changed-only: true
      commitlint: ${{ github.event_name == 'pull_request' }}
```

参照は `@latest` のまま使う（`latest` は main へ自動追従する。後述の「参照バージョン」節）。

## Inputs

### 実行環境

| 名前 | 必須 | デフォルト | 説明 |
|---|---|---|---|
| `runner-label` | - | `ubuntu-latest` | 全 lint ジョブを実行する runner ラベル。private は `gha-pool`（汎用のセルフホストランナーのプール用ラベル）等を指定 |
| `timeout-minutes` | - | `15` | 各 lint ジョブの timeout（分） |
| `node-version` | - | `lts/*` | markdownlint / commitlint が使う Node.js のバージョン |
| `python-version` | - | `3.x` | yamllint が使う Python のバージョン |

### lint の有効／無効

| 名前 | 必須 | デフォルト | 説明 |
|---|---|---|---|
| `markdownlint` | - | `true` | markdownlint-cli による Markdown lint |
| `editorconfig` | - | `true` | editorconfig-checker による EditorConfig 準拠チェック |
| `yamllint` | - | `true` | yamllint による YAML lint |
| `commitlint` | - | `true` | commitlint による Conventional Commits 検証（`pull_request` 専用） |

### reviewdog

| 名前 | 必須 | デフォルト | 説明 |
|---|---|---|---|
| `reviewdog` | - | `false` | markdownlint / yamllint の指摘を PR へインラインコメントする（`pull_request` 専用） |
| `reviewdog-reporter` | - | `github-pr-review` | `-reporter`。`github-pr-review` / `github-pr-check` / `github-check` / `local` のみ許可 |
| `reviewdog-filter-mode` | - | `added` | `-filter-mode`（`added` / `diff_context` / `file` / `nofilter`） |
| `reviewdog-level` | - | `warning` | `-level`（`info` / `warning` / `error`） |
| `reviewdog-fail-level` | - | `none` | `-fail-level`。既定の `none` は「コメントは出すがジョブは落とさない」段階導入向け |
| `reviewdog-version` | - | `v0.21.0` | reviewdog 本体の固定バージョン |

### 各 lint の詳細設定

| 名前 | 必須 | デフォルト | 説明 |
|---|---|---|---|
| `markdownlint-version` | - | `0.49.1` | markdownlint-cli の固定バージョン。**0.28.1 以上**（診断を `--json` で読むため。それより前の版は実行の失敗になる。後述） |
| `markdownlint-globs` | - | `**/*.md` | 検査対象の glob（**改行区切りで複数指定可**）。除外は `.markdownlintignore`。`-` で始まる値（オプション）は指定できない（`-` で始まるファイル名は `./` を付ける。後述） |
| `changed-only` | - | `false` | `true` にすると、`pull_request` では PR で変更したファイルだけを **markdownlint** で検査する（他の lint には効かない。後述） |
| `editorconfig-checker-version` | - | `v3.8.0` | editorconfig-checker 本体の release タグ |
| `yamllint-version` | - | `1.38.0` | yamllint の固定バージョン（`yamllint.cli` に `Format.parsable` と `run` がある版。後述） |
| `yamllint-targets` | - | `.` | 検査対象パス（**改行区切りで複数指定可**） |
| `yamllint-config` | - | （空） | `-c` に渡す設定ファイル。空なら yamllint の自動探索に任せる |
| `commitlint-version` | - | `21.2.1` | `@commitlint/cli` の固定バージョン |
| `commitlint-config-version` | - | `21.2.0` | `@commitlint/config-conventional` の固定バージョン |
| `commitlint-extends` | - | `@commitlint/config-conventional` | `--extends` に渡す共有設定。空にすると渡さない |

## 参照バージョン（`@latest`）

`Fandhe-AI/actions` は可変タグ `@latest` で参照する。`latest` は main への push ごとに
`.github/workflows/move-latest-tag.yml` が付け替えるため、呼び出し側で参照を更新する作業は不要である。
第三者の action（`actions/checkout` 等）は従来どおりコミット SHA で固定する。

本 workflow が内部で使う外部 action の SHA を更新する場合は、タグの実コミット SHA を
API で解決して使う（値をでっち上げない）:

```bash
# 例: reviewdog/action-setup の v1.5.0 タグのコミット SHA を解決
read -r type sha < <(gh api repos/reviewdog/action-setup/git/ref/tags/v1.5.0 --jq '.object.type + " " + .object.sha')
# .object.type が "tag"（annotated tag）の場合はもう 1 段 dereference する
if [ "${type}" = tag ]; then
  sha=$(gh api "repos/reviewdog/action-setup/git/tags/${sha}" --jq '.object.sha')
fi
echo "${sha}"
```

## テスト

`changed-only` の判定と markdownlint の実行は `lint-docs/tests/test.sh` で、`lint-docs.yml` から取り出した `run` の
まま、実際の git 履歴を使った一時リポジトリに対して検査する。markdownlint と yamllint の実行の失敗の判定（終了コード・
stderr・診断の JSON）も、同じく取り出した `run` を偽の linter・reviewdog で動かして検査する（`node` と `python3` を使う）。
linter を動かす step と reviewdog の step は、ジョブと同じに順に動かす（前の step が成功し、`reviewdog: true` のときだけ
後の step を動かす）。トークン（`secrets.*`・`github.token`）を参照するのが reviewdog の step だけであること、前の step が
失敗した・受け渡しのファイルが欠けた・変わったときに reviewdog の step が成功しないこと、reviewdog の出力が
`::stop-commands::` の内側に出て、reviewdog の終了コードがそのまま step の終了コードになることも確かめる。
`lint-docs/` と `lint-docs.yml` を変更した PR では `.github/workflows/lint-docs-test.yml` が、main への push では
`.github/workflows/main-full-check.yml` が、既定の版の markdownlint-cli と yamllint を導入して ubuntu（bash 5）と macOS（`/bin/bash` 3.2。macOS は main への push だけで、PR では ubuntu だけ）で実行する。手元では次のように実行する。

```bash
# markdownlint-version・yamllint-version の既定の版を workflow から読み、一時ディレクトリに導入する
default() { awk -v name="      $1:" '$0 == name { on = 1 } on && /^        default:/ { print $2; exit }' .github/workflows/lint-docs.yml; }
prefix=$(mktemp -d)
npm install --prefix "${prefix}" --no-save --no-audit --no-fund --ignore-scripts "markdownlint-cli@$(default markdownlint-version)"
venv=$(mktemp -d)
python3 -m venv "${venv}" && "${venv}/bin/python" -m pip install --quiet "yamllint==$(default yamllint-version)"
bash lint-docs/tests/test.sh "$(command -v bash)" .github/workflows/lint-docs.yml "${prefix}" "${venv}/bin/python"
```

第 3 引数（npm の prefix）・第 4 引数（yamllint を導入した python）を省くと、**実物の markdownlint・yamllint と照合する
検査は skip になる**（最後の行の `skip=` に件数が出る）。`markdownlint`・`yamllint` ジョブの配線（action の SHA を含む）を変えるときは、テストの期待値も変える。

## 注意事項

### permissions

- **`reviewdog: true` のときだけ呼び出し側 `uses:` ジョブに `pull-requests: write` を付与する。**
  reusable workflow のジョブが宣言した `permissions` は呼び出し側が付与した権限を**絞る方向に
  しか働かない**ため、`markdownlint` / `yamllint` ジョブでは job-level `permissions` を
  **あえて宣言していない**（`permissions:` は式を書けず「reviewdog のときだけ write」という
  条件付き宣言ができないため、呼び出し側の付与をそのまま継承する設計）。
  権限要件が無条件に決まる `editorconfig` / `commitlint` ジョブは `contents: read` を明示する
- 呼び出し側の `uses:` ジョブに `contents: read` は常に必要（checkout のため）
- **トークン（`GITHUB_TOKEN`）を渡すのは reviewdog の step（`Report markdownlint to reviewdog` /
  `Report yamllint to reviewdog`）だけ。** linter を動かす step（`Run markdownlint` / `Run yamllint`）の env には
  渡さない。markdownlint-cli は検査するリポジトリの設定（`.markdownlint.cjs`・`customRules` など）の JavaScript を
  実行し、そのコードは同じプロセスの環境変数を読めるため。診断は `$RUNNER_TEMP` のファイルで受け渡す
  - linter の step は、何かする前に前の受け渡しのファイルを消し、最後まで成功したときだけ、reviewdog に渡す rdjson の
    `cksum`（CRC と大きさ）を書いた受け渡しのファイル（fork のフォールバックで成功したときは `skip`）を書く。
    `cksum` は欠けと取り違えを見つけるためのもので、**認証ではない**（同じユーザーで動くコードなら、rdjson と
    受け渡しのファイルを偽造できる。下の前提と同じ）
  - reviewdog の step は `if: inputs.reviewdog` だけで動く（状態の関数を書かないので、前の step が失敗すれば skip され、
    ジョブは前の step の失敗で終わる）。受け渡しのファイルが無い・形が違う・rdjson の `cksum` が違うときは reviewdog を
    呼ばずに失敗し、`skip` なら何もせず成功する
  - **この分離は、linter のプロセスの環境変数からトークンを直接読ませないための多層防御で、悪意ある設定ファイル
    からの隔離ではない。** 検査するリポジトリのコード（`.markdownlint.cjs` など）は同じ runner の同じユーザーで動くので、
    トークンを持つ次の step で任意のコードを動かす経路が残る
    - `$GITHUB_ENV` への書き込みで次の step の環境（`BASH_ENV`・`LD_PRELOAD`・`NODE_OPTIONS` など）を差し込む
    - `$GITHUB_PATH` への書き込みで `PATH` の先頭にディレクトリを差し込む
    - reviewdog のバイナリ（`reviewdog/action-setup` が置いたもの）を差し替える
    - プロセスを残して、次の step の実行中に動かす
  - **前提**: 書き込めるトークンが付くのは、同じリポジトリの PR の `reviewdog: true`（呼び出し側が
    `pull-requests: write` を付けたとき）だけで、その PR の作者は workflow 自体も書き換えられる立場にある
    （fork の PR は reviewdog への報告をスキップし、トークンも読み取り専用）。この前提が成り立たない呼び出し方では
    `reviewdog: true` を使わない（例: `pull_request_target` で PR の head を checkout して `reviewdog: true` にする）。
    別ジョブには分けていない（CI の時間が増え、永続の self-hosted runner では隔離にもならないため）

### イベント制約

- `commitlint` / `reviewdog` は `pull_request` イベント専用。それ以外では**黙ってスキップせず
  エラーで停止**する（検証したつもりで検証されていない状態を避けるため）。
  `on: [pull_request, push]` の wrapper では上記セットアップ例 3 の書き方で切り替える
- **クロスリポジトリ（fork）からの PR では reviewdog への報告を自動的にスキップ**し、
  診断のログ出力のみにフォールバックする（この場合 `GITHUB_TOKEN` は read-only で
  `github-pr-*` reporter が 403 になるため）。スキップした事実は `::notice::` でログに残る。
  判定は `head.repo.full_name` と `github.repository` の比較で行うため、fork された
  リポジトリ内で完結する PR は通常どおり reviewdog で報告される
- フォールバック時も `reviewdog-fail-level` の設定を尊重する（既定の `none` なら
  違反があってもジョブは緑）。fork PR だけが違反で赤くなる不整合は起きない。
  ただし reviewdog が無いため `reviewdog-filter-mode` による絞り込みは効かず、
  `fail-level` は検出した**すべての**違反に対して適用される（差分行に限定されない）

### 出力・失敗の挙動

- 診断内容は reviewdog の有無にかかわらず**必ずジョブログに出力**する
  （reviewdog へ渡すだけでログに出さないと「理由の見えない赤」になるため）
- linter 出力と reviewdog の出力（`-reporter=local` ではリポジトリの内容を含む診断）は、推測できない marker
  （`/dev/urandom` の 16 バイト）の `::stop-commands::` で挟んで流すため、リポジトリ内のファイル名や内容に
  `::error::` 等が含まれても workflow command として解釈されない（出力が改行で終わらなくても、終わりの行は行頭に置く）
- reviewdog の終了コードは、そのまま reviewdog の step の終了コードにする（出力を挟んだ後に返す。
  `|| true` で握り潰さないため、403 等の報告失敗がパスに見えることはない）。linter の step は、reviewdog に
  渡すとき（同じリポジトリの PR の `reviewdog: true`）は判定を通れば成功で終わり、ジョブの成否は reviewdog の step で決まる
- reviewdog 無効時は linter の終了コードがそのままジョブの成否になる
- **巨大 PR（diff が 300 ファイル超で GitHub API が 406 を返す PR）でも reviewdog が失敗しない。**
  reviewdog は git CLI へフォールバックして merge-base と PR head を `git fetch` するが、
  checkout は `persist-credentials: false` で資格情報を残さないため fetch が認証エラーになる。
  そこで `reviewdog: true` の PR では checkout の `fetch-depth` を「PR のコミット数 + 2」にして
  必要なコミットを手元に揃え、reviewdog には `REVIEWDOG_SKIP_GIT_FETCH=true` を渡して fetch を省く
  （資格情報を後続ステップに渡さない。それ以外のイベント・`reviewdog: false` は depth 1。
  `changed-only: true` の PR の markdownlint ジョブだけは 2 以上にする）
- **linter 自体の実行失敗（設定ファイル不正・引数誤り等）は fail-open させない。**
  reviewdog は解析できない行を報告しないので、失敗の出力をそのまま渡すと、`reviewdog-fail-level: none` や
  fork のフォールバックでは「何も報告されないまま緑」になる。そこで markdownlint と yamllint は、reviewdog の
  有無にかかわらず、診断を**構造化した JSON**で受け取り、終了コードの意味・stderr・JSON の形で違反と実行の失敗を
  分ける。テキストの行で読まないので、名前に改行を含むファイル（yamllint では改行を含むキーのメッセージも）の
  診断も 1 件として扱い、通常の違反どおり reviewdog に渡す（fork のフォールバックでは `reviewdog-fail-level` を
  適用する）。reviewdog には `-f=rdjson` で渡し、重大度は載せない（以前の errorformat と同じく、`-fail-level` の
  扱いを変えない）。なお fork のフォールバックは、全診断を `reviewdog-level` の重大度とみなして `reviewdog-fail-level` と
  比べる（従来どおり）が、reviewdog v0.21.0 自体は重大度の無い診断を `none` 以外のすべての `-fail-level` で失敗にするので、
  `reviewdog-fail-level` が `warning` / `error` のときは両者が揃わないことがある（本変更の前から同じ）

  | linter | 診断の受け取り方 | 成功・違反とみなすもの | 出力によらず失敗にするもの |
  |---|---|---|---|
  | markdownlint-cli | `--json --output <ファイル>`（スタックトレースや設定を読めない旨は stderr に出て、ファイルと混ざらない） | stderr が空で、`0` は空か warning だけの配列（ファイルが無いのは、検査するファイルが 0 件の分岐と確かめたときだけ。下記）、`1` は 1 件以上の配列（0.46.0 は warning だけでも `1`）。各要素は `fileName`・`lineNumber`・`ruleNames`・`ruleDescription` を持つ。`severity` は 0.46.0 からで、無い旧版は warning を持たないので、すべて error とみなす | `0`・`1` 以外（`2`: `-o` に書けない・`3`: `-r` を読めない・`4`: 設定の誤りなど。終了コードはそのまま。[README](https://github.com/igorshubovych/markdownlint-cli/blob/v0.49.1/README.md#exit-codes)）、stderr に出力がある（`--config` の読めない設定は 0.49.1 などで `4` を `1` で上書きし、0.28.1 などは `0` のまま stderr にだけ書く。Node の起動の失敗・未捕捉の例外も `1`）、ファイルが JSON の配列でない・要素の形が違う、`1` で診断が無い、`0` で error がある |
  | yamllint | `yamllint.cli` の CLI（設定の探索・ignore・終了コードはそのまま）を、`-f parsable` の 1 件を整形する `Format.parsable` だけを 1 行の JSON（ASCII）に差し替えて動かす。例外や設定の誤りは stderr に出る | stderr が空で、stdout のすべての行が `path`・`line`・`column`（行・桁は 0 以上の整数。`document-end` は改行で終わらない 1 行のファイルで行 0 を出す）・`level`・`message` を持つ JSON で、`1` は error が 1 件以上、`0` は error なし（`--strict` を渡さないので warning は `0`） | `0`・`1` 以外（`2`: 引数の誤り・`255`: 設定の誤り・読めないファイル・`3`: `Format.parsable` の無い版。終了コード 1。[文書](https://yamllint.readthedocs.io/en/stable/configuration.html#errors-and-warnings)）、stderr に出力がある（Python の未捕捉の例外も `1`）、JSON でない行がある |

  どちらも、Node・Python 自身の警告は stderr に出て失敗になるので止める（`NODE_NO_WARNINGS=1`・`PYTHONWARNINGS=ignore`）。
  ログには、JSON から作った 1 件 1 行の診断（制御文字を含むパス・メッセージは JSON の文字列にする）と stderr を出す。
  JSON を読めない理由（変換器の出力）も、診断と同じく `::stop-commands::` の内側に出す。
- **markdownlint で検査するファイルが 0 件（Markdown の無いリポジトリ、changed-only で対象の無い PR など）は成功にする。**
  markdownlint-cli はこのとき診断のファイルを作らず終了コード 0 で終わるので、それが「glob と ignore に一致する
  ファイルが 0 件」の分岐だと出力から確かめられたときだけ成功にする。0.49.1 までは使い方を stdout に出すので、
  同じ markdownlint の `--help` の出力とバイト列で一致すること（stderr は空）、0.50.0 からは stdout が空で stderr が
  `No matching files found` だけであることを確かめる（0.28.1〜0.50.1 の実物で確かめた）。どちらでもなく
  診断のファイルが無ければ失敗にする。glob・ignore の展開を markdownlint の外で同じに再現するのは、版ごとに実装が
  違って確実でないので行わない。changed-only で対象が 0 件のときも markdownlint を起動して同じく確かめる
  （`--json`・`--output` を受け付ける版かも同時に確かめられる）。`markdownlint-globs` に `-` で始まる値（オプション）は
  指定できない（エラーで止める）。使い方の表示（`--help`・`-h`）や、後ろの glob を値として受け取るオプション
  （`-c`・`-i` など）は、検査するファイルを 0 件にし、0 件の成功と見分けられないため。`-` で始まるファイル名は
  `./-x.md` のように `./` を付けて書く。
  JSON の検査と rdjson への変換は、markdownlint ジョブは `node`、yamllint ジョブは `python` で行う（`jq` を前提にしない）。
  yamllint の `python -c` は、検査するリポジトリのファイルを import しないよう、カレントディレクトリを import の先頭から外す。
  editorconfig-checker と commitlint は終了コードをそのままジョブの成否にする（出力から成否を決めないので、同じ取り違えは起きない）
- **`markdownlint-version` は 0.28.1 以上が必要。** `--json` は 0.28.0 からで、0.28.0 は依存の欠落（`rc`）で起動しない。
  それより前の版を指定すると、`--json` を不明なオプションとして stderr に書いて終わるので、違反の有無によらず
  実行の失敗になる（以前は通常の違反を reviewdog に渡せていた）。**移行: `markdownlint-version` を外して既定の版を使うか、
  0.28.1 以上を指定する。** 診断の JSON・終了コード・stderr は、0.27.1・0.28.1・0.45.0（重大度なし）・0.46.0（warning
  だけでも `1`）・0.47.0・0.49.1・0.50.1 の実物で、違反・名前に改行を含むファイル・値の誤りの設定・`--config` の読めない
  設定について確かめた（CI で毎回確かめるのは既定の版だけ）
- **yamllint は `yamllint.cli` の `Format.parsable` と `run` に依存する。** 1.0.0 から 1.38.0 までの 10 版のソースで、
  `show_problems` が `-f parsable` の 1 件ごとに `Format.parsable(problem, file)` を呼ぶことを確かめた（実行して確かめたのは
  既定の版 1.38.0）。`Format.parsable` の無い版では終了コード 3 の実行の失敗になり、差し替えが効かずテキストの行が
  出る版では JSON でない行として失敗になる
- **linter が黙って飛ばす誤りは見つけられない。** markdownlint-cli は読めない `.markdownlint.{jsonc,json,yaml,yml}` を
  飛ばして、次の設定か既定のルールで検査する（終了コードも出力も通常の検査と同じ）。この場合は失敗にならない

### changed-only（変更したファイルだけの検査）

- **効くのは markdownlint だけ。** editorconfig-checker と yamllint は、ファイルの選び方（`yaml-files`・
  各階層の `.editorconfig` など）を変えずに差分へ絞るのが難しく、実行も短いので、いつも全件を検査する。
  commitlint は元から PR の commit だけを検査する
- **差分で検査するのは `pull_request` だけ。** `push` / `schedule` / `workflow_dispatch` / `merge_group` /
  `pull_request_target` などでは、指定しないときと同じコマンドで全件を検査する
- 差分は、GitHub が作るテストマージコミットと、その第 1 親（base）を比べて取る。リネームは追加として扱い、
  削除したファイルは検査しない
- **`markdownlint-globs` と `.markdownlintignore` はそのまま効く。** 変更したファイルを引数では渡さず、
  同じ glob に「変更したファイル以外を除外する」`--ignore-path` を足す。`.markdownlintignore` の内容は
  その後ろに続けるので、除外したファイルは変更しても検査しない
- **対象が 0 件でも、導入と設定の読み込みは行う。** 検査するファイルが無いだけで、`npm install`・glob・
  `.markdownlintignore`・設定の誤りは全件の検査と同じに失敗する（下の「全件と同じに失敗するもの」）。違反が
  無いので成功で終わり、`reviewdog: true` なら全件で違反が無いときと同じに reviewdog を空の入力で呼ぶ
  （古いコメントの削除や check の作成を省かない。reviewdog 自体が失敗すればジョブも失敗する）
- すべての glob が英数字と `.`・`_`・`/`・`*`・`-` だけで書かれ `.md` で終わるときは、名前に `.md` を含まない変更を
  対象に数えない（波括弧や空白を含む glob、ディレクトリの指定では、どの変更も対象に数える）
- 次のときは**全件を検査する**（ログの `changed-only: mode=full reason=…` に理由が出る）

  | reason | 全件にする条件 |
  |---|---|
  | `config-change` | `.markdownlint` で始まる名前のファイルかディレクトリ（全階層）、`.gitattributes`（全階層）、`.gitmodules`、`.github/` の下が変わった（大文字小文字は区別しない） |
  | `config-extends` | ルートの `.markdownlintrc` か `.markdownlint.{jsonc,json,yaml,yml}` に `extends` という文字列か `\`（エスケープや行の継続で `extends` と書ける）がある。参照先の変更を名前では見分けられないため |
  | `config-unreadable` | それらか `.markdownlintignore` がシンボリックリンクかディレクトリ、または読めない。`.markdownlintignore` に NUL などの文字がある |
  | `ignore-negation` | `.markdownlintignore` に否定の行（`!` で始まる。前に空白や BOM、英数字と `.`・`_`・`/`・`*`・`?`・`#`・`\`・`]`・`-` 以外の文字があってもよい）がある。変更していないファイルの除外まで解くため。`\!` とコメントは否定とみなさない |
  | `unsupported-glob` | `markdownlint-globs` が空か、次の行がある: `-`・`!`・`/`・`~` で始まる、`..`・`\`・`:` を含む、`{`・`,`・`(`・`\|` の直後に `/` がある、ASCII の印字可能文字以外（日本語、全角の空白、タブなど）を含む |
  | `symlink-change` / `gitlink-change` / `type-change` | シンボリックリンク・submodule の参照・ファイルの種別が変わった |
  | `unsafe-path` | 対象のパスかシンボリックリンクのパスが、制御文字・`[`・`]`・`\`・`*`・`?` を含むか、空白以外の ASCII の印字可能文字で終わらない。または改行を含む名前か UTF-8 でない名前（overlong・サロゲート・U+10FFFF を超えるもの・途中で切れた並びを含む）のファイルがリポジトリにあるか、制御文字を含む名前が変わった |
  | `path-mismatch` | 対象のファイルかシンボリックリンクが、commit と同じ綴りでディスクに無い（大文字小文字や Unicode の NFC / NFD だけが違う名前を区別しない FS で起こる） |
  | `worktree-mismatch` | 作業ツリーの種別がツリーと違う。シンボリックリンクが、同じ指し先のシンボリックリンクとして作業ツリーに無い（`core.symlinks=false` の checkout では、指し先のパスを中身とする通常ファイルになる）、または対象のファイルが作業ツリーで通常ファイルでない |
  | `ambiguous-name` | 名前を同一視する FS（macOS など）で、変わったパス（削除を含む）かシンボリックリンクのパスに ASCII 以外の文字がある。ケルビン記号と `K`、長い s と `s`、合字のように、ASCII の glob や設定ファイルの名前と同じファイルになりうるため |
  | `case-collision` | 対象のファイルかシンボリックリンク（と、その祖先のディレクトリ）と大文字小文字だけが違う名前がリポジトリにある。除外の照合が大文字小文字を区別せず、変更していないファイルの除外まで解くため。ASCII・CJK・かな・ハングル・U+10000 以上（絵文字など）以外の文字は、どれも同じ文字とみなして比べる（`é.md` と `è.md` があれば全件） |
  | `link-target` / `link-chain` | シンボリックリンクの指し先が、絶対パス・リポジトリの外・ルート・空のセグメント（`//`）・途中の `.` や `..` を含む（`link-target`）、別のリンクを含む・循環する（`link-chain`）。別のリンクを経由するものは順に解決する。変更に関わるかによらない |
  | `too-many-files` | 対象のファイル・シンボリックリンク・リンク経由の対象のどれかが 1000 件を超える（リンク経由の対象は、作る途中で数えて打ち切る） |
  | `unverified-diff` / `diff-failed` / `no-temp-dir` / `ignore-write-failed` | 差分の基準を確かめられない、または差分の取得や判定の途中で失敗した |

  判定のステップ自体が失敗したとき（判定に使う `git` などのコマンドが古くて使えないときを含む。git 2.17 では
  差分で検査できる）と、3 分で終わらないときも全件を検査する。日本語などの ASCII 以外のファイル名は、
  Linux の runner（大文字小文字を区別する FS）では差分のまま検査する
- **判定の時間切れ（3 分）で全件に倒れるのは、`timeout-minutes` が 3 を超えるときだけ。** 3 以下では、判定が
  終わらないとジョブ自体が先に時間切れになって失敗する
- **`--ignore-path` の動作を確かめたのは、`markdownlint-version` の既定の版だけ。** 別の版を指定するときは、
  その版で除外の扱いが同じことを確かめてから使う
- 判定に使う一時ファイルは判定のステップが、`--ignore-path` に渡すファイルは markdownlint の実行の直後に消す
  （実行の前に失敗したときだけ `RUNNER_TEMP` に残り、ジョブの終わりに runner が消す）
- markdownlint はシンボリックリンクを辿るので、変わっていないリンクの指し先（かその配下）が変わったときは、
  **リンクのパスでも検査する**。指し先が変わっていないリンクは検査しない。指し先の無いリンクは対象に残す
  （glob が名指ししていれば、全件と同じに失敗する）
- **全件と同じに失敗するもの（ファイルごとの違反以外）。** 差分（0 件・変更がすべて除外・差分あり）でも、終了
  コードと診断が全件と同じになるか、全件の検査に切り替わる

  | 全件の実行が失敗する（結果が変わる）条件 | 差分での扱い |
  |---|---|
  | reviewdog のイベント・`reviewdog-reporter` の誤り、`markdownlint-globs` が空 | 同じ検証で同じに失敗する（空の glob は `unsupported-glob` で全件） |
  | markdownlint の導入の失敗（版の誤り・ネットワーク） | 0 件でも導入するので、同じに失敗する |
  | Node の版が合わず markdownlint が起動しない | 見本の検査が失敗し、全件に切り替わって同じに失敗する |
  | `.markdownlintrc`（ホームや上位を含む）の構文の誤り | 見本の検査が失敗し、全件に切り替わる |
  | 見本の検査そのものの判断 | 終了コード 1 は、空でない出力のすべての行が `stdin:` の診断の形のときだけ見本の違反とみなし、差分のまま続ける。それ以外の 1・2 以上・診断かを確かめる `grep` の失敗は全件に切り替わる |
  | `.markdownlint.{jsonc,json,yaml,yml}` の構文の誤り（markdownlint は黙って飛ばし、次の設定や既定のルールを使う） | 存在するものを 1 つずつ確かめ、読めないものがあれば全件に切り替わる |
  | 設定ファイルの選択の順（`.jsonc` → `.json` → `.yaml` → `.yml`） | markdownlint の選択のまま。名前の変更・追加・削除は `config-change` で全件 |
  | 設定の値の誤りで落ちる（正規表現の誤りなど） | 設定を使って見本（見出しと段落）を検査し、落ちれば全件に切り替わる（既定の版で試した 28 種の誤りのうち、全件で落ちる 7 種はどれも見本でも落ちた）。試していない誤りと、見本に無い構文でだけ落ちるものは見つからないことがある |
  | glob の誤り・崩れ | 同じ glob を渡すので同じになる。オプションやリポジトリの外を指しうるものは `unsupported-glob` で全件 |
  | `.markdownlintignore` が読めない | `config-unreadable` で全件。中身は同じものを渡す |
  | 設定の `extends` の誤り | `config-extends` で全件 |
  | 開けないファイル（glob が名指しした、指し先の無いリンクとディレクトリのリンク） | リンク自身を対象に残すので同じに失敗する |
  | 開けないファイル（UTF-8 でない名前） | 変えていなくても `unsafe-path` で全件 |
  | reviewdog の失敗 | 同じに呼ぶので同じに失敗する |

- **検査の対象がずれる経路**（全件で検査しないものを検査する・変えたものを検査しない）は、次のように塞ぐ

  | 経路 | 扱い |
  |---|---|
  | `.markdownlintignore` の否定が、変えていないファイルを戻す | `ignore-negation` で全件 |
  | 大文字小文字だけ違う名前の除外まで解ける | `case-collision` で全件 |
  | ignore の行に字のまま書けない名前（改行・`[`・末尾の空白など） | `unsafe-path` で全件 |
  | ディスクの綴りが commit と違う・ASCII の名前と同一視される | `path-mismatch`・`ambiguous-name` で全件 |
  | 作業ツリーの種別が commit と違う（`core.symlinks=false` でリンクが通常ファイルになる、対象がシンボリックリンクや FIFO になっている） | `worktree-mismatch` で全件 |
  | リンク経由で検査されるファイル | リンクのパスを対象に足す。解決できないリンクは `link-target`・`link-chain` で全件 |
  | 先頭の BOM・CRLF・末尾の改行の無い `.markdownlintignore` | BOM を外して続ける。行の分け方は変わらない |
  | 名前に `.md` を含まない変更を対象に数えない | `.md` で終わる単純な glob だけ。リンクは、リンクのパスの名前で数える |
  | 差分の取り違え（リネーム・base が進む・置き換えの ref・grafts・git の設定） | テストマージコミットと第 1 親を、設定に左右されない指定で比べる。確かめられなければ全件 |

- **全件では見つかり、差分では見つからないもの。** markdownlint の組み込みルールは 1 ファイルの中だけを
  見るので（リンク先のファイルの有無は検査せず、MD051 などの見出しの参照も同じファイルの中だけ）、別の
  ファイルの変更によって、変えていないファイルに新しい違反が出ることはない。見つからないのは、変えて
  いないファイルの中身による失敗（元からある違反、その中身で markdownlint が異常終了すること）と、設定や
  入力が**上の「全件にする条件」に当たらない形で**変わって増える違反である。次のものから設定や入力が決まる
  場合は `changed-only` を使わないか、`push` や `schedule` の全件の検査で見つける

  | 変わるもの | 例 |
  |---|---|
  | `.github/` の外のファイルから決まる入力 | `markdownlint-globs`・`markdownlint-version`・`node-version` を、前のジョブがリポジトリのファイル（一覧・版・`package.json` など）から読んで `needs.<job>.outputs` で渡す。**そのファイルだけを変える PR は 0 件になりうる** |
  | リポジトリのファイル以外から決まる入力 | `vars`・`secrets` に由来する値、PR のラベルや本文、ブランチ名、日時、外部 API の応答（同じ PR の再実行でも変わりうる） |
  | 呼び出し元の workflow が別の場所にある | 別のリポジトリの reusable workflow や、ruleset の required workflow から本 workflow を呼ぶ |
  | 本 workflow と道具の版 | `@latest` の更新、既定の `markdownlint-version` の更新、`node-version: lts/*` が指す版、版を範囲で指定している markdownlint-cli の依存（markdownlint 本体など） |
  | runner の環境 | ホーム・`/etc`・作業ディレクトリの上位にある `.markdownlintrc` など、環境変数 `markdownlint_*`、git の設定（`core.autocrlf`・`core.attributesFile`・`filter` など、ファイルの取り出し方を変えるもの） |
  | PR の後に変わる base | 差分は実行時のテストマージコミットで見る。マージまでに base の設定が変わると、その設定では検査していない（strict の必須チェックか、マージ後の全件の検査で見つける） |

  `markdownlint-globs` に `--config` などのオプションを書く使い方と、`extends` で読む設定は、どのファイルを
  読むか分からないので常に全件になる
- `reviewdog` と併用すると、報告の対象も検査したファイルだけになる。`reviewdog-filter-mode: nofilter` では、
  変えていないファイルの指摘が出なくなる。それ以外（既定の `added` など）は PR の差分に絞って報告するので
  ほぼ変わらないが、reviewdog の差分は base との分岐点から取り、本機能の差分は base の先端から取る。**同じ
  変更が分岐の後に base にも入ったファイル**は本機能では変更と数えないので、全件なら出る指摘が出ない

### その他

- **`concurrency` は呼び出し側で設定する**（reusable workflow のトップレベル
  `concurrency` は機能しない）。PR 単位でグループ化する場合、`head_ref` だけだと
  fork PR や同名ブランチで別 PR のチェックを誤ってキャンセルしうるため
  PR 番号を含める（セットアップ例参照）
- `runner-label` は**単一ラベルの文字列**。`runs-on` の配列形式（複数ラベルの AND 指定）
  には対応しない
- markdownlint は `npx` ではなくジョブ専用ディレクトリ（`$RUNNER_TEMP`）への
  インストール後に直接実行する。`npx` は初回実行時のインストール警告を **stderr** へ出し、
  markdownlint の診断（同じく stderr）と混ざって reviewdog の解析へ流れ込むため
- Docker コンテナ型 action は使っていない（`editorconfig-checker` の action は
  `runs.using: node24`、`reviewdog/action-setup` はバイナリ配置のみ）。
  Docker-out-of-Docker 構成の self-hosted runner でも動作する
