# main-red-issue

main（既定）の CI が成功以外で終わったら Issue を起票し、成功したら close する Composite Action。

起動元の run ではなく、監視する workflow の **`branch` への push の最新の run** だけで判定します。main で古い run を
cancel していても、新しい push に置き換えられた run では通知せず、最新の run が赤のまま残ったときだけ通知します。

| 最新の run | 動作 | `result` |
|---|---|---|
| 未完了 | 何もしない（その run の完了でもう一度起動される） | `pending` |
| `success` | この action が作った open な Issue をすべて close する（無ければ何もしない） | `closed` / `nothing-to-close` |
| `failure` | open な Issue が無ければ「失敗」として起票する。「検証されないまま終わった」の Issue が open なら、その題名と本文を「失敗」に置き換える | `opened` / `already-open` / `updated` |
| `cancelled`・`timed_out`・`startup_failure`・`action_required`・`stale`・`neutral`・`skipped`・未知の値 | open な Issue が無ければ「検証されないまま終わった」として起票する | `opened` / `already-open` |
| 確かめられない（起動元が監視対象でない、一覧が空、取得の失敗、監視するブランチへの push の run でない、起動元の run より古いか矛盾する） | 失敗する。それより後の書き込みはしない | （なし） |

## 前提条件

- `gh` CLI が runner に導入済み（GitHub ホステッド runner は導入済み。self-hosted runner は要確認）。Linux と macOS で
  検証している（Windows は検証していない）
- 対象リポジトリで Issues が有効であること
- ジョブに `actions: read` と `issues: write` の permissions があること（`github.token` だけを使う。PAT は不要）。
  ラベルが無いときは `issues: write` の範囲で作る
- `workflow_run` の `completed` から、監視する workflow の、同じリポジトリの監視するブランチへの push の run の完了で
  呼ぶこと。それ以外から呼ぶと、API を呼ばずに失敗する（取得した run が古くないかを起動元の run と照合するため）
- github.com のリポジトリであること。GHES と ghe.com は対象外で、API を呼ばずに失敗する

## セットアップ

Secrets の登録は不要です。checkout もしません。既定ブランチに `.github/workflows/main-red-notify.yml` を置きます
（`workflow_run` は既定ブランチにある workflow だけを起動します）。

```yaml
name: main-red-notify

on:
  workflow_run:
    workflows: [CI] # 監視する workflow の name を並べる
    types: [completed]
    branches: [main]

permissions: {}

concurrency:
  # event と head_repository も含める（注意事項の「concurrency」）
  group: main-red-${{ github.event.workflow_run.workflow_id }}-${{ github.event.workflow_run.event }}-${{ github.event.workflow_run.head_repository.full_name }}
  cancel-in-progress: false

jobs:
  notify:
    if: >-
      github.event.workflow_run.event == 'push' &&
      github.event.workflow_run.head_branch == 'main' &&
      github.event.workflow_run.head_repository.full_name == github.repository
    runs-on: ubuntu-latest # 監視する workflow と同じ値にする
    timeout-minutes: 5
    permissions:
      actions: read
      issues: write
    steps:
      - uses: Fandhe-AI/actions/main-red-issue@latest
        with:
          workflow-id: ${{ github.event.workflow_run.workflow_id }}
          workflow-name: ${{ github.event.workflow_run.name }}
```

`if` は省かないでください。PR や他のブランチの run の完了でも起動し、この action が失敗します。

`main` 以外のブランチを監視するときは、`branch` と、上の例の `branches` と `if` の `main` を同じ値にします
（`workflow_run` の workflow は、監視するブランチではなく既定ブランチの版で動きます）。1 つの workflow につき監視する
ブランチは 1 本です。ラベルはブランチを含まないので、同じ workflow を複数のブランチで監視すると、片方の成功で
もう片方の Issue を close します。

main の古い run を cancel する設定を入れるときは、先にこの通知を入れて動作を確かめてください。

