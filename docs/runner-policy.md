# 組織 runner 方針

Fandhe-AI Organization における GitHub Actions の runner 選択方針。
ユーザー決定（2026-08-07）に基づく。各リポジトリの CI 設定・rule・CI 変更 issue は
本ドキュメントを参照すること。

## 1. 方針

リポジトリの**可視性**で runner を決める。

| リポジトリの可視性 | 使用する runner |
|---|---|
| public | GitHub ホステッド（`ubuntu-latest` 等）。本 org の public リポジトリは、条件を満たす軽量のジョブに限り `gha-light-public` を使ってよい（§3） |
| private | self-hosted runner（汎用プール。ラベル `gha-pool`） |

private の汎用のセルフホストランナーは、プール用ラベル `gha-pool` で選ぶ（2026-12-02 オーナー判断。
ランナーの保守で新しいジョブを止める〔drain〕とき、ランナーグループではなくこのラベルの付け外しで
行うため。Free の org でも同じ運用ができる）。`gha-pool` を Linux / X64 以外のランナーに付けない。

public 側で GitHub ホステッドを使う根拠として、fork からの PR で untrusted なコードを
self-hosted runner 上で実行しないことが挙げられる（`.github/workflows/ai-review.yml`
のコメント参照）。本 org の public リポジトリは PR の作成を `collaborators_only` にして外部の人の fork PR を受けないため、
資格情報を持たない軽量のセルフホストランナー（`gha-light-public`）に限って使ってよい（§3）。

### 記述例

public リポジトリ:

```yaml
jobs:
  build:
    runs-on: ubuntu-latest
```

private リポジトリ:

```yaml
jobs:
  build:
    runs-on: [self-hosted, gha-pool]
```

`self-hosted` 単独や `[self-hosted, linux, x64]` は書かない（`gha-pool` を要求しないため、drain で
`gha-pool` を外したランナーにも割り当たる）。本リポジトリの reusable workflow の文字列の input（`runner-label`・
`post-feedback-runner` など）には `gha-pool` を単独で渡す。

`gha-pool` はランナー側に付けておく必要がある。Free の org を含め、本リポジトリを別の org で使う
場合も、セルフホストランナーに `gha-pool` を付けるか、input で別のラベルを渡す。既定のまま、
`gha-pool` の付いたランナーが 1 台も無い org で使うと、ジョブは割り当て先がなく待ち続ける
（すぐには失敗にならず、24 時間を超えると失敗する）。

## 2. 対象リポジトリ一覧

2026-10-14 時点の該当リポジトリ。

### public（GitHub ホステッド）

- `fandhe-frontend`
- `agent-cli-skills`
- `agent-reference-skills`
- `actions`（本リポジトリ）
- `fandhe-backend`（2026-08-08 に public 化。CI のホステッド移行は同リポジトリ #550 で実施）
- `rust-ai-library`（2026-08-14 に public 化。CI のホステッド移行は同リポジトリ #457 で実施）
- `fandhe-multi-platform`（2026-10-14 に public 化。CI は公開と同時にホステッドへ移行。codex review のみ 3 節の例外で self-hosted）

### private（self-hosted）

- `local-llm-server`
- `team-hub`
- `articles`
- `ideas`
- `local-server`

> リポジトリを新設・可視性変更した際は、この一覧を更新すること。

## 3. 例外: ai-review（旧 codex-review）

`ai-review` の **agentic reviewer（codex / claude / gemini / antigravity）・local LLM 向け review ジョブが
使う self-hosted な sudo なし専用 runner** は、**public リポジトリでも許容される例外**とする。

- 認証が home-dir 方式（runner 上に配置したログイン済みディレクトリ）であり、GitHub
  ホステッドでは資格情報を保持できないため。local LLM は LAN 内到達性が理由
- API provider（`grok`、クラウドの `openai-compatible` endpoint）はツールを持たず GitHub
  ホステッドで成立するため、この例外の対象外（ホステッドのまま運用する）
- 例外を安全に成立させるための前提は `ai-review/README.md` および
  `.github/workflows/ai-review.yml` のコメントを参照。特に以下が必須:
  - fork からの PR では実行しない（untrusted コードを self-hosted runner で実行しない）
  - write 未満の actor（許可 bot の `dependabot[bot]` を除く）のイベントでは `preflight` を失敗させる
    （`collaborators-only`、既定有効）
  - ジョブユーザーに passwordless sudo を与えない（agentic のみ）
  - 信頼できないリポジトリへ runner を共有しない

