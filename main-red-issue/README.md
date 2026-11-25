# main-red-issue

main（既定）の CI が成功以外で終わったら Issue を起票し、成功したら close する Composite Action。

起動元の run ではなく、監視する workflow の **`branch` への push の最新の run** だけで判定します。main で古い run を
cancel していても、新しい push に置き換えられた run では通知せず、最新の run が赤のまま残ったときだけ通知します。

この action は「状態を観測する → 次の 1 手を決める → 書き込みを 1 件だけ行う」を繰り返し、観測した状態が次の目標を
満たしたときだけ正常に終わります。満たせないか確かめられなければ失敗します。

| 最新の run | 目標 | `result` |
|---|---|---|
| 未完了 | 何もしない（その run の完了でもう一度起動される）。まだ何も書き込んでいなければ Issue を調べずに終わる。この起動の起票にラベルが付かなかったときの片付けだけは先に行う | `pending` |
| `success` | 管理対象の open な Issue が 0 件（あれば close する） | `closed` / `nothing-to-close` |
| `failure` | 管理対象の open な Issue がちょうど 1 件で、種別が「失敗」 | `opened` / `already-open` / `updated` |
| `cancelled`・`timed_out`・`startup_failure`・`action_required`・`stale`・`neutral`・`skipped`・未知の値 | 管理対象の open な Issue がちょうど 1 件（種別は問わない）。新しく起票するときは「検証されないまま終わった」とする | `opened` / `already-open` / `updated` |

**管理対象**は、ラベル `main-red:<workflow_id>` が付き、作成者が `github-actions[bot]` で、本文にこの action の目印
（HTML コメント）がある、このリポジトリの Issue です。ラベルだけで決めると、手で付けたラベルで無関係な Issue を
close したり、通知が止まったりするからです。PR は対象外です。ラベルか目印を外した Issue は、更新も close もせず、
無いものとして扱います（赤なら新しく起票します）。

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

# concurrency は付けない（注意事項の「concurrency を付けない」）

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
| `result` | `opened`（この起動が起票した Issue が残っている）/ `already-open`（既に open な Issue がある）/ `updated`（種別が「失敗」でない Issue を「失敗」に置き換えた）/ `closed`（close した）/ `nothing-to-close`（close する Issue が無い）/ `pending`（最新の run が未完了）。失敗したときは出力しない |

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

### Issue の扱い

- **起票**: 1 回の起動で起票は最大 1 件です。サーバーが断った起票（HTTP 4xx。408 を除く）だけ、作成者の一覧にこの起動の
  起票が無いことを確かめてやり直します。起票したものが管理対象から外れ、赤のまま管理対象の open な Issue が無くなったときは、
  起票し直さずに失敗します
- **応答を受け取れなかった起票**: 本文に入れた起動の目印（通知の run の ID と試行）で、作成者の一覧からラベルによらず
  探します。作成者の一覧は新しい順にページを追い、目印が見つかるか、この起動の開始の 10 分前より前に作られた Issue か
  一覧の終わりに届くまで読みます（1 回の観測で 10 ページ・1,000 件まで。届かなければ確かめられないので、その観測は
  やり直します。同じ bot を使う別の workflow が短い間に 1,000 件を超えて起票すると失敗します）。見つかるまで待ち、見つからなければ、起票し直さずに失敗します（まだ現れていないだけかもしれないため）
- **ラベルの付かなかった起票**: この起動の起票に、起票の応答・作成者の一覧・ラベルの一覧・単体取得のどれでもラベルを一度も
  見ていなければ、run の状態によらず close します。一度でも見たものは、後でラベルが無くなっても触りません（人が外したものと
  扱う）。close した後、赤で管理対象の open な Issue が無ければ失敗します
- **赤が続くとき**: open な Issue には追記しません。run が `failure` で、残す Issue の種別が「失敗」でないとき（「検証され
  ないまま終わった」か、種別の目印が無いとき）だけ、題名と本文を「失敗」に 1 度置き換えます（手で書き足した内容は編集履歴に
  だけ残ります）。置き換えても、本文の起票元の目印（`main-red-by`）は残します（応答を受け取れなかった起票を、起票した
  通知が探す手がかりのため）。失敗から未検証へは戻しません
- **重複**: 赤のとき管理対象の open な Issue が 2 件以上あれば、番号が最小のものを残して close します。置き換えが要るときは、
  置き換えてから close します
