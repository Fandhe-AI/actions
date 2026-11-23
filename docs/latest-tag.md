# `latest` タグの契約と復旧手順

組織内の全リポジトリは本リポジトリを `@latest` で参照する。`latest` が読み込めない内容を指すと全 CI に波及するので、次の契約で動かす。

## 契約

- `move-latest-tag.yml` の run が成功したとき、`latest` は**検証に通った現在の `main` の先端**を指す。
- 検証に通らない commit へは動かさない。run は失敗し、`latest` は直前の位置に残る。
- `main` の履歴を変更した場合も、検証に通った新しい先端へ追従する。

## 検証

検証の入口は `scripts/validate-repo.sh <候補> [公開中の checkout]` で、候補はデータとして読むだけで実行しない。

| 検査 | 手段 |
| --- | --- |
| action manifest と workflow の形式 | `check-jsonschema` の組み込みスキーマ（版と hash を固定） |
| workflow の式・権限など | actionlint（版と SHA-256 を固定。候補の設定ファイルは読まない） |
| composite の step id の重複、anchor / alias の不使用 | `scripts/check-manifests.py` |
| `Fandhe-AI/actions/<path>@latest` の参照先 | 同上（workflow は `workflow_call` の宣言まで確認） |
| 公開インターフェースの互換性 | 同上（入口・inputs・outputs・secrets を公開中の側と比較） |

検証は 2 か所で動く。

- **PR（`validate-manifests.yml`）:** base の検証器と PR 自身の検証器の両方で PR の内容を検査する。壊れた内容や壊れた検証器を `main` に入れないための検査。
- **`main` への push（`move-latest-tag.yml`）:** 公開中の `latest` にある検証器で先端を検査してから動かす。検証器の変更は、`latest` に載った次の run から有効になる。`latest` タグが無いときは比較先を推測せず失敗する。

公開中の manifest の一部を読めないときは、その入口が残っていることだけを確認し、警告を出して続行する（破損を直す変更を止めないため）。1 件も読めないときは失敗にする。

## 意図した破壊的変更

入口や input の削除・改名、input の必須化は検証で止まる。意図した変更なら、同じ PR で `.github/breaking-changes.txt` に 1 行足し、PR に影響範囲（利用側と必要な追随変更）を書く。

```text
<対象> <理由>
rust-base-ci#inputs.old-name new-name へ改名（#123）
```

- 対象は `<入口>` または `<入口>#inputs.<名前>` / `#outputs.<名前>` / `#secrets.<名前>`。入口は action のディレクトリ、または `.github/workflows/<file>.yml`。
- 有効なのは公開中の `latest` に無い新しい行だけで、その行が `latest` に載ると失効する。

## 復旧手順

| 状況 | 対応 |
| --- | --- |
| 検証に失敗して `latest` が止まった | run の内容を直す PR をマージする。次の run が先端を検証して動かす |
| 検証中に新しい push があり古い run が失敗した | 新しい run の結果を確認する。成功していれば対応不要 |
| 新しい run も失敗・消失した | その run の**全 job** を再実行する（`move` だけの再実行は検証済みの古い SHA を使うので先端へ進まない） |
| `latest` タグが無い | 「タグの復元」 |
| 公開中の検証器の不具合で正しい変更が止まる | 「検証器の不具合」 |

### タグの復元

`latest` が無いと全リポジトリの CI が止まり、比較先も失われる。最後に検証済みの commit へ戻す。

1. 最後に成功した run のログから、`latest` が指していた SHA を確認する。run の `headSha` は、検証中に新しい push があると検証済みの SHA と異なるので使わない。

   ```bash
   run=$(gh run list -R Fandhe-AI/actions --workflow move-latest-tag.yml --branch main --status success --limit 1 --json databaseId --jq '.[0].databaseId')
   gh run view "${run}" -R Fandhe-AI/actions --log | grep -E 'latest (-> |は既に (現在の先端 )?)[0-9a-f]{40}'
   ```

   ログの保持期間を過ぎて SHA を確認できないときは、`main` の過去の commit を `scripts/validate-repo.sh <その commit の checkout>` で検証し、通った commit を使う。

2. その SHA でタグを作る。

   ```bash
   gh api --method POST repos/Fandhe-AI/actions/git/refs -f ref=refs/tags/latest -f "sha=<検証済みの SHA>"
   ```

3. 失敗した run の全 job を再実行する（`gh run rerun <run-id> -R Fandhe-AI/actions`）。

### 検証器の不具合

公開中の検証器自身に不具合があると、修正 PR も止まる。オーナーの判断で次を行う。

1. 修正 PR を、オーナーが必須チェックを一時的に bypass してマージする。
2. 手元で、修正後の検証器で先端を検証する（`scripts/validate-repo.sh <先端の checkout> <latest の checkout>`）。
3. 通ったら `latest` を手動で先端へ動かす。

   ```bash
   gh api --method PATCH repos/Fandhe-AI/actions/git/refs/tags/latest -f "sha=<先端の SHA>" -F force=true
   ```

## 依存の更新

- actionlint: `scripts/ensure-actionlint.sh` の版と 4 つの checksum を、公式の `checksums.txt` と照合して更新する。
- check-jsonschema: `scripts/requirements-validate.in` の版を変え、`scripts/validate-repo.sh` の先頭に書いたコマンドで lock を作り直す。
