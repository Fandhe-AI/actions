# changed-paths

PR の変更が「skip してよいパス」だけかを判定する Composite Action。

変更ファイルが**すべて** `skip-globs` に一致したときだけ `run=false` を返します。
判定できないとき（差分を確認できない、glob が不正、push や schedule など PR 以外のイベント）は
必ず `run=true` に倒します。workflow の `on.paths` と違い job は動くので、必須 check の
context が報告されないまま PR がマージ不能になることがありません。

## 前提条件

- 作業ディレクトリ（既定は `GITHUB_WORKSPACE`）の git リポジトリで、`HEAD` が `github.sha`
  （テストマージコミット）であり、その両親が読めて、第 2 親が PR の head であること。満たさない場合は常に `run=true`（`unverified-diff`）に
  なり、skip が効きません。推奨は、`actions/checkout` を **`fetch-depth: 2`** で実行し、`ref` と `path` は
  既定のままにすることです（`fetch-depth: 1` では親が無いので満たしません）
- 作業ツリーとインデックスが `HEAD` と一致していること（未 commit・staged の変更、ignore されていない
  未追跡のファイル、assume-unchanged / skip-worktree の印、初期化していない submodule のディレクトリに残った
  ファイルが無い）。満たさない場合は `run=true`
  （`dirty-worktree`）です。判定は commit 間の差分なので、再利用した checkout に残った変更はテストに
  見えても判定には見えないためです。`actions/checkout` の直後に置けば満たします（既定の `clean: true`）。
  前の step が ignore されていないファイルを作ると、毎回全体実行になります。`actions/checkout` の
  `sparse-checkout:` を使う repo も skip-worktree の印が付くので常に全体実行です。実行ビットは Windows 以外で
  必ず比べ（`core.fileMode` の設定を使わない。Windows では実行ビットの変更を比べません）、
  インデックスの stat 情報に頼らず全ファイルの内容を `HEAD` と照合し（キャッシュ復元などで同じサイズと時刻の
  別内容に差し替えられたファイルも見つけます。追跡しているファイルをすべて読むので、大きな repo では
  数秒かかります）、読めないディレクトリなどの警告も `diff-failed` にします
- bash・git と基本コマンド（`mktemp`・`rm`・`tr`・`sort`・`uniq`・`grep`・`uname`・`ls`）だけを使います（jq / Python / `gh` は不要。
  bash 3.2 と Windows の Git Bash でも動作します）
- Secrets と追加の permissions は不要です（`contents: read` で動作します）

## セットアップ

### 1. skip してよいパスを確認する

対象のファイルをテストやビルドが読んでいないことを、repo ごとに `git grep` で確認してください。
標準の雛形は下の例の `skip-globs` です。**`docs/**`、`**/*.md`、`README.md`、`LICENSE*` は雛形に入れません**
（テストやビルドが読む repo があるため、入れる場合は repo ごとに確認します）。
submodule の参照の更新を skip させる場合は、`docs/spec` と `docs/spec/**` のようにパスと中身の両方を書きます（注意事項の
「submodule の参照の更新」）。

### 2. ワークフローに追加する

```yaml
name: CI

on:
  pull_request:
    branches: [main] # 保護ブランチに絞る（注意事項の「PR の向き先」）
  push:
    branches: [main] # main は常に全体実行（not-pull-request）
  merge_group: # merge queue を使う場合に必要（常に全体実行）

permissions:
  contents: read

jobs:
  test:
    # public repo の例。private repo は self-hosted にする（docs/runner-policy.md）
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@df4cb1c069e1874edd31b4311f1884172cec0e10 # v6.0.3
        with:
          fetch-depth: 2
          persist-credentials: false

      - name: Detect changed paths
        id: paths
        uses: Fandhe-AI/actions/changed-paths@latest
        with:
          skip-globs: |
            .agents/**
            .claude/**
            skills-lock.json
            CLAUDE.md
            AGENTS.md
          always-run-globs: |
            .claude/hooks/**
            .claude/settings*.json

      - name: Test
        if: steps.paths.outputs.run != 'false'
        shell: bash
        run: |
          set -euo pipefail
          cargo test --workspace
```

消費側は必ず **`!= 'false'`** で判定してください（`== 'true'` だと、出力が欠けたときに skip されます）。

### 3. 必須チェックにする場合は base への追従を必須にする

