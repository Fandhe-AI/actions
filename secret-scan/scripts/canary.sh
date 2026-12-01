#!/usr/bin/env bash
# 検出器（同じディレクトリの secret-scan.sh）の陰性対照。検出器が壊れて常に合格する状態（fail-open）を見逃さないため、
# 実行時に組み立てた既知のダミーだけを入れた一時リポジトリの tree を走査させ、次を確かめる。
#   - ダミーを入れた tree: 終了コード 1・出力が期待した集計行の集合と完全に一致（余計な行は失敗）・ダミーの値とパスが出力に無い
#   - ダミーの無い tree: 終了コード 0
# 走査対象のリポジトリには触れない（一時ディレクトリに作ったリポジトリだけを使う）。
# ダミーの値は本ファイル自体が規則に当たらないよう、実行時に連結して組み立てる。値は出力しない。
#
# 使い方: canary.sh（引数なし）。canary.sh --list-diagnostics は転送を許す固定の診断文の一覧を出す
# 終了コード: 0 = 検出器が期待どおりに動いた / 1 = 検出能力の異常 / 2 = 検査不能（準備の失敗・検出器が 2 等を返した）。
# git などの生の診断は出さない（パスを含み得る）。
set -euo pipefail
unset CDPATH
set -E
trap 'echo "secret-scan-canary: internal error; aborting" >&2; exit 2' ERR
# bash 3.2 はコマンド置換の中でも ERR の trap を実行する（失敗を || で受けても内部エラーの文言が出る）ため、
# 失敗し得るコマンド置換は先頭で trap - ERR を置く。

# --list-diagnostics は検出器の固定の診断文の一覧を出すだけ（secret-scan/tests/test.sh の照合用）。
list_only=0
case "$#:${1:-}" in
  0:) ;;
  1:--list-diagnostics) list_only=1 ;;
  *)
    echo "usage: canary.sh [--list-diagnostics]" >&2
    exit 2
    ;;
esac

die() {
  echo "secret-scan-canary: $*" >&2
  exit 2
}

