#!/usr/bin/env bash
# select-tests.sh の回帰テスト。一時ディレクトリに base・PR head・マージ結果を持つ git リポジトリを作って検査する。
# 使い方: test.sh <検査対象の bash> <select-tests.sh> <リポジトリのルート>
set -euo pipefail
export LC_ALL=C

BASH_BIN=$1
SCRIPT=$(cd "$(dirname "$2")" && pwd)/$(basename "$2")
ROOT=$3

work=$(mktemp -d)
trap 'rm -rf "${work}"' EXIT
fail=0
total=0

ids=()
while IFS= read -r line; do ids[${#ids[@]}]=${line}; done < <("${BASH_BIN}" "${SCRIPT}" --list-ids)

export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com

# 初期状態の base に、PR 側で変更するファイルを作る。引数はパス（先頭の `-` は削除、それ以外は追加か変更）
# 結果は repo/ に作り、マージ結果の HEAD を EXPECTED、PR の head を PRHEAD に入れる
build_repo() {
  local repo=${work}/repo p
  rm -rf "${repo}"
  mkdir -p "${repo}"
  (
    cd "${repo}"
    git init -q -b main .
    echo base > base.txt
    for p in "$@"; do
      case "${p}" in
        -*)
          mkdir -p "$(dirname "${p#-}")"
          echo old > "${p#-}"
          ;;
      esac
    done
    git add -A
    git commit -q -m base
    git checkout -q -b pr
    for p in "$@"; do
      case "${p}" in
        -*) git rm -q -- "${p#-}" ;;
        *)
          mkdir -p "$(dirname "${p}")"
          echo new > "${p}"
          ;;
      esac
    done
    git add -A
    git commit -q --allow-empty -m pr
    git checkout -q main
    echo other > other.txt
    git add -A
    git commit -q -m main-advance
    git merge -q --no-ff -m merge pr
  )
  EXPECTED=$(git -C "${repo}" rev-parse HEAD)
  PRHEAD=$(git -C "${repo}" rev-parse pr)
}

# run_select <event> <expected> <prhead> [repo dir]: 出力を ${work}/out に書く
run_select() {
  local repo=${4:-${work}/repo}
  : > "${work}/out"
  (
    cd "${repo}"
    EVENT_NAME=$1 EXPECTED_SHA=$2 PR_HEAD_SHA=$3 GITHUB_OUTPUT=${work}/out RUNNER_TEMP=${work} \
      "${BASH_BIN}" "${SCRIPT}" > "${work}/log" 2>&1
  )
}

# out の job ID の値を取り出す
value_of() { sed -n "s/^$1=//p" "${work}/out" | head -n 1; }
skipped_ids() { awk '/^skipped<</{f=1;next} f&&/^EOF_/{f=0} f' "${work}/out"; }

# check <名前> <期待する true の job ID（空白区切り。"ALL" は全部）> <期待する reason>
check() {
  local name=$1 want=$2 reason=$3 id exp got bad=0 n_skip=0
  total=$((total + 1))
  for id in "${ids[@]}"; do
    if [ "${want}" = ALL ]; then
      exp=true
    else
      case " ${want} " in *" ${id} "*) exp=true ;; *) exp=false ;; esac
    fi
    got=$(value_of "${id}")
    [ "${got}" = "${exp}" ] || bad=1
    [ "${exp}" = true ] || n_skip=$((n_skip + 1))
  done
  [ "$(value_of reason)" = "${reason}" ] || bad=1
  [ "$(skipped_ids | grep -c .)" = "${n_skip}" ] || bad=1
  if grep -q 'skipped<<' "${work}/out" && [ "${bad}" = 0 ]; then
    echo "ok   ${name}"
  else
    echo "FAIL ${name}"
    sed 's/^/     /' "${work}/out"
    fail=$((fail + 1))
  fi
}

# 1 つのパスを変えたとき、期待する job だけが true になる
path_case() {
  local want=$1 p=$2
  build_repo "${p}"
  run_select pull_request "${EXPECTED}" "${PRHEAD}"
  check "path ${want:-none}" "${want}" selected
}

# 出力にファイル名が出ない
no_leak() {
  total=$((total + 1))
  if grep -q "$1" "${work}/out" "${work}/log"; then
    echo "FAIL ${2} (ファイル名が出力に出た)"
    fail=$((fail + 1))
  else
    echo "ok   ${2}"
  fi
}

