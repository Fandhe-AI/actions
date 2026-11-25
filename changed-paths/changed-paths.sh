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
# 取り出し方を変える git の設定ファイル（属性は全階層、submodule と LFS の設定はルート）と、
# 作業ツリーの検証と未追跡ファイルの列挙の対象を変える ignore の設定（全階層）
readonly BUILTIN_RE='^(\.github(/.*)?|\.gitmodules|\.lfsconfig|(.*/)?\.gitattributes|(.*/)?\.gitignore)$'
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
index_dir=""
index_n=0
# 後片付けはすべてベストエフォート。output を書いた後の失敗で step を落とさない
# shellcheck disable=SC2329 # EXIT trap から呼ぶ
cleanup() {
  local f
  for f in "${diff_file}" "${tree_file}" "${fold_file}"; do
    [ -z "${f}" ] || rm -f -- "${f}" 2> /dev/null || true
  done
  [ -z "${index_dir}" ] || rm -rf -- "${index_dir}" 2> /dev/null || true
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

# glob に一致するパスを配下に持ちうるディレクトリの正規表現にする（glob_to_regex が通した glob だけを渡す）。
# 先頭から k セグメント（最後のセグメントの手前まで）に一致するパスと、`**` に達したらその下の全パスが該当する。
# 該当するディレクトリが無い（1 セグメントの glob）ときは空を返す
glob_to_dir_regex() {
  local rest="$1/" seg part out="" alts=() joined="" alt
  while [ -n "${rest}" ]; do
    seg=${rest%%/*}
    rest=${rest#*/}
    if [ "${seg}" = '**' ]; then
      alts+=("${out}.+")
      break
    fi
    [ -n "${rest}" ] || break
    part=$(segment_to_regex "${seg}") || return 1
    out="${out}${part}"
    alts+=("${out}")
    out="${out}/"
  done
  for alt in ${alts[@]+"${alts[@]}"}; do
    joined="${joined:+${joined}|}${alt}"
  done
  [ -z "${joined}" ] || printf '^(%s)$' "${joined}"
}

# 連続する `**` のセグメントを 1 つにまとめる（`a/**/**/b` は `a/**/b` と同じパスに一致する）。
# 以降の変換（パス・配下のディレクトリ・被覆）がすべて同じ形の glob を見るように、変換の前に 1 回だけ行う
collapse_globstar() {
  # 空のセグメント（先頭・末尾の `/`、`//`）も残し、glob_to_regex がそのまま拒否できるようにする
  local rest="$1/" seg out="" prev="" first=1
  while [ -n "${rest}" ]; do
    seg=${rest%%/*}
    rest=${rest#*/}
    if [ "${seg}" = '**' ] && [ "${prev}" = '**' ]; then
      continue
    fi
    if [ "${first}" = 1 ]; then out=${seg}; first=0; else out="${out}/${seg}"; fi
    prev=${seg}
  done
  printf '%s' "${out}"
}

# 改行区切りの glob を compiled 配列の正規表現にし、配下に一致を持ちうるディレクトリの正規表現を
# compiled_dirs 配列に、配下を必ず覆うパスの正規表現（末尾が `/**` の glob の `/**` より前と、その下）を
# compiled_covers 配列にする。空行と `#` で始まる行は無視する
compile_globs() {
  local line regex dir_regex lines=() saved_ifs=${IFS}
  compiled=()
  compiled_dirs=()
  compiled_covers=()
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
    line=$(collapse_globstar "${line}")
    regex=$(glob_to_regex "${line}") || return 1
    regex_ok "${regex}" || return 1
    compiled[${#compiled[@]}]=${regex}
    dir_regex=$(glob_to_dir_regex "${line}") || return 1
    [ -z "${dir_regex}" ] || regex_ok "${dir_regex}" || return 1
    [ -z "${dir_regex}" ] || compiled_dirs[${#compiled_dirs[@]}]=${dir_regex}
    case "${line}" in
      */'**')
        # `P/**` は P の下の全パスに一致する（P 自身には一致しない）ので、P か P の下のパスの配下はすべて覆う
        regex=$(glob_to_regex "${line%/\*\*}") || return 1
        regex=${regex#^}
        regex_ok "^(${regex%\$})(/.*)?\$" || return 1
        compiled_covers[${#compiled_covers[@]}]="^(${regex%\$})(/.*)?\$"
        ;;
    esac
  done
}

# 正規表現を評価できない（`=~` が 2 を返す）ときは、不一致と区別して全体実行にする
matches_any() {
  local path=$1 regex rc
  shift
  for regex in "$@"; do
    # [[ ]] の終了状態そのもの（0 一致・1 不一致・2 評価できない）を使う
    # shellcheck disable=SC2319
    if [[ "${path}" =~ ${regex} ]]; then rc=0; else rc=$?; fi
    case "${rc}" in
      0) return 0 ;;
      1) ;;
      *) finish true invalid-glob ;;
    esac
  done
  return 1
}

# 変換した正規表現を bash が評価できるか（評価できない glob は判定に使わず invalid-glob にする）
regex_ok() {
  local rc
  # shellcheck disable=SC2319
  if [[ "" =~ $1 ]]; then rc=0; else rc=$?; fi
  [ "${rc}" -le 1 ]
}

# 判定してよいパス（差分のパスとツリーのエントリで共通の定義）。ASCII の許可した文字だけで、
# 別の OS で同じファイルの別名になりうるセグメント（`.` か空白で終わる）を含まない
is_safe_path() {
  # 否定する照合で評価エラーを不一致（安全）と取り違えないよう、matches_any で評価エラーを区別する
  matches_any "$1" "${SAFE_PATH_RE}" && ! matches_any "$1" "${ALIAS_SEGMENT_RE}"
}

# git status を比較を緩める設定（fsmonitor・untracked cache・実行ビットの無視）なしで実行する。
# 実行ビットは Windows 以外で必ず比べ、それを持たない Windows では既存の設定によらず比べない。
# 警告（stderr の hint: 以外の行）は確かめられなかったものとして扱い、差分があれば dirty-worktree にする
strict_status() {
  local dir=$1 warn=0 filemode
  case "$(uname -s 2> /dev/null)" in
    MINGW* | MSYS* | CYGWIN*) filemode=(-c core.fileMode=false) ;;
    *) filemode=(-c core.fileMode=true) ;;
  esac
  git -C "${dir}" --no-optional-locks -c core.fsmonitor=false -c core.untrackedCache=false \
    -c core.safecrlf=false -c advice.graftFileDeprecated=false "${filemode[@]}" \
    status --porcelain=v1 -z --untracked-files=normal --ignore-submodules=none \
    > "${tree_file}" 2> "${fold_file}" || finish true diff-failed
  grep -qv '^hint:' "${fold_file}" || warn=$?
  [ "${warn}" = 1 ] || finish true diff-failed
  [ ! -s "${tree_file}" ] || finish true dirty-worktree
}

# ディレクトリが空か（隠しファイルを含む）。読めなければ確かめられないので diff-failed
dir_is_empty() {
  local listing
  { [ -r "$1" ] && [ -x "$1" ]; } || finish true diff-failed
  # glob は列挙の失敗（権限の確認の後の I/O エラーなど）を空と区別できないので、ls の終了状態で確かめる。
  # 中身は見ず、出力が空かだけを使う。コマンド置換は末尾の改行を削るので、名前が改行だけのファイルでも
  # 出力が空にならないよう -q で表示できない文字を `?` にする
  listing=$(ls -qA -- "$1" 2> /dev/null) || finish true diff-failed
  [ -z "${listing}" ]
}

# シンボリックリンクは指し先を解決しない。差分には実体のパスしか出ないので、skip 対象外（または常時実行）の
# パスにあるリンクの指し先が skip 対象なら、実体の変更が skip されたままビルドの読む内容が変わる。
# そのため、skip 対象で常時実行でないパスのリンクだけを許し、それ以外が 1 つでもあれば全体実行にする
# （skip 対象のリンクの指し先が skip 対象外なら、その変更は実体のパスで元々実行される）。
# ディレクトリを指すリンクは配下のパスも生むので、そのツリーで指し先が通常ファイルと確かめられなければ
# （ディレクトリ・指し先なし・解決できない）、配下もすべて skip 対象で常時実行の一致がありえないことを求める。
# 指し先の種類はツリーごとに見る（base と head で指し先の種類が変わることがあり、作業ツリーは head しか表さない）
link_is_safe() { # 親から見たパス repo のディレクトリ commit repo 内のパス リンクの blob
  # リンクのパス自体は、指し先の種類によらず skip 対象で常時実行でないことを求める（`P/**` の cover は P 自身も
  # 含むが、P 自身は glob に一致しない）。配下まで覆われていれば指し先を調べない（git の呼び出しを減らす）
  ! is_protected "$1" || return 1
  matches_any "$1" "${skip_res[@]}" || return 1
  subtree_is_skip "$1" && return 0
  link_target_is_file "$2" "$3" "$4" "$5"
}

# commit のツリーで、リンクの指し先が通常ファイル（100644・100755）か。指し先は字句的にだけ解決し、
# 先頭の `../` の後は通常のセグメントだけを許す（絶対パス・途中の `.`・`..`・空のセグメント・ルートの外・
# 改行を含むものは偽）。途中のセグメントがリンクや submodule なら ls-tree が通常ファイルを返さないので偽
link_target_is_file() { # repo のディレクトリ commit repo 内のパス リンクの blob
  local dir=$1 commit=$2 path=$3 oid=$4 target base out rec size
  # bash 5 の「ignored null byte」の警告は展開中に出るので、代入ごと囲んで捨てる
  { target=$(git -C "${dir}" cat-file blob "${oid}" 2> /dev/null && printf x); } 2> /dev/null || finish true diff-failed
  target=${target%x}
  # コマンド置換は NUL を落とすが、git は NUL までを指し先にする。読んだ長さ（LC_ALL=C なのでバイト数）が
  # blob の大きさと違えば、判定と作業ツリーで指し先がずれうるので通常ファイルとは見なさない
  size=$(git -C "${dir}" cat-file -s "${oid}" 2> /dev/null) || finish true diff-failed
  [ "${size}" = "${#target}" ] || return 1
  case "${target}" in
    '' | /* | *$'\n'*) return 1 ;;
  esac
  base=""
  [[ "${path}" != */* ]] || base=${path%/*}
  while [[ "${target}" == ../* ]]; do
    [ -n "${base}" ] || return 1
    if [[ "${base}" == */* ]]; then base=${base%/*}; else base=""; fi
    target=${target#../}
  done
  [[ "/${target}/" != *//* && "/${target}/" != */./* && "/${target}/" != */../* ]] || return 1
  out=${base:+${base}/}${target}
  rec=$(git --literal-pathspecs -C "${dir}" ls-tree --full-tree "${commit}" -- "${out}" 2> /dev/null) ||
    finish true diff-failed
  case "${rec}" in
    "100644 blob "*$'\t'"${out}" | "100755 blob "*$'\t'"${out}") return 0 ;;
  esac
  return 1
}

# パスとその配下のすべてが skip 対象で、配下に always-run-globs の一致がありえないか
subtree_is_skip() {
  matches_any "$1" ${skip_cover_res[@]+"${skip_cover_res[@]}"} && ! may_contain_protected "$1"
}

# 初期化済みの submodule の commit のツリーにあるリンクを、親から見たパス（prefix 付き）で確かめる
check_sub_links() {
  local dir=$1 commit=$2 prefix=$3 rec oid ended=0
  git -C "${dir}" ls-tree -r --full-tree -z "${commit}" > "${tree_file}" 2> /dev/null || finish true diff-failed
  printf '%s\0' "${END_MARK}" >> "${tree_file}" || finish true diff-failed
  exec 4< "${tree_file}" || finish true diff-failed
  while IFS= read -r -d '' rec; do
    [ "${ended}" = 0 ] || finish true diff-failed
    if [ "${rec}" = "${END_MARK}" ]; then
      ended=1
      continue
    fi
    [[ "${rec}" == *$'\t'* ]] || finish true diff-failed
    [ "${rec%% *}" = "${SYMLINK}" ] || continue
    # リンクのパスは親と同じく別名になりうる綴りを拒む。リンク以外は参照の更新でしか変わらず、配下に常時実行の
    # 一致がありうれば綴りによらず gitlink-change になるので、ASCII 以外のファイル名（日本語の仕様書など）は許す
    is_safe_path "${prefix}${rec#*$'\t'}" || finish true unsafe-tree
    oid=${rec#* * }
    link_is_safe "${prefix}${rec#*$'\t'}" "${dir}" "${commit}" "${rec#*$'\t'}" "${oid%%$'\t'*}" ||
      finish true symlink-in-tree
  done <&4
  exec 4<&- || finish true diff-failed
  [ "${ended}" = 1 ] || finish true diff-failed
}

# 作業ツリーとインデックスが head と一致するか確かめる。判定は commit 間の差分なので、再利用した
# checkout に残った変更（staged・未 commit・ignore されていない未追跡）や、作業ツリーとの比較を
# 止めるインデックスの印（assume-unchanged・skip-worktree）があれば、テストが見る内容と判定が
# ずれる。いずれも run=false と code-files の前提にする（ignore されたファイルは対象外）。
# 1 つのリポジトリ（作業ツリーのルートか submodule）を commit と照合し、初期化済みの submodule へ再帰する
check_repo() {
  local dir=$1 commit=$2 prefix=$3 flags rc=0 rec path sha ended=0 i=0 subs=()
  # submodule のツリーは親の ls-tree に出ないので、リンクはここで親から見たパスで確かめる
  [ -z "${prefix}" ] || check_sub_links "${dir}" "${commit}" "${prefix}"
  strict_status "${dir}"
  # ls-files は cwd の配下だけを出すので、:/ でリポジトリ全体を指定する
  flags=$(git -C "${dir}" ls-files -v -- ':/' 2> /dev/null) || finish true diff-failed
  grep -q '^[a-zS] ' <<< "${flags}" || rc=$?
  case "${rc}" in
    0) finish true dirty-worktree ;;
    1) ;;
    *) finish true diff-failed ;;
  esac
  # gitlink を集める。未初期化の submodule（中に .git が無い gitlink のディレクトリ）に残ったファイルは
  # status に出ないので、何も無いか空のディレクトリであることを確かめる
  git -C "${dir}" ls-files -s -z --full-name -- ':/' > "${tree_file}" 2> /dev/null || finish true diff-failed
  printf '%s\0' "${END_MARK}" >> "${tree_file}" || finish true diff-failed
  exec 4< "${tree_file}" || finish true diff-failed
  while IFS= read -r -d '' rec; do
    [ "${ended}" = 0 ] || finish true diff-failed
    if [ "${rec}" = "${END_MARK}" ]; then
      ended=1
      continue
    fi
    [ "${rec%% *}" = 160000 ] || continue
    path=${dir}/${rec#*$'\t'}
    sha=${rec#* }
    sha=${sha%% *}
    if [ -e "${path}/.git" ]; then
      subs+=("${path}" "${sha}" "${prefix}${rec#*$'\t'}/")
    elif [ -d "${path}" ] && ! [ -L "${path}" ]; then
      dir_is_empty "${path}" || finish true dirty-worktree
    elif [ -e "${path}" ] || [ -L "${path}" ]; then
      finish true dirty-worktree
    fi
  done <&4
  exec 4<&- || finish true diff-failed
  [ "${ended}" = 1 ] || finish true diff-failed
  # インデックスの stat 情報が一致すると status は内容を読み直さないので、同じサイズと時刻の別内容に
  # 差し替えられたファイルを見落としうる。commit から stat 情報の無い一時インデックスを作り、全ファイルの
  # 内容を読み直して比べる。一時インデックスは専用ディレクトリの未作成のパスに作る（空のファイルは
  # 不正なインデックスとして拒否される版がある。ロックも同じディレクトリにでき、別の FS でも rename できる）
  index_n=$((index_n + 1))
  export GIT_INDEX_FILE="${index_dir}/index.${index_n}"
  git -C "${dir}" read-tree "${commit}" 2> /dev/null || finish true diff-failed
  strict_status "${dir}"
  unset GIT_INDEX_FILE
  while [ "${i}" -lt "${#subs[@]}" ]; do
    check_repo "${subs[i]}" "${subs[i + 1]}" "${subs[i + 2]}"
    i=$((i + 3))
  done
}

check_worktree() {
  index_dir=$(mktemp -d "${temp_dir%/}/changed-paths-index.XXXXXX") || finish true diff-failed
  check_repo "${root_dir}" "${head}" ""
}

# base と head のツリー全体が、大文字小文字を区別しない FS でも 1 エントリ 1 ファイルになるか確かめる。
# 差分に出ないパスとの衝突（skip 対象のパスと大文字小文字だけ違うコードのパスなど）は差分だけでは
# 見えないため、ツリー全体のエントリ（ディレクトリを含む）が安全なパスで、ASCII の大文字小文字の
# 畳み込みで重複しないことを run=false と code-files の前提にする。削除で衝突が消える場合もあるので、
# 変更前（base）と変更後（head）の両方を確かめる。
# あわせて、ツリーのシンボリックリンクがすべて link_is_safe を満たすことも前提にする
check_tree() {
  local commit=$1 entry path oid ended=0 dups
  # 一時ファイルは 1 回だけ作り、2 回目は上書きして使う（後片付けの対象を増やさない）
  if [ -z "${tree_file}" ]; then
    tree_file=$(mktemp "${temp_dir%/}/changed-paths-tree.XXXXXX") || finish true diff-failed
  fi
  if [ -z "${fold_file}" ]; then
    fold_file=$(mktemp "${temp_dir%/}/changed-paths-fold.XXXXXX") || finish true diff-failed
  fi
  git ls-tree -r -t --full-tree -z "${commit}" > "${tree_file}" 2> /dev/null || finish true diff-failed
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
    # 形式は「mode 種別 object<TAB>パス」
    [[ "${entry}" == *$'\t'* ]] || finish true diff-failed
    path=${entry#*$'\t'}
    is_safe_path "${path}" || finish true unsafe-tree
    if [ "${entry%% *}" = "${SYMLINK}" ]; then
      oid=${entry#* * }
      link_is_safe "${path}" "${root_dir}" "${commit}" "${path}" "${oid%%$'\t'*}" || finish true symlink-in-tree
    fi
    printf '%s\n' "${path}" >&3 || finish true diff-failed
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
  if matches_any "${path}" "${BUILTIN_RE}" ${always_res[@]+"${always_res[@]}"}; then
    rc=0
  fi
  shopt -u nocasematch
  return "${rc}"
}

# パスの配下（ディレクトリを指すリンクの先や submodule の中）に always-run-globs の一致がありうるか。
# 組み込みの常時実行（.github・.gitmodules・.lfsconfig・.gitattributes・.gitignore）は配下には適用しない。
# リンクの配下のものは git と GitHub が読まない。submodule の中のものは git がその submodule の checkout で読むが、
# 効くのはその submodule の中身だけで、skip するのは中身がすべて skip 対象のときだけなので、判定は変わらない
may_contain_protected() {
  local rc=1
  shopt -s nocasematch
  if matches_any "$1" ${always_dir_res[@]+"${always_dir_res[@]}"}; then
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
skip_cover_res=(${compiled_covers[@]+"${compiled_covers[@]}"})
compile_globs "${ALWAYS_RUN_GLOBS:-}" || {
  echo "::warning::changed-paths: always-run-globs に使えない glob があるので全体実行にする"
  finish true invalid-glob
}
always_res=(${compiled[@]+"${compiled[@]}"})
always_dir_res=(${compiled_dirs[@]+"${compiled_dirs[@]}"})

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
  # 既存の submodule の参照の更新は中身を変える。更新前の commit は取得されていないことが多く中身を比べられない
  # ので、gitlink のパスが skip 対象で、中身もすべて skip 対象で常時実行の一致がありえない（`vendor/sub` と
  # `vendor/sub/**`、または `vendor/**` で覆う）ときだけ skip し、それ以外は全体実行にする
  if [ "${old_mode}" = "${GITLINK}" ] || [ "${new_mode}" = "${GITLINK}" ]; then
    { matches_any "${path}" "${skip_res[@]}" && subtree_is_skip "${path}"; } || finish true gitlink-change
  elif ! matches_any "${path}" "${skip_res[@]}"; then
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
# ツリーのパスは repo のルートからの相対なので、作業ツリーを見るときはルートを付ける
root_dir=$(git rev-parse --show-cdup 2> /dev/null) || finish true diff-failed
root_dir=${root_dir:-.}
check_tree "${base}"
check_tree "${head}"
check_worktree
[ -z "${list_file}" ] || finish true non-skip-path
finish false all-skip
