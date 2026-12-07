#!/usr/bin/env bash
# checkout 後のパス検査と、workspace-dir から checkout のルートまでの Cargo / rustup の設定の検査（docs/crates-release.md §4.2）。
# cargo・rustup は実行ディレクトリ（workspace-dir）とその祖先から設定を探すので、cargo・rustup を呼ぶ前にこの範囲を確定させる。
# pin は単一値（"" / absent / 64 桁）か、祖先の複数ディレクトリを固定する `<dir>=<sha256>` の列（pin_parse）。
# workspace-dir の Cargo.lock も必須とする（無いと依存の解決が公開の時点で変わり、承認した SHA に固定されない。§6.7）。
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
if [ ! -e "${ws}/Cargo.lock" ] && [ ! -L "${ws}/Cargo.lock" ]; then
  fail "Cargo.lock is not found in workspace-dir (commit Cargo.lock; repositories without it are not supported)"
fi
{ [ -f "${ws}/Cargo.lock" ] && [ ! -L "${ws}/Cargo.lock" ]; } || fail "workspace-dir/Cargo.lock must be a regular file"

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
cargo_found_dirs=()
cargo_found_hashes=()
tc_found_dirs=()
tc_found_hashes=()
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
    cargo_found_dirs[${#cargo_found_dirs[@]}]="${d}"
    cargo_found_hashes[${#cargo_found_hashes[@]}]="${cargo_hash}"
  fi
  f="${p}/rust-toolchain.toml"
  if [ -e "${f}" ] || [ -L "${f}" ]; then
    { [ -f "${f}" ] && [ ! -L "${f}" ]; } || fail "rust-toolchain.toml must be a regular file"
    tc_count=$((tc_count + 1))
    tc_hash="$(sha256_of "${f}")"
    tc_found_dirs[${#tc_found_dirs[@]}]="${d}"
    tc_found_hashes[${#tc_found_hashes[@]}]="${tc_hash}"
  fi
done

# 複数 pin の照合。F_DIRS / F_HASHES は見つかった場所（空でありうるので添字で回す）
check_pin_map() { # <label> <pin>
  local label="$1" i j k hit
  pin_parse "$2"
  for ((i = 0; i < ${#PIN_DIRS[@]}; i++)); do
    hit=0
    for ((k = 0; k < ${#dirs[@]}; k++)); do
      if [ "${dirs[k]}" = "${PIN_DIRS[i]}" ]; then hit=1; fi
    done
    [ "${hit}" -eq 1 ] || fail "${label} pin entry $((i + 1)) is not workspace-dir or its ancestor"
  done
  for ((j = 0; j < ${#F_DIRS[@]}; j++)); do
    hit=0
    for ((i = 0; i < ${#PIN_DIRS[@]}; i++)); do
      if [ "${PIN_DIRS[i]}" = "${F_DIRS[j]}" ]; then hit=1; fi
    done
    [ "${hit}" -eq 1 ] || fail "${label} exists in a directory that is not pinned"
  done
  for ((i = 0; i < ${#PIN_DIRS[@]}; i++)); do
    hit=0
    for ((j = 0; j < ${#F_DIRS[@]}; j++)); do
      if [ "${F_DIRS[j]}" = "${PIN_DIRS[i]}" ]; then hit=1; fi
    done
    [ "${hit}" -eq 1 ] || fail "${label} is missing in the directory of pin entry $((i + 1))"
  done
  for ((i = 0; i < ${#PIN_DIRS[@]}; i++)); do
    for ((j = 0; j < ${#F_DIRS[@]}; j++)); do
      if [ "${F_DIRS[j]}" = "${PIN_DIRS[i]}" ] && [ "${F_HASHES[j]}" != "${PIN_HASHES[i]}" ]; then
        echo "::error::crates-release: ${label} sha256 does not match pin entry $((i + 1))"
        echo "expected: ${PIN_HASHES[i]}"
        echo "actual:   ${F_HASHES[j]}"
        exit 1
      fi
    done
  done
}

check_pin() { # <label> <pin> <count> <actual>
  case "$2" in
    "") ;;
    absent) [ "$3" -eq 0 ] || fail "$1 must be absent" ;;
    *=*) check_pin_map "$1" "$2" ;;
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
F_DIRS=()
F_HASHES=()
for ((i = 0; i < ${#cargo_found_dirs[@]}; i++)); do
  F_DIRS[i]="${cargo_found_dirs[i]}"
  F_HASHES[i]="${cargo_found_hashes[i]}"
done
check_pin ".cargo/config.toml" "${cargo_pin}" "${cargo_count}" "${cargo_hash}"
F_DIRS=()
F_HASHES=()
for ((i = 0; i < ${#tc_found_dirs[@]}; i++)); do
  F_DIRS[i]="${tc_found_dirs[i]}"
  F_HASHES[i]="${tc_found_hashes[i]}"
done
check_pin "rust-toolchain.toml" "${toolchain_pin}" "${tc_count}" "${tc_hash}"

# workspace-dir より下（メンバーとその配下・メンバーと workspace-dir の間）の検査は、メンバーの一覧が要るため
# resolve.sh が cargo metadata の直後に行う。ここまでの検査で cargo / rustup が読む範囲は確定している
echo "config: ok"