- **手で close した Issue**: 管理対象に数えません。赤のまま手で close すると、次に赤で終わったときに新しく起票します
- **ラベル**: 起票するときに無ければ作り、既にあれば色と説明を変えません
- **Issue に入れる値**: workflow 名・ブランチ名（`branch` の値）・run の URL・conclusion・固定の文と、目印（workflow の ID、
  種別、通知の run の ID と試行）だけです。workflow 名は workflow の定義の名前を API から取り、文字・数字・空白と
  `. _ / + ( ) -` 以外を空白に置き換えて 80 文字までにします。run の `name` は `run-name` を使う workflow ではその評価結果
  （commit message などを含みうる）になるため、`workflow-name` の値は照合だけに使います。run の URL は ID から組み立て、
  conclusion は固定の語彙だけを出します。`gh` の出力はログに出さず、失敗時は HTTP ステータスだけを出します
- **目印の衝突**: 同じラベルと目印を使って Issue を作る別の bot の workflow を作らないでください。管理対象になります
- **workflow の作り直し**: workflow ファイルの改名や作り直しで workflow の ID が変わると、旧 ID の Issue は自動では
  close されません。手で close してください

### 観測と書き込み

- **観測**: 最新の run・管理対象の Issue・（起票するとき）ラベルを取り直します。run が未完了で、この起動がまだ何も
  書き込んでいなければ、Issue は調べずに `pending` で終わります（Issue の API の障害で失敗しない）。起票を断られた後と、起票の応答を受け取れ
  なかった後は、作成者の一覧も取り直します。一覧は反映が遅れうるので、run と Issue の状態は 1 件ずつの取得で決め、この起動で
  見た Issue は一覧に無くても調べます。起動元の run や、この起動で既に見た run より前に戻った値と、起動元と矛盾する値は
  使いません
- **書き込み**: ラベルの作成・起票・更新・close のどれも、直前にもう一度観測し、run・管理対象の Issue の集合と種別・残す
  Issue・ラベルが、判定したときと同じときだけ 1 件行います。観測の後、書き込みの直前に、run をもう一度取り直し、更新と
  close では残す Issue と対象の Issue も取り直します。どれかが違えば、書き込まずに判定からやり直します
- **書き込みの成否**: 応答だけで終わりにせず、次の観測で確かめます。応答を受け取った書き込みは、応答の内容によらず
  繰り返しません。close と更新は、観測に現れるまで、ほかの書き込みも終了もせずに待ちます（run の状態によらない。人が元に
  戻したものも同じ）。断られた書き込みは後回しにして、ほかにできるものを先に行います
- **上限**: 進まなかった周（取得の失敗、状態の変化、断られた書き込み、応答の無い書き込み、反映待ち）は 5 秒・10 秒・20 秒
  待って 3 回までやり直し、それでも進まなければ書き込まずにもう一度だけ観測して、目標を満たしていれば正常に終わり、
  満たしていなければ失敗します。書き込み（送った POST / PATCH。断られたものも数える）は 1 回の起動で 20 回までです。
  20 回に達した後も観測と判定は行い、目標を満たしていれば正常に終わり、まだ書き込みが要れば失敗します（たとえば緑で open な
  Issue が 20 件なら `closed`、21 件なら 20 件を close して失敗）。rate limit の回復は待ちません。通知の run を再実行すれば、
  その時点の状態で判定します
- **API の呼び出し**: 未完了で何も書き込んでいない起動は、run の取得だけです。それ以外の観測 1 回で、REST API を 4 回と、
  Issue 1 件ごとに 1 回、起票するときはさらに 1 回、起票を断られた後と応答を受け取れなかった後は作成者の一覧を 1〜10 回
  呼びます（ラベルの一覧が 100 件を超えればその分増えます）。書き込み 1 件ごとに、観測を 2 回と、直前の取り直し（REST API で 3〜5 回）を行います

### 残る競合

- 書き込みの直前の確認（作成では run、更新と close では Issue。ほかの項目はその少し前の観測）の後に
  変わったものには間に合いません（その間に人が close・編集した Issue を更新や close することがあります）。次の周で目標の
  状態に戻しますが、上書きした本文は戻しません
- 応答を受け取れなかった起票が、この起動が失敗するか取り消されて終わった後に現れることがあります。ラベルがあれば次の起動が
  管理し、無ければ open のまま残ります。失敗した起動のログを見て、手で close してください
