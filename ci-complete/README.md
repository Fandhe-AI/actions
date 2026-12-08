# ci-complete

集約ジョブで `toJSON(needs)` を判定する Composite Action。必須チェックを集約ジョブ 1 件に寄せるときの
判定ロジックを 1 か所にまとめます（`main-full-check-complete` の「success 以外は失敗」と
`lint-docs-complete` の「skipped は成功」を共通化する位置づけです）。

| `needs` の各ジョブの result | 判定 |
|---|---|
| `success` | 合格 |
| `skipped` で、ジョブ ID が `allow-skipped` に含まれる | 合格 |
| `skipped`（許可なし）・`failure`・`cancelled`・未知の値 | 不合格 |

`needs` が 0 件、`needs-json` が空・不正な JSON、`allow-skipped` に `needs` に無いジョブ ID がある場合も不合格です
（全ジョブが success でも不合格。綴りの誤りで判定が緩むのを防ぎます）。

## 前提条件

- runner に bash と `jq` が必要です（GitHub ホステッド runner には入っています。self-hosted では確認してください）
- checkout は不要です。Secrets と permissions も不要です
- 集約ジョブの `needs` に、判定対象のジョブをすべて列挙します

## セットアップ

`on.pull_request.paths` で絞った workflow は、対象外の PR で check が報告されず必須チェックにできません。
全 PR で起動する `ci.yml` に部品ごとのジョブと集約ジョブ `ci-complete` を置き、必須にするのは `ci-complete` だけにします。

1. [`templates/ci.yml`](templates/ci.yml) を `.github/workflows/ci.yml` にコピーします
2. 部品ごとに `changed-paths` の `skip-globs` を決めます。「その部品に影響しえないパス」を除外型で書き、
   テストやビルドが読んでいないことを repo ごとに検索して確かめます
3. 部品ジョブの中身（`test` / `docs` のプレースホルダ）を repo のコマンドに置き換えます
4. 部品を足すときは 4 か所を触ります: `changes` の step、`changes` の outputs、`skipped` の一覧、`ci-complete` の `needs`

構成は `changes`（変更パスの判定）→ 部品ジョブ（job レベルの `if: needs.changes.outputs.<id> != 'false'`。push では全部実行）
→ `ci-complete`（`if: always()`、`allow-skipped` に判定ジョブが対象外としたジョブ ID を渡す）です。

### 必須チェックの置き換えの順序

1. `ci.yml` を導入する PR をマージします。この時点では ruleset を変えません
2. 実際の PR で `ci-complete` が報告され、合格になることを確かめます。対象外のパスだけを変える PR と、
   対象のパスを変える PR の両方で確かめます
3. ruleset の必須チェックを `ci-complete` に置き換えます（人の作業）。旧チェックを外すのは 3 の後です

順序を逆にすると、まだ報告されない必須チェックを待って全 PR が止まります。

## Inputs

| 名前 | 必須 | デフォルト | 説明 |
|---|---|---|---|
| `needs-json` | はい | - | `${{ toJSON(needs) }}` を渡す |
| `allow-skipped` | いいえ | `''` | skipped を合格として扱うジョブ ID（改行区切り）。`needs` に無い ID があると不合格 |

## 参照バージョン

可変タグ `@latest` で参照します（`latest` は main へ自動追従します）。

```yaml
uses: Fandhe-AI/actions/ci-complete@latest
```

## テスト

判定は `ci-complete/tests/test.sh` で検査する。`.github/workflows/ci-complete-test.yml` が、PR では
`ci.yml` から（変更パスで判定して）、main への push では `main-full-check.yml` から呼ばれ、
ubuntu（bash 5）と macOS（`/bin/bash` 3.2。macOS は main への push だけで、PR では ubuntu だけ）で実行される。手元では次で実行できる。

```bash
bash ci-complete/tests/test.sh "$(command -v bash)" ci-complete/ci-complete.sh
```

## 注意事項

- **集約ジョブには `if: always()` が必須です。** 無いと上流の失敗で集約ジョブが skipped になり、
  必須チェックでは skipped が合格扱いになります（fail-open）。`!cancelled()` もキャンセル時に集約が
  skipped になり同じ問題が起きるため使いません
- `needs` に並べなかったジョブは判定されません。件数は固定しないので、ジョブを足したら `needs` にも足します
- `allow-skipped` を変更パスの判定ジョブの output から組み立てる場合、判定ジョブが失敗すると output が空になり、
  skip は許可されません（fail-closed）。判定ジョブ自体も `needs` に入れます
- matrix ジョブの result は集約された 1 値です
- ログに出すのはジョブ ID と result の語彙（success / failure / cancelled / skipped / unknown）だけです。
  入力値や `needs` の outputs は出しません
- 集約ジョブには `permissions: {}` を推奨します（API もトークンも使いません）
- **matrix ジョブを job レベルの `if` で skip すると matrix は展開されません。** `test (ubuntu-latest)` のような個別の
  check は報告されませんが、必須にするのは `ci-complete` だけなので問題ありません。個別の matrix の check は必須にしないでください
- **reusable workflow にしません。** 呼び出すと check 名が `<呼び出し側の job id> / ci-complete` になります。
  同じ repo に `ci-complete` という名前の job を 2 つ作らないでください（同名の context が 2 つ報告されます）
- skip で合格になる check なので、`pull_request` の `branches` は必須にするブランチ 1 本に絞り、strict か merge queue を使います
  （[changed-paths の「PR の向き先」「base の更新」](../changed-paths/README.md#注意事項)）
- `skip-globs` は除外型で書きます（対象を列挙する形は書けません）。どの部品にも書いていないパスは全部品が走ります。
  `<…>` のようなプレースホルダは `invalid-glob` になり、常に全体実行になります
- 部品の数だけ `changed-paths` を呼ぶので、追跡ファイルを全部読む処理が部品数ぶん（各数秒）かかります
