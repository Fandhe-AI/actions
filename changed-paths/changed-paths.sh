#!/usr/bin/env bash
# PR の変更が skip してよいパスだけかを判定する。判定できないときは必ず全体実行（run=true）に倒す。
# run=false にできる入力を許可リストで定義する（パスの文字種・ファイル種別・git の出力の形式）。
# bash 3.2 互換。jq / python は使わない。ログと output にファイル名を出さない。
#
# 入力（環境変数）: SKIP_GLOBS / ALWAYS_RUN_GLOBS / EVENT_NAME / EXPECTED_SHA / PR_HEAD_SHA
# 出力（$GITHUB_OUTPUT）: run / reason / code-files
set -euo pipefail
export LC_ALL=C
# 残った git の環境変数で判定がぶれないようにする保険（GITHUB_* は対象外）。
# 同じ job の前の step は信頼する前提で、ここは改ざんへの防御ではない（README の信頼境界）
for name in $(compgen -e); do
  case "${name}" in
    GIT_*) unset "${name}" ;;
  esac
done
export GIT_NO_REPLACE_OBJECTS=1
export GIT_GRAFT_FILE=/dev/null
shopt -u nocasematch

: "${GITHUB_OUTPUT:?GITHUB_OUTPUT is required}"

# 呼び出し側から上書きできない常時実行のパス。workflow と、blob が同じでも他のファイルの
# 取り出し方を変える git の設定ファイル（属性は全階層、submodule と LFS の設定はルート）
readonly BUILTIN_RE='^(\.github(/.*)?|\.gitmodules|\.lfsconfig|(.*/)?\.gitattributes)$'
readonly SHA_RE='^([0-9a-f]{40}|[0-9a-f]{64})$'
readonly GLOB_CHARS_RE='^[A-Za-z0-9._/+@*?-]+$'
# 別の OS で同じファイルの別名になりうるパス（大文字小文字の畳み込みを除く）は判定しない
readonly SAFE_PATH_RE='^[A-Za-z0-9._/+@ -]+$'
readonly ALIAS_SEGMENT_RE='(^|/)[^/]*[. ](/|$)'
readonly MODES='(000000|100644|100755|120000|160000)'
readonly OID='[0-9a-f]{40,64}'
readonly META_RE="^:${MODES} ${MODES} ${OID} ${OID} ([AMDT])\$"
readonly PARENTS_RE="^(${OID}) (${OID}) (${OID})\$"
readonly SYMLINK=120000
readonly GITLINK=160000
readonly END_MARK='changed-paths:end'

list_file=""
diff_file=""
tree_file=""
fold_file=""
index_file=""
# 後片付けはすべてベストエフォート。output を書いた後の失敗で step を落とさない
# shellcheck disable=SC2329 # EXIT trap から呼ぶ
cleanup() {
  local f
  for f in "${diff_file}" "${tree_file}" "${fold_file}" "${index_file}" "${index_file:+${index_file}.lock}"; do
    [ -z "${f}" ] || rm -f -- "${f}" 2> /dev/null || true
  done
}
trap cleanup EXIT

# output を最初に書き、後片付けはその後に行う。output が書けなければ step ごと失敗させる
finish() {
  local run=$1 reason=$2 files="" stale=""
  if [ "${reason}" = "non-skip-path" ]; then
    files=${list_file}
  else
    stale=${list_file}
  fi
  printf 'run=%s\nreason=%s\ncode-files=%s\n' "${run}" "${reason}" "${files}" >> "${GITHUB_OUTPUT}" || exit 1
  printf 'changed-paths: run=%s reason=%s\n' "${run}" "${reason}" || true
  [ -z "${stale}" ] || rm -f -- "${stale}" 2> /dev/null || true
  exit 0
}

# 1 セグメントの glob を正規表現にする。`*` と `?` は `/` をまたがない
segment_to_regex() {
  local seg=$1 out="" ch i
  for ((i = 0; i < ${#seg}; i++)); do
    ch=${seg:i:1}
    case "${ch}" in
      '*')
        [ "${seg:i+1:1}" != '*' ] || return 1
        out="${out}[^/]*"
        ;;
      '?') out="${out}[^/]" ;;
      . | +) out="${out}\\${ch}" ;;
      *) out="${out}${ch}" ;;
    esac
  done
  printf '%s' "${out}"
}

