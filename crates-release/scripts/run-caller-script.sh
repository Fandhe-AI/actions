#!/usr/bin/env bash
# 呼び出し側のスクリプトの検証と起動（docs/crates-release.md §4.3）。作業ディレクトリは checkout のルート。
#   setup  CR_BUILD_SETUP_SCRIPT を実行する    check  CR_BUILD_CHECK_SCRIPT を実行する
# CR_PHASE は build / verify。指定が空なら何もしない。ログには検証済みのパスだけを出す。
set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

sub="${1:-}"
case "${sub}" in
  setup) script="${CR_BUILD_SETUP_SCRIPT-}" ;;
  check) script="${CR_BUILD_CHECK_SCRIPT-}" ;;
  *) fail "unknown subcommand" ;;
esac
phase="${CR_PHASE-}"
[ "${phase}" = "build" ] || [ "${phase}" = "verify" ] || fail "invalid phase"

if [ -z "${script}" ]; then
  echo "caller script (${sub}): not specified"
  exit 0
fi
{ check_rel_path "${script}" && [ "${script}" != "." ]; } || fail "invalid caller script path"
check_no_symlink_segments . "${script}" || fail "caller script path must not contain symlinks"
{ [ -f "${script}" ] && [ ! -L "${script}" ]; } || fail "caller script is not a regular file"

plan_load
packages=""
for n in "${PLAN_NAMES[@]}"; do
  packages="${packages:+${packages} }${n}"
done

echo "caller script (${sub}): ${script}"
export CRATES_RELEASE_PHASE="${phase}"
export CRATES_RELEASE_PACKAGES="${packages}"
export RUNNER_OS="${RUNNER_OS-}"
if [ "${sub}" = "check" ]; then
  [[ "${CRATES_RELEASE_TARGET_DIR-}" == /* ]] || fail "CRATES_RELEASE_TARGET_DIR must be an absolute path"
  export CRATES_RELEASE_TARGET_DIR
fi
bash -- "./${script}"
