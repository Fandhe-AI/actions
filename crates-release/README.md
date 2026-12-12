# crates-release

crates.io への公開を共通化する reusable workflow。設計の正本は
[`docs/crates-release.md`](../docs/crates-release.md)。

ジョブは `package`（入力の検証・承認 SHA の照合・対象の解決）→ `build`（`build-runners` の matrix で検証ビルド）
→ `verify` →（`mode: dry-run-only` のときだけ）`precheck` → `publish`（`mode: publish` のときだけ。複数クレートは依存順に 1 件ずつ公開し、公開済みで
cksum が一致するものは飛ばし、429 は `rate-limit-*` で再試行する）の順に動く。
テストは `tests/test.sh` と `.github/workflows/crates-release-test.yml`。

`precheck` は `mode: dry-run-only` のときだけ動き、publish ジョブの認証より前の検査（`publish.sh precheck`。ダイジェストの再照合・crates.io の owner の照合・公開状況の確認）を実 cargo で流す。
トークン・ID トークン・environment は持たず、`contents: read` だけで動く（`mode: publish` では skipped で、同じ検査は publish ジョブの中で走る）。
そのため publish で止まる設定（`auth: oidc` で `crates-io-owners` が空・ダイジェストや公開済みの cksum の不一致・owner の不一致）は、dry-run でも先に止まる。
ただし dry-run だけは、`auth: oidc` で crates.io に無いクレート（初回公開の前）を、その crate の owner の照合を飛ばした notice にして続行する（`mode: publish` は従来どおり失敗する）。全件が公開済みは dry-run でも失敗する（verify ジョブも同じ条件で失敗する）。

## 前提条件

- 呼び出し側は `workflow_dispatch` だけで起動する。
- `workspace-dir`（Cargo の workspace のルート）に `Cargo.lock` をコミットしておく。無いと各ジョブの設定の検査で固定文で失敗し、公開へ進まない（`Cargo.lock` をコミットしないリポジトリは非対応。`cargo generate-lockfile` で作ってコミットしてから移る。設計文書 §6.7）。
- 呼び出し側は他の `Fandhe-AI/actions` と同じく `@latest` で参照する（2026-12-11 に SHA 固定の例外を撤回。設計文書 §7.2）。
- `concurrency` は reusable workflow のトップレベルでは機能しないため、呼び出し側で設定する。
- `mode: publish` では承認したコミットの 40 桁 SHA を `expected_sha` に渡し、`github.sha` と一致すること。
- `mode: publish` は呼び出し側の default branch（`refs/heads/<default branch>`）から起動したときだけ進む。他のブランチ・タグからは認証より前に固定文で失敗する（追加の権限は要らない。`mode: dry-run-only` は ref を見ない）。
- `auth: token` のときは `CARGO_REGISTRY_TOKEN` secret を渡す。`auth: oidc` はトークン不要。
  secret は `secrets:` で名指しして渡し、`secrets: inherit` は使わない。
- publish ジョブは permissions を宣言せず、呼び出し側の job の permissions をそのまま使う（package・build・verify・precheck は
  `contents: read` だけを宣言する）。呼び出し側の job には `auth` に合わせて次だけを付ける。
  - `auth: oidc`: `contents: read` と `id-token: write`
  - `auth: token`: `contents: read` だけ（`id-token: write` は要らない）
- 呼び出し側の job に足した権限は publish ジョブの全ステップから使える状態になる。呼び出し側は自分の契約テストで
  この permissions を固定する（例: fandhe-frontend の `crates/xtask/tests/workflow_release_caller_contract.rs`）。
- `auth: oidc` で `id-token: write` を渡し忘れると、publish ジョブの先頭（認証より前）で固定文で失敗する。
- publish ジョブは `environment`（既定 `crates-io-release`）で動く。呼び出し側のリポジトリに同名の
  environment を作り、required reviewers と deployment branch policy（default branch のみ）を設定する。
  共通側は environment の保護ルールを確かめない。呼び出し側の guard ジョブでの確認を推奨する（セットアップ 3 の後の節）。
