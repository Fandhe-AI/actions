#!/usr/bin/env bash
# 変更ファイルから、再テストする crate（`cargo test` の `-p` の並び）を求める。
# 判断できないときは必ず全体実行（scope が空）に倒す。テストすべき crate を落とすのが最も重い誤り。
# bash 3.2 互換。cargo・git・jq（1.6 以上）と基本コマンドだけを使う。cargo は --offline で呼ぶ
# （指定のツールチェーンが無いときに rustup が取得しうるので、導入は呼び出し側が先に済ませる）。
#
# 入力（環境変数）:
#   CODE_FILES     changed-paths の code-files（1 行 1 パスの一覧ファイル。パスはリポジトリのルートからの相対）
#   MANIFEST_PATH  対象の workspace の Cargo.toml（既定 Cargo.toml。作業ディレクトリからの相対か絶対）
#   MAX_PERCENT    影響を受ける crate がこの割合（%）以上なら全体実行（0〜100 の整数。既定 70）
#   作業ディレクトリは changed-paths を実行したリポジトリの中であること
#
# 出力（標準出力に次の 4 行だけ。値は検証済みの文字だけで、$GITHUB_OUTPUT へそのまま書ける形）:
#   scope=-p a -p b     crate 名の昇順。空は全体実行（--workspace）
#   reason=<固定の語彙>  scope があるときは必ず scoped。語彙は is_full_reason の説明を参照
#   affected-count=<n>  再テストする crate の数（求める前に全体実行と決めたときは空）
#   member-count=<n>    workspace の member の数（同上）
# 全体実行も内部エラーも終了コードは 0。0 以外で終わるか 4 行が揃わないとき、呼び出し側は全体実行として扱う。
#
# 対象外（呼び出し側が先に判定する）: イベントの種類、Cargo.lock・ツールチェーン・.cargo などの変更、
# [patch] / [replace] / paths による差し替え、依存グラフに現れない入力（別の crate のファイルの include など）。
# Windows は cargo が返すパスの形が違うので常に全体実行（metadata-invalid など）になる。
set -euo pipefail
export LC_ALL=C
unset CDPATH
# 残った git の環境変数でリポジトリのルートがぶれないようにする（GITHUB_* は対象外）
for name in $(compgen -e); do
  case "${name}" in
    GIT_*) unset "${name}" ;;
  esac
done
shopt -u nocasematch

readonly PERCENT_RE='^(0|[1-9][0-9]?|100)$'
readonly SCOPE_RE='^-p [A-Za-z0-9_][A-Za-z0-9_-]*( -p [A-Za-z0-9_][A-Za-z0-9_-]*)*$'
readonly COUNT_RE='^[1-9][0-9]*$'
readonly END_MARK=':rust-affected:end'

work_dir=""
emitted=0

emit() {
  emitted=1
  printf 'scope=%s\nreason=%s\naffected-count=%s\nmember-count=%s\n' "$1" "$2" "$3" "$4"
}

# 想定外の終了（set -e・set -u）も全体実行にする。後片付けはベストエフォート
# shellcheck disable=SC2329 # EXIT trap から呼ぶ
on_exit() {
  local status=$?
  set +e
  [ -z "${work_dir}" ] || rm -rf -- "${work_dir}" 2> /dev/null
  if [ "${emitted}" = 0 ]; then
    emit "" internal-error "" "" || exit 1
    exit 0
  fi
  exit "${status}"
}
trap on_exit EXIT

# 出力はここで 1 回だけ行う。書けなければ失敗で終わる
finish() { # 理由 [scope 再テストする crate の数 member の数]
  emit "${2:-}" "$1" "${3:-}" "${4:-}" || exit 1
  exit 0
}

# affected.jq が返してよい全体実行の理由。この他に本ファイルが no-code-files・invalid-code-files・
# unsafe-path・invalid-max-percent・missing-tool・invalid-manifest-path・repo-root-failed・
# manifest-changed・special-file・metadata-failed・graph-failed・internal-error を返す
is_full_reason() {
  case "$1" in
    metadata-invalid | invalid-crate-name | ambiguous-crate-name | unmapped-path | max-percent) return 0 ;;
  esac
  return 1
}

# パスの変更が Cargo.toml か（大文字小文字を区別しないファイルシステムでは綴り違いも同じファイルになる）
is_manifest() {
  local rc=1
  shopt -s nocasematch
  case "$1" in
    Cargo.toml | */Cargo.toml) rc=0 ;;
  esac
  shopt -u nocasematch
  return "${rc}"
}