# glob を正規表現にする。許可していない形は失敗にする（全体実行に倒す）
glob_to_regex() {
  local glob=$1 rest seg part out="" has_name=0
  [[ "${glob}" =~ ${GLOB_CHARS_RE} ]] || return 1
  case "${glob}" in
    /* | */ | *//*) return 1 ;;
  esac
  rest="${glob}/"
  while [ -n "${rest}" ]; do
    seg=${rest%%/*}
    rest=${rest#*/}
    case "${seg}" in
      . | ..) return 1 ;;
      '**')
        if [ -n "${rest}" ]; then out="${out}(.+/)?"; else out="${out}.+"; fi
        continue
        ;;
      *[A-Za-z0-9_]*) has_name=1 ;;
    esac
    part=$(segment_to_regex "${seg}") || return 1
    out="${out}${part}"
    [ -z "${rest}" ] || out="${out}/"
  done
  # 名前を含まない glob（`**`、`*/*`、`**/*.*` など）で CI 全体を skip させない
  [ "${has_name}" = 1 ] || return 1
  printf '^%s$' "${out}"
}

# 改行区切りの glob を compiled 配列の正規表現にする。空行と `#` で始まる行は無視する
compile_globs() {
  local line regex lines=() saved_ifs=${IFS}
  compiled=()
  set -f
  IFS=$'\n'
  # shellcheck disable=SC2206 # 改行で分割する（glob 展開は set -f で止めている）
  lines=($1)
  IFS=${saved_ifs}
  set +f
  for line in ${lines[@]+"${lines[@]}"}; do
    line=${line%$'\r'}
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line%"${line##*[![:space:]]}"}"
    case "${line}" in
      '' | '#'*) continue ;;
    esac
    regex=$(glob_to_regex "${line}") || return 1
    compiled[${#compiled[@]}]=${regex}
  done
}

matches_any() {
  local path=$1 regex
  shift
  for regex in "$@"; do
    if [[ "${path}" =~ ${regex} ]]; then
      return 0
    fi
  done
  return 1
}

# 判定してよいパス（差分のパスとツリーのエントリで共通の定義）。ASCII の許可した文字だけで、
# 別の OS で同じファイルの別名になりうるセグメント（`.` か空白で終わる）を含まない
is_safe_path() {
  [[ "$1" =~ ${SAFE_PATH_RE} ]] && ! [[ "$1" =~ ${ALIAS_SEGMENT_RE} ]]
}

# 作業ツリーとインデックスが head と一致するか確かめる。判定は commit 間の差分なので、再利用した
# checkout に残った変更（staged・未 commit・ignore されていない未追跡）や、作業ツリーとの比較を
# 止めるインデックスの印（assume-unchanged・skip-worktree）があれば、テストが見る内容と判定が
# ずれる。いずれも run=false と code-files の前提にする（ignore されたファイルは対象外）。
# 比較を緩める設定（fsmonitor・untracked cache・実行ビットの無視）は使わない。実行ビットは、
# それを持たない Windows 以外で必ず比べる
# git status を比較を緩める設定なしで実行する。警告（stderr の hint: 以外の行）は確かめられなかった
# ものとして扱い、差分があれば dirty-worktree にする
strict_status() {
  local warn=0 filemode=()
  case "$(uname -s 2> /dev/null)" in
    MINGW* | MSYS* | CYGWIN*) ;;
    *) filemode=(-c core.fileMode=true) ;;
  esac
  git --no-optional-locks -c core.fsmonitor=false -c core.untrackedCache=false -c core.safecrlf=false \
    -c advice.graftFileDeprecated=false ${filemode[@]+"${filemode[@]}"} \
    status --porcelain=v1 -z --untracked-files=normal --ignore-submodules=none \
    > "${tree_file}" 2> "${fold_file}" || finish true diff-failed
  grep -qv '^hint:' "${fold_file}" || warn=$?
  [ "${warn}" = 1 ] || finish true diff-failed
  [ ! -s "${tree_file}" ] || finish true dirty-worktree
}