- `auth: oidc` の `mode: publish` では `crates-io-owners` が必須。Trusted Publishing は owner を確かめないため、publish の前（認証より前）に crates.io の owners API で対象の全 owner がこの集合に含まれることを照合する（含まれない・取得できない場合は失敗）。
- 初回公開（crates.io にまだ無いクレート）は共通ワークフローを通さず、所有者が手元から短期の API トークンで行い、その後に Trusted Publishing を登録する（手順は `docs/crates-release.md` §12.6）。共通ワークフローの `auth: oidc` は crates.io に無いクレートを公開前に止める。
- 公開は取り消せない。認証の前にダイジェストを再照合し、公開の直前に作り直して照合し、公開後に index の
  `cksum` を照合する。index の照合は当該版の行がちょうど 1 件のときだけ行い、2 件以上なら失敗する。
  失敗したら「Re-run failed jobs」で再開する（公開済みで一致するものは飛ばす）。

## セットアップ

### 1. environment を作る

呼び出し側のリポジトリに `crates-io-release`（`environment` 入力と同じ名前）を作り、required reviewers と
deployment branch policy を設定する。branch policy は「Selected branches and tags」にし、default branch の名前と
完全一致する branch のルールを 1 件だけ置く（「Protected branches only」は保護されたブランチ全部を許すので使わない）。

### 2. 認証を用意する（どちらか一方）

- `auth: token`（移行用。org secret の `CARGO_REGISTRY_TOKEN` は削除済み。通常は `auth: oidc`）: 呼び出し側の Settings > Secrets and variables > Actions に
  `CARGO_REGISTRY_TOKEN` を登録し、`secrets:` で名指しして渡す。
- `auth: oidc`（Trusted Publishing）: crates.io のクレートの設定に次の値を登録する。

| 項目 | 登録する値 |
|---|---|
| Repository owner | `Fandhe-AI` |
| Repository name | 呼び出し側のリポジトリ名（本リポジトリ `actions` ではない） |
| Workflow filename | `release.yml`（本ワークフローの `crates-release.yml` ではない） |
| Environment | `crates-io-release`（`environment` 入力の値と一致させる） |

- crates.io が照合するのは `repository`・`workflow_ref` のファイル名・environment で、`job_workflow_ref` は見ない
  （設計文書 §7.3）。呼び出し側の `release.yml` を書き換えられる者が公開できるので、防御は呼び出し側の
  書き込み権限と environment の保護ルールになる。
- 登録できるのは既存のクレートだけ。reusable workflow 経由での照合は実機未確認（設計文書 §10）。
- crates.io の画面での手順・リポジトリごとの登録対象・登録できたことの確かめ方は `docs/crates-release.md` §12。

### 3. ワークフローを置く

雛形 [`templates/release.yml`](templates/release.yml) を呼び出し側の `.github/workflows/release.yml` に
コピーし、プレースホルダ（`<…>` のクレート名・SHA・`crates-io-owners` の owner と、`uses:` の行のコメントの日付
`YYYY-MM-DD`）をすべて置き換える。`crates-io-owners` は `auth: oidc` の `mode: publish` で必須で、対象クレートの
crates.io の owner を全員書く。ファイル名を変えると Trusted Publishing の照合に失敗する。任意の設定
（`cargo-config-sha256` の pin など）は雛形のコメントを参照。

#### （推奨）environment の保護を呼び出し側で確かめる

共通側は environment の保護ルール（required reviewers・deployment branch policy）を確かめない。設定を外される
ミスを検出するため、呼び出し側に guard ジョブを置き、`uses:` のジョブを `needs: guard` にする。
`actions: read` は guard にだけ付け、`uses:` のジョブの権限は増やさない。fandhe-browser の `release.yml` の
guard ジョブと `scripts/release.sh` を元に、許可するブランチを default branch に限る確認を足した例（設計文書 §7.4）。