- 応答を受け取れなかった起票から、この起動が見つけるまでの間に人がラベルを外すと、ラベルが付かなかったものとして close
  します
- 同じ workflow の通知は並行して動きます。重複した起票が一時的に並ぶことがありますが、最後に終わる通知が番号の最小の
  ものに揃えます。並行した通知の確認と書き込みの間の競合は、上の「書き込みの直前の確認の後に変わったもの」と同じです
- 古い通知が、run の一覧の遅れで新しい run を見ないまま、新しい通知が終わった後に書き込むと、目標から外れたまま残る
  ことがあります（次の通知で直ります）。新しい run は完了よりずっと前（起動した時点）から一覧に載るので、まれです
- 一覧に遅れて現れた Issue は、その時点で重複として整理します。終了までに現れなければ次の起動に任せます（人が開き直した
  Issue と、並行した通知が直前に起票した Issue も同じ。緑で終わる通知が、並行した通知の直前の起票を一覧で見ないまま
  終わると、その起票は、起票した通知がまだ動いていればその通知が close し、終わっていれば次の通知まで残ります）。単体取得まで遅れて古い内容を返すと、応答を受け取れなかった書き込みをもう一度送ることがあります
- cancel された run の完了時に新しい run がまだ一覧に現れていないと、「検証されないまま終わった」として起票することが
  あります。新しい run が成功すると close されます
- 監視するブランチと同じ名前の tag の push は、API の値ではブランチへの push と区別できません（作れるのは push 権限の
  あるユーザーだけ）。同じ名前の tag は作らないでください

### 運用

- **concurrency を付けない**: 通知の workflow に `concurrency` を付けないでください（`cancel-in-progress: false` でも）。
  同じ group の待機枠は 1 つで、到着順に置き換わるので、新しい run の完了通知が待機中に古い run の完了通知が届くと、
  新しい方が取り消されます。残った古い通知が新しい run の完了前を見ると `pending` で終わり、新しい run の完了は誰も
  見ないまま残ります。付けなければ、完了通知は 1 件も取り消されません。各通知は、自分の起動元の run を下限に最新の run を
  見ます（それより古い値は使わない）。最後に完了した run の通知は、その run かそれより新しい run の完了後の状態を見て、
  目標の状態にしてから終わります。並行して動く通知どうしは、上の「観測と書き込み」の規則で同じ目標に揃います
  （GitHub が完了通知を配らなかったときは取りこぼします）
- **runner の環境**: `GH_TOKEN` が見えるのは、この action の step の環境だけです。その step の外側の shell は
  `bash --noprofile --norc -p -e -o pipefail` で起動し、script も `bash -p` で起動するので、どちらも `BASH_ENV`・`ENV`・
  環境変数で渡された関数（`bash`・`set` などの差し替えを含む）・`SHELLOPTS`・`BASHOPTS` を取り込みません。信頼する前提は、
  runner 自身と、`PATH` で見つかる `bash`・`gh`・基本コマンド（`PATH` を変えうる同じ job の前の step を含む）です。
  `gh` に渡す環境変数（変数名として正しい名前のもの）を許可リスト（`PATH`・ホームと一時ディレクトリ・proxy・
  証明書の設定と、この action が決める値）に絞り、接続先を github.com に固定し、空の `GH_CONFIG_DIR` を使います。runner の
  `GH_HOST`・`GH_ENTERPRISE_TOKEN`・`GITHUB_TOKEN`・`GH_DEBUG` などや、保存済みの資格情報の影響は受けません。変数名にならない
  名前の環境変数（bash が関数を渡すもの）は `gh` の環境に残ることがありますが、`gh` は読みません（上の例のように、この
  action だけの job にしてください）
- **`skipped` と `neutral`**: 成功ではないので起票します。job がすべて skip されうる workflow は監視の対象にしないか、
  必ず動く集約 job を置いてください
- **承認待ちの run**: 未完了として扱うので、承認されるまで通知しません
- **通知が起動しない場合**: `workflow_run` が発火しなければ、この action は動きません（監視する workflow の `name` を
  変えたのに `workflows` を直していない、workflow ファイルが壊れていて別の名前の run になるなど）
- **`actions` リポジトリのアクセス**: `actions` は public のため共有設定（提供側）は不要。ただし利用側の org /
  リポジトリの Settings → Actions → General で外部 Action の利用が制限されている場合は許可が必要