check_gitlinks() {
  local rec path cdup found ended=0
  cdup=$(git rev-parse --show-cdup 2> /dev/null) || finish true diff-failed
  git ls-files -s -z --full-name -- ':/' > "${tree_file}" 2> /dev/null || finish true diff-failed
  printf '%s\0' "${END_MARK}" >> "${tree_file}" || finish true diff-failed
  exec 4< "${tree_file}" || finish true diff-failed
  while IFS= read -r -d '' rec; do
    [ "${ended}" = 0 ] || finish true diff-failed
    if [ "${rec}" = "${END_MARK}" ]; then ended=1; continue; fi
    [ "${rec%% *}" = 160000 ] || continue
    path=${cdup}${rec#*$'\t'}
    [ ! -e "${path}/.git" ] || continue
    if [ -d "${path}" ] && ! [ -L "${path}" ]; then
      found=$(find "${path}" -mindepth 1 -maxdepth 1 -print -quit 2> /dev/null) || finish true diff-failed
      [ -z "${found}" ] || finish true dirty-worktree
    elif [ -e "${path}" ] || [ -L "${path}" ]; then
      finish true dirty-worktree
    fi
  done <&4
  exec 4<&- || finish true diff-failed
  [ "${ended}" = 1 ] || finish true diff-failed
}

check_worktree() {
  local flags rc=0
  strict_status
  # ls-files は cwd の配下だけを出すので、:/ でリポジトリ全体を指定する
  flags=$(git ls-files -v -- ':/' 2> /dev/null) || finish true diff-failed
  grep -q '^[a-zS] ' <<< "${flags}" || rc=$?
  case "${rc}" in
    0) finish true dirty-worktree ;;
    1) ;;
    *) finish true diff-failed ;;
  esac
  # 未初期化の submodule（中に .git が無い gitlink のディレクトリ）に残ったファイルは status に出ない
  # ので、gitlink のパスには何も無いか、空のディレクトリであることを確かめる
  check_gitlinks
  # インデックスの stat 情報が一致すると status は内容を読み直さないので、同じサイズと時刻の別内容に
  # 差し替えられたファイルを見落としうる。head から stat 情報の無い一時インデックスを作り、全ファイルの
  # 内容を読み直して比べる
  index_file=$(mktemp "${temp_dir%/}/changed-paths-index.XXXXXX") || finish true diff-failed
  # ロックは GIT_INDEX_FILE の隣に作られるので、RUNNER_TEMP が別のファイルシステムでも rename できる
  export GIT_INDEX_FILE=${index_file}
  git read-tree "${head}" 2> /dev/null || finish true diff-failed
  strict_status
  unset GIT_INDEX_FILE
}

# base と head のツリー全体が、大文字小文字を区別しない FS でも 1 エントリ 1 ファイルになるか確かめる。
# 差分に出ないパスとの衝突（skip 対象のパスと大文字小文字だけ違うコードのパスなど）は差分だけでは
# 見えないため、ツリー全体のエントリ（ディレクトリを含む）が安全なパスで、ASCII の大文字小文字の
# 畳み込みで重複しないことを run=false と code-files の前提にする。削除で衝突が消える場合もあるので、
# 変更前（base）と変更後（head）の両方を確かめる
check_tree() {
  local commit=$1 entry ended=0 dups
  # 一時ファイルは 1 回だけ作り、2 回目は上書きして使う（後片付けの対象を増やさない）
  if [ -z "${tree_file}" ]; then
    tree_file=$(mktemp "${temp_dir%/}/changed-paths-tree.XXXXXX") || finish true diff-failed
  fi
  if [ -z "${fold_file}" ]; then
    fold_file=$(mktemp "${temp_dir%/}/changed-paths-fold.XXXXXX") || finish true diff-failed
  fi
  git ls-tree -r -t --full-tree --name-only -z "${commit}" > "${tree_file}" 2> /dev/null || finish true diff-failed
  printf '%s\0' "${END_MARK}" >> "${tree_file}" || finish true diff-failed
  # 一覧はエントリごとに開き直さず、fd 3 で 1 回だけ開いて書く
  exec 3> "${fold_file}" || finish true diff-failed
  # 入力も fd で明示的に開く（ループへのリダイレクトの失敗は set -e で output 無しに終わるため）
  exec 4< "${tree_file}" || finish true diff-failed
  while IFS= read -r -d '' entry; do
    [ "${ended}" = 0 ] || finish true diff-failed
    if [ "${entry}" = "${END_MARK}" ]; then
      ended=1
      continue
    fi
    is_safe_path "${entry}" || finish true unsafe-tree
    printf '%s\n' "${entry}" >&3 || finish true diff-failed
  done <&4
  exec 4<&- || finish true diff-failed
  exec 3>&- || finish true diff-failed
  [ "${ended}" = 1 ] || finish true diff-failed
  # エントリは安全なパス（改行を含まない ASCII）なので、行単位で畳み込みの重複を数えられる
  dups=$(tr '[:upper:]' '[:lower:]' < "${fold_file}" | sort | uniq -d) || finish true diff-failed
  [ -z "${dups}" ] || finish true unsafe-tree
}

# 常時実行の判定は大文字小文字を区別しない（区別しない FS では同じファイルになる）
is_protected() {
  local path=$1 rc=1
  shopt -s nocasematch
  if [[ "${path}" =~ ${BUILTIN_RE} ]] || matches_any "${path}" ${always_res[@]+"${always_res[@]}"}; then
    rc=0
  fi
  shopt -u nocasematch
  return "${rc}"
}

# 差分の基準は pull_request のテストマージコミットだけ。それ以外は入力の検証より先に全体実行で返す
[ "${EVENT_NAME:-}" = "pull_request" ] || finish true not-pull-request

