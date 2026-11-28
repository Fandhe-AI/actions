# manifest の検証

組織内の全リポジトリは本リポジトリを `@latest` で参照するので、壊れた manifest が `main` に入ると全 CI に波及する。よくある破損を PR の時点で止める。

## 仕組み

組織の ruleset の `workflows` ルールが `.github/workflows/validate-manifests.yml` を **commit SHA で固定して**必須にする。検証器は固定した commit から取得し、PR のマージ結果はデータとして読むだけで実行しない。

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

検証器のテストは `bash scripts/tests/test.sh scripts/check-manifests.py <通るべき checkout>` で実行する（`validate-manifests-test.yml` が `scripts/` の変更を含む PR で、`main-full-check.yml` が main への push で実行する。必須チェックではないので、固定先を切り替える前に「検証器の更新」の手順 3 で新しい SHA の版を実行する）。フィクスチャは一時ディレクトリに作る。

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
- 検証後に `main` が進んだときの組み合わせは検証器では見ない。`main-protection` の strict で、最新の `main` とのマージ結果の検証を必須にして防ぐ（初回の有効化の手順 1）。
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

## 初回の有効化

組織のオーナーが、本 workflow を含む commit が `main` に入った後に行う。

1. 本リポジトリの `main-protection` の `required_status_checks`（必須 check が登録されていること）で `strict_required_status_checks_policy` を `true` にする。古い `main` に対する成功結果でマージすると、action を消す PR と参照を足す PR がそれぞれ通り、両方のマージ後に `@latest` の参照が壊れるため。この設定を外さない。
2. 組織の ruleset を作る。対象は本リポジトリの既定ブランチだけにする（検査は本リポジトリの構成を前提にする）。bypass は空にする。
3. `workflows` ルールに、本リポジトリ・`.github/workflows/validate-manifests.yml`・マージ commit の SHA を指定する。検証器は固定先が `main` にあるかを自分では確かめないので、指定する前に `git merge-base --is-ancestor <sha> origin/main` で確認し、「検証器の更新」の手順 3 の動作確認も済ませる。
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
2. 組織のオーナーが、新しい SHA が `main` の祖先であることと、旧 SHA からの `validate-manifests.yml`・`scripts/`・`requirements-validate.txt` の差分（hash の増減を含む）を確認する。旧版の検証器は検証を弱める変更を止められないので、この確認がゲートになる。
3. 固定先を切り替える前に、新しい SHA の検証器が動くことを確かめる。CI と同じ OS と Python（Ubuntu 24.04 / Python 3.12）の使い捨ての環境で、新しい SHA を checkout して次を実行する。対象には、正常と分かっている `main` の checkout を使う（固定中の検証器を通ったもの。初回の有効化ではその時点の `main`、検証器の不具合で止めているときは修正 PR の直前の `main`）。0 で終わらなければ固定先を更新しない。

   ```bash
   bash <新しい SHA の checkout>/scripts/validate-repo.sh <main の checkout>
   ```

   `runs:` を消した `action.yml` を置いた checkout と、`action.yml` を FIFO に置き換えた checkout の両方で、待ち続けずに 0 以外で終わることも確かめる。`validate-manifests.yml` の取得の step はこの手順では動かないので、差分があるときは手順 2 で特に確認する。

   循環と上限の超過を拒否することは、回帰テスト（`scripts/tests/test.sh`）で確かめる。回帰テストの workflow（`validate-manifests-test.yml`）は必須チェックではないので、PR で通ったことを根拠にしない。
   - 手順 2 の差分の確認を終えてから、同じ使い捨ての環境で実行する。テストは checkout のコードを実行する（検証ツールの取得を含む）ので、環境に GitHub のトークンや ssh の鍵などの資格情報を置かない。ネットワークが要る。`TMPDIR` は git のリポジトリの外に置く。
   - 新しい SHA のテストを、新しい SHA の検証器に対して実行する。
   - 旧 SHA（ruleset の今の `sha`）に `scripts/tests/test.sh` があれば、旧 SHA のテストも新しい SHA の検証器に対して実行する。新しい SHA のテストは新しい SHA の版なので、ケースを消したり弱めたりしても自分では気付けない。旧版のテストはそれを見つけるためのもの。

   ```bash
   bash <新しい SHA の checkout>/scripts/tests/test.sh \
     <新しい SHA の checkout>/scripts/check-manifests.py <main の checkout>
   echo "exit=$?"
   bash <旧 SHA の checkout>/scripts/tests/test.sh \
     <新しい SHA の checkout>/scripts/check-manifests.py <main の checkout>
   echo "exit=$?"
   ```

   どちらも、最後の行が `pass=<件数> fail=0` で、終了コードが 0 であることを確かめる。加えて、旧 SHA の `pass` の件数が 1 以上で、新しい SHA の件数がそれ以上であることを確かめる。次のどれかに当たれば、固定先を更新しない。
   - `FAIL` の行が 1 件でもある
   - 0 以外で終わる
   - 新しい SHA の件数が減っている

   例外は、旧版のケースが手順 2 で確かめた意図した仕様の変更で失敗する場合だけ。そのときは、失敗したケースのすべてがその変更によるものだと確かめ、失敗したケースの名前と理由を検証器を変えた PR に書いてから進める。

   旧 SHA に `scripts/tests/test.sh` が無い場合（初回）は、旧版のテストを実行できず、件数の比較もできない。テストを実行する前に、手順 2 で新しい SHA の `scripts/tests/test.sh` を全部読み、循環・段数・種類数のケースが揃っていることを確かめる。
4. ruleset の今の `sha` を控え、マージ commit へ更新する。
5. 次の PR で `validate manifests` が通ることを確認する。検証器の不具合で通らなければ、`sha` を控えた値に戻す。

## 検証器の不具合で正しい PR が止まるとき

修正 PR も固定中の検証器で止まるので、組織のオーナーが次を行う。無効にしている間は検証が働かないので、修正 PR 以外をマージしない。

1. `main-protection` に `validate manifests` を足しているときは先に外す（`disabled` の間は check が出ず、修正 PR をマージできないため）。その後、ruleset の今の `sha` を控え、`enforcement` を一時的に `disabled` にする。
2. 修正 PR をマージする。
3. 「検証器の更新」の手順 2 と 3 を済ませ、止まっていた PR のマージ結果が新しい検証器で通ることも確かめる。
4. ruleset の `sha` をマージ commit へ更新し、`enforcement` を `active` に戻す。
5. 次の PR で `validate manifests` が通ることを確認し、手順 1 で外した check を足し直す。

手順 3 または 5 の確認に失敗したら、ruleset の `sha` を手順 1 で控えた値に戻して `enforcement` を `active` にし、手順 1 からやり直す。旧い検証器に戻るので、それまで正しい PR が止まることがある。外した check は、やり直した後の手順 5 で足し直す。外している間は、全 check の必須登録を求める自動マージのゲートは PR を止める。