# --- 対応表の各パターン ---
path_case "ai-review-scripts-test" ai-review/scripts/deep/dir/a.sh
path_case "ai-review-scripts-test" .github/workflows/ai-review.yml
path_case "ai-review-scripts-test" .github/workflows/ai-review-multi.yml
path_case "ai-review-scripts-test" .github/workflows/ai-review-scripts-test.yml
path_case "changed-paths-test" changed-paths/README.md
path_case "changed-paths-test" .github/workflows/changed-paths-test.yml
path_case "changed-paths-test rust-affected-test" changed-paths/changed-paths.sh
path_case "ci-complete-test" ci-complete/action.yml
path_case "ci-complete-test" .github/workflows/ci-complete-test.yml
path_case "crates-release-test" crates-release/x/y/z.txt
path_case "crates-release-test" .github/workflows/crates-release.yml
path_case "crates-release-test" .github/workflows/crates-release-test.yml
path_case "lint-docs-test" lint-docs/a/b
path_case "lint-docs-test" .github/workflows/lint-docs.yml
path_case "lint-docs-test" .github/workflows/lint-docs-test.yml
path_case "main-red-issue-test" main-red-issue/action.yml
path_case "main-red-issue-test" .github/workflows/main-red-issue-test.yml
path_case "move-latest-tag-test" move-latest-tag/a
path_case "move-latest-tag-test" .github/workflows/move-latest-tag-test.yml
path_case "move-latest-tag-test" .github/workflows/move-latest-tag.yml
path_case "rust-affected-test" rust-affected/a/b
path_case "rust-affected-test" .github/workflows/rust-affected-test.yml
path_case "rust-base-ci-test" rust-base-ci/a
path_case "rust-base-ci-test" .github/workflows/rust-base-ci.yml
path_case "rust-base-ci-test" .github/workflows/rust-base-ci-test.yml
path_case "secret-scan-test" secret-scan/a/b
path_case "secret-scan-test" .github/workflows/secret-scan.yml
path_case "secret-scan-test" .github/workflows/secret-scan-test.yml
path_case "skills-update-test" skills-update/action.yml
path_case "skills-update-test" .github/workflows/update-external.yml
path_case "skills-update-test" .github/workflows/skills-update-test.yml
path_case "validate-manifests-test" scripts/a/b.py
path_case "validate-manifests-test" .github/workflows/validate-manifests-test.yml

# 削除したファイルも対象になる
build_repo -lint-docs/deep/gone.md
run_select pull_request "${EXPECTED}" "${PRHEAD}"
check "deleted file" "lint-docs-test" selected

# 複数部品
build_repo lint-docs/a secret-scan/b
run_select pull_request "${EXPECTED}" "${PRHEAD}"
check "multiple" "lint-docs-test secret-scan-test" selected

# 一致してはいけないもの（全部 false で skipped に全件が並ぶ）
for p in lint-docsx/a ai-review/README.md .github/workflows/ai-review-self.yml README.md \
  .github/workflows/validate-manifests.yml scripts-extra/a; do
  build_repo "${p}"
  run_select pull_request "${EXPECTED}" "${PRHEAD}"
  check "no match ${p}" "" selected
done

# --- 判定不能は全部を対象にする ---
build_repo lint-docs/a
run_select push "${EXPECTED}" "${PRHEAD}"
check "event push" ALL not-pull-request

run_select pull_request "$(printf 'a%.0s' $(seq 1 40))" "${PRHEAD}"
check "head mismatch" ALL unverified-diff

run_select pull_request "${EXPECTED}" "$(printf 'b%.0s' $(seq 1 40))"
check "second parent mismatch" ALL unverified-diff

run_select pull_request "xyz" "${PRHEAD}"
check "bad expected sha" ALL unverified-diff

run_select pull_request "${EXPECTED}" "NOTASHA"
check "bad pr head sha" ALL unverified-diff

# 親が 1 つ（fetch-depth 1 相当）
(
  cd "${work}/repo"
  git checkout -q pr
  git checkout -q -b single
)
single=$(git -C "${work}/repo" rev-parse single)
run_select pull_request "${single}" "${PRHEAD}"
check "single parent" ALL unverified-diff

# 差分 0 件
build_repo
run_select pull_request "${EXPECTED}" "${PRHEAD}"
check "no changes" ALL no-changes

# git リポジトリでない場所
mkdir -p "${work}/nogit"
run_select pull_request "$(printf 'a%.0s' $(seq 1 40))" "$(printf 'b%.0s' $(seq 1 40))" "${work}/nogit"
check "not a git repo" ALL unverified-diff

# RUNNER_TEMP が使えない
build_repo lint-docs/a
: > "${work}/out"
(
  cd "${work}/repo"
  EVENT_NAME=pull_request EXPECTED_SHA=${EXPECTED} PR_HEAD_SHA=${PRHEAD} GITHUB_OUTPUT=${work}/out \
    RUNNER_TEMP=${work}/missing "${BASH_BIN}" "${SCRIPT}" > "${work}/log" 2>&1
)
check "bad runner temp" ALL diff-failed

# 判定そのものの変更
for p in .github/ci/select-tests.sh .github/ci/tests/test.sh .github/workflows/ci.yml; do
  build_repo "${p}"
  run_select pull_request "${EXPECTED}" "${PRHEAD}"
  check "judge changed ${p}" ALL judge-changed