temp_dir=${RUNNER_TEMP:-}
if [ -z "${temp_dir}" ] || [ ! -d "${temp_dir}" ] || [[ "${temp_dir}" == *[[:cntrl:]]* ]]; then
  finish true list-write-failed
fi

compiled=()
compile_globs "${SKIP_GLOBS:-}" || {
  echo "::warning::changed-paths: skip-globs に使えない glob があるので全体実行にする"
  finish true invalid-glob
}
# 空配列の ${#compiled[@]} は bash 3.2 の set -u でも 0 を返す（展開 "${compiled[@]}" とは違い未束縛にならない）
if [ "${#compiled[@]}" -eq 0 ]; then
  echo "::warning::changed-paths: skip-globs が空なので全体実行にする"
  finish true invalid-glob
fi
skip_res=("${compiled[@]}")
compile_globs "${ALWAYS_RUN_GLOBS:-}" || {
  echo "::warning::changed-paths: always-run-globs に使えない glob があるので全体実行にする"
  finish true invalid-glob
}
always_res=(${compiled[@]+"${compiled[@]}"})

[[ "${EXPECTED_SHA:-}" =~ ${SHA_RE} ]] || finish true unverified-diff
[[ "${PR_HEAD_SHA:-}" =~ ${SHA_RE} ]] || finish true unverified-diff

head=$(git rev-parse --verify --quiet 'HEAD^{commit}' 2> /dev/null) || finish true unverified-diff
[ "${head}" = "${EXPECTED_SHA}" ] || finish true unverified-diff
parents=$(git rev-list --parents -n 1 "${head}" -- 2> /dev/null) || finish true unverified-diff
[[ "${parents}" =~ ${PARENTS_RE} ]] || finish true unverified-diff
base=${BASH_REMATCH[2]}
if [ "${BASH_REMATCH[1]}" != "${head}" ] || [ "${BASH_REMATCH[3]}" != "${PR_HEAD_SHA}" ]; then
  finish true unverified-diff
fi

diff_file=$(mktemp "${temp_dir%/}/changed-paths-diff.XXXXXX") || finish true diff-failed
git diff --raw --no-abbrev --no-renames --no-relative --no-ext-diff --ignore-submodules=none -z \
  "${base}" "${head}" -- > "${diff_file}" 2> /dev/null || finish true diff-failed
# read は EOF と読み取りエラーを区別できないので、終端マーカーまで読めたときだけ読み切ったとみなす。
# マーカーは meta の位置にだけ現れ、git の meta（`:` 始まり）と取り違えない
printf '%s\0' "${END_MARK}" >> "${diff_file}" || finish true diff-failed

count=0
meta=""
ended=0
# 入力は fd で明示的に開く（ループへのリダイレクトの失敗は set -e で output 無しに終わるため）
exec 4< "${diff_file}" || finish true diff-failed
while IFS= read -r -d '' meta; do
  # マーカーの後ろにデータがあれば、形式が想定と違うので信用しない
  [ "${ended}" = 0 ] || finish true diff-failed
  if [ "${meta}" = "${END_MARK}" ]; then
    ended=1
    meta=""
    continue
  fi
  IFS= read -r -d '' path || finish true diff-failed
  [[ "${meta}" =~ ${META_RE} ]] || finish true diff-failed
  old_mode=${BASH_REMATCH[1]}
  new_mode=${BASH_REMATCH[2]}
  status=${BASH_REMATCH[3]}
  count=$((count + 1))

  is_safe_path "${path}" || finish true unsafe-path
  if is_protected "${path}"; then
    finish true always-run-path
  fi
  [ "${status}" != "T" ] || finish true type-change
  if [ "${old_mode}" = "${SYMLINK}" ] || [ "${new_mode}" = "${SYMLINK}" ]; then
    finish true symlink-change
  fi
  if [ "${status}" != "M" ] && { [ "${old_mode}" = "${GITLINK}" ] || [ "${new_mode}" = "${GITLINK}" ]; }; then
    finish true gitlink-change
  fi
  if ! matches_any "${path}" "${skip_res[@]}"; then
    if [ -z "${list_file}" ]; then
      list_file=$(mktemp "${temp_dir%/}/changed-paths.XXXXXX") || {
        list_file=""
        finish true list-write-failed
      }
    fi
    printf '%s\n' "${path}" >> "${list_file}" || finish true list-write-failed
  fi
  meta=""
done <&4
exec 4<&- || finish true diff-failed

# 終端マーカーまで読めていない、または途中で切れた出力は信用しない
[ "${ended}" = 1 ] || finish true diff-failed
[ -z "${meta}" ] || finish true diff-failed
[ "${count}" -gt 0 ] || finish true no-changes
check_tree "${base}"
check_tree "${head}"
check_worktree
[ -z "${list_file}" ] || finish true non-skip-path
finish false all-skip
