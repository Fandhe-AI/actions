# crates-release fixture

`crates-release-test.yml` が `mode: dry-run-only` で reusable workflow を呼ぶための 2 クレートの workspace。

- 実際の公開は決してしない。`verify.sh published` は未公開を要求するので、公開すると以後のテストが落ちる
- `Cargo.lock` は削除しない（共通側は `workspace-dir` の `Cargo.lock` を必須にしている。設計文書 §6.7）
- 外部の crate には依存しない（`Cargo.lock` に外部依存を足さない）
- `rust-toolchain.toml` を変更したら、`.github/workflows/crates-release-test.yml` の
  `rust-toolchain-sha256` も更新する（`shasum -a 256 crates-release/tests/fixture/rust-toolchain.toml`）
- `Cargo.toml` の version を変えたら、同 workflow の `version` も合わせる