```yaml
  guard:
    if: inputs.mode == 'publish'
    runs-on: ubuntu-latest
    permissions:
      contents: read
      actions: read
    steps:
      - name: Check environment protection
        shell: bash
        env:
          GH_TOKEN: ${{ github.token }}
          REPO: ${{ github.repository }}
          ENV_NAME: crates-io-release
        run: |
          set -euo pipefail
          fail() { echo "::error::environment protection is not configured"; exit 1; }
          default_branch=$(gh api "repos/${REPO}" --jq '.default_branch | strings') || fail
          [[ "${default_branch}" =~ ^[A-Za-z0-9._/-]{1,255}$ ]] || fail
          gh api "repos/${REPO}/environments/${ENV_NAME}" > env.json || fail
          jq -e '
            ([.protection_rules[]? | select(.type == "required_reviewers") | .reviewers[]?] | length) >= 1
            and .deployment_branch_policy.protected_branches == false
            and .deployment_branch_policy.custom_branch_policies == true
          ' env.json > /dev/null || fail
          gh api --paginate "repos/${REPO}/environments/${ENV_NAME}/deployment-branch-policies" \
            --jq '.branch_policies[]' > policies.json || fail
          jq -e -n --arg branch "${default_branch}" --slurpfile p policies.json '
            ($p | length) == 1 and $p[0].type == "branch" and $p[0].name == $branch
          ' > /dev/null || fail
```

- 確かめること: required reviewers が 1 人以上いる。branch policy が「Selected branches and tags」
  （`custom_branch_policies == true` かつ `protected_branches == false`）で、そのルールがちょうど 1 件・
  `type` が `branch`・`name` が default branch と完全一致する。`*` などのパターンへ広げた設定・tag のルール・
  2 件以上のルール・「Protected branches only」（保護されたブランチ全部を許す）は失敗にする。
- 読めない（200 以外）・形が崩れている（`branch_policies` が無い・`type` が無いなど）・default branch が
  取れないときも失敗する（fail-closed）。`mode: dry-run-only` では動かさない。
- `uses:` のジョブには `needs: guard` を付ける。guard が skipped のとき（dry-run-only）も進めるよう
  `if: ${{ !failure() && !cancelled() }}` を併せて付ける。

#### （任意）複数の workspace を公開する

1 回の呼び出しで扱う workspace は 1 つ。workspace が複数ある場合（例: 本体と別 workspace のホスト）は、
雛形 [`templates/release.multi-workspace.yml`](templates/release.multi-workspace.yml) を
`.github/workflows/release.yml` として置き、workspace ごとに `uses:` のジョブを並べる。プレースホルダ
（`<…>` の各 workspace のクレート名・2 つ目の workspace のディレクトリ・SHA・`crates-io-owners` の owner と、
コメントの日付 `YYYY-MM-DD`）はすべて置き換える。ファイルは 1 本のままなので、
Trusted Publishing の登録（リポジトリ・`release.yml`・environment）の単位は変わらない。1 回にまとめない理由は
設計文書 §9.1。

共通側が呼び出しごとに行う（呼び出し側は持たなくてよい。固定する SHA が各機能を含む版であること）:

- default branch 以外からの `mode: publish` の拒否（#491 以降）。呼び出し側の `github.ref` の条件は不要
- `expected_sha` と実行コミットの照合、ダイジェストの再照合
- crates.io の owner の照合（#492 以降。`crates-io-owners` は各呼び出しに渡す）
- 公開済みで cksum が一致するものを飛ばす再開、429 の再試行、OIDC のトークンの取り直し（#493 以降）
- 各 workspace の設定の検査

呼び出し側が持つ:

- environment の保護を確かめる guard ジョブ（共通側は確かめない。設計 §7.4）
- 呼び出しの間の順序。`needs` と `if` で書き、`!cancelled()` に加えて上流の結果を値で明示して cancelled・timeout を通さない
- crate の選択から、どの呼び出しを動かすかの振り分け
- トップレベルの `concurrency`（全呼び出しを 1 つの group で直列、`cancel-in-progress: false`）
- 各 `uses:` ジョブの permissions（`auth` ごとの最小。全ジョブに同じものを書く）
- workspace ごとの設定の pin（`<dir>=<sha256>` の列で祖先の複数ディレクトリも固定できる）と `publish-timeout-minutes`（件数で決める）
- 公開後の smoke（後ろのジョブとして置く）
- workspace 間に registry 経由の依存がある場合の公開順（必須。後ろの workspace の dry-run は、前の workspace の
  当該版が公開されるまで通らない）

