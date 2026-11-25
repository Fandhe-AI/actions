#!/usr/bin/env bash
# 変更ファイルから、再テストする crate（`cargo test` の `-p` の並び）を求める。
# 判断できないときは必ず全体実行（scope が空）に倒す。テストすべき crate を落とすのが最も重い誤り。
# bash 3.2 互換。cargo・git・jq（1.6・1.7・1.7.1・1.8.2 で確認）と基本コマンドだけを使う。
#
# 入力（環境変数）:
#   CODE_FILES     changed-paths の code-files（1 行 1 パスの一覧ファイル。パスはリポジトリのルートからの相対）
#   MANIFEST_PATH  対象の workspace の Cargo.toml（既定 Cargo.toml。リポジトリの中。作業ディレクトリからの相対か絶対）
#   MAX_PERCENT    影響を受ける crate がこの割合（%）以上なら全体実行（0〜100 の整数。既定 70）
#   FEATURE_ARGS   呼び出し側が cargo test に渡す feature の引数をそのまま（既定は空）。空か、ちょうど `--all-features`
#                  のときだけ範囲を絞る。それ以外（--features・-F・--no-default-features、空白や改行を含むもの）は
#                  feature-args（全体実行）。-p で選ばない crate の feature を指定すると cargo が拒否し、
#                  --no-default-features では下の保証が成り立たないため
#
# 出力（標準出力に次の 4 行だけ。値は検証済みの文字だけで、$GITHUB_OUTPUT へそのまま書ける形）:
#   scope=-p a -p b     crate 名の昇順。空は全体実行（--workspace）
#   reason=<固定の語彙>  scope があるときは必ず scoped。全体実行の理由は次のどれか
#     no-code-files invalid-code-files unsafe-path invalid-max-percent invalid-manifest-path
#     missing-tool repo-root-failed internal-error manifest-changed build-config-changed special-file
#     metadata-failed metadata-invalid lockfile-invalid symlinked-path graph-failed feature-args
#     invalid-crate-name ambiguous-crate-name unmapped-path external-required-feature max-percent
#   affected-count=<n>  再テストする crate の数（求める前に全体実行と決めたときは空）
#   member-count=<n>    workspace の member の数（同上）
# 全体実行も内部エラーも終了コードは 0。0 以外で終わるか 4 行が揃わないとき、呼び出し側は全体実行として扱う。
#
# 保証: scope に入れた member 自身の feature の集合は --workspace のときと同じ（required-features と cfg(feature) の
# テストが選択から外れない）。そのために、その feature を増やしうる member と、required-features が `依存/feature` で
# 指す依存先の member も scope に足す（外部の crate を指すときは external-required-feature）。FEATURE_ARGS が空か
# `--all-features` のときに成り立つ（--all-features では選んだ crate の feature はすべて有効になる）
#
# 前提（確かめずに信頼するもの）:
#   - 一覧は changed-paths が、この作業ディレクトリのリポジトリで作ったもの。作業ツリーと HEAD の一致、差分の
#     完全さ（改名の両側を含む）、削除された symlink と submodule は changed-paths が判定する（一覧からは分からない）。
#     submodule の中の symlink と、追跡していない symlink（target と manifest のパスの途中を除く）は見ない。
#     workspace のルートの package では、target のファイルとディレクトリの外にある symlink と submodule も見ない
#     （changed-paths は skip-globs に入らない symlink を全体実行にし、submodule の更新は special-file になる）
#   - PATH・CARGO_HOME・RUSTUP_HOME・RUSTUP_TOOLCHAIN などの環境と、ignore された生成物。PR のコードを実行する
#     step より前に置く（同じ job の前の step は信頼する。changed-paths の信頼境界と同じ）。cargo を / で起動するので、
#     ファイルシステムのルートに書き込める永続 runner では、PR のコードが / に rust-toolchain や .cargo を残せる。
#     その runner では特に、PR のコードを動かす step より前に使う（前の job が残したものは信頼する環境に含む）
#   - 変更していない Cargo.toml の中身（base と同じ）。workspace の外を指す path 依存の manifest も cargo が読む。
#     cargo の起動前に、MANIFEST_PATH のリポジトリの中の各要素、Cargo.toml という名前の追跡している symlink、
#     リポジトリの外のディレクトリを指す追跡している symlink を拒否する（symlinked-path）。ignore されたファイル
#     （FIFO など）は信頼する環境に含む
#   - workspace の Cargo.lock があり、cargo が書いた形のままであること（commit していない workspace と、手で整形したり
#     注釈を足したりした Cargo.lock では、毎回 lockfile-invalid になる）。cargo の設定の resolver.lockfile-path で別の
#     場所に置く repo では使わない（環境変数だけは見て lockfile-invalid にする）
#   - cargo は / で起動し、リポジトリと祖先の rust-toolchain と .cargo を読ませない。そのため rustup の既定の
#     toolchain（rustup default か RUSTUP_TOOLCHAIN）が要る。無いとき（rust-toolchain-setup の allow-network-install が
#     --default-toolchain none で導入した直後など）と、それが manifest を読めない版のときは、毎回 metadata-failed
#     になる。既定の toolchain が未導入のときの自動導入は RUSTUP_AUTO_INSTALL=0 で止める
#     （rustup 1.29.3 で確認。この変数を知らない古い rustup は取得しにいくことがある）
#
# 対象外（判定しない。利用側が承知して使う）:
#   - イベントの種類（PR 以外は全体実行）。呼び出し側が先に判定する
#   - 範囲に入らない依存先（member と外部の crate）の feature の差。cargo は選んだ crate だけで依存の feature を統合する
#     ので、依存先は `-p` と `--workspace` で違う feature の組でビルドされうる。ある member が共有する依存先の feature を
#     有効にする構成では、(1) その feature の下でだけ落ちる別の member のテストが、その member だけの変更では通り、
#     (2) その feature に頼って feature を宣言していない member は、--workspace ではビルドできても -p ではできない。
#     外部の crate の feature は --no-deps では求められず、member だけ揃えても保証にならないので対象にしない。PR は範囲を
#     絞り main は常に全体実行する運用（main の全体実行が拾う）と、各 member が `-p` 単独でビルドできることを前提にする。
#     main の全体実行が無い repo では使わない。cargo の resolver.feature-unification = "workspace" は揃える手段だが、
#     安定版（1.100）では無視される
#   - 依存グラフに現れない入力（他の crate のファイルの include や #[path]、他の crate の fixture や実行ファイルを
#     読むテスト、member の中にあるコード生成の入力など）。どの member にも属さないパスの変更は unmapped-path になる
#   - [patch] / [replace] / paths などの差し替えは、Cargo.lock に現れる辺だけを見る
#   - Windows（cargo が返すパスの形が違うので metadata-invalid などになり、常に全体実行）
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