done

# diff が失敗する（base のオブジェクトを壊す）
build_repo lint-docs/a
base_oid=$(git -C "${work}/repo" rev-parse "HEAD^1^{tree}")
rm -f "${work}/repo/.git/objects/${base_oid%"${base_oid#??}"}/${base_oid#??}"
run_select pull_request "${EXPECTED}" "${PRHEAD}" || true
check "diff failed" ALL diff-failed

# GITHUB_OUTPUT に書けないときはジョブを失敗させる
build_repo lint-docs/a
total=$((total + 1))
if (
  cd "${work}/repo"
  EVENT_NAME=pull_request EXPECTED_SHA=${EXPECTED} PR_HEAD_SHA=${PRHEAD} GITHUB_OUTPUT=${work}/nodir/out \
    RUNNER_TEMP=${work} "${BASH_BIN}" "${SCRIPT}" > "${work}/log" 2>&1
); then
  echo "FAIL output write failure should exit non-zero"
  fail=$((fail + 1))
else
  echo "ok   output write failure"
fi

# --- 特殊なパス ---
sp="we ird/na me[1]*?.txt"
build_repo "${sp}" "lint-docs/with space/a b.md"
run_select pull_request "${EXPECTED}" "${PRHEAD}"
check "special chars" "lint-docs-test" selected
no_leak "ird" "special path not leaked"

nl=$'dir/with\nnewline.txt'
build_repo "${nl}"
run_select pull_request "${EXPECTED}" "${PRHEAD}"
check "newline path" "" selected

build_repo 'scripts*/a' 'lint-docs[x]/a'
run_select pull_request "${EXPECTED}" "${PRHEAD}"
check "glob chars not expanded" "" selected

# --- 整合性 ---
total=$((total + 1))
want_ids=$(cd "${ROOT}/.github/workflows" && for f in *-test.yml; do echo "${f%.yml}"; done | sort)
have_ids=$(printf '%s\n' "${ids[@]}" | sort)
if [ "${want_ids}" = "${have_ids}" ]; then
  echo "ok   ids match *-test.yml"
else
  echo "FAIL ids differ from *-test.yml"
  diff <(printf '%s\n' "${want_ids}") <(printf '%s\n' "${have_ids}") || true
  fail=$((fail + 1))
fi

if [ -f "${ROOT}/.github/workflows/ci.yml" ]; then
  for id in "${ids[@]}"; do
    total=$((total + 1))
    if grep -qF "${id}: \${{ steps.select.outputs.${id} }}" "${ROOT}/.github/workflows/ci.yml"; then
      echo "ok   ci.yml output ${id}"
    else
      echo "FAIL ci.yml output ${id}"
      fail=$((fail + 1))
    fi
  done

  # 呼び出し・集約ジョブの整合（grep の行照合。needs は ci-complete の `      - <id>` 行）
  CI_YML="${ROOT}/.github/workflows/ci.yml"
  ok_if() { # name, grep -F/-x pattern args...
    local name=$1
    shift
    total=$((total + 1))
    if grep -q "$@" "${CI_YML}"; then
      echo "ok   ${name}"
    else
      echo "FAIL ${name}"
      fail=$((fail + 1))
    fi
  }
  for id in "${ids[@]}"; do
    ok_if "ci.yml calls ${id}" -xF "    uses: ./.github/workflows/${id}.yml"
    ok_if "ci.yml if for ${id}" -xF "    if: needs.changes.outputs.${id} != 'false'"
    ok_if "ci-complete needs ${id}" -xF "      - ${id}"
  done
  ok_if "ci-complete needs changes" -xF "      - changes"
  ok_if "ci-complete if always" -xF "    if: always()"
  ok_if "ci-complete allow-skipped" -F 'allow-skipped: ${{ needs.changes.outputs.skipped }}'

  total=$((total + 1))
  if grep -q "validate-manifests\.yml" "${CI_YML}" && grep -q "uses: .*validate-manifests\.yml" "${CI_YML}"; then
    echo "FAIL ci.yml must not call validate-manifests.yml"
    fail=$((fail + 1))
  else
    echo "ok   ci.yml does not call validate-manifests.yml"
  fi

  # *-test.yml は workflow_call だけ（pull_request を持つと PR で二重に起動する）
  for f in "${ROOT}"/.github/workflows/*-test.yml; do
    total=$((total + 1))
    if grep -Eq '^  pull_request(_target)?:|^on: *\[?.*pull_request' "${f}"; then
      echo "FAIL ${f##*/} has pull_request trigger"
      fail=$((fail + 1))
    else
      echo "ok   ${f##*/} has no pull_request trigger"
    fi
  done
fi

echo "${total} checks, ${fail} failed"
[ "${fail}" = 0 ]