この job を ruleset の必須チェックにする場合は、次のどちらかも同じ ruleset で設定してください。設定しないと、
base が進んだ後（skip 対象のファイルを読むテストが base に入った後など）も、古い `all-skip` の成功で
マージできます（詳細は注意事項の「base の更新」）。

- **strict**: 必須チェックの `strict_required_status_checks_policy: true`（ブランチを最新の base に追従させる）
- **merge queue**: ruleset の `merge_queue` を有効にし、workflow の `on` に `merge_group:` を入れる
  （上の例は入れてあります。`merge_group` では常に全体実行です）

strict は確実ですが、base が進むたびに各 PR の更新と再実行が要ります。PR が多い repo では merge queue が
向いています。必須にするブランチは `branches` と同じ 1 本にしてください（注意事項の「PR の向き先」）。

## Inputs

| 名前 | 必須 | デフォルト | 説明 |
|---|---|---|---|
| `skip-globs` | Yes | - | 改行区切りの glob。変更ファイルがすべて一致したときだけ `run=false` にする |
| `always-run-globs` | No | （空） | 改行区切りの glob。1 件でも一致すれば全体実行にする（`skip-globs` より優先） |

glob の書式:

| 記法 | 意味 |
|---|---|
| `*` | `/` を除く 0 文字以上 |
| `?` | `/` を除く 1 文字 |
| `**` | セグメント全体でのみ使える。途中と先頭は 0 階層以上、末尾は 1 階層以上。連続する `**`（`a/**/**/b`）は 1 つの `**` と同じに扱う |
| `#` で始まる行・空行 | 無視する |

使える文字は ASCII の英数字と `. _ / + @ - * ?` です。次の glob は不正として全体実行にします:
`/` 始まり・`/` 終わり、`//`、`.` / `..` のセグメント、`!`、`[]`、`{}`、セグメントの一部に使った `**`、
`**` 単独や `*/*`、`**/*.*` のように固定の英数字か `_` を 1 文字も含まないもの。
`**/*e*` のように形式は正しくても広く一致する glob は検出できないので、呼び出し側で範囲を確認してください。

`always-run-globs` と組み込みの常時実行は大文字小文字を区別せず、`skip-globs` は区別します。
大文字小文字を区別しない FS で別のパスと同じファイルになる変更は、`skip-globs` に一致しても skip しません
（`unsafe-tree`）。

## Outputs

| 名前 | 説明 |
|---|---|
| `run` | `true` / `false`。`false` は変更がすべて skip 対象のときだけ |
| `reason` | 判定の理由（下表の固定の語彙。ファイル名を含まない） |
| `code-files` | `reason` が `non-skip-path` のときだけ、skip 対象外のパス（削除されたパスを含む）を 1 行 1 件で書いたファイルのパス（`RUNNER_TEMP` 配下）。それ以外は空。`run=true` で空のときは、変更範囲を絞らず全体を実行する |

| `reason` | `run` | 意味 |
|---|---|---|
| `all-skip` | `false` | 変更がすべて skip 対象 |
| `non-skip-path` | `true` | skip 対象外の変更がある |
| `always-run-path` | `true` | 組み込みの常時実行（`.github/**`、`.gitmodules`、`.lfsconfig`、全階層の `.gitattributes`・`.gitignore`）か `always-run-globs` に一致 |
| `type-change` | `true` | ファイルの種別が変わった（通常ファイルと symlink など） |
| `symlink-change` | `true` | symlink の追加・変更・削除 |
| `gitlink-change` | `true` | submodule の追加・削除か、gitlink のパスが `skip-globs` に一致しない・中身のすべてを `skip-globs` で覆えない・中身に常時実行の一致がありうる submodule の参照の更新（注意事項の「submodule の参照の更新」を参照） |
| `unsafe-path` | `true` | ASCII の英数字と `. _ / + @ -`、空白以外を含むパス（日本語名を含む）、または `.` か空白で終わるセグメントを含むパス |
| `unsafe-tree` | `true` | base か head のツリー（差分に出ないファイルとディレクトリを含む）に、`unsafe-path` と同じ条件のパスか、大文字小文字だけが違うパスの組がある。または、head の初期化済みの submodule の中に `unsafe-path` と同じ条件のパスのシンボリックリンクがある。大文字小文字を区別しない FS では差分に出ないファイルの中身も変わりうるため、skip も一覧の確定もしない |
| `symlink-in-tree` | `true` | base か head のツリー（head の初期化済みの submodule の中を含む）に、注意事項の「シンボリックリンク」の許可条件を満たさないリンクがある（常時実行のパス・skip 対象外のパス・配下を skip 対象で覆えないか配下に常時実行の一致がありうるディレクトリのリンクなど） |
| `dirty-worktree` | `true` | 作業ツリーかインデックスが `HEAD` と一致しない（前提条件を参照） |
| `no-changes` | `true` | 差分が 0 件 |
| `not-pull-request` | `true` | `pull_request` 以外のイベント |
| `unverified-diff` | `true` | HEAD がテストマージコミットだと確認できない |
| `invalid-glob` | `true` | glob が不正、`skip-globs` が空、または glob から変換した正規表現を bash が評価できない（判定の途中を含む） |
| `diff-failed` | `true` | 差分の取得または解析に失敗 |
| `list-write-failed` | `true` | `RUNNER_TEMP` が使えない、または一覧ファイルを書けない |

