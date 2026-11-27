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
   fandhe 系 private リポジトリでは `self-hosted` 等を明示指定する）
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
      runner-label: self-hosted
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
| `runner-label` | - | `ubuntu-latest` | 全 lint ジョブを実行する runner ラベル。private は `self-hosted` 等を指定 |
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
| `markdownlint-version` | - | `0.49.1` | markdownlint-cli の固定バージョン |
| `markdownlint-globs` | - | `**/*.md` | 検査対象の glob（**改行区切りで複数指定可**）。除外は `.markdownlintignore` |
| `changed-only` | - | `false` | `true` にすると、`pull_request` では PR で変更したファイルだけを **markdownlint** で検査する（他の lint には効かない。後述） |
| `editorconfig-checker-version` | - | `v3.8.0` | editorconfig-checker 本体の release タグ |
| `yamllint-version` | - | `1.38.0` | yamllint の固定バージョン |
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
まま、実際の git 履歴を使った一時リポジトリに対して検査する。markdownlint と yamllint の実行の失敗の判定（終了コードと
出力の形）も、同じく取り出した `run` を偽の linter・reviewdog で動かして検査する。`lint-docs/` と `lint-docs.yml` を
変更した PR と main への push では、`.github/workflows/lint-docs-test.yml` が、既定の版の markdownlint-cli を導入して ubuntu（bash 5）と
macOS（`/bin/bash` 3.2）で実行する。手元では次のように実行する。

```bash
# markdownlint-version の既定の版を workflow から読み、一時ディレクトリに導入する
version=$(awk '/^      markdownlint-version:$/ { on = 1 } on && /^        default:/ { print $2; exit }' .github/workflows/lint-docs.yml)
prefix=$(mktemp -d)
npm install --prefix "${prefix}" --no-save --no-audit --no-fund --ignore-scripts "markdownlint-cli@${version}"
bash lint-docs/tests/test.sh "$(command -v bash)" .github/workflows/lint-docs.yml "${prefix}"
```

第 3 引数（npm の prefix）を省くと、**実物の markdownlint と照合する検査は skip になる**（最後の行の `skip=` に件数が
出る）。`markdownlint` ジョブの配線（action の SHA を含む）を変えるときは、テストの期待値も変える。

## 注意事項

### permissions

- **`reviewdog: true` のときだけ呼び出し側 `uses:` ジョブに `pull-requests: write` を付与する。**
  reusable workflow のジョブが宣言した `permissions` は呼び出し側が付与した権限を**絞る方向に
  しか働かない**ため、`markdownlint` / `yamllint` ジョブでは job-level `permissions` を
  **あえて宣言していない**（`permissions:` は式を書けず「reviewdog のときだけ write」という
  条件付き宣言ができないため、呼び出し側の付与をそのまま継承する設計）。
  権限要件が無条件に決まる `editorconfig` / `commitlint` ジョブは `contents: read` を明示する
- 呼び出し側の `uses:` ジョブに `contents: read` は常に必要（checkout のため）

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
- linter 出力は `::stop-commands::` で挟んで流すため、リポジトリ内のファイル名や内容に
  `::error::` 等が含まれても workflow command として解釈されない
- reviewdog はステップ最後のコマンドとして実行し、終了コードを伝播させる
  （`|| true` で握り潰さないため、403 等の報告失敗がパスに見えることはない）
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
  有無にかかわらず、終了コードの意味と出力の形で違反と実行の失敗を分ける

  | linter | 違反とみなす終了コード | それ以外の終了コード | 終了コード 1 でも失敗にするもの |
  |---|---|---|---|
  | markdownlint-cli | `1`（error あり）。`0` は成功（warning はありうる） | `2`（`-o` に書けない）・`3`（`-r` を読めない）・`4`（設定の誤りなど）は、出力によらず失敗（終了コードはそのまま）。[README](https://github.com/igorshubovych/markdownlint-cli/blob/v0.49.1/README.md#exit-codes) | 空でない出力のすべての行が `パス:行[:桁] error\|warning ルール名 …` の形で、`error` の行が 1 件以上ある、のでなければ失敗（`--config` の読めない設定は `4` を `1` で上書きする。Node の起動の失敗・未捕捉の例外も `1`） |
  | yamllint | `1`（error あり。`--strict` を渡さないので warning は `0`） | `2`（引数の誤り）・`255`（設定の誤り・読めないファイル）などは、出力によらず失敗（終了コード 1）。[文書](https://yamllint.readthedocs.io/en/stable/configuration.html#errors-and-warnings) | 空でない出力のすべての行が `パス:行:桁: [error\|warning] …` の形で、`[error]` の行が 1 件以上ある、のでなければ失敗（Python の未捕捉の例外も `1` で、それまでの診断が出力に残る） |

  どちらも、Node・Python 自身の警告は出力に混ざらないよう止める（`NODE_NO_WARNINGS=1`・`PYTHONWARNINGS=ignore`）。
  名前に改行を含むファイルの診断は形が崩れるので、違反でも失敗になる。editorconfig-checker と commitlint は
  終了コードをそのままジョブの成否にする（出力から成否を決めないので、同じ取り違えは起きない）
- **診断の形を確かめたのは、`markdownlint-version` の既定の版（0.49.1）と yamllint の既定の版（1.38.0）だけ。**
  markdownlint-cli は 0.47.0 から診断に重大度（`error` / `warning`）を付ける。それより前の版を指定すると、
  通常の違反でも診断の形でないとみなして失敗する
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
