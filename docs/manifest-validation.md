# manifest の検証

組織内の全リポジトリは本リポジトリを `@latest` で参照するので、壊れた manifest が `main` に入ると全 CI に波及する。よくある破損を PR の時点で止める。

## 仕組み

組織の ruleset の `workflows` ルールが `.github/workflows/validate-manifests.yml` を **commit SHA で固定して**必須にする。検証器は固定した commit から取得し、PR のマージ結果はデータとして読むだけで実行しない。

| 検査 | 手段 |
| --- | --- |
| action manifest と workflow の形式 | `check-jsonschema` の組み込みスキーマ（版と hash を固定） |
| workflow の式・権限など | actionlint（版と SHA-256 を固定。対象の設定は読まず、shellcheck / pyflakes は使わない） |
| action manifest の anchor / alias / マージキー / 明示タグ / 非スカラーのキー、大文字小文字を無視したキーの重複 | `scripts/check-manifests.py` |
| composite の step id の形式と重複 | 同上 |
| 配布物の中身が commit の blob と一致すること（直下のディレクトリと `.github/workflows`。`docs` と隠しディレクトリは除く） | 同上。`git archive` の結果を blob と照合するので、どの属性で変わったかに左右されない |
| `Fandhe-AI/actions/<path>@latest` の参照先 | 同上（workflow は `workflow_call` の宣言まで確認） |
| 検査から外れる経路が無いこと | 同上。action の入口はリポジトリ直下のディレクトリ（`docs` と隠しディレクトリを除く）の `action.yml` / `action.yaml` だけを許す（`Dockerfile`、大文字違い、深い階層は拒否）。symlink は運用ディレクトリの中で運用ディレクトリを指すものだけを許す |

手元では `scripts/validate-repo.sh <検証する checkout>` で同じ検証を実行できる。形式は作業ツリー、配布物は `HEAD` から読むので、作業ツリーを `HEAD` と一致させて実行する。

## 検証しないこと

- composite action の式の中身（構文、使える context）、step のキーの組み合わせ、`with` の値の型。runner の読み込み処理の再現はしない。
- `@latest` 以外の自己参照、`./` の参照、宣言されていない `with`、action のディレクトリの外を指すパス。
- `templates/` の workflow の actionlint（利用側の runner ラベルやローカル参照を含むため。スキーマと `@latest` の参照先は検査する）。
- merge queue。`merge_group` では動かないので、有効にするときは本 workflow の trigger を見直す。
- 公開インターフェースの互換性（action の削除や改名、input の削除や必須化など）。AI レビューが `AGENTS.md` の後方互換性の基準で審査する。
- リポジトリ直下の `.agents` / `.claude` / `.codex` の、action の入口以外の中身。入口の名前（`action.yml`・`Dockerfile` など）は skill の資料でも置けないので、fixture やサンプルは別の名前にする。
- `<action>/templates/` 直下以外の YAML と、`jobs` を持たない YAML（workflow として扱わない）。`docs/*/templates/` も対象外。`templates/` 直下で YAML として読めないもの、`jobs` を持つのに workflow でないものは失敗にする。
- 検証側（ruamel）と runner の YAML パーサの解釈の差。差が出やすい anchor・マージキー・明示タグ・非スカラーのキーは action manifest で拒否するが、すべての端は再現しない（`%YAML` ディレクティブなど）。template のマージキーは検査しない。存在しない日付の形の値（`2026-02-30`）は解析できず失敗するので、引用符で囲む。
- `a/` と `A/` のように大文字小文字だけが違うディレクトリ。大文字小文字を区別しないファイルシステムの runner では衝突しうるので作らない。
- Git LFS の実体。`git archive` は LFS の pointer のまま比較するので、action の同梱物に LFS を使わない。
- composite 以外の action の `main` / `image` の参照先と、空の `steps`。
- `.YML` のような大文字の拡張子の workflow と、`Jobs:` と書いた template。
- 検証後に `main` が進んだときの組み合わせは検証器では見ない。`main-protection` の strict で、最新の `main` とのマージ結果の検証を必須にして防ぐ（初回の有効化の手順 1）。
- `latest` タグの直接の操作。`move-latest-tag.yml` の動作は変えていない。

