#!/usr/bin/env bash
# 公開前の検証（docs/crates-release.md §4.6）。作業ディレクトリは workspace-dir。
#   cargo-version  published  list  dry-run
# cargo の出力（ファイル名など）は workflow command に解釈されないよう、標準出力に出さない。
set -euo pipefail
export LC_ALL=C
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

: "${RUNNER_TEMP:?}"
require_cmd cargo jq curl
cd -- "${CR_WORKSPACE_DIR:?}"
sub="${1:-}"
plan_load
unpublished="${RUNNER_TEMP}/crates-release/unpublished"

case "${sub}" in
  cargo-version)
    [[ "${CR_VERSION:-}" =~ ^[0-9A-Za-z.+-]+$ ]] || fail "invalid version input"
    for n in "${PLAN_NAMES[@]}"; do
      id="$(cargo pkgid -p "${n}" --locked)" || fail "cargo pkgid failed"
      v="${id##*#}"
      v="${v##*@}"
      [[ "${v}" =~ ^[0-9A-Za-z.+-]+$ ]] || fail "unexpected cargo pkgid output"
      if [ "${v}" != "${CR_VERSION}" ]; then
        echo "::error::crates-release: the package version does not match the input"
        echo "package: ${n}"
        echo "expected: ${CR_VERSION}"
        echo "actual: ${v}"
        exit 1
      fi
    done
    echo "versions match: ${CR_VERSION}"
    ;;
  published)
    pub=()
    unpub=()
    for n in "${PLAN_NAMES[@]}"; do
      if index_has_version "${n}" "${PLAN_VERSION}"; then
        pub+=("${n}")
      else
        unpub+=("${n}")
      fi
    done
    [ "${#unpub[@]}" -gt 0 ] || fail "all targets are already published at this version"
    if [ "${#pub[@]}" -gt 0 ]; then
      [ "${#PLAN_NAMES[@]}" -gt 1 ] || fail "the target is already published at this version"
      echo "::notice::crates-release: some targets are already published; only the rest are checked"
      echo "published: ${pub[*]}"
      echo "unpublished: ${unpub[*]}"
    fi
    tmp="$(mktemp "${unpublished}.XXXXXX")"
    printf '%s\n' "${unpub[@]}" > "${tmp}"
    mv -f -- "${tmp}" "${unpublished}"
    echo "unpublished targets: ${#unpub[@]}"
    ;;
  list)
    : "${GITHUB_STEP_SUMMARY:=/dev/null}"
    for n in "${PLAN_NAMES[@]}"; do
      out="$(cargo package --list --locked -p "${n}")" || fail "cargo package --list failed"
      [ -n "${out}" ] || fail "cargo package --list returned no files"
      count="$(printf '%s\n' "${out}" | wc -l | tr -d ' ')"
      {
        echo "### ${n} (${count} files)"
        echo '```text'
        printf '%s\n' "${out}" | tr -c '[:print:]\n' '?' | tr '`' "'"
        echo '```'
      } >> "${GITHUB_STEP_SUMMARY}"
      echo "package files: ${n}: ${count}"
    done
    ;;
  dry-run)
    [[ "${CARGO_TARGET_DIR-}" == /* ]] || fail "CARGO_TARGET_DIR must be an absolute path"
    { [ -f "${unpublished}" ] && [ ! -L "${unpublished}" ]; } || fail "the unpublished list is missing"
    args=()
    while IFS= read -r n; do
      printf '%s\n' "${PLAN_NAMES[@]}" | grep -Fxq -- "${n}" || fail "the unpublished list is unexpected"
      args+=(-p "${n}")
    done < "${unpublished}"
    [ "${#args[@]}" -gt 0 ] || fail "the unpublished list is empty"
    unset CARGO_REGISTRY_TOKEN
    cargo publish --registry crates-io --dry-run --locked "${args[@]}"
    ;;
  *) fail "unknown subcommand" ;;
esac