## 参照バージョン（`@latest`）

`Fandhe-AI/actions` は可変タグ `@latest` で参照する。`latest` は main への push ごとに
`.github/workflows/move-latest-tag.yml` が付け替えるため、呼び出し側で参照を更新する作業は不要である。
第三者の action（`actions/checkout` 等）は従来どおりコミット SHA で固定する。

## テスト

判定は `changed-paths/tests/test.sh` で、実際の git 履歴を使った一時リポジトリに対して検査します。
`changed-paths/` を変更した PR では、`.github/workflows/changed-paths-test.yml` が、main への push では
`.github/workflows/main-full-check.yml` が、ubuntu（bash 5）と macOS（`/bin/bash` 3.2。macOS は main への push だけで、PR では ubuntu だけ）で実行します。手元では次のように実行します。

```bash
bash changed-paths/tests/test.sh "$(command -v bash)" changed-paths/changed-paths.sh
```

## 注意事項

- **必須 check の workflow に `on.paths` を付けない**: workflow ごと skip されると context が
  報告されず、PR がマージ不能になります。この action で step を skip してください
- **`if` を付けない step**: 秘密情報の検査、shell の検査、依存の監査、必須の check-run を発行する
  step には付けません。重い処理と同じ step にある場合は、先に分割してください
- **準備の step を skip するとき**: それを使う step もすべて skip してください
- **`continue-on-error` を付けない**: この action の失敗（`GITHUB_OUTPUT` に書けない場合など）は
  job の失敗として扱います
- **改名は削除と追加として評価する**: コードを skip 対象へ移す PR は `run=true` になります。最終の `reason` が
  `non-skip-path` のときは `code-files` に削除された旧パスが入るので、範囲を絞る利用側は削除されたパスも
  変更として扱ってください（そのパスを含んでいたパッケージを対象にする、判断できなければ全体を実行する）。
  旧パスが常時実行に一致するときなどは別の `reason` で一覧は空になり、全体を実行します
- **組み込みの常時実行**: `.github/**`（workflow）と、blob が同じでも他のファイルの取り出し方を変える
  git の設定ファイル（`.gitmodules`、`.lfsconfig`、全階層の `.gitattributes`）と、作業ツリーの検証や
  未追跡ファイルの列挙（`git ls-files --others --exclude-standard` など）の対象を変える全階層の `.gitignore` は、
  `skip-globs` に書いても常に全体実行です
- **submodule**: 既存 gitlink の参照先の更新は、gitlink のパスと中身を `skip-globs` で覆う（`docs/spec` と
  `docs/spec/**` の両方）ときだけ skip できます（下の「submodule の参照の更新」）。追加・削除は常に全体実行です
- **判定の範囲**: PR の差分だけを見ます。push・schedule・`workflow_dispatch`・`merge_group` は
  常に全体実行なので、main では全検査が動きます。PR 以外のイベントは入力の検証より先に
  `not-pull-request` を返します（glob の誤りは PR の run で `invalid-glob` として見つかります）。
  `reason` は、全体実行を即決する条件（`unsafe-path`・`always-run-path`・`type-change`・`symlink-change`・
  `gitlink-change`、途中の `diff-failed`・`list-write-failed`）のうち差分の並び順で最初に見つかったものになり、
  いずれも `run=true` です。差分を最後まで読み切った後に base と head のツリー全体（`unsafe-tree`・`symlink-in-tree`）と作業ツリー（`dirty-worktree`）を確かめ、
  それも通ったときだけ `non-skip-path`（このときだけ `code-files` が入ります）か `all-skip` を返します。
  許可していない文字（日本語名や `~ ( ) [ ] # = ,` など）を含むパスや、`.` か空白で終わるセグメントが
  ツリーに 1 つでもある repo では常に `unsafe-tree` になり、skip は効きません