# パスに最も近い Cargo.toml のあるディレクトリ（ルートは空）を nearest に入れる。member の中にある member でない
# パッケージ（exclude したもの・fixture など）のファイルを、外側の member に対応づけないために使う
find_nearest_manifest() {
  nearest=$1
  while :; do
    case "${nearest}" in
      */*) nearest=${nearest%/*} ;;
      *) nearest="" ;;
    esac
    local file="${root}/${nearest:+${nearest}/}Cargo.toml"
    if [ -e "${file}" ] || [ -L "${file}" ] || [ -z "${nearest}" ]; then
      return 0
    fi
  done
}

max_percent=${MAX_PERCENT:-70}
[[ "${max_percent}" =~ ${PERCENT_RE} ]] || finish invalid-max-percent

# changed-paths が全体実行を返したとき code-files は空
[ -n "${CODE_FILES:-}" ] || finish no-code-files
{ [ -f "${CODE_FILES}" ] && [ -r "${CODE_FILES}" ]; } || finish invalid-code-files

for name in cargo git jq mktemp cat tr tail dirname; do
  command -v "${name}" > /dev/null 2>&1 || finish missing-tool
done

work_dir=$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/rust-affected.XXXXXX" 2> /dev/null) || finish internal-error
here=$(cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")" 2> /dev/null && pwd -P) || finish internal-error

# 一覧は写しを取り、以降は写しだけを読む。許可した文字（changed-paths と同じ）と改行以外を 1 文字でも
# 含むか、空か、最後の行が改行で終わらない（途中で切れた）一覧は使わない
cat < "${CODE_FILES}" > "${work_dir}/list" 2> /dev/null || finish invalid-code-files
tr -d 'A-Za-z0-9._/+@ \n-' < "${work_dir}/list" > "${work_dir}/unsafe" || finish internal-error
[ ! -s "${work_dir}/unsafe" ] || finish unsafe-path
last_byte=$(tail -c 1 < "${work_dir}/list" && printf x) || finish internal-error
[ "${last_byte}" = $'\n'x ] || finish invalid-code-files
# read は EOF と読み取りエラーを区別できないので、パスになりえない終端の行まで読めたときだけ読み切ったとみなす
printf '%s\n' "${END_MARK}" >> "${work_dir}/list" || finish internal-error

# cargo は渡した綴りの絶対パスを返すので、リポジトリのルートと manifest をどちらも実体のパスに揃える
root=$(git rev-parse --show-toplevel 2> /dev/null) || finish repo-root-failed
case "${root}" in
  /*) ;;
  *) finish repo-root-failed ;;
esac
root=$(cd -P -- "${root}" 2> /dev/null && pwd -P) || finish repo-root-failed
[[ "${root}" != *[[:cntrl:]]* ]] || finish repo-root-failed

manifest=${MANIFEST_PATH:-Cargo.toml}
case "${manifest}" in
  /*) ;;
  *) manifest=./${manifest} ;;
esac
[ "${manifest##*/}" = Cargo.toml ] && [ -f "${manifest}" ] || finish invalid-manifest-path
manifest_dir=$(cd -P -- "${manifest%/*}/" 2> /dev/null && pwd -P) || finish invalid-manifest-path

# 入力は fd で明示的に開く（ループへのリダイレクトの失敗は set -e で途中で終わるため）
exec 4< "${work_dir}/list" || finish internal-error
exec 5> "${work_dir}/changed" || finish internal-error
ended=0
while IFS= read -r path <&4; do
  [ "${ended}" = 0 ] || finish internal-error
  if [ "${path}" = "${END_MARK}" ]; then
    ended=1
    continue
  fi
  # 空・絶対パス・空のセグメントと、`.` か空白で終わるセグメント（`.` と `..` を含む）は使わない
  case "/${path}/" in
    *//* | *./* | *' /'*) finish unsafe-path ;;
  esac
  # グラフは変更後の manifest からしか求められないので、manifest が変わったら信用しない
  if is_manifest "${path}"; then
    finish manifest-changed
  fi
  # 通常ファイルか、削除されて無いものだけを扱う（submodule・symlink・ディレクトリに変わったパスは扱わない）
  if [ -L "${root}/${path}" ] || { [ -e "${root}/${path}" ] && [ ! -f "${root}/${path}" ]; }; then
    finish special-file
  fi
  find_nearest_manifest "${path}"
  printf '%s\t%s\n' "${nearest}" "${path}" >&5 || finish internal-error
done
exec 4<&- || finish internal-error
exec 5>&- || finish internal-error
[ "${ended}" = 1 ] || finish internal-error

# cargo と jq のエラー出力には Cargo.toml の中身が出る（workflow command になりうる）ので捨てる
cargo metadata --no-deps --format-version 1 --offline --manifest-path "${manifest_dir%/}/Cargo.toml" \
  < /dev/null > "${work_dir}/metadata.json" 2> /dev/null || finish metadata-failed
result=$(jq -rs --arg root "${root}" --argjson max "${max_percent}" --rawfile changed "${work_dir}/changed" \
  -f "${here}/affected.jq" < "${work_dir}/metadata.json" 2> /dev/null) || finish graph-failed

# 結果は「理由|再テストする crate の数|member の数|scope」の 1 行。形を確かめたものだけを出力する
[[ "${result}" != *$'\n'* ]] || finish graph-failed
IFS='|' read -r reason affected members scope extra <<< "${result}" || finish graph-failed
[ -z "${extra}" ] || finish graph-failed
for name in "${affected}" "${members}"; do
  [ -z "${name}" ] || [[ "${name}" =~ ${COUNT_RE} ]] || finish graph-failed
done
if [ "${reason}" = scoped ]; then
  [ -n "${affected}" ] && [ -n "${members}" ] && [[ "${scope}" =~ ${SCOPE_RE} ]] || finish graph-failed
else
  is_full_reason "${reason}" && [ -z "${scope}" ] || finish graph-failed
fi
finish "${reason}" "${scope}" "${affected}" "${members}"