ホステッドランナー既定（public）のリポジトリが例外を適用する際の条件・wrapper の書き方・
例外が及ばない範囲は [`ai-review/docs/runner-exception.md`](../ai-review/docs/runner-exception.md)
にまとめている。

この例外は ai-review の review ジョブ（`runner`、既定値は provider 名と同名ラベル）に限る（下記の `gha-light-public` は、これとは別の限定的な許可で、資格情報を持たない軽量のランナーに限る）。
`preflight` / `post_feedback`（資格情報に触れない）は、呼び出し側の可視性に応じて
**private なら `gha-light`（資格情報を持たない軽量のセルフホストランナー）・public なら `ubuntu-latest`
へ自動で切り替わる**（既定値のまま呼び出せば方針に合致し、明示指定は不要）。multi の `ai-review-gate`
（`gate-runner`）も同じ。

**本 org の public リポジトリの `gha-light-public`（2026-12-09 に ai-review の gate など・2026-12-10 に軽量のジョブへ広げた）**:
GitHub ホステッドの同時実行の枠（org で 60）を空けるため、本 org の public リポジトリ（本リポジトリを含む）は、下の条件を満たすジョブに
限り `gha-light-public` を使ってよい（2026-12-10 オーナー判断）。`gha-light-public` は資格情報を持たない軽量のセルフホストランナーの
public 用のラベルで、そのランナーグループは本 org の public リポジトリだけを許可する（ワークフロー制限は 2026-12-10 に外した。
それまでは `ai-review.yml` と `ai-review-multi.yml` の `@refs/tags/latest` のジョブだけが載った）。ランナーは非 root・sudo なし・
Docker なし・1 ジョブ 384 MiB・内部のネットワークへ届かないコンテナで、ジョブごとに作り直す（2026-12-13 から。前のジョブが
仕込んだものは次のジョブへ残らない。それまでは常駐で、残りうる点を受け入れていた）。

- 使ってよいジョブ（すべて満たす）:
  - ai-review の `preflight` / `post_feedback` / `ai-review-gate`（wrapper で `post-feedback-runner`・multi の `gate-runner` に渡す）、
    または軽量のジョブ（checkout が無いか小さく、bash・git・jq・gh・curl・python3 程度で済む。集約の判定〔`ci-complete`〕・PR の
    タイトルの検査・main の失敗の通知〔`main-red-issue`〕・変更範囲の判定・小さい静的検査など）
  - ビルド・テスト（cargo・pnpm の全体の install など）・Docker（`container:`・`services:`・docker コマンド）・sudo・apt を使わない
  - `GITHUB_TOKEN` 以外の secrets（PAT・API キー・レジストリのトークン。`secrets: inherit` を含む）を受け取らない
  - 公開・配布・共有する ref の書き換えのような影響の大きい書き込みをしない（パッケージの公開・Pages のデプロイ・`latest` タグの
    付け替え・release など。`GITHUB_TOKEN` の権限でも）。`permissions` は最小限にする
  - `pull_request_target`・`issue_comment` などで PR のコードを扱うトリガーを使わない
- 書き方: `runs-on: gha-light-public` と単独のラベルで書く（`[self-hosted, gha-light-public]` は割り当たらない）。
  `self-hosted` などほかのセルフホストのラベルは、従来どおり ai-review の review ジョブの例外（上記）にだけ使う。
- 前提（リポジトリと org の設定）: リポジトリの PR の作成が `collaborators_only`（外部の人の fork PR が来ない）・リポジトリが
  ランナーグループの許可リストに入っていること（入っていないとジョブは割り当て先がなく待ち続ける）。外部の fork PR を止めるのは
  この設定（と org の fork の PR の実行承認）で、ジョブ側の条件ではない。設定が外れると外部の人のコードがこのランナーで動くので、
  public リポジトリを作る・設定を変えるときは必ず確かめる。`pull_request` で起動するジョブに
  `github.event.pull_request.head.repo.full_name == github.repository` の条件を足して二重にしてもよい。既定値（public は
  `ubuntu-latest`）は変えない。このランナーの無い org（Free の org を含む）では使わない。
