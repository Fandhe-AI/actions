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

```yaml
jobs:
  changes:
    # 変更パスの判定ジョブ（outputs に skip 対象の部品を出す）
    runs-on: ubuntu-latest
    # ...

  a:
    needs: [changes]
    if: needs.changes.outputs.a == 'true'
    # ...

  ci-complete:
    if: always()
    needs: [changes, a]
    permissions: {}
    runs-on: ubuntu-latest
    timeout-minutes: 5
    steps:
      - uses: Fandhe-AI/actions/ci-complete@latest
        with:
          needs-json: ${{ toJSON(needs) }}
          # 意図して skip したジョブだけを合格にする（例は a が対象外のとき）
          allow-skipped: ${{ needs.changes.outputs.a != 'true' && 'a' || '' }}
```

変更パスで部品を振り分ける詳細な雛形は別途追加します。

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

判定は `ci-complete/tests/test.sh` で検査する。`.github/workflows/ci-complete-test.yml` が main への push で
`main-full-check.yml` から呼ばれ、ubuntu（bash 5）と macOS（`/bin/bash` 3.2）で実行される。
現時点では PR では実行されない。手元では次で実行できる。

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
