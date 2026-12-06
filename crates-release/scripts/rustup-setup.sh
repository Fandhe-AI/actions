#!/usr/bin/env bash
# rustup の確認と rustup show（rust-toolchain.toml があればそのツールチェーンを導入し、channel が stable なら最新へ揃える）。
# rustup が無い runner では導入せずに失敗する。作業ディレクトリは workspace-dir。
set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

cd -- "${CR_WORKSPACE_DIR:?}"
command -v rustup > /dev/null 2>&1 || fail "rustup not found on this runner"
# channel が stable のとき、rustup show は runner イメージ同梱の stable をそのまま使い更新しない。
# イメージごとに版が違うと package のダイジェストが runner 間で食い違うため、最新の stable に揃える。
active=$(rustup show active-toolchain 2> /dev/null || true)
case "${active}" in
  stable-* | stable)
    rustup toolchain install stable --profile minimal --no-self-update
    ;;
esac
rustup show
cargo --version