# affected.jq が返してよい全体実行の理由
is_full_reason() {
  case "$1" in
    metadata-invalid | lockfile-invalid | invalid-crate-name | ambiguous-crate-name | unmapped-path | \
      external-required-feature | max-percent) return 0 ;;
  esac
  return 1
}

# 変更されたら範囲を絞らないパスの理由を path_reason に入れる（該当しなければ空）。manifest と lockfile が変わると
# 変更後のグラフだけでは判断できず、toolchain と cargo・git の設定は全 crate のビルドに効く。どの階層でも、
# 大文字小文字を区別せずに判定する（区別しないファイルシステムでは綴り違いも同じファイルになる）
classify_path() {
  path_reason=""
  shopt -s nocasematch
  case "/$1" in
    */Cargo.toml) path_reason="manifest-changed" ;;
    */Cargo.lock | */rust-toolchain | */rust-toolchain.toml | */.cargo | */.cargo/* | /.github | /.github/* | \
      /.gitmodules | /.lfsconfig | */.gitattributes | */.gitignore) path_reason="build-config-changed" ;;
  esac
  shopt -u nocasematch
}

# パスに最も近い Cargo.toml のあるディレクトリ（ルートは空）を nearest に入れる。member の中にある member でない
# パッケージ（exclude したもの・fixture など）のファイルを、外側の member に対応づけないために使う
find_nearest_manifest() {
  local file
  nearest=$1
  while :; do
    case "${nearest}" in
      */*) nearest=${nearest%/*} ;;
      *) nearest="" ;;
    esac
    file="${root}/${nearest:+${nearest}/}Cargo.toml"
    if [ -e "${file}" ] || [ -L "${file}" ] || [ -z "${nearest}" ]; then
      return 0
    fi
  done
}

# ルートの下のパスの途中か末尾に symlink があるか
has_symlink() {
  local rest=${1#"${root}"/} current=${root}
  while [ -n "${rest}" ]; do
    current=${current}/${rest%%/*}
    [ ! -L "${current}" ] || return 0
    case "${rest}" in
      */*) rest=${rest#*/} ;;
      *) rest="" ;;
    esac
  done
  return 1
}

