#!/usr/bin/env bash
# crates-release の共通関数（source 専用）。set -euo pipefail は呼び出し側で設定する。

# 固定文だけを ::error:: に出して終了する。不正な値そのものは渡さない
fail() {
  echo "::error::crates-release: $1"
  exit 1
}

require_cmd() {
  local c
  for c in "$@"; do
    command -v "${c}" > /dev/null 2>&1 || fail "required command not found: ${c}"
  done
}

sha256_of() {
  if command -v sha256sum > /dev/null 2>&1; then
    sha256sum -- "$1" | cut -d' ' -f1
  else
    shasum -a 256 -- "$1" | cut -d' ' -f1
  fi
}

# checkout のルートからの相対パスの形式検査（成功 0 / 失敗 1。出力しない）。
# 許可文字のみ・先頭が / でも - でもない・空 / "." / ".." の区間なし（値が "." 単体の場合を除く）
check_rel_path() {
  local rest="$1" seg
  [[ "${rest}" =~ ^[A-Za-z0-9._/-]+$ ]] || return 1
  [[ "${rest}" != /* && "${rest}" != -* ]] || return 1
  [ "${rest}" != "." ] || return 0
  while :; do
    seg="${rest%%/*}"
    case "${seg}" in "" | "." | "..") return 1 ;; esac
    [[ "${rest}" == */* ]] || break
    rest="${rest#*/}"
  done
  return 0
}

# <root> 配下の <rel> の各区間が symlink でないこと（成功 0 / 失敗 1）。"." は常に成功
check_no_symlink_segments() {
  local root="$1" rest="$2" cur seg
  [ "${rest}" != "." ] || return 0
  cur="${root}"
  while :; do
    seg="${rest%%/*}"
    cur="${cur}/${seg}"
    [ ! -L "${cur}" ] || return 1
    [[ "${rest}" == */* ]] || break
    rest="${rest#*/}"
  done
  return 0
}