## Inputs

| 名前 | 必須 | デフォルト | 説明 |
|---|---|---|---|
| `workflow-id` | Yes | - | 監視する workflow の ID（先頭が 0 でない 15 桁以内の数字だけ）。起動元の run の workflow と違えば失敗する |
| `workflow-name` | No | （空） | 監視する workflow の名前。API の値と突き合わせ、違えばログに出すだけで、Issue には使わない（注意事項の「Issue に入れる値」） |
| `branch` | No | `main` | 監視するブランチ。英数字か `_` で始まる 100 文字以内の英数字と `. _ / + -`（`..` は使えない）。起動元の run のブランチと違えば失敗する |

## Outputs

| 名前 | 説明 |
|---|---|
| `result` | `opened`（起票した）/ `already-open`（既に open な Issue がある）/ `updated`（「検証されないまま終わった」の Issue を「失敗」に置き換えた）/ `closed`（close した）/ `nothing-to-close`（close する Issue が無い）/ `pending`（最新の run が未完了）。失敗したときは出力しない。起票の応答を受け取れず、直後の一覧で見つけた Issue は、他の実行が起票したものと区別できないので `already-open` になる |

## 参照バージョン（`@latest`）

`Fandhe-AI/actions` は可変タグ `@latest` で参照する。`latest` は main への push ごとに
`.github/workflows/move-latest-tag.yml` が付け替えるため、呼び出し側で参照を更新する作業は不要である。
第三者の action（`actions/checkout` 等）は従来どおりコミット SHA で固定する。

## テスト

`main-red-issue/tests/test.sh` が `gh` を差し替えて検査します（`jq` が要ります）。`main-red-issue/` を変更した PR と
main への push では、`.github/workflows/main-red-issue-test.yml` が ubuntu（bash 5）と macOS（`/bin/bash` 3.2）で実行します。

```bash
bash main-red-issue/tests/test.sh "$(command -v bash)" main-red-issue/main-red-issue.sh
```

## 注意事項

- **重複の判定と close の対象**: ラベル `main-red:<workflow_id>` が付いた open な Issue のうち、作成者が
  `github-actions[bot]` で、本文にこの action の目印（HTML コメント）があるものだけを扱います。ラベルは Triage 権限の
  あるユーザーなら誰でも付けられるため、ラベルだけで判定すると、無関係な Issue を close したり、手で付けたラベルで
  通知が止まったりするからです。PR は対象外です。ラベルか目印を消すと、その Issue は対象から外れます
- **close 済みの Issue**: 重複の判定に使いません。赤のまま手で close すると、次に赤で終わったときに新しく起票します。
  Issue が open の間は、続けて赤になっても追記しません。「検証されないまま終わった」として起票した後に失敗したときだけ、
  題名と本文を 1 度置き換えます（手で書き足した内容は編集履歴にだけ残ります）。失敗から未検証へは戻しません
- **重複した Issue**: 赤のとき、この action が作った open な Issue が 2 件以上あれば、番号が最小のものだけを残して
  close します（成功したときはすべて close します）。3 回試して close できなかったもの、起票の後の一覧を取得できない
  とき、一覧に自分の起票がまだ現れないときは、job を失敗にせず、次の起動でもう一度整理します（前の 2 つは警告を出す）
- **目印の衝突**: 同じラベルと目印を使って Issue を作る別の bot の workflow を作らないでください。この action が作った
  Issue として扱い、close や更新の対象になります
- **workflow の作り直し**: workflow ファイルの改名や作り直しで workflow の ID が変わると、旧 ID の Issue は自動では
  close されません。手で close してください
- **ラベル**: 無ければ作り、既にあれば色と説明を変えません。用意できなければ起票せずに失敗します。
  起票した Issue にラベルが付かなかったときは、重複し続けないようその Issue を close して（3 回まで試す）失敗します。
  ラベルの無い Issue は以後の一覧に現れず、残してよい場合が無いので、この close だけは run を確かめずに行います