- **PR の向き先**: 判定は向き先（base）との差分ですが、check-run は head の commit に付きます。
  ある向き先で `all-skip` になった check は、向き先の付け替えや、同じ head を別のブランチへ向けた PR でも、
  同じ名前の必須 check を満たしてしまいます。次のどちらかにしてください
  - この check を必須にするブランチ（ruleset の対象）を 1 本にし、`on.pull_request.branches` も同じ 1 本に絞る
  - 複数のブランチで必須にする場合は、向き先ごとに別の名前の check にする（job の `name` に
    `${{ github.base_ref }}` を含め、ruleset ごとにその名前を必須にする）。付け替え先の名前の check は、
    head に新しい commit を push するまで報告されません。job レベルの `if` で向き先ごとの job に分けると、
    skip された job が必須 check を満たしてしまうので使わないでください。この方式は merge queue と
    併用できません（`merge_group` では `github.base_ref` が空なので、向き先ごとの名前の check が報告されません）。
    merge queue を使う repo は前者（必須にするブランチを 1 本にする）にしてください
- **base の更新**: 判定はその時点の base との差分です。base が進んだ後も、以前の `all-skip` の check が
  必須 check を満たし続けます（たとえば base に後から skip 対象のファイルを読むテストが入り、PR の変更が
  そのテストを壊しても、PR では検査されません）。PR の時点で最新の base との照合を保証するには、ruleset で
  最新の base への追従（strict）を必須にするか、merge queue を使ってください。merge queue を使うときは
  workflow の `on` に `merge_group:` を足してください（無いと queue 上の check が報告されず止まります。
  `merge_group` では常に全体実行です）。どちらも使わない場合は、マージ後の main の全体実行で検出する前提になります
- **シンボリックリンク**: 差分には実体のパスしか出ないので、既存のリンクの実体だけを変える PR は、リンクの
  パスから見える内容が変わっても実体のパスで判定されます。そのため、次を満たすリンクだけを許します。それ以外のリンクが 1 本でもあれば、差分にかかわらず `symlink-in-tree`（全体実行・一覧は空）です
  - リンクのパスが常時実行でなく、`skip-globs` に一致する
  - 指し先がそのツリーの通常ファイルであるか、リンクの配下のすべてが `skip-globs` に含まれ（`.claude/**` のように
    末尾が `/**` の glob で覆う）、配下に `always-run-globs` の一致がありえない（`.claude/hooks/**` に対する
    `.claude/hooks` のリンクは許しません）。`P/**` は `P` 自身に一致しないので、`P` にあるディレクトリのリンクは
    `P` と `P/**` の両方（または `P` の祖先の `/**`）が要ります

  指し先の種類は、base と head のそれぞれのツリーで確かめます（作業ツリーは見ません）。指し先は字句的にだけ
  解決し、先頭の `../` の後に通常のセグメントだけが続く形（`../../LICENSE`、`AGENTS.md` など）だけを
  通常ファイルと確かめられます。絶対パス・途中の `.` や `..`・ルートの外・途中にリンクや submodule がある指し先は、
  配下まで覆われている必要があります

  初期化済みの submodule の中のリンクも、親から見たパスで同じ条件を確かめ、パスが `unsafe-path` と同じ条件なら
  `unsafe-tree` です。submodule の中のリンク以外のファイル名は確かめません（ASCII 以外の名前の仕様書なども
  許します）。中身は参照の更新でしか変わらず、配下に常時実行の一致がありうれば綴りによらず `gitlink-change`
  になるためです

  skip 対象のパスのリンクは、指し先が skip 対象外ならその変更が実体のパスで実行されるので、別名にはなりません。
  コードの場所にあるリンク（crate ごとの `LICENSE` など）でも skip を効かせたい場合は、ビルドが読まないことを
  確かめたうえで、そのリンクのパスを `skip-globs` に足してください
- **submodule の参照の更新**: 更新前の commit は取得されていないことが多く、中身の変更を比べられません。そのため、
  submodule のパスが `skip-globs` に一致し、その中身のすべても含まれ（`docs/spec` と `docs/spec/**` の両方を
  書くか、`docs/**` のように祖先の `/**` で覆う。片方だけでは覆えません）、中身に `always-run-globs` の一致がありえないときだけ skip し、
  それ以外は `gitlink-change`（全体実行・一覧は空）です
