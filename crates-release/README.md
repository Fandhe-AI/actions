# crates-release

crates.io への公開を共通化する reusable workflow。設計の正本は
[`docs/crates-release.md`](../docs/crates-release.md)。

> **段階実装中**: 現状の `.github/workflows/crates-release.yml` は `package`・`build`・`verify`・
> `publish` ジョブを実行する。`publish` は `mode: publish` のときだけ動き、複数クレートを依存順に
> 1 件ずつ公開する（公開済みで cksum が一致するものは飛ばし、429 は `rate-limit-*` で再試行する）。
> テストは `tests/test.sh` と `.github/workflows/crates-release-test.yml`。outputs、雛形（#406）は後続の issue で追加する。

## 前提条件

- 呼び出し側は `workflow_dispatch` だけで起動する。
- 呼び出し側は 40 桁のコミット SHA で固定して参照する（`@latest` は使わない。理由は設計文書 §7.2）。
- `concurrency` は reusable workflow のトップレベルでは機能しないため、呼び出し側で設定する。
- `mode: publish` では承認したコミットの 40 桁 SHA を `expected_sha` に渡し、`github.sha` と一致すること。
- `auth: token` のときは `CARGO_REGISTRY_TOKEN` secret を渡す。`auth: oidc` はトークン不要。
  secret は `secrets:` で名指しして渡し、`secrets: inherit` は使わない。
- publish ジョブは `id-token: write` を要求するため、`auth: token` のときも呼び出し側の job に
  `permissions: id-token: write` が要る（reusable workflow は呼び出し側が持つ権限までしか使えない）。
- publish ジョブは `environment`（既定 `crates-io-release`）で動く。呼び出し側のリポジトリに同名の
  environment を作り、required reviewers と deployment branch policy（`main` のみ）を設定する。
- 初回公開（crates.io にまだ無いクレート）は `auth: token` で行う。Trusted Publishing は既存のクレートにだけ登録できる。
- 公開は取り消せない。認証の前にダイジェストを再照合し、公開の直前に作り直して照合し、公開後に index の
  `cksum` を照合する。失敗したら「Re-run failed jobs」で再開する（公開済みで一致するものは飛ばす）。

## セットアップ

```yaml
name: release

on:
  workflow_dispatch:
    inputs:
      version: { type: string, required: true }
      expected_sha: { type: string, required: false }

permissions: {}

concurrency:
  group: crates-release
  cancel-in-progress: false

jobs:
  release:
    permissions:
      contents: read
      id-token: write
    uses: Fandhe-AI/actions/.github/workflows/crates-release.yml@<40 桁のコミット SHA>
    with:
      crates: my-crate
      version: ${{ inputs.version }}
      mode: dry-run-only
      expected_sha: ${{ inputs.expected_sha }}
      auth: oidc
```

## Inputs

| 名前 | 必須 | デフォルト | 説明 |
|---|---|---|---|
| `crates` | いいえ | `''` | 公開するパッケージ名（空白・改行区切り）。`workspace` と同時には指定しない |
| `workspace` | いいえ | `false` | true なら workspace の公開可能なメンバー全部を対象にする |
| `version` | はい | - | 公開する版（対象の全パッケージの `Cargo.toml` の version と一致すること） |
| `mode` | はい | - | `dry-run-only` または `publish` |
| `expected_sha` | いいえ | `''` | 承認したコミットの 40 桁の SHA（小文字）。`mode: publish` では必須 |
| `auth` | はい | - | `oidc` または `token` |
| `environment` | いいえ | `crates-io-release` | publish ジョブの environment 名 |
| `workspace-dir` | いいえ | `.` | Cargo の workspace のルート（checkout のルートからの相対パス） |
| `cargo-config-sha256` | いいえ | `''` | `.cargo/config.toml` の扱い（空は照合なし・`absent` は存在不可・64 桁の 16 進は sha256 の一致） |
| `rust-toolchain-sha256` | いいえ | `''` | `rust-toolchain.toml` の扱い（値の意味は `cargo-config-sha256` と同じ） |
| `build-setup-script` | いいえ | `''` | 検証ビルドの前提を整える呼び出し側のスクリプト（現状は検証のみ） |
| `build-check-script` | いいえ | `''` | 検証ビルドの後に実行する呼び出し側のスクリプト（現状は検証のみ） |
| `build-runners` | いいえ | `["ubuntu-latest"]` | build ジョブの runner の JSON 配列（1〜4 件。現状は検証のみ） |
| `build-timeout-minutes` | いいえ | `30` | build ジョブの上限（分。10〜360。現状は検証のみ） |
| `verify-timeout-minutes` | いいえ | `30` | verify ジョブの上限（分。10〜360。現状は検証のみ） |
| `publish-timeout-minutes` | いいえ | `55` | publish ジョブの上限（分。55〜360） |
| `rate-limit-retries` | いいえ | `12` | 429 のときの 1 クレートあたりの再試行回数の上限（0〜20） |
| `rate-limit-wait-seconds` | いいえ | `300` | 429 の後の待ち時間（秒。30〜900） |

Secrets: `CARGO_REGISTRY_TOKEN`（`auth: token` のときだけ）。

## 参照バージョン

他のアクションと異なり `@latest` ではなく、40 桁のコミット SHA で固定する（設計文書 §7.2）。

SHA の取得（`main` の最新のコミットを使う場合）:

```sh
gh api repos/Fandhe-AI/actions/commits/main --jq .sha
```

更新するときは、呼び出し側のワークフローの `uses: ...crates-release.yml@<SHA>` の SHA を上のコマンドで得た
新しい 40 桁の値に書き換え、PR でレビューしてからマージする。

## 注意事項

- package ジョブは `ubuntu-latest` 固定（`runner-label` 入力はない。`docs/runner-policy.md` の例外を参照）。private リポジトリの self-hosted は対象外。
- `auth: token` の Secret は呼び出し側のリポジトリの Settings > Secrets and variables > Actions に `CARGO_REGISTRY_TOKEN` として登録し、`secrets:` で渡す。
- 入力はすべて `env:` 経由でスクリプトへ渡し、検証してから使う。
- スクリプトは `job.workflow_repository` / `job.workflow_sha` から取得する。
- 2 件以上のパッケージを公開する場合は cargo 1.91 以上が必要。
- 複数件を公開するときの `publish-timeout-minutes` は、1 件あたり数分〜最悪 約 23 分 + 作り直し 約 5 分を見込み、件数に合わせて引き上げる。予算が足りなければ公開を始めずに止まり、Re-run failed jobs で続きから再開する（公開済みは飛ばされる）。
- `auth: oidc` のトークンは 30 分有効。予算が足りなければ止まるので、Re-run failed jobs で再開する。
- 新規クレートの初回公開の 429 は、token 認証で起きやすい。
- 段階実装のため、仕様は後続の issue で拡張される。