承認と再開: environment の承認は呼び出しごとの publish ジョブで求められる見込み（未確認。設計 §10）。前の呼び出しが
失敗したら「Re-run failed jobs」で再開する。後ろの呼び出しも依存として再実行される見込み（未確認）で、公開済みは飛ばされる。
既存の呼び出し側は `@latest` で参照するので、#491〜#493 は本リポジトリへのマージ後の次の run から効く。`auth: oidc` の
呼び出し側には、先に `crates-io-owners` の追加が要る。

### 4. 実行する

1. まず `mode: dry-run-only` で実行する（`precheck` ジョブが publish の認証より前の検査も流す）。
2. 承認したコミットの 40 桁 SHA（`gh api repos/<owner>/<repo>/commits/main --jq .sha` など）を `expected_sha` に入れ、
   同じコミットを指す default branch（`main`）から `mode: publish` で実行する。
3. 承認（environment の required reviewers）は、通常は 1 run で 1 回。`auth: oidc` のトークンは期限の前にスクリプトが
   自動で取り直すので、件数が多くても 30 分の期限では止まらない。止まったとき（取り直せない・予算が足りないなど）は
   「Re-run failed jobs」で publish ジョブだけを再実行して再開する（公開済みで cksum が一致するものは飛ばす）。
   再実行のたびに environment の承認が求められる見込み（required reviewers がある場合。文書に明記が無く未確認）。

## Inputs

| 名前 | 必須 | デフォルト | 説明 |
|---|---|---|---|
| `crates` | いいえ | `''` | 公開するパッケージ名（空白・改行区切り）。`workspace` と同時には指定しない |
| `workspace` | いいえ | `false` | true なら workspace の公開可能なメンバー全部を対象にする |
| `version` | はい | - | 公開する版（対象の全パッケージの `Cargo.toml` の version と一致すること） |
| `mode` | はい | - | `dry-run-only` または `publish`（`publish` は呼び出し側の default branch からだけ） |
| `expected_sha` | いいえ | `''` | 承認したコミットの 40 桁の SHA（小文字）。`mode: publish` では必須 |
| `auth` | はい | - | `oidc` または `token` |
| `crates-io-owners` | 条件付き | `''` | 期待する crates.io の owner（空白・改行区切り、1〜10 件。user は GitHub login、team は `github:<org>:<team>`）。`mode: publish` かつ `auth: oidc` では必須。`auth: token` は任意（空なら照合を飛ばす） |
| `environment` | いいえ | `crates-io-release` | publish ジョブの environment 名 |
| `workspace-dir` | いいえ | `.` | Cargo の workspace のルート（checkout のルートからの相対パス）。`Cargo.lock` を置く |
| `cargo-config-sha256` | いいえ | `''` | `.cargo/config.toml` の扱い（空は照合なし・`absent` は存在不可・64 桁の 16 進は sha256 の一致。祖先の複数ディレクトリにあるときは `<dir>=<64 桁の 16 進>` を改行か空白で 1〜16 件並べる） |
| `rust-toolchain-sha256` | いいえ | `''` | `rust-toolchain.toml` の扱い（値の意味・複数ディレクトリの書き方は `cargo-config-sha256` と同じ） |
| `build-setup-script` | いいえ | `''` | 検証ビルドの前提を整える呼び出し側のスクリプト |
| `build-check-script` | いいえ | `''` | 検証ビルドの後に実行する呼び出し側のスクリプト |
| `build-runners` | いいえ | `["ubuntu-latest"]` | build ジョブの runner の JSON 配列（1〜4 件） |
| `build-timeout-minutes` | いいえ | `30` | build ジョブの上限（分。10〜360） |
| `verify-timeout-minutes` | いいえ | `30` | verify ジョブの上限（分。10〜360） |
| `publish-timeout-minutes` | いいえ | `55` | publish ジョブの上限（分。55〜360） |
| `rate-limit-retries` | いいえ | `12` | 429 のときの 1 クレートあたりの再試行回数の上限（0〜20） |
| `rate-limit-wait-seconds` | いいえ | `300` | 429 の後の待ち時間（秒。30〜900） |

### Secrets

`CARGO_REGISTRY_TOKEN`（`auth: token` のときだけ）。

### Outputs

