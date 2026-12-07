#!/usr/bin/env bash
# 入力の検証と承認 SHA の照合（docs/crates-release.md §3.4）。checkout より前に走る。
# 入力は env の CR_* だけから読む。不正な値そのものはログへ出さない。
set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

crates="${CR_CRATES-}"
workspace="${CR_WORKSPACE-}"
version="${CR_VERSION-}"
mode="${CR_MODE-}"
expected_sha="${CR_EXPECTED_SHA-}"
auth="${CR_AUTH-}"
environment="${CR_ENVIRONMENT-}"
event_sha="${CR_EVENT_SHA-}"
event_name="${CR_EVENT_NAME-}"
event_ref="${CR_EVENT_REF-}"
default_branch="${CR_DEFAULT_BRANCH-}"

[ "${workspace}" = "true" ] || [ "${workspace}" = "false" ] || fail "workspace must be true or false"

# crates: 空白・改行区切り
set -f
# shellcheck disable=SC2206 # 既定の IFS で分割する
names=(${crates})
set +f
count="${#names[@]}"
if [ "${workspace}" = "true" ]; then
  [ "${count}" -eq 0 ] || fail "crates and workspace: true are mutually exclusive"
else
  [ "${count}" -ge 1 ] || fail "specify crates or workspace: true"
  [ "${count}" -le 50 ] || fail "too many crates (max 50)"
  seen=$'\n'
  for n in "${names[@]}"; do
    [[ "${n}" =~ ^[A-Za-z][A-Za-z0-9_-]{0,63}$ ]] || fail "invalid crate name"
    # crates.io は大文字小文字と - / _ を同一視する
    key="$(printf '%s' "${n}" | tr 'A-Z-' 'a-z_')"
    case "${seen}" in
      *$'\n'"${key}"$'\n'*) fail "duplicate crate name: ${n}" ;;
    esac
    seen="${seen}${key}"$'\n'
  done
fi

[[ "${version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?(\+[0-9A-Za-z.-]+)?$ ]] \
  || fail "invalid version (expected a single-line semver)"

[ "${mode}" = "dry-run-only" ] || [ "${mode}" = "publish" ] || fail "mode must be dry-run-only or publish"
[ "${auth}" = "oidc" ] || [ "${auth}" = "token" ] || fail "auth must be oidc or token"
[[ "${environment}" =~ ^[A-Za-z0-9._-]{1,255}$ ]] || fail "invalid environment name"

# 承認 SHA
[[ "${event_sha}" =~ ^[0-9a-f]{40}$ ]] || fail "unexpected github.sha format"
if [ -n "${expected_sha}" ]; then
  [[ "${expected_sha}" =~ ^[0-9a-f]{40}$ ]] || fail "expected_sha must be 40 lowercase hex characters"
  [ "${expected_sha}" = "${event_sha}" ] || fail "expected_sha does not match the commit of this run"
elif [ "${mode}" = "publish" ]; then
  fail "expected_sha is required when mode is publish"
fi
if [ "${mode}" = "publish" ]; then
  [ "${event_name}" = "workflow_dispatch" ] || fail "mode publish is allowed only for workflow_dispatch"
  # 公開は呼び出し側の default branch の ref からだけ（environment の branch policy と二重にする）。
  # branch 名は push できる人が決めるので、値はログに出さない
  [[ "${default_branch}" =~ ^[A-Za-z0-9._/-]{1,255}$ ]] || fail "could not determine the default branch of the calling repository"
  { [ -n "${event_ref}" ] && [ "${event_ref}" = "refs/heads/${default_branch}" ]; } \
    || fail "mode publish is allowed only from the default branch of the calling repository"
fi

# crates-io-owners（§3.4）。publish かつ oidc では必須、それ以外は値があるときだけ形式を検査する
owners="${CR_CRATES_IO_OWNERS-}"
if [ -n "${owners//[[:space:]]/}" ]; then
  owners_parse "${owners}"
elif [ "${mode}" = "publish" ] && [ "${auth}" = "oidc" ]; then
  fail "crates-io-owners is required when mode is publish and auth is oidc"
fi

# パス（symlink・種別の検査は checkout 後に config-guard.sh 等で行う）
check_rel_path "${CR_WORKSPACE_DIR-}" || fail "invalid workspace-dir"
for v in "${CR_BUILD_SETUP_SCRIPT-}" "${CR_BUILD_CHECK_SCRIPT-}"; do
  if [ -n "${v}" ]; then
    { check_rel_path "${v}" && [ "${v}" != "." ]; } || fail "invalid build script path"
  fi
done

# pin
for v in "${CR_CARGO_CONFIG_SHA256-}" "${CR_RUST_TOOLCHAIN_SHA256-}"; do
  case "${v}" in
    "" | absent) ;;
    *=*) pin_parse "${v}" ;;
    *) [[ "${v}" =~ ^[0-9a-f]{64}$ ]] || fail "invalid sha256 pin" ;;
  esac
done

# build-runners: 1〜4 件の文字列の JSON 配列（jq の \z で改行入りの要素も拒否する）
require_cmd jq
jq -s -e 'length == 1 and (.[0] | type == "array" and length >= 1 and length <= 4
  and all(.[]; type == "string" and test("\\A[A-Za-z0-9._-]+\\z")))' \
  <<< "${CR_BUILD_RUNNERS-}" > /dev/null 2>&1 \
  || fail "invalid build-runners (expected a JSON array of 1 to 4 runner labels)"

check_num() { # <name> <value> <min> <max>
  [[ "$2" =~ ^[0-9]{1,4}$ ]] || fail "$1 must be an integer"
  { [ "$((10#$2))" -ge "$3" ] && [ "$((10#$2))" -le "$4" ]; } || fail "$1 out of range ($3-$4)"
}
check_num build-timeout-minutes "${CR_BUILD_TIMEOUT_MINUTES-}" 10 360
check_num verify-timeout-minutes "${CR_VERIFY_TIMEOUT_MINUTES-}" 10 360
check_num publish-timeout-minutes "${CR_PUBLISH_TIMEOUT_MINUTES-}" 55 360
check_num rate-limit-retries "${CR_RATE_LIMIT_RETRIES-}" 0 20
check_num rate-limit-wait-seconds "${CR_RATE_LIMIT_WAIT_SECONDS-}" 30 900

echo "inputs: ok (mode=${mode})"