- private のリポジトリへ複製されうるテンプレートのリポジトリは、可視性で切り替える式で書く
  （`${{ github.event.repository.private && 'gha-light' || 'gha-light-public' }}`）。この式はイベントのペイロードに
  `repository` があるトリガー（`pull_request`・`push`・`workflow_run`・`workflow_dispatch` など）でだけ使う。`schedule` には
  `repository` が無く、private でも `gha-light-public` になって待ち続けるので、`schedule` で動くジョブには使わない。複製先が許可リストに入っていない public の
  リポジトリでは待ち続けるので、README で `ubuntu-latest` へ戻す・許可リストへの追加を頼むことを案内する。
- 実行に失敗する（メモリ・ツールの不足など）ジョブは `ubuntu-latest` に戻す。
- このランナーを ai-review の gate などと軽量のジョブで共有することの残りのリスクは、リポジトリ直下の `README.md`
  「受容済み残留リスク」の「`gha-light-public` を ai-review の gate などと軽量のジョブで共有する設計」で受容している。

複数モデルでの同時レビューを 1 つの呼び出しで行う `ai-review-multi.yml` も同じ扱いで、例外の対象は
中で呼ぶ各 provider の review ジョブだけ（資格情報は self-hosted runner のコンテナ内の決まったパスから
読む。1 ランナー 1 provider）。集約の判定ジョブ `ai-review-gate` は資格情報に触れず、`preflight` /
`post_feedback` と同じく既定では可視性どおりの runner（public は `ubuntu-latest`）で動く（本 org の public リポジトリでは上記の `gha-light-public` を明示してよい）。

## 4. 本リポジトリの reusable workflow との関係

本リポジトリの reusable workflow は、runner ラベルを**呼び出し側から入力で受け取る**。
したがって、どの runner を使うかは**呼び出し側リポジトリの可視性**が決める。

| 呼び出し側 | 渡すラベル |
|---|---|
| public リポジトリ | `ubuntu-latest` を**明示的に指定**（`pages-deploy` の `runner-label` 等）。本 org では §3 の条件を満たすジョブに `gha-light-public` を渡してよい（`pages-deploy` は対象外） |
| private リポジトリ | `gha-pool`（汎用プールのラベル。`update-external` の `runner-json` は `'["self-hosted","gha-pool"]'`）。既定値が `gha-pool` の input は既定のままで方針に合致 |

reusable workflow ごとの runner 既定値:

| reusable workflow | 入力 | 既定値 | 可視性での自動切替 |
|---|---|---|---|
| `ai-review` | `runner`（review ジョブ） | agentic は provider 名と同名ラベル、API は private: `gha-pool` / public: `ubuntu-latest` | あり（API provider のみ） |
| `ai-review` | `post-feedback-runner`（preflight/post_feedback）・`gate-runner`（multi の gate） | private: `gha-light`（資格情報を持たない軽量のセルフホストランナー）/ public: `ubuntu-latest`（本 org の public は `gha-light-public` を明示してよい。§3） | あり |
| `pages-deploy` | `runner-label` | `gha-pool` | なし（public は明示指定が必須） |
| `rust-base-ci` | `runner-label` | `gha-pool` | なし（public は明示指定が必須） |
| `lint-docs` | `runner-label` | `ubuntu-latest` | なし（private は `gha-pool` を明示） |
| `secret-scan` | `runner-label` | private: `gha-pool` / public: `ubuntu-latest` | あり |
| `update-external` | `runner-json` | `'"ubuntu-latest"'` | なし（private は `'["self-hosted","gha-pool"]'` を明示） |
| `crates-release` | なし（package ジョブは `ubuntu-latest` 固定） | `ubuntu-latest` | なし（下の例外を参照） |

**注意**: `pages-deploy` と `rust-base-ci` の `runner-label` は
既定値が `gha-pool` である（可視性での自動切替が無い）。既定値は private
リポジトリを前提としているため、public リポジトリから呼び出す場合は方針に合わせてラベルを
明示的に渡す必要がある。一方 `ai-review` の `preflight` / `post_feedback` は
`github.event.repository.private` を見て既定値が自動切替するため、public リポジトリでも
明示指定は不要（詳細は [`ai-review/docs/runner-exception.md`](../ai-review/docs/runner-exception.md)）。

