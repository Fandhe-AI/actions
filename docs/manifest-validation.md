# manifest の検証

組織内の全リポジトリは本リポジトリを `@latest` で参照するので、読み込めない manifest が `main` に入ると全 CI に波及する。これを PR の時点で止める。

## 仕組み

組織の ruleset が `.github/workflows/validate-manifests.yml` を **commit SHA で固定して**必須にする。実行されるのは固定した commit の workflow と検証器で、PR が同じファイルを書き換えても検証は変わらない。PR のマージ結果はデータとして読むだけで実行しない。

| 検査 | 手段 |
| --- | --- |
| action manifest と workflow の形式 | `check-jsonschema` の組み込みスキーマ（版と hash を固定） |
| workflow の式・権限など | actionlint（版と SHA-256 を固定。対象の設定ファイルは読まない） |
| action manifest の YAML anchor / alias の不使用 | `scripts/check-manifests.py` |
| composite の step id の形式と重複 | 同上 |
| `Fandhe-AI/actions/<path>@latest` の参照先 | 同上（workflow は `workflow_call` の宣言まで確認） |

手元では `scripts/validate-repo.sh <検証する checkout>` で同じ検証を実行できる。

## 検証しないこと

- 公開インターフェースの互換性（input の削除や必須化など）。AI レビューが `AGENTS.md` の後方互換性の基準で審査する。
- 同時にマージされた PR の組み合わせ。各 PR のマージ結果だけを検証する。
- `latest` タグの直接の操作。`move-latest-tag.yml` の動作は変えていない。

## 検証器の更新

検証器を変える PR は、固定中の検証器で検証される。マージしただけでは有効にならない。

1. 検証器を変える PR をマージする。
2. 組織のオーナーが ruleset の `sha` をマージ commit へ更新する。
3. 次の PR で `validate manifests` が通ることを確認する。

## 検証器の不具合で正しい PR が止まるとき

修正 PR も固定中の検証器で止まるので、組織のオーナーが次を行う。

1. ruleset の `enforcement` を一時的に `disabled` にする。
2. 修正 PR をマージする。
3. ruleset の `sha` をマージ commit へ更新し、`enforcement` を `active` に戻す。
