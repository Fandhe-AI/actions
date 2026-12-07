# manifest の検証

組織内の全リポジトリは本リポジトリを `@latest` で参照するので、壊れた manifest が `main` に入ると全 CI に波及する。よくある破損を PR の時点で止める。

## 仕組み

`.github/workflows/validate-manifests.yml` は通常の `pull_request` の CI として動き、本リポジトリの ruleset `main-protection` が job 名 `validate manifests` を必須チェック（strict）にする（「必須化の設定」）。検証器は PR の base の commit（`github.event.pull_request.base.sha`）から取得し、PR のマージ結果はデータとして読むだけで実行しない。PR が `scripts/` の検証器を変えても、その PR 自身の検査には効かない。`main` への push では `main-full-check.yml` が同じ workflow を呼び、`main` の HEAD を検証器と対象の両方に使う。

| 検査 | 手段 |
| --- | --- |
| action manifest と workflow の形式 | `check-jsonschema` の組み込みスキーマ（版と hash を固定） |
| workflow の式・権限など | actionlint（版と SHA-256 を固定。対象の設定は読まず、shellcheck / pyflakes は使わない） |
| `Fandhe-AI/actions/<path>@latest` の形式と参照先 | `scripts/check-manifests.py`（前後の空白と、パスの英数字・`.`・`_`・`-`・`/` 以外の文字を拒否し、workflow は `workflow_call` の宣言まで確認） |
| workflow の job が `./` で参照する workflow | 同上。パスの文字・存在・`workflow_call` の宣言を確認する |
| 再利用 workflow の呼び出しの循環と上限 | 同上。上の 2 つの検査を通った workflow の参照（テンプレートからの `@latest` を含む）を、参照先のリポジトリ相対パスでつないだグラフにする。循環（自己参照を含む）、10 段を超える入れ子、50 種を超える呼び出しを失敗にする（数え方は下記） |
| symlink を辿らせないこと | 同上。運用ディレクトリの中に閉じる相対リンク（`..` は先頭だけ）だけを許し、それ以外は読む前に失敗にする |
| commit の中身を検査すること | workflow の取得の step が `.git/info/attributes` で `.gitattributes` の変換（改行、`ident`、`filter`、`working-tree-encoding`）を無効にする |
| 通常ファイルだけを読むこと | `scripts/check-manifests.py`。manifest は開いた後に種類を確かめ、FIFO やデバイスなら読まずに失敗にする。外部ツールには読み取った内容の写しだけを渡し、対象を開かせない |
| 大きさ | 同上。1 件 512 KiB、合計 4 MiB、500 件、alias を展開した大きさ（ノード数と文字数の和）1 Mi を超えると失敗にする |

### 呼び出しの数え方