- **配下の常時実行**: ディレクトリを指すリンクの配下と submodule の中身は、`always-run-globs` の glob が
  一致しうるかで判定します（実際の中身は見ません）。`**/build.rs` のように `**` で始まる glob は、すべての
  ディレクトリのリンクと submodule の参照の更新を全体実行にします。組み込みの常時実行（`.github`・`.gitmodules`・
  `.lfsconfig`・`.gitattributes`・`.gitignore`）は、配下には適用しません。リンクの配下のものは git と GitHub が
  読みません。submodule の中のものは git がその submodule の checkout で読みますが、効くのはその submodule の中身
  だけです。参照の更新を skip するのは中身がすべて `skip-globs` に含まれるときだけなので、中身の取り出し方が
  変わっても、影響はテストやビルドが読まないと宣言したパスに限られます（中身と commit の一致は作業ツリーの
  検証で確かめます。ignore された未追跡ファイルと、正規化で同じになる書き換えは「判定の対象外」と同じく見ません）
- **`code-files` はデータとして扱う**: 中身は PR の作成者が決められます。`while IFS= read -r` で読み、
  コマンドへ渡すときは `--` を付け、ログや `$GITHUB_OUTPUT` へ展開しないでください。一覧にはルートの `-` という
  名前のファイルも入りうるので（`cat -- -` は標準入力を読みます）、ファイルとして開くときはリポジトリのルートから
  `cat -- "./${path}"` のように `./` を付けて渡してください。
  一覧ファイルは `RUNNER_TEMP` に残ります（runner が job ごとに掃除する前提です）
- **信頼境界**: `pull_request` の workflow と glob は PR のマージ結果から読まれます。PR の作成者は、
  fork の PR（実行が許可されたもの）を含め、対象 repo への push 権限が無くても workflow や glob を変えて
  判定を書き換えられます。この action はうっかり skip する事故を防ぐものです。判定をマージ条件として
  信頼するには、PR から変えられない ruleset の required workflows などを併用してください。
  同じ job の前の step は信頼する前提です。`$GITHUB_ENV`・`$GITHUB_PATH`（`BASH_ENV` や `PATH`）を変えられる
  step の後では判定を偽装できるので、**この action は checkout の直後、PR のコードを実行する前に置いてください**。
  ランナーの git の設定（システム・グローバル・`.git/config`）も信頼する環境の一部です。作業ツリーの照合は
  `git status` で行うので、その設定に登録され `.gitattributes` で選ばれた clean フィルタ（LFS など）は判定の前に
  動きます。同じフィルタは checkout（smudge）や後の step の `git status`・`git diff`・`git add` でも動くので、
  この action が新たに実行させる種類のものではありません。作業ツリーのファイルを実行するフィルタは、`pull_request` の job が PR のコードを実行するのと
  同じ扱いです。PR のコードを判定の前に一切動かせない環境では、そうしたフィルタをランナーに登録しないでください
- **判定の対象外**: 次はテストに影響しうるものの、判定では見ません。(1) ignore されたファイル（キャッシュ・
  ビルド成果物。`.gitignore` のほか `.git/info/exclude`・グローバルな `core.excludesFile` で除外したものを
  含む）と空の未追跡ディレクトリ。(2) 同じ job の前の step が作った環境（環境変数・`PATH`・ツールの導入・
  `.git` の設定）。(3) checkout の外にあるファイル。(4) git とイベントのメタデータ（commit メッセージ・タグ・
  ブランチ名・SHA・PR のタイトルや本文・ラベル）。commit lint・changelog・バージョンの埋め込みのように
  これらを読む step には `if` を付けないでください。(5) git が未変更とみなす書き換え。作業ツリーの一致は、
  git が比べる内容（改行の正規化や clean フィルタを適用した後）で判定します。checkout の後に追跡ファイルを、
  正規化すると同じになる形（CRLF への変換など）に書き換えたものは見ません。(6) この action より後の step が
  変える内容（`git submodule update --init` で後から初期化した submodule の中身など）。submodule を使う repo は
  `actions/checkout` の `submodules:` で、この action より前に初期化してください。永続するセルフホストランナーでは、
  (1)〜(3) と (5) をジョブ間で残さない運用にしてください
