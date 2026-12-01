#!/usr/bin/env bash
# 走査対象の commit を、作業ツリーを展開せずにオブジェクトだけ取得する（secret-scan の reusable workflow が使う）。
# actions/checkout は使わない（コミットの件名・ファイルのパスがログへ出るため）。
#
# 使い方: fetch.sh --url <repository-url> --dir <new-dir> <commit-sha>...
#   --url  取得元（https:// または file://）。https のときだけ、環境変数 SECRET_SCAN_TOKEN が空でなければ
#          そのトークンを Authorization ヘッダーとして git に渡す（空なら匿名）
#   --dir  作るディレクトリ（存在しないこと）。ここに git init し、各 commit を refs/secret-scan/<n> として取得する
# トークンはコマンドライン引数・remote URL・.git/config に書かない（git の環境変数 GIT_CONFIG_* でこの取得の
# 1 回の git にだけ渡す）。ログにも出さない（GitHub Actions では ::add-mask:: で伏せる）。
# 終了コード: 0 = すべて取得できた / 2 = 取得できない（固定の文言だけを出す。fail-closed）。
set -euo pipefail
unset CDPATH
set -E
trap 'echo "secret-scan-fetch: internal error; aborting" >&2; exit 2' ERR
# bash 3.2 はコマンド置換の中でも ERR の trap を実行する（失敗を || で受けても内部エラーの文言が出る）ため、
# 失敗し得るコマンド置換は先頭で trap - ERR を置く。

# トークンは最初に受け取り、環境から外す（以降に起動する子プロセスへ継がせない）。
token="${SECRET_SCAN_TOKEN:-}"
unset SECRET_SCAN_TOKEN

usage() {
  echo "usage: fetch.sh --url <repository-url> --dir <new-dir> <commit-sha>..." >&2
  exit 2
}
fail() {
  echo "secret-scan-fetch: failed to fetch the scan targets" >&2
  exit 2
}

url=""
dir=""
shas=()
n=0
while [ "$#" -gt 0 ]; do
  case "$1" in
    --url)
      [ "$#" -ge 2 ] || usage
      url="$2"
      shift 2
      ;;
    --dir)
      [ "$#" -ge 2 ] || usage
      dir="$2"
      shift 2
      ;;
    -*) usage ;;
    *)
      [[ "$1" =~ ^[0-9a-f]{40}$ ]] || usage
      shas+=("$1")
      n=$((n + 1))
      shift
      ;;
  esac
done
[ -n "${url}" ] && [ -n "${dir}" ] && [ "${n}" -gt 0 ] || usage

for _c in git base64 tr; do
  command -v "${_c}" > /dev/null 2>&1 || {
    echo "secret-scan-fetch: required command not found on PATH: ${_c}" >&2
    exit 2
  }
done
unset _c

# 取得元は https と file（試験用）だけ。それ以外の transport（ext:: など）は使わせない。
auth_key=""
case "${url}" in
  https://*)
    host="${url#https://}"
    host="${host%%/*}"
    [[ "${host}" =~ ^[A-Za-z0-9.-]+(:[0-9]+)?$ ]] || usage
    auth_key="http.https://${host}/.extraheader"
    ;;
  file:///*) ;;
  *) usage ;;
esac

# 呼び出し元の GIT_* とシステム・グローバルの設定（資格情報ヘルパー・stale な extraheader を含む）を読まない。
for _v in $(compgen -e); do
  case "${_v}" in
    GIT_*) unset "${_v}" ;;
  esac
done
unset _v
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_ATTR_NOSYSTEM=1 GIT_TERMINAL_PROMPT=0 GIT_NO_REPLACE_OBJECTS=1
g() {
  git -c core.hooksPath=/dev/null -c core.fsmonitor=false -c gc.auto=0 -c maintenance.auto=false "$@"
}

[ ! -e "${dir}" ] && [ ! -L "${dir}" ] || fail
g init -q "${dir}" > /dev/null 2>&1 || fail

refspecs=()
i=0
for sha in "${shas[@]}"; do
  i=$((i + 1))
  refspecs+=("${sha}:refs/secret-scan/${i}")
done

fetch() {
  g -C "${dir}" -c transfer.fsckObjects=true -c protocol.allow=never -c protocol.https.allow=always \
    -c protocol.file.allow=always fetch --quiet --no-tags --no-write-fetch-head --depth=1 -- "${url}" "${refspecs[@]}"
}
fetch_rc=0
if [ -n "${token}" ] && [ -n "${auth_key}" ]; then
  # base64 は改行を入れる実装があるので取り除く。値は表に出さない。
  if ! basic="$(trap - ERR; printf 'x-access-token:%s' "${token}" | base64 | tr -d '\n')" || [ -z "${basic}" ]; then
    fail
  fi
  if [ "${GITHUB_ACTIONS:-}" = "true" ]; then
    echo "::add-mask::${basic}"
  fi
  GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0="${auth_key}" GIT_CONFIG_VALUE_0="AUTHORIZATION: basic ${basic}" \
    fetch > /dev/null 2>&1 || fetch_rc=$?
  basic=""
else
  fetch > /dev/null 2>&1 || fetch_rc=$?
fi
token=""
[ "${fetch_rc}" -eq 0 ] || fail

# 取得した ref が指定どおりの commit を指すことを確かめる。
i=0
for sha in "${shas[@]}"; do
  i=$((i + 1))
  got="$(trap - ERR; g -C "${dir}" rev-parse --verify --quiet "refs/secret-scan/${i}^{commit}" 2> /dev/null)" || fail
  [ "${got}" = "${sha}" ] || fail
done
echo "secret-scan-fetch: fetched ${n} commit(s)"
