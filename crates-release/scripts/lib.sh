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

# resolve.sh が書いた plan.json（公開順）を読み、PLAN_NAMES（配列）と PLAN_VERSION に入れる。
# サブシェルで呼ばないこと（fail の出力が捕まる）。形式が崩れていれば失敗する
plan_load() {
  local f n
  : "${RUNNER_TEMP:?}"
  f="${RUNNER_TEMP}/crates-release/plan.json"
  { [ -f "${f}" ] && [ ! -L "${f}" ]; } || fail "plan.json is missing"
  jq -e '(.packages | type == "array" and length >= 1)
    and all(.packages[]; (keys | sort) == ["name", "version"]
      and (.name | type == "string" and test("\\A[A-Za-z][A-Za-z0-9_-]{0,63}\\z"))
      and (.version | type == "string"))' "${f}" > /dev/null 2>&1 || fail "plan.json is malformed"
  PLAN_NAMES=()
  while IFS= read -r n; do
    PLAN_NAMES+=("${n}")
  done < <(jq -r '.packages[].name' "${f}")
  # shellcheck disable=SC2034 # 呼び出し側のスクリプトが使う
  PLAN_VERSION="$(jq -r '.packages[0].version' "${f}")"
}
