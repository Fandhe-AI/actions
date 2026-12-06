#!/usr/bin/env bash
# checkout 後のパス検査と Cargo / rustup の設定の検査（docs/crates-release.md §4.2）。
# 作業ディレクトリは checkout のルート。cargo・rustup は呼ばない。パス名はログへ出さない。
set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

ws="${CR_WORKSPACE_DIR-}"
cargo_pin="${CR_CARGO_CONFIG_SHA256-}"
toolchain_pin="${CR_RUST_TOOLCHAIN_SHA256-}"

# 呼ばれる前に guard-inputs.sh が検証済みだが、単体でも安全側に倒す
check_rel_path "${ws}" || fail "invalid workspace-dir"
check_no_symlink_segments . "${ws}" || fail "workspace-dir must not contain symlinks"
[ -d "${ws}" ] || fail "workspace-dir is not a directory"
{ [ -f "${ws}/Cargo.toml" ] && [ ! -L "${ws}/Cargo.toml" ]; } || fail "workspace-dir/Cargo.toml must be a regular file"

# workspace-dir から checkout のルートまでのディレクトリ（両端を含む）
dirs=()
cur="${ws}"
while :; do
  dirs+=("${cur}")
  [ "${cur}" != "." ] || break
  case "${cur}" in
    */*) cur="${cur%/*}" ;;
    *) cur="." ;;
  esac
done

cargo_hash=""
cargo_count=0
tc_hash=""
tc_count=0
for d in "${dirs[@]}"; do
  p="${d}"
  [ "${d}" != "." ] || p="."
  [ ! -L "${p}/.cargo" ] || fail ".cargo must not be a symlink"
  { [ ! -e "${p}/.cargo/config" ] && [ ! -L "${p}/.cargo/config" ]; } || fail "legacy .cargo/config is not allowed"
  { [ ! -e "${p}/rust-toolchain" ] && [ ! -L "${p}/rust-toolchain" ]; } || fail "legacy rust-toolchain is not allowed"
  f="${p}/.cargo/config.toml"
  if [ -e "${f}" ] || [ -L "${f}" ]; then
    { [ -f "${f}" ] && [ ! -L "${f}" ]; } || fail ".cargo/config.toml must be a regular file"
    cargo_count=$((cargo_count + 1))
    cargo_hash="$(sha256_of "${f}")"
  fi
  f="${p}/rust-toolchain.toml"
  if [ -e "${f}" ] || [ -L "${f}" ]; then
    { [ -f "${f}" ] && [ ! -L "${f}" ]; } || fail "rust-toolchain.toml must be a regular file"
    tc_count=$((tc_count + 1))
    tc_hash="$(sha256_of "${f}")"
  fi
done

check_pin() { # <label> <pin> <count> <actual>
  case "$2" in
    "") ;;
    absent) [ "$3" -eq 0 ] || fail "$1 must be absent" ;;
    *)
      [ "$3" -eq 1 ] || fail "$1 must exist in exactly one directory (pinned)"
      if [ "$4" != "$2" ]; then
        echo "::error::crates-release: $1 sha256 does not match the pin"
        echo "expected: $2"
        echo "actual:   $4"
        exit 1
      fi
      ;;
  esac
}
check_pin ".cargo/config.toml" "${cargo_pin}" "${cargo_count}" "${cargo_hash}"
check_pin "rust-toolchain.toml" "${toolchain_pin}" "${tc_count}" "${tc_hash}"

# workspace-dir より下の設定（workspace-dir 自身の直下は上の検査の対象）。target と .git は直下だけ除く
found="$(find "${ws}" \( -path "${ws}/target" -o -path "${ws}/.git" \) -prune -o \
  \( -name rust-toolchain -o -name rust-toolchain.toml -o -name .cargo \) \
  ! -path "${ws}/rust-toolchain" ! -path "${ws}/rust-toolchain.toml" ! -path "${ws}/.cargo" \
  -print -quit)"
[ -z "${found}" ] || fail "rust-toolchain / .cargo found under workspace-dir (member-level config is not allowed)"

echo "config: ok"