現状は無い（設計文書 §3.3 の `crates-json` は未実装）。複数の workspace の順序づけは出力ではなく `needs.<job>.result` で行う。

## 参照バージョン

他のアクションと同じく `@latest`（`latest` は main への push ごとに付け替わる）。2026-12-06 に決めた
40 桁のコミット SHA で固定する例外は、2026-12-11 に撤回した（ユーザー判断。理由は「Fandhe-AI org のものは安全とする」。
設計文書 §7.2）。

```yaml
uses: Fandhe-AI/actions/.github/workflows/crates-release.yml@latest
```

tools（スクリプト）は `job.workflow_sha` から取得するので、`@latest` で呼んでも、解決されたコミットの
workflow とスクリプトが組で動く。Trusted Publishing は `job_workflow_ref` を見ないため、本リポジトリの main の
変更は、各リポジトリの公開権限の下で次の公開からそのまま動く（org の中のものは安全とする判断で受け入れた）。
呼び出し側の防御は `expected_sha`・environment の保護ルール・リポジトリへの書き込み権限である。

## 注意事項

- package ジョブは `ubuntu-latest` 固定（`runner-label` 入力はない。`docs/runner-policy.md` の例外を参照）。private リポジトリの self-hosted は対象外。
- `auth: token` の Secret は呼び出し側のリポジトリの Settings > Secrets and variables > Actions に `CARGO_REGISTRY_TOKEN` として登録し、`secrets:` で渡す。
- `workspace-dir` が祖先の workspace のメンバーなど、Cargo の workspace のルートでないと対象の解決で失敗する（Cargo は `Cargo.lock` を workspace のルートから読むため。設計文書 §6.7）。
- 入力はすべて `env:` 経由でスクリプトへ渡し、検証してから使う。
- `rust-toolchain`・`rust-toolchain.toml`・`.cargo` は、`workspace-dir` とその祖先（checkout のルートまで）にだけ置ける（pin は `cargo-config-sha256`・`rust-toolchain-sha256`）。workspace のメンバーのディレクトリとその配下、メンバーと `workspace-dir` の間にあれば失敗する。メンバーでも祖先でもないディレクトリ（スキルのサンプル、`exclude` した別 workspace など）は検査しない（cargo と rustup は実行ディレクトリとその祖先からしか設定を探さないため。`docs/crates-release.md` §4.2）。祖先の複数ディレクトリに設定ファイルがあるときは、`cargo-config-sha256`・`rust-toolchain-sha256` に `<dir>=<sha256>`（`<dir>` は checkout のルートからの相対パスで、ルートは `.`）を並べて固定できる。pin に無い場所にあれば失敗する。
- スクリプトは `job.workflow_repository` / `job.workflow_sha` から取得する。
- 2 件以上のパッケージを公開する場合は cargo 1.91 以上が必要。
- 複数件を公開するときの `publish-timeout-minutes` は、`1320 + 件数 × (310 + 1360 + 取り直し 90) + 240` 秒（最悪値。通常はずっと短い。分に直して切り上げる。上限 360）を目安に、件数に合わせて引き上げる。予算が足りなければ公開を始めずに止まり、Re-run failed jobs で続きから再開する（公開済みは飛ばされる）。
- `auth: oidc` のトークンは 30 分有効。`cargo publish` の直前に残りが足りなければ、スクリプトが ID トークンを要求して crates.io のトークンを取り直す（`id-token: write` の範囲内。追加の権限・secret は不要）。取り直せないとき（ID トークンを要求できない・要求や交換の失敗・取り直しの上限）だけ、公開を始めずに止まり、Re-run failed jobs で再開する。`auth: token` では取り直さない。設計は `docs/crates-release.md` §6.6。
- owner の照合は「対象クレートの全 owner が `crates-io-owners` に含まれる」ことを見る（部分集合。期待の一部が owner に居なくてもよいが、期待外の owner が 1 人でもいれば失敗）。crates.io の owner を変えたら `crates-io-owners` も同時に更新する。`auth: oidc` で crates.io に無いクレートは失敗する（初回公開は手元から。`docs/crates-release.md` §12.6）。通ったときは `owners verified: N crate(s)` を 1 行出す（N は照合したクレート数。飛ばしたクレートは数えない。owner の値は出さない）。設計は `docs/crates-release.md` §7.7。
- `auth: oidc` の呼び出し側は `crates-io-owners` を書く必要がある。`@latest` なので、この入力を足したマージの後は、書いていない呼び出し側の `mode: publish` が先頭で失敗する。
- 新規クレートの初回公開のレート制限（429）は、手元の初回公開（§12.6）で当たる。共通ワークフローの 429 の再試行は、既存クレートの新しい版の公開に効く。
- 雛形のファイル名（`release.yml`）を変えたり `release-all.yml` のように別ファイルへ分けたりしない（Trusted Publishing の登録が 1 本に対応する）。複数 workspace の雛形（`release.multi-workspace.yml`）も呼び出し側では `release.yml` として置く。

