#!/usr/bin/env bash
# 検証ビルド（docs/crates-release.md §4.5・§6.3）。作業ディレクトリは workspace-dir。
# 依存の build.rs・proc-macro を動かす唯一のスクリプトなので、ステップ順は最後付近（後ろは build-check-script だけ）。
# 保証は「照合した .crate から（1 件は展開した木を、2 件以上は同じ入力から作り直したものを）ビルドした」まで。
set -euo pipefail
export LC_ALL=C
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

: "${RUNNER_TEMP:?}"
require_cmd cargo jq
cd -- "${CR_WORKSPACE_DIR:?}"
[[ "${CARGO_TARGET_DIR-}" == /* ]] || fail "CARGO_TARGET_DIR must be an absolute path"
plan_load

if [ "${#PLAN_NAMES[@]}" -eq 1 ]; then
  dir="${RUNNER_TEMP}/crates-release/extract/${PLAN_NAMES[0]}-${PLAN_VERSION}"
  { [ -d "${dir}" ] && [ ! -L "${dir}" ] && [ -f "${dir}/Cargo.toml" ] && [ ! -L "${dir}/Cargo.toml" ]; } \
    || fail "the extracted package directory is missing or unexpected"
  cargo build --locked --manifest-path "${dir}/Cargo.toml"
else
  args=()
  for n in "${PLAN_NAMES[@]}"; do
    args+=(-p "${n}")
  done
  cargo package --registry crates-io --locked "${args[@]}"
fi
