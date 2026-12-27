#!/usr/bin/env bash
# PR の変更パスから、ci.yml で走らせる自己テストの job を決める。判定できないときは全部を対象にする。
# 部品と変更パスの対応は下の MAP が唯一の定義（job ID は ci.yml の job ID と一致させる）。
# bash 3.2 互換。jq / python は使わない。ログと output にファイル名を出さない。
#
# 入力（環境変数）: EVENT_NAME / EXPECTED_SHA / PR_HEAD_SHA / GITHUB_OUTPUT / RUNNER_TEMP
# 引数: --list-ids で MAP の job ID を 1 行ずつ出して終了する
# 出力（$GITHUB_OUTPUT）: 各 job ID の true / false、reason、skipped（false の job ID を改行区切り）
set -euo pipefail
export LC_ALL=C
for name in $(compgen -e); do
  case "${name}" in
    GIT_*) unset "${name}" ;;
  esac
done
export GIT_NO_REPLACE_OBJECTS=1
export GIT_GRAFT_FILE=/dev/null

# 書式: job ID<TAB>パターン。`dir/**` は配下すべて、それ以外は完全一致
readonly TAB=$'\t'
readonly MAP="ai-review-scripts-test${TAB}ai-review/scripts/**
ai-review-scripts-test${TAB}.github/workflows/ai-review.yml
ai-review-scripts-test${TAB}.github/workflows/ai-review-multi.yml
ai-review-scripts-test${TAB}.github/workflows/ai-review-scripts-test.yml
changed-paths-test${TAB}changed-paths/**
changed-paths-test${TAB}.github/workflows/changed-paths-test.yml
ci-complete-test${TAB}ci-complete/**
ci-complete-test${TAB}.github/workflows/ci-complete-test.yml
crates-release-test${TAB}crates-release/**
crates-release-test${TAB}.github/workflows/crates-release.yml
crates-release-test${TAB}.github/workflows/crates-release-test.yml
lint-docs-test${TAB}lint-docs/**
lint-docs-test${TAB}.github/workflows/lint-docs.yml
lint-docs-test${TAB}.github/workflows/lint-docs-test.yml
main-red-issue-test${TAB}main-red-issue/**
main-red-issue-test${TAB}.github/workflows/main-red-issue-test.yml
move-latest-tag-test${TAB}move-latest-tag/**
move-latest-tag-test${TAB}.github/workflows/move-latest-tag-test.yml
move-latest-tag-test${TAB}.github/workflows/move-latest-tag.yml
rust-affected-test${TAB}rust-affected/**
rust-affected-test${TAB}changed-paths/changed-paths.sh
rust-affected-test${TAB}.github/workflows/rust-affected-test.yml
rust-base-ci-test${TAB}rust-base-ci/**
rust-base-ci-test${TAB}cargo-tool-install/**
rust-base-ci-test${TAB}.github/workflows/rust-base-ci.yml
rust-base-ci-test${TAB}.github/workflows/rust-base-ci-test.yml
secret-scan-test${TAB}secret-scan/**
secret-scan-test${TAB}.github/workflows/secret-scan.yml
secret-scan-test${TAB}.github/workflows/secret-scan-test.yml
skills-update-test${TAB}skills-update/**
skills-update-test${TAB}.github/workflows/update-external.yml
skills-update-test${TAB}.github/workflows/skills-update-test.yml
validate-manifests-test${TAB}scripts/**
validate-manifests-test${TAB}.github/workflows/validate-manifests-test.yml"

# この判定自体の変更は全部を対象にする
readonly JUDGE_PREFIX='.github/ci'
readonly JUDGE_FILE='.github/workflows/ci.yml'

readonly SHA_RE='^([0-9a-f]{40}|[0-9a-f]{64})$'
readonly OID='[0-9a-f]{40,64}'
readonly PARENTS_RE="^(${OID}) (${OID}) (${OID})\$"
# 終端マーカーは `/` で始める。git の相対パスの出力は `/` で始まらないので、実在するファイル名と衝突しない
readonly END_MARK='/select-tests:end'

# 重複を除いた job ID（MAP の出現順）
ids=()
while IFS="${TAB}" read -r id _pat; do
  case " ${ids[*]-} " in
    *" ${id} "*) ;;
    *) ids[${#ids[@]}]=${id} ;;
  esac
done <<< "${MAP}"

if [ "${1:-}" = "--list-ids" ]; then
  printf '%s\n' "${ids[@]}"
  exit 0
fi

: "${GITHUB_OUTPUT:?GITHUB_OUTPUT is required}"

diff_file=""
# shellcheck disable=SC2329 # EXIT trap から呼ぶ
cleanup() {
  [ -z "${diff_file}" ] || rm -f -- "${diff_file}" 2> /dev/null || true
}
trap cleanup EXIT

# selected は改行で囲んだ対象の job ID。output を書けなければ exit 1（ジョブが失敗する）
finish() {
  local reason=$1 selected=$2 id value skipped="" out="" delim
  for id in "${ids[@]}"; do
    case "${selected}" in
      *$'\n'"${id}"$'\n'*) value=true ;;
      *)
        value=false
        skipped="${skipped:+${skipped}$'\n'}${id}"
        ;;
    esac
    out="${out}${id}=${value}"$'\n'
    printf 'select-tests: %s=%s\n' "${id}" "${value}" || true
  done
  delim="EOF_$(od -An -N8 -tx1 /dev/urandom 2> /dev/null | tr -d ' \n')_${RANDOM}"
  {
    printf '%s' "${out}"
    printf 'reason=%s\n' "${reason}"
    printf 'skipped<<%s\n' "${delim}"
    [ -z "${skipped}" ] || printf '%s\n' "${skipped}"
    printf '%s\n' "${delim}"
  } >> "${GITHUB_OUTPUT}" || exit 1
  printf 'select-tests: reason=%s\n' "${reason}" || true
  exit 0
}

all_selected=$'\n'
for id in "${ids[@]}"; do
  all_selected="${all_selected}${id}"$'\n'
done
all() { finish "$1" "${all_selected}"; }

# MAP の形を検査する（誤りはジョブを失敗させる）。`**` は末尾の `/**` だけ許す
while IFS="${TAB}" read -r id pat; do
  base_pat=${pat}
  case "${pat}" in
    */'**') base_pat=${pat%'/**'} ;;
  esac
  case "${base_pat}" in
    *'*'* | *'?'* | *'['*)
      echo "::error::select-tests: MAP の形が不正"
      exit 1
      ;;
  esac