**例外: `crates-release`**: package（と publish）のジョブは `ubuntu-latest` に固定し、`runner-label` 入力を
持たない。使い捨ての VM であること（前の run の状態が残らない）と GNU coreutils を前提にするため
（`docs/crates-release.md` のジョブ構成の節）。対象は public リポジトリの crates.io 公開で、private リポジトリでの
self-hosted の利用は対象外とする。

なお `rust-toolchain-setup` は self-hosted runner の永続環境で rustup を自己修復する
Composite Action であり、private リポジトリ側での利用を想定している
（`rust-toolchain-setup/README.md` 参照）。

## 5. self-hosted runner での rust-cache 利用

**適用範囲**: `CARGO_HOME` をジョブ間・リポジトリ間で永続共有している self-hosted runner が
対象。GitHub ホステッド runner は毎回使い捨て環境のため対象外。

**ルール**: self-hosted runner 上のジョブで [`Swatinem/rust-cache`](https://github.com/Swatinem/rust-cache)
を使う場合は、**`with: cache-bin: false` を必須**とする。

**根拠**: 既定の `cache-bin: true` は post ステップで `${CARGO_HOME}/bin` 配下の
「cargo install 由来でない通常ファイル」を削除するため、runner イメージに焼き込んだ
rustup 本体等が失われうる。`CARGO_HOME` を使い捨てない self-hosted 環境ではこの副作用が
別ジョブ・別リポジトリの CI に波及するため、明示的に無効化する。

### 記述例

```yaml
jobs:
  build:
    runs-on: [self-hosted, gha-pool]
    steps:
      - uses: actions/checkout@df4cb1c069e1874edd31b4311f1884172cec0e10 # v6.0.3
      - uses: Swatinem/rust-cache@c19371144df3bb44fab255c43d04cbc2ab54d1c4 # v2.9.1
        with:
          cache-bin: false
```

## 6. Rust の版

**方針**（2026-11-28 オーナー判断）: Rust は版を固定せず、最新の stable に追従する。
リポジトリが増えても、版の更新を各リポジトリで行わないため。

- `rust-toolchain.toml` は `channel = "stable"` にする（`components` / `targets` / `profile` は各リポジトリで決めてよい）。
  具体版（`channel = "1.97.1"` など）には固定しない。
- Dockerfile のビルド用イメージも版を書かない（例: `rust:1-slim-bookworm`）。Debian の世代（`bookworm` など）は
  実行用イメージの glibc と合わせるため明示する。可変のタグを使うのは、再現性より最新への追従を優先する判断で、
  依存クレートの固定は `Cargo.lock` と `--locked` で担保する（第三者の action を SHA で固定する方針は変えない）。
- 新しい stable で CI が失敗したら、そのときにリポジトリ側を直す（新しい lint への対応など）。
- MSRV（`Cargo.toml` の `rust-version`）を確かめるジョブと、fuzz・サニタイザ用の固定した nightly を別ステップで
  入れるジョブ（[`rust-toolchain-setup/README.md`](../rust-toolchain-setup/README.md)）だけは、その版を明示してよい。

**self-hosted runner**: イメージに焼き込む toolchain も `stable` という名前にしている。名前が同じなので、
`rust-toolchain-setup`（中で `rustup show` を実行し、導入済みの toolchain は更新しない）を使うジョブは
焼き込んだ stable をそのまま使い、ジョブごとに別の toolchain を導入しない。新しい stable が出たら、
runner の管理者がイメージを作り直して全台の版を揃える（作り直した時点で揃い、次の stable が出るまで保たれる）。`dtolnay/rust-toolchain`・名前を指定した
`rustup toolchain install stable`・`rustup update stable` は、導入済みの stable をそのジョブを受けた runner でだけ新しい版へ上げるため、
作り直すまでの間は runner ごとに版が分かれうる。self-hosted のジョブでは `rust-toolchain-setup` を使う。
引数なしの `rustup toolchain install` は導入済みの toolchain を更新しない（`using existing install`）。GitHub ホストの runner で
最新の stable を使うなら、名前を指定した形で導入（更新）してから使う。

## 関連

- [`ai-review/docs/runner-exception.md`](../ai-review/docs/runner-exception.md)
- [`ai-review/README.md`](../ai-review/README.md)
- [`pages-deploy/README.md`](../pages-deploy/README.md)
- [`rust-toolchain-setup/README.md`](../rust-toolchain-setup/README.md)