max_percent=${MAX_PERCENT:-70}
[[ "${max_percent}" =~ ${PERCENT_RE} ]] || finish invalid-max-percent
case "${FEATURE_ARGS-}" in
  '' | --all-features) ;;
  *) finish feature-args ;;
esac

# changed-paths が全体実行を返したとき code-files は空
[ -n "${CODE_FILES:-}" ] || finish no-code-files
{ [ -f "${CODE_FILES}" ] && [ ! -L "${CODE_FILES}" ] && [ -r "${CODE_FILES}" ]; } || finish invalid-code-files

for name in cargo git jq mktemp cat tr tail grep dirname; do
  command -v "${name}" > /dev/null 2>&1 || finish missing-tool
done

work_dir=$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/rust-affected.XXXXXX" 2> /dev/null) || finish internal-error
work_dir=$(cd -P -- "${work_dir}" 2> /dev/null && pwd -P) || finish internal-error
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
root=$(git rev-parse --show-toplevel 2> /dev/null && printf x) || finish repo-root-failed
root=${root%$'\n'x}
case "${root}" in
  /*) ;;
  *) finish repo-root-failed ;;
esac
[[ "${root}" != *[[:cntrl:]]* ]] || finish repo-root-failed
root=$(cd -P -- "${root}" 2> /dev/null && pwd -P) || finish repo-root-failed

manifest=${MANIFEST_PATH:-Cargo.toml}
[[ "${manifest}" != *[[:cntrl:]]* ]] || finish invalid-manifest-path
case "${manifest}" in
  /*) ;;
  *) manifest=${PWD%/}/${manifest} ;;
esac
[ "${manifest##*/}" = Cargo.toml ] && [ -f "${manifest}" ] || finish invalid-manifest-path
manifest_dir=$(cd -P -- "${manifest%/*}/" 2> /dev/null && pwd -P) || finish invalid-manifest-path
case "${manifest_dir}/" in
  "${root}"/*) ;;
  *) finish invalid-manifest-path ;;
esac
# 書かれたパスの要素のうち、リポジトリの中にある symlink を拒否する（リポジトリに入るまでの symlink は許す）。
# cargo には実体のパスを渡すが、書かれたパスの意味が変わる manifest で判定しない。最後の要素も同じ
rest=${manifest#/}
current=""
while [ -n "${rest}" ]; do
  current=${current}/${rest%%/*}
  case "${rest}" in
    */*) rest=${rest#*/} ;;
    *) rest="" ;;
  esac
  [ -L "${current}" ] || continue
  parent=$(cd -P -- "${current%/*}/" 2> /dev/null && pwd -P) || finish invalid-manifest-path
  case "${parent}/" in
    "${root}"/*) finish symlinked-path ;;
  esac
done
[ ! -L "${manifest_dir}/Cargo.toml" ] && [ -f "${manifest_dir}/Cargo.toml" ] || finish symlinked-path

# 一覧の全行を、cargo を起動する前に判定する
exec 4< "${work_dir}/list" || finish internal-error
exec 5> "${work_dir}/changed" || finish internal-error
ended=0
paths=()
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
  classify_path "${path}"
  [ -z "${path_reason}" ] || finish "${path_reason}"
  # 通常ファイルか、削除されて無いものだけを扱う（submodule・symlink・ディレクトリに変わったパスは扱わない）
  if [ -L "${root}/${path}" ] || { [ -e "${root}/${path}" ] && [ ! -f "${root}/${path}" ]; }; then
    finish special-file
  fi
  find_nearest_manifest "${path}"
  paths[${#paths[@]}]=${path}
  printf '%s\t%s\n' "${nearest}" "${path}" >&5 || finish internal-error
done
exec 4<&- || finish internal-error
exec 5>&- || finish internal-error
[ "${ended}" = 1 ] || finish internal-error

# 追跡している symlink と submodule（mode 120000 / 160000）のうち、先の変更が一覧のパスからは分からないものを
# 集める。名前の改行は置き換えて 1 行 1 件にする
git -c core.fsmonitor=false ls-files -s -z --full-name -- ':/' > "${work_dir}/index" 2> /dev/null || finish repo-root-failed
tr '\n\0' '\001\n' < "${work_dir}/index" > "${work_dir}/entries" || finish internal-error
rc=0
grep -E '^1[26]0000 ' < "${work_dir}/entries" > "${work_dir}/tracked" || rc=$?
[ "${rc}" -le 1 ] || finish internal-error
printf '%s\n' "${END_MARK}" >> "${work_dir}/tracked" || finish internal-error
exec 4< "${work_dir}/tracked" || finish internal-error
exec 5> "${work_dir}/links" || finish internal-error
ended=0
while IFS= read -r entry <&4; do
  if [ "${entry}" = "${END_MARK}" ]; then
    ended=1
    continue
  fi
  # cargo は workspace の member を glob と path でたどって Cargo.toml を読む。cargo を起動する前に、Cargo.toml という
  # 名前の symlink と、リポジトリの外のディレクトリを指す symlink を拒否する（リポジトリの外のファイルを読ませない）
  if [ "${entry%% *}" = 120000 ]; then
    case "/${entry#*$'\t'}" in
      */[Cc][Aa][Rr][Gg][Oo].[Tt][Oo][Mm][Ll]) finish symlinked-path ;;
    esac
    if target=$(cd -P -- "${root}/${entry#*$'\t'}/" 2> /dev/null && pwd -P); then
      case "${target}/" in
        "${root}"/*) ;;
        *) finish symlinked-path ;;
      esac
    fi
  fi
  # 指し先が通常ファイルなら、それが一覧にあるときだけ。ディレクトリと、指し先の無いもの（削除を含む）は常に
  file=${root}/${entry#*$'\t'}
  if [ -f "${file}" ]; then
    hit=0
    for path in "${paths[@]}"; do
      if [ "${file}" -ef "${root}/${path}" ]; then
        hit=1
        break
      fi
    done
    [ "${hit}" = 1 ] || continue
  fi
  printf '%s\n' "${entry}" >&5 || finish internal-error
done
exec 4<&- || finish internal-error
exec 5>&- || finish internal-error
[ "${ended}" = 1 ] || finish internal-error

# --no-deps を外さない。外すと依存の解決のために rustc が起動し、.cargo/config.toml の rustc-wrapper などで PR の
# コードが動きうる（レジストリの取得も要る）。/ で起動するのは、rustup が cwd の祖先の rust-toolchain（path は任意の
# cargo を指せる）を、cargo が cwd の祖先の .cargo/config.toml を読むため。変更の有無に依らず読ませない。
# cargo と jq のエラー出力には Cargo.toml の中身が出る（workflow command になりうる）ので捨てる
(cd / && RUSTUP_AUTO_INSTALL=0 cargo metadata --no-deps --format-version 1 --offline \
  --manifest-path "${manifest_dir}/Cargo.toml") < /dev/null > "${work_dir}/metadata.json" 2> /dev/null || finish metadata-failed

# manifest と target のパスに symlink があると、変更として現れるのは別のパスになるので範囲を絞らない。
# jq は $HOME/.jq を読み込むので、HOME をそれが無い場所に向ける
HOME=${work_dir} jq -rs --arg mark "${END_MARK}" '
  .[0] | (.workspace_root, (.packages[] | .manifest_path, .targets[].src_path), $mark)
  | if type == "string" and all(explode[]; . >= 32 and . != 127) then . else error("path") end
' < "${work_dir}/metadata.json" > "${work_dir}/paths" 2> /dev/null || finish metadata-invalid
exec 4< "${work_dir}/paths" || finish internal-error
workspace_root=""
ended=0
while IFS= read -r path <&4; do
  if [ "${path}" = "${END_MARK}" ]; then
    ended=1
    continue
  fi
  [ -n "${workspace_root}" ] || workspace_root=${path}
  case "${path}" in
    "${root}"/*) ! has_symlink "${path}" || finish symlinked-path ;;
  esac
done
exec 4<&- || finish internal-error
[ "${ended}" = 1 ] || finish internal-error
case "${workspace_root}/" in
  "${root}"/*) ;;
  *) finish metadata-invalid ;;
esac
[ -z "${CARGO_RESOLVER_LOCKFILE_PATH:-}" ] || finish lockfile-invalid
lockfile=${workspace_root}/Cargo.lock
[ -f "${lockfile}" ] && [ ! -L "${lockfile}" ] && [ -r "${lockfile}" ] || finish lockfile-invalid

result=$(HOME=${work_dir} jq -rs --arg root "${root}" --argjson max "${max_percent}" \
  --rawfile changed "${work_dir}/changed" --rawfile links "${work_dir}/links" --rawfile lock "${lockfile}" \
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
