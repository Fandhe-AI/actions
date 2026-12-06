#!/usr/bin/env bash
# rustup の確認と rustup show（rust-toolchain.toml があればそのツールチェーンを導入する）。
# rustup が無い runner では導入せずに失敗する。作業ディレクトリは workspace-dir。
set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

cd -- "${CR_WORKSPACE_DIR:?}"
command -v rustup > /dev/null 2>&1 || fail "rustup not found on this runner"
rustup show