## 既知の誤検知

次の入力は正しくても PR が止まる。

- actionlint に教えていない runner ラベル（`runs-on: [self-hosted, fandhe-server]` など）と未対応の新しい構文（`concurrency.queue` など）。使うときは先に検証器を更新する。
- スキーマが GitHub の実装より厳しい点（input の `default: true`・`default: 1`、composite の `if: true` など）。該当するときは文字列で書く。
- upstream の skill に入口の名前のファイルが入ったとき。skill 側で改名してから取り込む。

## 初回の有効化

組織のオーナーが、本 workflow を含む commit が `main` に入った後に行う。

1. 本リポジトリの `main-protection` の `required_status_checks`（必須 check が登録されていること）で `strict_required_status_checks_policy` を `true` にする。古い `main` に対する成功結果でマージすると、action を消す PR と参照を足す PR がそれぞれ通り、両方のマージ後に `@latest` の参照が壊れるため。この設定を外さない。
2. 組織の ruleset を作る。対象は本リポジトリの既定ブランチだけにする（他のリポジトリでは取得元の照合で失敗する）。bypass は空にする。
3. `workflows` ルールに、本リポジトリ・`.github/workflows/validate-manifests.yml`・マージ commit の SHA を指定する。
4. 検証用の PR で次を実機で確認する。
   - `validate manifests` が実行されて通り、ログの `validator:` が ruleset の SHA と一致する。
   - 壊れた manifest の PR がマージできない。
   - PR 側で `on:` を書き換えて同じ名前の check を緑にしても、ruleset の判定が通らない。
   - 別の base で開き、ruleset の実行が一度もない head を `main` へ付け替えても BLOCKED のままになる。マージできるなら有効化を中止する。
   - 検証が通った PR でも、`main` が進むと、追随して新しいマージ結果の検証が通るまでマージできない。

   どれかが成り立たないときは ruleset を `disabled` に戻し、原因を直してからやり直す。

ルールを作った時点で開いている PR では、新しい push か reopen まで本 workflow が動かない。`GITHUB_TOKEN` が起こしたイベントでも動かない。

固定の効力は `workflows` ルールから来るので、このルールを**外さない**。PR の版の workflow は `on:` の書き換えや専用ブランチへの PR で同じ名前の check を出せる。名前での必須化（`required_status_checks`）だけに置き換えると固定の意味がなくなる。`workflows` ルールがその check を数えないことは手順 4 の実機確認で確かめる。

自動マージのゲートが HEAD の全 check の必須登録を求めるときは、`validate manifests` を `main-protection` にも足す。これは `workflows` ルールの補助で、単独の根拠にしない。足すのは手順 4 の確認の後にする（先に足すと、ruleset が動くまで全 PR が止まる）。

## 検証器の更新

検証器を変える PR は、固定中の検証器で検証される。マージしただけでは有効にならない。

1. 検証器を変える PR をマージする。
2. 組織のオーナーが `validate-manifests.yml`・`scripts/`・`requirements-validate.txt` の差分（hash の増減を含む）を確認し、ruleset の `sha` をマージ commit へ更新する。旧版の検証器は検証を弱める変更を止められないので、この確認がゲートになる。
3. 次の PR で `validate manifests` が通ることを確認する。

## 検証器の不具合で正しい PR が止まるとき

修正 PR も固定中の検証器で止まるので、組織のオーナーが次を行う。無効にしている間は検証が働かないので、修正 PR 以外をマージしない。

1. ruleset の `enforcement` を一時的に `disabled` にする。
2. 修正 PR をマージする。
3. ruleset の `sha` をマージ commit へ更新し、`enforcement` を `active` に戻す。