- **Issue に入れる値**: workflow 名・ブランチ名（`branch` の値）・run の URL・conclusion・固定の文だけです。
  workflow 名は workflow の定義の名前を API から取り、文字・数字・空白と `. _ / + ( ) -` 以外を空白に置き換えて 80 文字までにします。
  run の `name` は `run-name` を使う workflow ではその評価結果（commit message などを含みうる）になるため、
  `workflow-name` の値は照合だけに使います。
  run の URL は ID から組み立て、conclusion は固定の語彙だけを出します。`gh` の出力はログに出さず、
  失敗時は HTTP ステータスだけを出します
- **concurrency**: 同じ workflow の通知を直列にします。`cancel-in-progress: false` でも、待機中の run は後から来た run に
  置き換えられます。job の `if` で skip される起動（fork の `main` からの PR など）も group に入るので、
  group に event と head_repository を含め、push の通知が置き換えられないようにしてください。同じ group の後の起動は
  最新の run を見るので、置き換えられても取りこぼしません。concurrency が無くても次の「書き込みの直前の確認」は
  行いますが、確認と書き込みの間の競合は防げません
- **書き込みの直前の確認**: ラベルの作成・起票・更新・close は、1 件ごとに（再試行も）直前に最新の run を取り直し、
  判定したときと違えば、その書き込みも残りも行わずに判定からやり直します（判定は 3 回まで。それでも変われば失敗）。例外は上の
  「ラベルの付かなかった起票」の close だけです。1 件の書き込みごとに `gh` を 2 回（REST API で 3 回）余分に呼びます
- **古い値を使わない**: run の一覧は反映が遅れることがあります。状態は run の単体取得で確かめ、
  取得した run が起動元の run より古いか矛盾すれば使いません。起動元の run は、監視対象の完了イベントかどうかと
  この照合にだけ使い、赤か緑かの判定には使いません
- **runner の環境**: `gh` に渡す環境変数を許可リスト（`PATH`・ホームと一時ディレクトリ・proxy・証明書の設定と、この action が
  決める値）に絞り、接続先を github.com に固定し、空の `GH_CONFIG_DIR` を使います。runner の `GH_HOST`・
  `GH_ENTERPRISE_TOKEN`・`GITHUB_TOKEN`・`GH_DEBUG` などや、保存済みの資格情報の影響は受けません。`PATH` にある `gh` と、
  同じ job の前の step は信頼する前提です（上の例のように、この action だけの job にしてください）
- **`gh` の失敗**: 読み取り・起票・更新・close は 3 回まで試し（待ち時間は 5 秒と 10 秒）、だめなら job が失敗します
  （上の「重複した Issue」を除く）。rate limit の回復は待ちません。復旧後に通知の run を再実行すれば、その時点の最新の run で判定します
- **`skipped` と `neutral`**: 成功ではないので起票します。job がすべて skip されうる workflow は監視の対象にしないか、
  必ず動く集約 job を置いてください
- **置き換えの直後**: cancel された run の完了時に、新しい run がまだ一覧に現れていないと、「検証されないまま終わった」と
  して起票することがあります。新しい run が成功すると close されます
- **承認待ちの run**: 未完了として扱うので、承認されるまで通知しません
- **通知が起動しない場合**: `workflow_run` が発火しなければ、この action は動きません（監視する workflow の `name` を
  変えたのに `workflows` を直していない、workflow ファイルが壊れていて別の名前の run になるなど）
- **ブランチと同じ名前の tag**: 監視するブランチと同じ名前の tag の push は、API の値ではブランチへの push と区別できません
  （作れるのは push 権限のあるユーザーだけ）。同じ名前の tag は作らないでください
- **`actions` リポジトリのアクセス**: `actions` は public のため共有設定（提供側）は不要。ただし利用側の org /
  リポジトリの Settings → Actions → General で外部 Action の利用が制限されている場合は許可が必要