## publish ジョブの権限の受容済み残留リスク（2026-12-06 オーナー判断）

publish ジョブが `id-token: write` を静的に宣言していると、`auth: token` の呼び出し側が
`id-token: write` を渡さない限り、publish が `if` で skipped になる dry-run を含めて run の開始時に
`startup_failure` になる（[fandhe-db の run 47641183997](https://github.com/Fandhe-AI/fandhe-db/actions/runs/47641183997)、
Fandhe-AI/fandhe-db#4107）。`permissions` は式を受け付けず、`auth` ごとに宣言を切り替えられない。
このため、共通側で publish の権限の上限を宣言する代わりに、呼び出し側の job の権限をそのまま使う
設計を採る。この節は受容判断の記載で、現行の `.github/workflows/crates-release.yml` は本節のとおり実装済み。

受容する設計は次のとおり:

- `.github/workflows/crates-release.yml` のトップレベルに `permissions` を置かず、publish ジョブも
  `permissions` を宣言しない。publish は呼び出し側の `uses:` の job の権限をそのまま使う
- package・build・verify・precheck は各ジョブで `contents: read` だけを宣言する（ビルドコードと呼び出し側の
  スクリプトを動かすのはこの 2 つ〔build・verify〕だけで、そこには呼び出し側の権限が入らない）
- 呼び出し側の job の権限は `auth` で分ける。`auth: oidc` は `contents: read` と `id-token: write`、
  `auth: token` は `contents: read` だけ。呼び出し側は自分の契約テストでこの permissions を固定する
  （例: fandhe-frontend の `crates/xtask/tests/workflow_release_caller_contract.rs`）
- `auth: oidc` で ID トークンを要求できないときは、publish の先頭（認証・公開より前）で固定文で失敗する
  （fail-closed）

**共通側は publish ジョブの権限の上限を持たない。** 呼び出し側が job に余計な権限
（`contents: write`・`auth: token` での `id-token: write` 等）を付けると、publish ジョブの全ステップ
（`actions/checkout`・rustup・cargo・本リポジトリのスクリプト）がその権限の下で動く。公開の挙動は
変わらない（publish で `GITHUB_TOKEN` を使うのは `persist-credentials: false` の `actions/checkout`
だけで、`cargo` はすべて `--no-verify`、認証のステップは `auth: oidc` のときだけ動く）が、
渡された `id-token: write` ではどのステップからでも ID トークンを要求できる。

この残留を承知のうえで採る。根拠は次の 2 点。

- 呼び出し側の job の権限を書けるのは、呼び出し側のリポジトリの `release.yml` へ push できる主体に
  限られる（fork の PR からは書けない）。その主体は `release.yml` の `uses:` を別の workflow や
  任意のステップに置き換えられるので、共通側に上限を置いてもその主体は制限できない
  （`docs/crates-release.md` §7.3）。environment の保護ルール（required reviewers・deployment branch
  policy）は、この設計でも従来どおり publish ジョブに効く
- 上限の代わりに、呼び出し側の契約テストで job の permissions を固定する

受容の範囲外（従来どおり P0/P1）: package・build・verify・precheck の `contents: read` の明示をやめる・広げる
変更、publish 以外のジョブを宣言なしにする変更、`auth: oidc` で ID トークンが無いときに認証へ進む
fail-open 化、呼び出し側の雛形（`templates/release.yml`）で `auth` ごとの最小の権限を超える権限を
既定にする変更。
