#!/usr/bin/env bash
# CI の入口: 陰性対照（canary.sh）で検出器が動くことを確かめてから、指定した commit をそれぞれ走査する
# （secret-scan の reusable workflow と composite action が使う）。
#
# 使い方: ci.sh --repo <dir> [--exclude-from <file>] <label>=<revision>...
#   <label>     ログに出す名前（英小文字・数字・`-`。例: head・merge-result・commit）
#   <revision>  走査する commit（SHA・HEAD など）。同じ commit に解決されるものは 1 回だけ走査する
# 出力は固定の文言・規則 ID ごとの件数・commit の SHA だけ（値・パス・コミットの件名を出さない）。
# 1 つが失敗しても残りを走査し、両方の結果をログに残す。
# 終了コード: 0 = すべて検出なし / 1 = どれかで検出（検査不能が無い） / 2 = どれかで検査不能（陰性対照の失敗を含む）。
set -euo pipefail
unset CDPATH
set -E
trap 'echo "secret-scan-ci: internal error; aborting" >&2; exit 2' ERR
# bash 3.2 はコマンド置換の中でも ERR の trap を実行する（失敗を || で受けても内部エラーの文言が出る）ため、
# 失敗し得るコマンド置換は先頭で trap - ERR を置く。

usage() {
  echo "usage: ci.sh --repo <dir> [--exclude-from <file>] <label>=<revision>..." >&2
  exit 2
}

_src="${BASH_SOURCE[0]}"
case "${_src}" in
  */*) _src_dir="${_src%/*}" ;;
  *) _src_dir="." ;;
esac
[ -n "${_src_dir}" ] || _src_dir="/"
DIR="$(trap - ERR; cd -- "${_src_dir}" && pwd)" || {
  echo "secret-scan-ci: cannot resolve the script directory" >&2
  exit 2
}
unset _src _src_dir

repo=""
exclude_from=""
n=0
labels=()
revs=()
while [ "$#" -gt 0 ]; do
  case "$1" in
    --repo)
      [ "$#" -ge 2 ] || usage
      repo="$2"
      shift 2
      ;;
    --exclude-from)
      [ "$#" -ge 2 ] || usage
      exclude_from="$2"
      shift 2
      ;;
    -*) usage ;;
    *=*)
      label="${1%%=*}"
      rev="${1#*=}"
      [[ "${label}" =~ ^[a-z0-9][a-z0-9-]*$ ]] || usage
      [ -n "${rev}" ] || usage
      labels+=("${label}")
      revs+=("${rev}")
      n=$((n + 1))
      shift
      ;;
    *) usage ;;
  esac
done
# bash 3.2 は set -u の下で空配列の長さの参照が落ちるので、件数は n で数える
[ -n "${repo}" ] && [ "${n}" -gt 0 ] || usage

for _v in $(compgen -e); do
  case "${_v}" in
    GIT_*) unset "${_v}" ;;
  esac
done
unset _v
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_ATTR_NOSYSTEM=1 GIT_NO_REPLACE_OBJECTS=1

# 1. 陰性対照。検出器が常に合格する壊れ方（fail-open）なら、走査の結果を信用できないので 2 で止める。
canary_rc=0
"${BASH}" "${DIR}/canary.sh" || canary_rc=$?
if [ "${canary_rc}" -ne 0 ]; then
  echo "secret-scan-ci: the canary failed; the scanner cannot be trusted" >&2
  exit 2
fi

# 2. 各 commit の走査。commit の SHA を解決して重複を除く（解決できないものは検出器が 2 を返す）。
worst=0
scanned=" "
i=0
while [ "${i}" -lt "${n}" ]; do
  label="${labels[i]}"
  rev="${revs[i]}"
  i=$((i + 1))
  sha=""
  case "${rev}" in
    -*) ;;
    *) sha="$(trap - ERR; git -c core.hooksPath=/dev/null -C "${repo}" rev-parse --verify --quiet --end-of-options "${rev}^{commit}" 2> /dev/null)" || sha="" ;;
  esac
  if [[ "${sha}" =~ ^[0-9a-f]{40}([0-9a-f]{24})?$ ]]; then
    if [[ "${scanned}" == *" ${sha} "* ]]; then
      echo "secret-scan-ci: ${label}: ${sha} is the same commit as an earlier target; already scanned"
      continue
    fi
    scanned="${scanned}${sha} "
    echo "secret-scan-ci: scanning ${label}: ${sha}"
    target="${sha}"
  else
    echo "secret-scan-ci: scanning ${label}: (unresolved)"
    target="${rev}"
  fi
  rc=0
  if [ -n "${exclude_from}" ]; then
    "${BASH}" "${DIR}/secret-scan.sh" --repo "${repo}" --exclude-from "${exclude_from}" "${target}" || rc=$?
  else
    "${BASH}" "${DIR}/secret-scan.sh" --repo "${repo}" "${target}" || rc=$?
  fi
  case "${rc}" in
    0) echo "secret-scan-ci: ${label}: no findings" ;;
    1)
      echo "secret-scan-ci: ${label}: findings detected" >&2
      [ "${worst}" -ge 1 ] || worst=1
      ;;
    *)
      echo "secret-scan-ci: ${label}: the scan could not complete" >&2
      worst=2
      ;;
  esac
done

case "${worst}" in
  0) echo "secret-scan-ci: result: no findings" ;;
  1) echo "secret-scan-ci: result: findings detected (values and file paths are not shown; scan the commit in a private terminal with secret-scan.sh --show-paths)" >&2 ;;
  *) echo "secret-scan-ci: result: the scan could not complete" >&2 ;;
esac
exit "${worst}"