done <<< "${MAP}"

[ "${EVENT_NAME:-}" = "pull_request" ] || all not-pull-request

temp_dir=${RUNNER_TEMP:-}
if [ -z "${temp_dir}" ] || [ ! -d "${temp_dir}" ]; then
  all diff-failed
fi

[[ "${EXPECTED_SHA:-}" =~ ${SHA_RE} ]] || all unverified-diff
[[ "${PR_HEAD_SHA:-}" =~ ${SHA_RE} ]] || all unverified-diff
head=$(git rev-parse --verify --quiet 'HEAD^{commit}' 2> /dev/null) || all unverified-diff
[ "${head}" = "${EXPECTED_SHA}" ] || all unverified-diff
parents=$(git rev-list --parents -n 1 "${head}" -- 2> /dev/null) || all unverified-diff
[[ "${parents}" =~ ${PARENTS_RE} ]] || all unverified-diff
base=${BASH_REMATCH[2]}
if [ "${BASH_REMATCH[1]}" != "${head}" ] || [ "${BASH_REMATCH[3]}" != "${PR_HEAD_SHA}" ]; then
  all unverified-diff
fi

diff_file=$(mktemp "${temp_dir%/}/select-tests-diff.XXXXXX") || all diff-failed
git diff --name-only --no-renames --no-relative --no-ext-diff -z "${base}" "${head}" -- \
  > "${diff_file}" 2> /dev/null || all diff-failed
# 終端マーカーまで読めたときだけ読み切ったとみなす
printf '%s\0' "${END_MARK}" >> "${diff_file}" || all diff-failed

selected=$'\n'
count=0
ended=0
exec 4< "${diff_file}" || all diff-failed
while IFS= read -r -d '' p <&4; do
  if [ "${p}" = "${END_MARK}" ]; then
    ended=1
    break
  fi
  count=$((count + 1))
  case "${p}" in
    "${JUDGE_PREFIX}"/* | "${JUDGE_FILE}") all judge-changed ;;
  esac
  while IFS="${TAB}" read -r id pat; do
    hit=0
    case "${pat}" in
      */'**')
        prefix=${pat%'**'}
        case "${p}" in "${prefix}"*) hit=1 ;; esac
        ;;
      *)
        [ "${p}" != "${pat}" ] || hit=1
        ;;
    esac
    if [ "${hit}" = 1 ]; then
      case "${selected}" in
        *$'\n'"${id}"$'\n'*) ;;
        *) selected="${selected}${id}"$'\n' ;;
      esac
    fi
  done <<< "${MAP}"
done
exec 4<&-
[ "${ended}" = 1 ] || all diff-failed
[ "${count}" -gt 0 ] || all no-changes
finish selected "${selected}"