# 起動時のパス解決は bash の組み込みだけで行う（依存の確認より前に外部コマンドを呼ばない）。
_src="${BASH_SOURCE[0]}"
case "${_src}" in
  */*) _src_dir="${_src%/*}" ;;
  *) _src_dir="." ;;
esac
[ -n "${_src_dir}" ] || _src_dir="/"
DIR="$(trap - ERR; cd -- "${_src_dir}" && pwd)" || die "cannot resolve the script directory"
unset _src _src_dir
scanner="${DIR}/secret-scan.sh"
[ -f "${scanner}" ] || die "the scanner is missing"

for _c in git mktemp mkdir rm sort cmp grep; do
  command -v "${_c}" > /dev/null 2>&1 || die "required command not found on PATH: ${_c}"
done
unset _c

# 呼び出し元の GIT_* に左右されないよう外し、システム・グローバルの設定も読まない。
for _v in $(compgen -e); do
  case "${_v}" in
    GIT_*) unset "${_v}" ;;
  esac
done
unset _v
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_ATTR_NOSYSTEM=1 GIT_NO_REPLACE_OBJECTS=1
g() {
  git -c core.hooksPath=/dev/null -c core.fsmonitor=false "$@"
}

work_dir="$(trap - ERR; mktemp -d "${TMPDIR:-/tmp}/secret-scan-canary.XXXXXX" 2> /dev/null)" || die "mktemp failed"
trap 'rm -rf -- "${work_dir}"' EXIT
work_dir="$(trap - ERR; cd "${work_dir}" 2> /dev/null && pwd -P)" || die "cannot resolve the temporary directory"
export TMPDIR="${work_dir}"
repo="${work_dir}/repo"
g init -q "${repo}" > /dev/null 2>&1 || die "failed to create the temporary repository"
export GIT_INDEX_FILE="${work_dir}/index"

# make_tree <path> <content> ...: 一時 index に blob を並べて tree を書き、ID を tree_id に入れる。
tree_id=""
make_tree() {
  local blob
  rm -f -- "${GIT_INDEX_FILE}"
  g -C "${repo}" read-tree --empty > /dev/null 2>&1 || die "failed to prepare the temporary index"
  while [ "$#" -ge 2 ]; do
    blob="$(trap - ERR; printf '%s\n' "$2" | g -C "${repo}" hash-object -w --stdin 2> /dev/null)" || die "hash-object failed"
    [ -n "${blob}" ] || die "hash-object returned nothing"
    g -C "${repo}" update-index --add --cacheinfo "100644,${blob},$1" > /dev/null 2>&1 || die "update-index failed"
    shift 2
  done
  tree_id="$(trap - ERR; g -C "${repo}" write-tree 2> /dev/null)" || die "write-tree failed"
  [ -n "${tree_id}" ] || die "write-tree returned nothing"
}

# 公開ログへ通してよい検出器の固定の診断文。検出器が 2 を返したときの原因の調査用に、行全体の完全一致（grep -Fx）で
# 一致した行だけを転送する。検出器の文言を変えたら一緒に直す（secret-scan/tests/test.sh が照合する）。
fixed_diagnostics() {
  printf '%s\n' \
    'secret-scan: cannot enter the repository; aborting' \
    'secret-scan: cannot read the exclude list; aborting' \
    'secret-scan: cannot resolve the revision; aborting' \
    'secret-scan: failed to compare normalized diff; aborting' \
    'secret-scan: failed to list files; aborting' \
    'secret-scan: failed to normalize diff; aborting' \
    'secret-scan: failed to read diff; aborting' \
    'secret-scan: failed to resolve the empty tree; aborting' \
    'secret-scan: internal error; aborting' \
    'secret-scan: invalid exclude pattern; aborting' \
    'secret-scan: mktemp failed; aborting' \
    'secret-scan: no files were selected for scanning; aborting' \
    'secret-scan: not a git repository; aborting' \
    'secret-scan: regex evaluation failed; aborting' \
    'secret-scan: self-test failed (regex engine / locale mismatch?); aborting' \
    'secret-scan: the revision has no files to scan; aborting'
}
if [ "${list_only}" -eq 1 ]; then
  fixed_diagnostics
  exit 0
fi

# run_scanner <tree>: 検出器を走らせ、出力を out・終了状態を rc に入れる。検出器は同じ bash で起動する。
rc=0
run_scanner() {
  rc=0
  { "${BASH}" "${scanner}" --repo "${repo}" "$1" > "${work_dir}/out" 2>&1; } 2> /dev/null || rc=$?
}
cannot_judge() {
  echo "secret-scan-canary: scanner could not complete (exit ${rc}); cannot judge" >&2
  if fixed_diagnostics 2> /dev/null > "${work_dir}/allowed"; then
    grep -aFx -f "${work_dir}/allowed" "${work_dir}/out" >&2 2> /dev/null || true
  fi
  exit 2
}
fail() {
  # 検出器の生出力は転送しない（値・パスが再掲され得る）。
  echo "secret-scan-canary: FAILED: $1" >&2
  exit 1
}

dash='-----'
key_line="${dash}BEGIN EC PRIVATE"" KEY${dash}"
dummy_dir="canary-path-d41d8cd9"

# 1. ダミーを入れた tree は検出（1）になること。
make_tree "${dummy_dir}/dummy.txt" "${key_line}" "${dummy_dir}/.env" "canary placeholder" "${dummy_dir}/clean.txt" "nothing here"
run_scanner "${tree_id}"
case "${rc}" in
  1) ;;
  0) fail "scanner exit code was 0 on the planted dummies, expected 1" ;;
  *) cannot_judge ;;
esac
# 出力は期待した集計行の集合と完全に一致すること（パスなどの余計な行があれば失敗）。順序には依存しない。
printf '%s\n' \
  'secret-scan: findings detected' \
  'secret-scan: env-file: 1 file(s)' \
  'secret-scan: private-key: 1 line(s)' \
  'secret-scan: total: 2 finding(s) in 2 file(s)' \
  'secret-scan: replace the values with a placeholder or an environment variable reference, or remove the file.' |
  sort > "${work_dir}/expected.sorted" 2> /dev/null || die "failed to prepare the expected summary"
sort "${work_dir}/out" > "${work_dir}/out.sorted" 2> /dev/null || die "failed to sort the scanner output"
cmp_rc=0
cmp -s -- "${work_dir}/expected.sorted" "${work_dir}/out.sorted" || cmp_rc=$?
case "${cmp_rc}" in
  0) ;;
  1) fail "scanner summary does not exactly match the expected lines" ;;
  *) die "could not compare the scanner output" ;;
esac
# grep の終了状態は 0 = 一致 / 1 = 不一致 / 2 以上 = エラー。1 のときだけ「出ていない」とする。
for needle in "${key_line}" "${dummy_dir}" "PRIVATE KEY"; do
  grep_rc=0
  grep -qF -- "${needle}" "${work_dir}/out" 2> /dev/null || grep_rc=$?
  case "${grep_rc}" in
    1) ;;
    0) fail "scanner output contains a planted value or path" ;;
    *) die "could not check the scanner output" ;;
  esac
done

# 2. ダミーの無い tree は検出なし（0）になること（常に失敗する壊れ方も見つける）。
make_tree "${dummy_dir}/clean.txt" "nothing here"
run_scanner "${tree_id}"
case "${rc}" in
  0) ;;
  1) fail "scanner exit code was 1 on a clean tree, expected 0" ;;
  *) cannot_judge ;;
esac

echo "secret-scan-canary: the scanner detected the planted dummies (private-key: 1, env-file: 1) and passed a clean tree"
