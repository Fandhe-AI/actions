#!/usr/bin/env bash
# 公開物（.crate）のダイジェストの確定と照合（docs/crates-release.md §4.4・§4.5）。
#   emit    package ジョブ。sha256 を公開順の JSON にして GITHUB_OUTPUT の crates_json に書く（書き手はここだけ）。
#   extract build ジョブ。crates_json を検証し、.crate を作り直して全件を照合する。1 件のときだけ展開して読み取り専用にする。
#   check   publish ジョブ（認証の前）。extract と同じ照合だけを行い、展開しない。
# 作業ディレクトリは workspace-dir。--no-verify のため build.rs・proc-macro は動かない。
set -euo pipefail
export LC_ALL=C
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

: "${RUNNER_TEMP:?}"
require_cmd cargo jq tar find
cd -- "${CR_WORKSPACE_DIR:?}"

shas=()

# plan.json の全対象を 1 回の cargo package で作り、shas（公開順）を埋める
package_crates() {
  local n f c count=0 args=()
  plan_load
  [[ "${CARGO_TARGET_DIR-}" == /* ]] || fail "CARGO_TARGET_DIR must be an absolute path"
  { [ ! -e "${CARGO_TARGET_DIR}/package" ] && [ ! -L "${CARGO_TARGET_DIR}/package" ]; } \
    || fail "the package output directory already exists"
  for n in "${PLAN_NAMES[@]}"; do
    args+=(-p "${n}")
  done
  cargo package --registry crates-io --no-verify --locked "${args[@]}"
  for c in "${CARGO_TARGET_DIR}/package/"*.crate; do
    if [ -e "${c}" ] || [ -L "${c}" ]; then
      count=$((count + 1))
    fi
  done
  [ "${count}" -eq "${#PLAN_NAMES[@]}" ] || fail "unexpected number of packaged .crate files"
  shas=()
  for n in "${PLAN_NAMES[@]}"; do
    f="${CARGO_TARGET_DIR}/package/${n}-${PLAN_VERSION}.crate"
    { [ -f "${f}" ] && [ ! -L "${f}" ]; } || fail "packaged .crate file not found for a target"
    c="$(sha256_of "${f}")"
    [[ "${c}" =~ ^[0-9a-f]{64}$ ]] || fail "the computed digest is not a 64-character lowercase hex value"
    shas+=("${c}")
  done
}

cmd_emit() {
  local i lines="" json
  : "${GITHUB_OUTPUT:?}"
  package_crates
  for i in "${!PLAN_NAMES[@]}"; do
    lines="${lines}${PLAN_NAMES[$i]}"$'\t'"${shas[$i]}"$'\n'
    echo "crates-release-sha256 ${PLAN_NAMES[$i]} ${PLAN_VERSION} ${shas[$i]}"
  done
  json="$(printf '%s' "${lines}" | jq -R -s -c --arg v "${PLAN_VERSION}" \
    'split("\n") | map(select(length > 0) | split("\t") | {name: .[0], version: $v, sha256: .[1]})')"
  echo "crates_json=${json}" >> "${GITHUB_OUTPUT}"
}

# crates_json を検証し、.crate を作り直して全件の sha256 を照合する（不一致は失敗）
verify_digests() {
  local json="${CR_CRATES_JSON-}" i exp bad=0
  plan_load
  crates_json_valid "${json}" || fail "crates_json from the package job is missing or malformed"

  package_crates
  for i in "${!PLAN_NAMES[@]}"; do
    exp="$(printf '%s' "${json}" | jq -r --argjson i "${i}" '.[$i].sha256')"
    if [ "${exp}" != "${shas[$i]}" ]; then
      bad=1
      echo "::error::crates-release: package digest mismatch (the toolchain or cargo may differ between the jobs)"
      echo "crate: ${PLAN_NAMES[$i]}"
      echo "expected: ${exp}"
      echo "actual:   ${shas[$i]}"
    fi
  done
  [ "${bad}" -eq 0 ] || exit 1
}

cmd_check() {
  verify_digests
  echo "digests verified: ${#PLAN_NAMES[@]} packages"
}

cmd_extract() {
  local dir entries=() e
  verify_digests

  # 2 件以上は展開しない（docs §6.3）
  if [ "${#PLAN_NAMES[@]}" -ne 1 ]; then
    echo "digests verified: ${#PLAN_NAMES[@]} packages (not extracted)"
    return 0
  fi
  dir="${RUNNER_TEMP}/crates-release/extract"
  { [ ! -e "${dir}" ] && [ ! -L "${dir}" ]; } || fail "the extraction directory already exists"
  mkdir -- "${dir}"
  tar -xzf "${CARGO_TARGET_DIR}/package/${PLAN_NAMES[0]}-${PLAN_VERSION}.crate" -C "${dir}"
  while IFS= read -r e; do
    entries+=("${e}")
  done < <(find "${dir}" -mindepth 1 -maxdepth 1)
  e="${dir}/${PLAN_NAMES[0]}-${PLAN_VERSION}"
  { [ "${#entries[@]}" -eq 1 ] && [ "${entries[0]}" = "${e}" ] \
    && [ -d "${e}" ] && [ ! -L "${e}" ] && [ -f "${e}/Cargo.toml" ] && [ ! -L "${e}/Cargo.toml" ]; } \
    || fail "unexpected layout of the extracted package"
  chmod -R a-w "${dir}"
  echo "digest verified and extracted: ${PLAN_NAMES[0]} ${PLAN_VERSION}"
}

case "${1:-}" in
  emit) cmd_emit ;;
  extract) cmd_extract ;;
  check) cmd_check ;;
  *) fail "unknown subcommand" ;;
esac