GitHub の上限に合わせる（[Reusing workflow configurations](https://docs.github.com/en/actions/reference/workflows-and-actions/reusing-workflow-configurations) の「Limitations of reusable workflows」と、[Reuse workflows](https://docs.github.com/en/actions/how-tos/reuse-automations/reuse-workflows) の「Nesting reusable workflows」）。

- 循環: 「Loops in the workflow tree are not permitted.」。`./` と `Fandhe-AI/actions/.github/workflows/<file>@latest` は、同じファイルを指せば同じ workflow として扱う（`@latest` は検証するマージ結果の内容で評価する）。同じ workflow を複数の job や workflow から呼ぶ形は循環にしない。
- 段数: 最上位の呼び出し元を 1 段目として、10 段まで（「the top-level caller workflow and up to nine levels of reusable workflows」）。
- 種類数: 最上位の呼び出し元から辿れる再利用 workflow を、最上位を除いて 1 種ずつ数え、50 種まで（「This limit includes any trees of nested reusable workflows」）。
- `workflow_call` を宣言する workflow は利用側から呼ばれうるので、利用側の呼び出し元を 1 段、自分を 1 種として足す。

循環があるときは、そのエラーで失敗するので段数と種類数は見ない。

検証器のテストは `bash scripts/tests/test.sh scripts/check-manifests.py <通るべき checkout>` で実行する（`ci.yml` が `scripts/` の変更を含む PR で `validate-manifests-test.yml` を呼び、`main-full-check.yml` が main への push で実行する。`ci-complete` を通じてマージの条件になったが、PR の版のテストで動くので、検証器を変える PR では「検証器の更新」の手順で確かめる）。フィクスチャは一時ディレクトリに作る。

手元では `scripts/validate-repo.sh <検証する checkout>` で同じ検証を実行できる（`python3.12` が要る）。対象は作業ツリーの内容で、`.gitattributes` の変換は無効にしない。一時ディレクトリ（`TMPDIR`）が git のリポジトリの中にあると失敗する。

## 検証しないこと

- action の入口の制限（`Dockerfile`、大文字違い、深い階層）、配布物（`git archive`）と blob の照合、action manifest の anchor / alias / マージキー / 明示タグ / キーの重複（alias の展開の大きさだけは制限する）、composite の step id の形式と重複。後続の PR で足す。
- composite action の式の中身（構文、使える context）、step のキーの組み合わせ、`with` の値の型。runner の読み込み処理の再現はしない。
- `@latest` 以外の自己参照（`@latest` の後ろに文字が続く表記を含む）、step の `./` の参照先の存在、`./` の参照先の `inputs`・`secrets`・`outputs` の照合（actionlint には写しだけを渡すので参照先を読まない）、composite action の `with` と宣言の照合、action のディレクトリの外を指すパス。
- `templates/` の workflow の actionlint（利用側の runner ラベルやローカル参照を含むため。スキーマと `@latest` の参照先は検査する）。
- merge queue。`merge_group` では動かないので、有効にするときは本 workflow の trigger を見直す。
- 公開インターフェースの互換性（action の削除や改名、input の削除や必須化など）。AI レビューが `AGENTS.md` の後方互換性の基準で審査する。
- リポジトリ直下の `.agents` / `.claude` / `.codex` の中身。
- `<action>/templates/` 直下以外の YAML と、`jobs` を持たない YAML（workflow として扱わない）。`docs/*/templates/` も対象外。`templates/` 直下で YAML として読めないもの、`jobs` を持つのに workflow でないものは失敗にする。
- 検証側（ruamel）と runner の YAML パーサの解釈の差。存在しない日付の形の値（`2026-02-30`）は解析できず失敗するので、引用符で囲む。
- `a/` と `A/` のように大文字小文字だけが違うディレクトリで、manifest のパスが重ならないもの。大文字小文字を区別しないファイルシステムの runner では衝突しうるので作らない（manifest のパスが重なるものは失敗にする）。
- composite 以外の action の `main` / `image` の参照先と、空の `steps`。
- `.YML` のような大文字の拡張子の workflow と、`Jobs:` と書いた template。
- 検証後に `main` が進んだときの組み合わせは検証器では見ない。`main-protection` の strict で、最新の `main` とのマージ結果の検証を必須にして防ぐ（「必須化の設定」）。
- 利用側の中の入れ子（利用側の再利用 workflow から本リポジトリの workflow を呼ぶ形）、第三者の再利用 workflow、テンプレートの job の `./`（利用側の workflow を指す）による段数と種類数。数えるのは本リポジトリの workflow とテンプレートから辿れる範囲だけで、利用側の呼び出し元は 1 段として数える。
- 本リポジトリの workflow を `@latest` 以外（SHA やほかのタグ）で呼ぶ参照の循環。`@latest` 以外の自己参照は形式も検査しない（上記）。
- `latest` タグの直接の操作。`move-latest-tag.yml` の動作は変えていない。

## 既知の誤検知

次の入力は正しくても PR が止まる。

- actionlint に教えていない runner ラベル（`runs-on: [self-hosted, fandhe-server]` など）と未対応の新しい構文（`concurrency.queue` など）。使うときは先に検証器を更新する。
- スキーマが GitHub の実装より厳しい点（input の `default: true`・`default: 1`、composite の `if: true` など）。該当するときは文字列で書く。
- `@latest` の自己参照のパスの末尾の `/`、`//`、`\`、`.`。runner は受け付けるものがあるが、一覧の表記どおりに書く。
- 参照される action のディレクトリ名や workflow のファイル名に、英数字・`.`・`_`・`-` 以外の文字（空白、`+`、日本語など）があるもの。名前を変える。
- alias を多用し、展開した大きさが上限を超えるもの。
- 利用側から呼ばれない workflow でも、`workflow_call` を宣言していれば利用側の呼び出し元を 1 段・自分を 1 種として数えるので、上限の 1 つ手前で止まることがある。

## 必須化の設定

本リポジトリの ruleset `main-protection` の `required_status_checks` で次を設定する（設定済み。変えるのは組織のオーナー）。

- `validate manifests`（GitHub Actions）を必須にする。job 名を変える PR は、先に必須の名前を変えないと全 PR が止まるので、job 名は変えない。
- `validate manifests` 以外の必須チェック（2 件。合わせて 3 件）は `docs/required-checks-migration.md` と CLAUDE.md「必須チェック」節を参照する。
- `strict_required_status_checks_policy` を `true` にする。古い `main` に対する成功結果でマージすると、action を消す PR と参照を足す PR がそれぞれ通り、両方のマージ後に `@latest` の参照が壊れるため。この設定を外さない。

`on.pull_request` に `branches` / `paths` の絞りを付けない。絞ると対象外の PR で必須の check が出ず、マージできなくなる。`GITHUB_TOKEN` が作った PR や push では workflow が動かないので、その PR はマージできない。

### 受け入れたリスク

以前は組織の ruleset（`workflows` ルール）が本 workflow を commit SHA で固定して必須にしていた。今は名前での必須化だけなので、PR で `validate-manifests.yml` を書き換えれば（`on:` や検証器の取得先の変更など）同じ名前の check を緑にできる。PR の版の検証器（`scripts/`）は使わないので検証器の書き換えは防げるが、workflow 自体の書き換えは防げない。

組織のオーナーはこのリスク（外部の fork の PR の経路を含む）を受け入れ、組織の ruleset を廃止した（2026-12-02）。受容の内容・範囲・fork の PR の扱いは [`README.md`「受容済み残留リスク」](../README.md#受容済み残留リスク) と `AGENTS.md`「リポジトリ固有の観点」の「必須チェックを通常の pull_request の run で効かせる設計」の項を正とし、ここでは繰り返さない。`validate-manifests.yml` と検証器を変える PR は、承認・マージする人がその差分を確認する。

## 検証器の更新

検証器（`scripts/`・`scripts/requirements-validate.txt`）を変える PR は、base の検証器（変更前の版）で検証される。新しい検証器はマージ後に作られる PR のイベントから効く。マージ前に起きたイベントの run を再実行しても、同じ base の版が使われる。strict により、開いている PR は `main` に追随した時点の新しいイベントで新しい検証器の検査を受ける。

旧版の検証器は検証を弱める変更を止められないので、レビューで次を確かめる。

1. PR の差分で、`validate-manifests.yml`・`scripts/`・`scripts/requirements-validate.txt` の変更（hash の増減を含む）を確認する。
2. PR で `validate-manifests-test` が通ることを確認する。`ci-complete` を通じてマージの条件になったが、PR の版のテストなので、通ったことだけを根拠にしない。ケースを消したり弱めたりしても新しい版のテストでは気付けないので、旧版（base）の `scripts/tests/test.sh` を新しい検証器に対しても実行する。CI と同じ OS と Python（Ubuntu 24.04 / Python 3.12）の使い捨ての環境で行い、環境に GitHub のトークンや ssh の鍵などの資格情報を置かない（テストは checkout のコードを実行する。ネットワークが要る。`TMPDIR` は git のリポジトリの外に置く）。

   ```bash
   bash <PR の checkout>/scripts/tests/test.sh \
     <PR の checkout>/scripts/check-manifests.py <main の checkout>
   echo "exit=$?"
   bash <base の checkout>/scripts/tests/test.sh \
     <PR の checkout>/scripts/check-manifests.py <main の checkout>
   echo "exit=$?"
   ```

   どちらも、最後の行が `pass=<件数> fail=0` で、終了コードが 0 であることを確かめる。加えて、PR の版の `pass` の件数が base の版以上であることを確かめる。旧版のケースが意図した仕様の変更で失敗する場合は、失敗したケースのすべてがその変更によるものだと確かめ、ケースの名前と理由を PR に書く。

   `runs:` を消した `action.yml` を置いた checkout と、`action.yml` を FIFO に置き換えた checkout の両方で、`bash <PR の checkout>/scripts/validate-repo.sh <checkout>` が待ち続けずに 0 以外で終わることも確かめる。
3. マージ後、`main-full-check` の `validate-manifests`（`main` の HEAD を検証器と対象の両方に使う）が通ることを確認する。通らなければ「検証器の不具合で正しい PR が止まるとき」に進む。

## 検証器の不具合で正しい PR が止まるとき

修正 PR も base の（不具合のある）検証器で検証されるので止まる。組織のオーナーが次を行う。必須から外している間は検証が働かないので、修正 PR 以外をマージしない。

1. `main-protection` の今の設定を控え（`gh api repos/<owner>/<repo>/rulesets/<id>` の JSON を保存する）、`required_status_checks` から `validate manifests` を一時的に外す。
2. 修正 PR をマージする。
3. `main-full-check` の `validate-manifests` が `main` で通ること、止まっていた PR のマージ結果が新しい検証器で通ることを確かめる（「検証器の更新」の手順 2 の確認も済ませる）。
4. 手順 1 で控えた設定どおりに `validate manifests` を必須に戻す。
5. 次の PR で `validate manifests` が通ることを確認する。

手順 3 の確認に失敗したら、`validate manifests` を外したまま次の修正 PR を作り、手順 2 からやり直す。外している間は、全 check の必須登録を求める自動マージのゲートは PR を止める。
