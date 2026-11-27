#!/usr/bin/env bash
# 変更ファイルから、再テストする crate（`cargo test` の `-p` の並び）を求める。
# 判断できないときは必ず全体実行（scope が空）に倒す。テストすべき crate を落とすのが最も重い誤り。
# bash 3.2 互換。cargo・git・jq（1.6・1.7・1.7.1・1.8.2 で確認）と基本コマンドだけを使う。同じディレクトリの affected.jq と toml.jq を読む。
#
# 入力（環境変数）:
#   CODE_FILES     changed-paths の code-files（1 行 1 パスの一覧ファイル。パスはリポジトリのルートからの相対）
#   EVENT_NAME / EXPECTED_SHA / PR_HEAD_SHA
#                  github.event_name・github.sha・github.event.pull_request.head.sha。skip-globs で除外される前の全差分を、
#                  changed-paths と同じ基準（テストマージコミットの HEAD^1..HEAD）で自分で求めるために使う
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
#     not-pull-request unverified-diff diff-failed code-files-mismatch skipped-source dependency-override
#     config-reference-changed unreadable-config unowned-link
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
#   - 一覧は changed-paths が、この作業ディレクトリのリポジトリで作ったもの。作業ツリーと HEAD の一致は changed-paths が
#     判定する。差分は自分でも求め、一覧がその部分集合であること（違えば code-files-mismatch）を確かめる。
#     skip-globs で除外された変更も、manifest・Cargo.lock・toolchain・cargo と git の設定（build-config-changed など）、
#     symlink と submodule（special-file）、Rust のソース（*.rs。skipped-source）なら全体実行にする。それ以外の除外された
#     変更（文書など）はテストが読まないという skip-globs の宣言を信頼する（include_str! で読む README などは対象外）。
#     ただしこれは呼ばれたときだけ働く。変更がすべて skip-globs に一致すると changed-paths が run=false を返し、
#     この script は呼ばれない。skip-globs に Rust のビルドとテストが読むパスを入れないのは呼び出し側の契約（README）。
#     submodule の中の symlink と、追跡していない symlink（target と manifest のパスの途中を除く）は見ない。
#     member（workspace のルートの package を含む。target の外も含む）の中の symlink と submodule は、その member を
#     再テストする（通常ファイルを指す symlink は、そのファイルが変わったときだけ。ディレクトリを指すもの・指す先の
#     無いもの・submodule は常に）。どの member にも属さない submodule は見ない（中身の更新は special-file になる）。
#     どの member にも属さない symlink は、skip-globs で除外されなかった変更が指す先にあれば unowned-link で全体実行に
#     する（除外された変更だけなら、指す先はテストが読まないという skip-globs の宣言を信頼する。skip-globs に入らない
#     パスのリンクが除外されたファイルを指すときは、changed-paths が全体実行にする）
#   - PATH・CARGO_HOME・RUSTUP_HOME・RUSTUP_TOOLCHAIN と、cargo と rustc の環境変数（RUSTC・RUSTC_WRAPPER・
#     RUSTC_WORKSPACE_WRAPPER・RUSTDOC・RUSTFLAGS・RUSTDOCFLAGS・CARGO_ENCODED_RUSTFLAGS・CARGO_BUILD_*・
#     CARGO_TARGET_<triple>_LINKER / RUNNER / RUSTFLAGS など）、ignore された生成物。これらがリポジトリの中のファイルを
#     指していても、その変更は判定しない（設定ファイルに書いたものだけを判定する）。PR のコードを実行する
#     step より前に置く（同じ job の前の step は信頼する。changed-paths の信頼境界と同じ）。cargo を / で起動するので、
#     ファイルシステムのルートに書き込める永続 runner では、PR のコードが / に rust-toolchain や .cargo を残せる。
#     その runner では特に、PR のコードを動かす step より前に使う（前の job が残したものは信頼する環境に含む）
#   - 変更していない Cargo.toml の中身（base と同じ）。workspace の外を指す path 依存の manifest も cargo が読む。
#     cargo の起動前に、MANIFEST_PATH のリポジトリの中の各要素、Cargo.toml という名前の追跡している symlink、
#     リポジトリの外のディレクトリを指す追跡している symlink を拒否する（symlinked-path）。ignore されたファイル
#     （FIFO など）は信頼する環境に含む
#   - Cargo.lock の解決結果がテストのときと同じであること。member から member への辺は metadata から取り、Cargo.lock に
#     member の依存が無ければ lockfile-invalid にする。workspace の外の path 依存を持つ member は常に再テストするので、
#     古い Cargo.lock で外のパッケージを経由する辺を読み落としても範囲は狭くならない。registry と git のパッケージが member
#     に依存できるのは差し替え（[patch]・[replace]・paths）を通したときだけなので、workspace のルートの Cargo.toml、
#     追跡している .cargo/config(.toml)、リポジトリの祖先と CARGO_HOME の設定にそれらが書かれていれば（toml.jq で
#     テーブルとキーの位置を読んで判定する。読めない書き方は unreadable-config）dependency-override で全体実行にする。cargo test には --locked を
#     付ける（古い Cargo.lock はテストのときに失敗として現れる）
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
#     絞り main は常に全体実行する運用（main の全体実行が見つける。push の後なので、見つかるのはマージの後）と、
#     各 member が `-p` 単独でビルドできることを前提にする。main の全体実行が無い repo では使わない。cargo の
#     resolver.feature-unification = "workspace" は揃える手段だが、安定版（1.100）では無視される
#   - 依存グラフに現れない入力（他の crate のファイルの include や #[path]、他の crate の fixture や実行ファイルを
#     読むテスト、member の中にあるコード生成の入力など）。どの member にも属さないパスの変更は unmapped-path になる
#   - 呼び出し側の cargo test の --config による差し替えと、ignore されたファイル（設定を含む）。README の「呼び出し側の契約」で禁じる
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
# toml.jq に読ませる Cargo.toml と設定の大きさの上限（バイト）
readonly TOML_MAX_BYTES=262144
readonly SHA_RE='^([0-9a-f]{40}|[0-9a-f]{64})$'
readonly OID='[0-9a-f]{40,64}'
readonly MODES='(000000|100644|100755|120000|160000)'
readonly META_RE="^:${MODES} ${MODES} ${OID} ${OID} ([AMDT])\$"
readonly PARENTS_RE="^(${OID}) (${OID}) (${OID})\$"
# 判定に使えるパス（changed-paths の許可と同じ文字）と、後段に 1 行 1 件で渡せる名前（ASCII の表示できる文字）
readonly SAFE_PATH_RE='^[A-Za-z0-9._/+@ -]+$'
readonly PRINTABLE_RE='^[ -~]+$'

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
      external-required-feature | unowned-link | max-percent) return 0 ;;
  esac
  return 1
}

# ディレクトリの実体のパスを physical に入れる。コマンド置換は末尾の改行を削るので、印を付けて取り出し、
# 制御文字を含むものは使わない（削った後の別のパスを検査しない）
physical_dir() {
  physical=$(cd -P -- "$1" 2> /dev/null && pwd -P && printf x) || return 1
  physical=${physical%$'\n'x}
  [[ "${physical}" == /* && "${physical}" != *[[:cntrl:]]* ]]
}

# 設定が指す絶対パスを、作業ツリー上で要素ごとにたどる。リポジトリの外の symlink は実体へ進み、リポジトリの中の
# symlink（ルートの直下を含む）と最後の要素の symlink は指す先を確かめないので 1 を返す。リポジトリの中なら ref_rel に
# ルートからの相対パス、外なら空を入れる。大文字小文字を区別しない FS では別の綴りが同じファイルを指すので、
# ルートとの比較は大文字小文字を区別しない（区別する FS では全体実行が増えるだけ）。存在しない要素かディレクトリで
# ない要素の後の .. は、カーネルでは打ち消されず開けない（その要素の追加・削除で意味が変わる）ので 1 を返す
reference_path() {
  local rest=${1#/} cur="" comp next rc=0
  ref_rel=""
  shopt -s nocasematch
  while [ -n "${rest}" ]; do
    comp=${rest%%/*}
    case "${rest}" in
      */*) rest=${rest#*/} ;;
      *) rest="" ;;
    esac
    case "${comp}" in
      '' | .) continue ;;
      ..)
        if [ -n "${cur}" ] && [ ! -d "${cur}" ]; then
          rc=1
          break
        fi
        cur=${cur%/*}
        continue
        ;;
    esac
    next=${cur}/${comp}
    if [ -L "${next}" ]; then
      case "${cur}/" in
        "${root}"/*) rc=1 ;;
      esac
      [ "${rc}" = 0 ] && [ -n "${rest}" ] && physical_dir "${next}/" || rc=1
      [ "${rc}" = 0 ] || break
      cur=${physical%/}
    else
      cur=${next}
    fi
  done
  if [ "${rc}" = 0 ]; then
    case "${cur}" in
      "${root}") rc=1 ;;
      "${root}"/*) ref_rel=${cur:${#root}+1} ;;
    esac
  fi
  shopt -u nocasematch
  return "${rc}"
}

# 指す先の無いリンク $1（ルートからの相対）の中身 $2 を、作業ツリー上でたどれるところまで実体で解き（途中の symlink は
# 実体へ進む）、残りは字句的につなぐ。ltarget にルートからの相対（先頭に /。ルートは空）を入れる。外を指すものは
# 「-」、解けないもの（制御文字・空・実体のパスに制御文字・存在しない要素かディレクトリでない要素の後の ..）は「?」。
# 存在しない要素の後の .. はカーネルでは打ち消されないので、字句的に打ち消すと、その要素が消えて切れたリンクを
# 別の場所（変わっていないもの）と比べてしまう
lexical_target() {
  local text=$2 rest cur comp next missing=0
  ltarget="?"
  [ -n "${text}" ] && [[ "${text}" != *[[:cntrl:]]* ]] || return 0
  case "${text}" in
    /*) cur="" ;;
    *)
      case "$1" in
        */*) physical_dir "${root}/${1%/*}/" || return 0 ;;
        *) physical=${root} ;;
      esac
      cur=${physical%/}
      ;;
  esac
  rest=${text#/}
  while [ -n "${rest}" ]; do
    comp=${rest%%/*}
    case "${rest}" in
      */*) rest=${rest#*/} ;;
      *) rest="" ;;
    esac
    case "${comp}" in
      '' | .) ;;
      ..)
        [ "${missing}" = 0 ] || return 0
        cur=${cur%/*}
        ;;
      *)
        next=${cur}/${comp}
        if [ "${missing}" = 0 ] && [ -d "${next}" ]; then
          physical_dir "${next}/" || return 0
          cur=${physical%/}
        else
          cur=${next}
          missing=1
        fi
        ;;
    esac
  done
  shopt -s nocasematch
  case "${cur}/" in
    "${root}"/*) ltarget=${cur:${#root}} ;;
    *) ltarget="-" ;;
  esac
  shopt -u nocasematch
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

for name in cargo git jq mktemp cat tr tail grep sed sort comm wc awk readlink xargs find sh ls rm; do
  command -v "${name}" > /dev/null 2>&1 || finish missing-tool
done

work_dir=$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/rust-affected.XXXXXX" 2> /dev/null) || finish internal-error
physical_dir "${work_dir}" || finish internal-error
work_dir=${physical}
case "${BASH_SOURCE[0]}" in
  */*) physical_dir "${BASH_SOURCE[0]%/*}/" || finish internal-error ;;
  *) physical_dir . || finish internal-error ;;
esac
here=${physical}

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
physical_dir "${root}" || finish repo-root-failed
root=${physical}
# jq に渡すと UTF-8 として読めないバイトは置き換わる。置き換わらない（往復で同じ）ルートだけを使う
[ "$(HOME=/nonexistent jq -nj --arg r "${root}" '$r' 2> /dev/null && printf x)" = "${root}x" ] || finish repo-root-failed

manifest=${MANIFEST_PATH:-Cargo.toml}
[[ "${manifest}" != *[[:cntrl:]]* ]] || finish invalid-manifest-path
case "${manifest}" in
  /*) ;;
  *) manifest=${PWD%/}/${manifest} ;;
esac
[ "${manifest##*/}" = Cargo.toml ] && [ -f "${manifest}" ] || finish invalid-manifest-path
physical_dir "${manifest%/*}/" || finish invalid-manifest-path
manifest_dir=${physical}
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
  physical_dir "${current%/*}/" || finish invalid-manifest-path
  case "${physical}/" in
    "${root}"/*) finish symlinked-path ;;
  esac
done
[ ! -L "${manifest_dir}/Cargo.toml" ] && [ -f "${manifest_dir}/Cargo.toml" ] || finish symlinked-path

# 一覧の全行を、cargo を起動する前に判定する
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
  classify_path "${path}"
  [ -z "${path_reason}" ] || finish "${path_reason}"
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

# skip-globs で除外される前の全差分を、changed-paths と同じ基準で求める（テストマージコミットの両親の間）。
# HEAD が github.sha でない、親が 2 つでない、第 2 親が PR の head でないときは確かめられないので全体実行にする
[ "${EVENT_NAME:-}" = pull_request ] || finish not-pull-request
[[ "${EXPECTED_SHA:-}" =~ ${SHA_RE} ]] && [[ "${PR_HEAD_SHA:-}" =~ ${SHA_RE} ]] || finish unverified-diff
export GIT_NO_REPLACE_OBJECTS=1 GIT_GRAFT_FILE=/dev/null
head=$(git rev-parse --verify --quiet 'HEAD^{commit}' 2> /dev/null) || finish unverified-diff
[ "${head}" = "${EXPECTED_SHA}" ] || finish unverified-diff
parents=$(git rev-list --parents -n 1 "${head}" -- 2> /dev/null) || finish unverified-diff
[[ "${parents}" =~ ${PARENTS_RE} ]] || finish unverified-diff
base=${BASH_REMATCH[2]}
[ "${BASH_REMATCH[1]}" = "${head}" ] && [ "${BASH_REMATCH[3]}" = "${PR_HEAD_SHA}" ] || finish unverified-diff
git diff --raw --no-abbrev --no-renames --no-relative --no-ext-diff --ignore-submodules=none -z \
  "${base}" "${head}" -- > "${work_dir}/diff" 2> /dev/null || finish diff-failed
printf '%s\0' "${END_MARK}" >> "${work_dir}/diff" || finish internal-error
exec 4< "${work_dir}/diff" || finish internal-error
exec 5> "${work_dir}/all" || finish internal-error
ended=0
meta=""
all_paths=()
while IFS= read -r -d '' meta <&4; do
  [ "${ended}" = 0 ] || finish diff-failed
  if [ "${meta}" = "${END_MARK}" ]; then
    ended=1
    meta=""
    continue
  fi
  IFS= read -r -d '' path <&4 || finish diff-failed
  [[ "${meta}" =~ ${META_RE} ]] || finish diff-failed
  old_mode=${BASH_REMATCH[1]}
  new_mode=${BASH_REMATCH[2]}
  status=${BASH_REMATCH[3]}
  [[ "${path}" =~ ${SAFE_PATH_RE} ]] || finish unsafe-path
  case "/${path}/" in
    *//* | *./* | *' /'*) finish unsafe-path ;;
  esac
  classify_path "${path}"
  [ -z "${path_reason}" ] || finish "${path_reason}"
  [ "${status}" != T ] || finish special-file
  case "${old_mode}:${new_mode}" in
    120000:* | *:120000 | 160000:* | *:160000) finish special-file ;;
  esac
  printf '%s\n' "${path}" >&5 || finish internal-error
  all_paths[${#all_paths[@]}]=${path}
  meta=""
done
exec 4<&- || finish internal-error
exec 5>&- || finish internal-error
[ "${ended}" = 1 ] && [ -z "${meta}" ] || finish diff-failed
# 一覧は全差分の部分集合でなければならない。全差分から一覧を除いたもの（skip-globs で除外された変更）は、Rust の
# ソースなら全体実行にする（除外されると、その crate の変更が範囲に現れない）
sed '$d' "${work_dir}/list" | sort -u > "${work_dir}/code.sorted" || finish internal-error
sort -u "${work_dir}/all" > "${work_dir}/all.sorted" || finish internal-error
comm -23 "${work_dir}/code.sorted" "${work_dir}/all.sorted" > "${work_dir}/extra" || finish internal-error
[ ! -s "${work_dir}/extra" ] || finish code-files-mismatch
comm -13 "${work_dir}/code.sorted" "${work_dir}/all.sorted" > "${work_dir}/skipped" || finish internal-error
rc=0
grep -iq '\.rs$' "${work_dir}/skipped" || rc=$?
case "${rc}" in
  0) finish skipped-source ;;
  1) ;;
  *) finish internal-error ;;
esac

# 追跡している symlink と submodule（mode 120000 / 160000）のうち、先の変更が一覧のパスからは分からないものを集め、
# 追跡している .cargo/config(.toml) を集める。名前は NUL 区切りのまま扱い、置き換えた値で検査しない
git -c core.fsmonitor=false ls-files -s -z --full-name -- ':/' > "${work_dir}/index" 2> /dev/null || finish repo-root-failed
printf '%s\0' "${END_MARK}" >> "${work_dir}/index" || finish internal-error
exec 4< "${work_dir}/index" || finish internal-error
exec 5> "${work_dir}/links" || finish internal-error
ended=0
configs=()
link_entries=()
link_kinds=()
link_targets=()
link_names=()
while IFS= read -r -d '' entry <&4; do
  [ "${ended}" = 0 ] || finish internal-error
  if [ "${entry}" = "${END_MARK}" ]; then
    ended=1
    continue
  fi
  [[ "${entry}" == *$'\t'* ]] || finish internal-error
  mode=${entry%% *}
  name=${entry#*$'\t'}
  case "/${name}" in
    */[.][Cc][Aa][Rr][Gg][Oo]/[Cc][Oo][Nn][Ff][Ii][Gg] | */[.][Cc][Aa][Rr][Gg][Oo]/[Cc][Oo][Nn][Ff][Ii][Gg].[Tt][Oo][Mm][Ll])
      # symlink や submodule の設定は中身を確かめられない
      [ "${mode}" = 100644 ] || [ "${mode}" = 100755 ] || finish dependency-override
      configs[${#configs[@]}]=${name}
      ;;
  esac
  case "${mode}" in
    120000 | 160000) ;;
    *) continue ;;
  esac
  # cargo は workspace の member を glob と path でたどって Cargo.toml を読む。cargo を起動する前に、Cargo.toml という
  # 名前の symlink と、リポジトリの外のディレクトリを指す symlink を拒否する（リポジトリの外のファイルを読ませない）
  if [ "${mode}" = 120000 ]; then
    case "/${name}" in
      */[Cc][Aa][Rr][Gg][Oo].[Tt][Oo][Mm][Ll]) finish symlinked-path ;;
    esac
    # 後段（jq）には 1 行 1 件で渡すので、改行や制御文字、ASCII 以外を含む名前は表せない
    [[ "${name}" =~ ${PRINTABLE_RE} ]] || finish unsafe-path
    # 指す先の変更は、すべての symlink の名前を集めてから下で判定する
    link_entries[${#link_entries[@]}]=${entry}
    link_names[${#link_names[@]}]=${name}
    if [ -f "${root}/${name}" ]; then
      link_kinds[${#link_kinds[@]}]="file"
      link_targets[${#link_targets[@]}]=""
    elif physical_dir "${root}/${name}/"; then
      case "${physical}/" in
        "${root}"/*) ;;
        *) finish symlinked-path ;;
      esac
      link_kinds[${#link_kinds[@]}]="dir"
      link_targets[${#link_targets[@]}]=${physical#"${root}"}
    elif [ -d "${root}/${name}" ]; then
      finish symlinked-path
    else
      # 指す先の無いもの（削除を含む）。リンクの中身（指す先の文字列）を字句的に解き、リポジトリの中なら記録する
      link_kinds[${#link_kinds[@]}]="none"
      oid=${entry#* }
      oid=${oid%% *}
      # 大きさを先に調べ、PATH_MAX（4096）を超える中身は読まずに解けないとする（カーネルも解かない）
      link_size=$(git cat-file -s "${oid}" 2> /dev/null) || finish internal-error
      [[ "${link_size}" =~ ^[0-9]+$ ]] || finish internal-error
      ltarget="?"
      if [ "${link_size}" -le 4096 ]; then
        { link_text=$(git cat-file blob "${oid}" 2> /dev/null && printf x); } 2> /dev/null || finish internal-error
        link_text=${link_text%x}
        # コマンド置換は NUL を落とすので、読んだ長さが blob の大きさと違えば解かない
        [ "${link_size}" != "${#link_text}" ] || lexical_target "${name}" "${link_text}"
      fi
      link_targets[${#link_targets[@]}]=${ltarget}
    fi
    continue
  fi
  [[ "${name}" =~ ${PRINTABLE_RE} ]] || finish unsafe-path
  # submodule の中身は、参照の更新（special-file になる）なしには変わらないので、持ち主の判定にだけ使う
  printf 's %s\n' "${entry}" >&5 || finish internal-error
done
exec 4<&- || finish internal-error
[ "${ended}" = 1 ] || finish internal-error

# 通常ファイルを指す symlink の実体のパスを fpath に入れる（ルートからの相対、先頭に /。外なら空）。たどれなければ 1
resolve_file() {
  local p=$1 n=0 t
  while [ -L "${p}" ]; do
    n=$((n + 1))
    [ "${n}" -le 40 ] || return 1
    { t=$(readlink -- "${p}" 2> /dev/null && printf x); } 2> /dev/null || return 1
    t=${t%$'\n'x}
    [ -n "${t}" ] && [[ "${t}" != *[[:cntrl:]]* ]] || return 1
    case "${t}" in
      /*) p=${t} ;;
      *) p=${p%/*}/${t} ;;
    esac
  done
  physical_dir "${p%/*}/" || return 1
  fpath=""
  shopt -s nocasematch
  case "${physical}/" in
    "${root}"/*) fpath=${physical:${#root}}/${p##*/} ;;
  esac
  shopt -u nocasematch
}
# symlink ごとに「種類<TAB>指す先<TAB>名前<TAB>inode」を書く（種類は file・dir・none。指す先はルートからの相対で先頭に
# /、ルートは空。file でたどれないものは ?）。下の awk は ASCII の大文字小文字だけを畳むので、ASCII の外の文字を含む
# 行き先は綴りで比べられない（大文字小文字を ASCII の外まで畳む FS では、ケルビン記号 U+212A の名前で k のファイルを
# 開ける）。変更パスは ASCII に限る（それ以外は unsafe-path）ので、そうした行き先が現れるのは symlink の中身だけ。
# git の checkout はハードリンクを作らないが、作業ツリーで後から作られると、綴りの違う追跡しているファイルが同じ
# ファイルになる（リンク数が 2 以上のものは find -links +1 を 1 回でまとめて調べる）。これらのファイルとディレクトリを
# 指すものは、綴りでなくファイルの同一性（inode）で比べる。inode は、全差分のパス・一覧のパスの祖先のディレクトリ・
# symlink の親の祖先のディレクトリをまとめて ls -di で 1 回だけ求め（inode だけで比べるので、別の FS の同じ番号は
# 一致とみなし、c の側に倒れる）、行き先は 1 件ずつ求める。どちらも ls の出力の名前をキーにしない（GNU ls は
# QUOTING_STYLE などで名前を引用して出す）。行き先は行の先頭の番号だけを読み、まとめて求めるものは渡した順で対応づけて
# 名前の一致を確かめる。指す先の無いものは解けないとする
: > "${work_dir}/file-targets" || finish internal-error
: > "${work_dir}/file-index" || finish internal-error
i=0
while [ "${i}" -lt "${#link_entries[@]}" ]; do
  if [ "${link_kinds[i]}" = file ]; then
    if resolve_file "${root}/${link_names[i]}"; then link_targets[i]=${fpath:--}; else link_targets[i]="?"; fi
    case "${link_targets[i]}" in
      /*)
        printf '%s\0' "${root}${link_targets[i]}" >> "${work_dir}/file-targets" || finish internal-error
        printf '%s\t%s\n' "${i}" "${root}${link_targets[i]}" >> "${work_dir}/file-index" || finish internal-error
        ;;
    esac
  fi
  i=$((i + 1))
done
# リンク数が 2 以上のファイルを指す symlink の番号を multi_links に印す（find の出力と番号の表を awk で 1 回で突き合わせ、
# リンクごとに出力を走査しない）。パスには改行もタブも無い（ルートと行き先に制御文字が無いことを確かめている）。
# find は渡したパスをそのまま出すはずだが、ls と同じく出力の名前を信じない。出力の各行が渡したパスのどれかと完全に
# 一致することを確かめ、1 行でも外れれば internal-error（変換されて一致しないと、ハードリンクを見落とす側に倒れる）
multi_links=()
if [ -s "${work_dir}/file-targets" ]; then
  xargs -0 sh -c 'exec find "$@" -prune -links +1 -print' sh < "${work_dir}/file-targets" \
    > "${work_dir}/multi-links" 2> /dev/null || finish internal-error
  if [ -s "${work_dir}/multi-links" ]; then
    awk -F '\t' '
      FNR == 1 { f++ }
      f == 1 { known[$2] = 1; next }
      f == 2 { if (!($0 in known)) { bad = 1; exit } m[$0] = 1; next }
      ($2 in m) { print $1 }
      END { if (bad || f != 3) exit 1 }
    ' "${work_dir}/file-index" "${work_dir}/multi-links" "${work_dir}/file-index" > "${work_dir}/multi-index" 2> /dev/null ||
      finish internal-error
    while IFS= read -r j; do
      [[ "${j}" =~ ^[0-9]+$ ]] || finish internal-error
      multi_links[j]=1
    done < "${work_dir}/multi-index"
  fi
fi
# 同一性で比べる symlink の行き先の inode を求める（求められなければ ?）。ls は色の設定を外して呼ぶ（下と同じ）
link_inode() {
  local out
  inode="?"
  out=$(cd / && unset CLICOLOR CLICOLOR_FORCE LS_COLORS && ls -diL -- "$1" 2> /dev/null) || return 0
  out=${out#"${out%%[! ]*}"}
  out=${out%% *}
  if [[ "${out}" =~ ^[0-9]+$ ]]; then inode=${out}; fi
}
exec 6> "${work_dir}/link-targets" || finish internal-error
by_inode=0
i=0
while [ "${i}" -lt "${#link_entries[@]}" ]; do
  target=${link_targets[i]}
  inode=""
  case "${link_kinds[i]}:${target}" in
    file:/*)
      if [[ "${target}" == *[^\ -~]* ]] || [ -n "${multi_links[i]:-}" ]; then link_inode "${root}${target}"; fi
      ;;
    dir:*[^\ -~]*) link_inode "${root}${target}" ;;
    *[^\ -~]*) target="?" ;;
  esac
  [ -z "${inode}" ] || by_inode=1
  printf '%s\t%s\t%s\t%s\n' "${link_kinds[i]}" "${target}" "${link_names[i]}" "${inode}" >&6 || finish internal-error
  i=$((i + 1))
done
exec 6>&- || finish internal-error
# 同一性で比べるものがあるときだけ、比べる相手の inode を「inode<TAB>パス」で 1 回で求める（無いパスは除く）
: > "${work_dir}/inodes" || finish internal-error
if [ "${by_inode}" = 1 ]; then
  : > "${work_dir}/inode-paths" || finish internal-error
  add_ancestors() {
    local d=$1
    while :; do
      [ ! -e "${root}/${d}" ] || printf '%s\n' "${d}" >> "${work_dir}/inode-paths" || finish internal-error
      case "${d}" in
        */*) d=${d%/*} ;;
        *) return 0 ;;
      esac
    done
  }
  for path in ${all_paths[@]+"${all_paths[@]}"}; do add_ancestors "${path}"; done
  for path in ${link_names[@]+"${link_names[@]}"}; do
    case "${path}" in */*) add_ancestors "${path%/*}" ;; esac
  done
  if [ -s "${work_dir}/inode-paths" ]; then
    # パスは ASCII の表示できる文字だけ（タブも改行も含まない）。各行の先頭の番号を、渡したパスに渡した順で対応づけ、
    # 番号の後の名前が渡したパスと完全に一致することを 1 行ずつ確かめる（ls の出力の名前をキーにしない）。GNU ls は
    # QUOTING_STYLE で名前を引用して出し、ロケールの順に並べ替えうるので、QUOTING_STYLE=literal と LC_ALL=C で上書きし、
    # -f で並べ替えさせない（BSD ls は QUOTING_STYLE を読まない）。BSD ls は CLICOLOR と CLICOLOR_FORCE があると端末で
    # なくても名前に色の制御文字を付けるので、サブシェルの中で色の設定（GNU の LS_COLORS も）を外して呼ぶ。渡す前に
    # C の順に揃えて重複を除くので、C の順に並べ替える ls でも対応は崩れない。件数が合わないか、番号と名前の形で
    # ないか、名前が一致しない行があれば internal-error
    LC_ALL=C sort -u < "${work_dir}/inode-paths" > "${work_dir}/inode-paths.sorted" || finish internal-error
    (cd "${root}" && unset CLICOLOR CLICOLOR_FORCE LS_COLORS &&
      tr '\n' '\0' < "${work_dir}/inode-paths.sorted" | LC_ALL=C QUOTING_STYLE=literal xargs -0 ls -dfi1L --) \
      > "${work_dir}/inode-numbers" 2> /dev/null || finish internal-error
    LC_ALL=C awk '
      FILENAME == ARGV[1] {
        # BSD ls は番号の桁を左の空白で揃える。番号と名前の間は空白 1 つ
        if (!match($0, /^ *[0-9]+ /)) { bad = 1; exit }
        num = substr($0, 1, RLENGTH - 1)
        sub(/^ +/, "", num)
        ino[++n] = num
        name[n] = substr($0, RLENGTH + 1)
        next
      }
      {
        if ((name[FNR] "") != ($0 "")) { bad = 1; exit }
        print ino[FNR] "\t" $0
        m = FNR
      }
      END { if (bad || m != n) exit 1 }
    ' "${work_dir}/inode-numbers" "${work_dir}/inode-paths.sorted" > "${work_dir}/inodes" 2> /dev/null || finish internal-error
  fi
fi
: > "${work_dir}/link-names" || finish internal-error
if [ "${#link_names[@]}" -gt 0 ]; then
  printf '%s\n' "${link_names[@]}" > "${work_dir}/link-names" || finish internal-error
fi
# symlink の印を awk で 1 回で求める（symlink の数だけ一覧を走査しない）。パスは大文字小文字を畳んで比べる。印は、
# skip-globs で除外されなかった変更が指す先にある（または分からない）とき c、それ以外は s、書かないものは -。
# - 通常ファイルを指すもの: 全差分に同じファイル（実体のパス）があるときだけ書く（skip-globs で除外された変更も含めて
#   比べ、除外されたファイルを指すリンクも見落とさない）。一覧にあれば c
# - ディレクトリを指すもの: 常に書く。配下（自身を含む）に一覧のパスか、判定中のリンク以外の symlink（さらに先が
#   変わりうる）があれば c。祖先を指すリンクは自分自身が配下に入るので、それは数えない
# - 指す先の無いもの（削除を含む）: 常に書く。行き先（経路の symlink は実体へ進めたもの）か配下が一覧にあるか、
#   行き先かその経路に別の symlink（たどれなかったもの）があれば c。経路の自分自身（解けない循環で、どの変更でも
#   直らない）は数えない。解けないもの（?）は c、外を指すもの（-）は s
# - inode で比べるもの: ファイルなら、全差分のうち同じ inode のものが一覧にあれば c、全差分にだけあれば s、どれにも
#   無ければ書かない。ディレクトリなら、一覧のパスの祖先か、判定中のリンク以外の symlink の親の祖先に同じ inode が
#   あれば c。inode を求められなかったもの（?）は c
awk -F '\t' '
  function prefixes(set, p,   n, k, parts, acc) {
    n = split(tolower(p), parts, "/")
    acc = ""
    for (k = 1; k <= n; k++) {
      acc = acc "/" parts[k]
      set[acc]++
    }
  }
  function has_ancestor(set, t, own,   n, k, parts, acc) {
    n = split(substr(tolower(t), 2), parts, "/")
    acc = ""
    for (k = 1; k <= n; k++) {
      acc = acc "/" parts[k]
      # 畳んだ名前が自分と同じでも、同じ名前のリンクがほかにもあれば（大文字小文字を区別する FS の別のリンク）数える
      if ((acc in set) && (acc != own || set[acc] > 1)) return 1
    }
    return 0
  }
  # パス p の親から上の祖先のディレクトリの inode を anc に集める（ino_of にあるものだけ）
  function ancestors(anc, p,   d) {
    d = p
    while (sub(/\/[^\/]*$/, "", d)) if (d in ino_of) anc[ino_of[d]] = 1
  }
  function build(   k, a, x, seen) {
    for (k = 1; k <= nall; k++) {
      if (!(alls[k] in ino_of)) continue
      all_ino[ino_of[alls[k]]] = 1
      if (alls[k] in code_raw) code_ino[ino_of[alls[k]]] = 1
    }
    for (k = 1; k <= ncode; k++) ancestors(code_anc, codes[k])
    for (k = 1; k <= nlink; k++) {
      split("", seen)
      ancestors(seen, links[k])
      for (x in seen) link_anc[x]++
    }
  }
  FILENAME == ARGV[1] { prefixes(code_under, $0); code["/" tolower($0)] = 1; codes[++ncode] = $0; code_raw[$0] = 1; next }
  FILENAME == ARGV[2] { all["/" tolower($0)] = 1; alls[++nall] = $0; next }
  FILENAME == ARGV[3] { prefixes(link_under, $0); link["/" tolower($0)]++; links[++nlink] = $0; next }
  FILENAME == ARGV[4] { ino_of[$2] = $1; next }
  {
    kind = $1; t = $2; lt = tolower(t); own = "/" tolower($3)
    if ($4 != "") {
      if (!built) { build(); built = 1 }
      ino = $4
      if (ino == "?") flag = "c"
      else if (kind == "file") flag = (ino in code_ino) ? "c" : ((ino in all_ino) ? "s" : "-")
      else {
        split("", mine)
        ancestors(mine, $3)
        others = ((ino in link_anc) ? link_anc[ino] : 0) - ((ino in mine) ? 1 : 0)
        flag = ((ino in code_anc) || others > 0) ? "c" : "s"
      }
      print flag
      next
    }
    if (kind == "file") {
      if (t == "?") flag = "c"
      else if (t == "-" || !(lt in all)) flag = "-"
      else flag = (lt in code) ? "c" : "s"
    } else if (kind == "dir") {
      # 配下のリンクの数から、配下にある判定中のリンク自身を引く
      if (t == "?") flag = "c"
      else if (t == "-") flag = "s"
      else if (t == "") flag = (ncode > 0 || nlink > 1) ? "c" : "s"
      else {
        others = (lt in link_under) ? link_under[lt] : 0
        if (index(own, lt "/") == 1) others--
        flag = ((lt in code_under) || others > 0) ? "c" : "s"
      }
    } else {
      if (t == "?") flag = "c"
      else if (t == "-") flag = "s"
      else if (t == "") flag = (ncode > 0) ? "c" : "s"
      else flag = ((lt in code_under) || has_ancestor(link, t, own)) ? "c" : "s"
    }
    print flag
  }
' "${work_dir}/code.sorted" "${work_dir}/all.sorted" "${work_dir}/link-names" "${work_dir}/inodes" "${work_dir}/link-targets" \
  > "${work_dir}/link-flags" 2> /dev/null || finish internal-error
exec 6< "${work_dir}/link-flags" || finish internal-error
i=0
while [ "${i}" -lt "${#link_entries[@]}" ]; do
  IFS= read -r flag <&6 || finish internal-error
  case "${flag}" in
    c | s) printf '%s %s\n' "${flag}" "${link_entries[i]}" >&5 || finish internal-error ;;
    -) ;;
    *) finish internal-error ;;
  esac
  i=$((i + 1))
done
IFS= read -r flag <&6 && finish internal-error
exec 6<&- || finish internal-error
exec 5>&- || finish internal-error

# --no-deps を外さない。外すと依存の解決のために rustc が起動し、.cargo/config.toml の rustc-wrapper などで PR の
# コードが動きうる（レジストリの取得も要る）。/ で起動するのは、rustup が cwd の祖先の rust-toolchain（path は任意の
# cargo を指せる）を、cargo が cwd の祖先の .cargo/config.toml を読むため。変更の有無に依らず読ませない。
# cargo と jq のエラー出力には Cargo.toml の中身が出る（workflow command になりうる）ので捨てる
(cd / && RUSTUP_AUTO_INSTALL=0 cargo metadata --no-deps --format-version 1 --offline \
  --manifest-path "${manifest_dir}/Cargo.toml") < /dev/null > "${work_dir}/metadata.json" 2> /dev/null || finish metadata-failed

# manifest と target のパスに symlink があると、変更として現れるのは別のパスになるので範囲を絞らない。jq は UTF-8 として
# 読めないバイトを U+FFFD に置き換えるので、それを含むパスは置き換えた後の別のパスを検査することになり、使わない。
# jq は $HOME/.jq を読み込むので、HOME をそれが無い場所に向ける
HOME=${work_dir} jq -rs --arg mark "${END_MARK}" '
  .[0] | (.workspace_root, (.packages[] | .manifest_path, .targets[].src_path), $mark)
  | if type == "string" and all(explode[]; . >= 32 and . != 127 and . != 65533) then . else error("path") end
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

# Cargo.toml と cargo の設定を toml.jq で読む（キーの位置で判定する。読めない書き方は unreadable-config）。
# - 依存の差し替え（Cargo.toml の [patch]・[replace]、設定の [patch]・paths・include）があると、registry や git の
#   パッケージを経由して member に戻る辺が Cargo.lock の古さによって変わりうるので、dependency-override にする
# - 設定がビルド全体に効くファイル（rustc・rustc-wrapper・rustc-workspace-wrapper・rustdoc・linker・runner・
#   [source] の directory・local-registry・file:// の取得元、認証のプログラム、http.cainfo、
#   build.target の target spec・[env] の relative なパス）を指していれば、その変更は crate の中にあっても全体実行に
#   する（config-reference-changed）。指す先を確かめられない書き方（rustflags の中のパス・相対の基準が分からない
#   [env]・links の上書き・[unstable]）は unreadable-config にする。runner と認証のプログラムは cargo と同じく、文字列なら
#   空白で分けた各語を、配列なら各要素を分けずに見る（引数の / を含む相対パスは実行時の作業ディレクトリが基準なので
#   unreadable-config。file の URL のホスト部・% エンコード・クエリ・フラグメントも同じ）。それ以外は文字列全体をパスと
#   して見る。指す先の経路のリポジトリの中に symlink があるもの、最後の要素が
#   symlink のもの、ASCII の表示できる文字以外を含むものは unreadable-config にする。大文字小文字を区別しない FS を
#   考え、指す先と変更の比較は大文字小文字を区別しない。256 KiB を超えるファイルと 4096 文字を超える行は読まない
#   （unreadable-config）
# 読むのは、workspace のルートの Cargo.toml（必ずある）、追跡している .cargo/config(.toml)（必ずある）、リポジトリの
# ルートとその祖先、CARGO_HOME の設定（あれば）。設定の相対パスの基準は .cargo の親ディレクトリ
tomls=("${workspace_root}/Cargo.toml")
kinds=(manifest)
bases=("${workspace_root}")
for name in ${configs[@]+"${configs[@]}"}; do
  tomls[${#tomls[@]}]=${root}/${name}
  kinds[${#kinds[@]}]=config
  dir=${root}/${name%/*}
  bases[${#bases[@]}]=${dir%/*}
done
required_count=${#tomls[@]}
dir=${root}
while :; do
  for file in config config.toml; do
    tomls[${#tomls[@]}]=${dir%/}/.cargo/${file}
    kinds[${#kinds[@]}]=config
    bases[${#bases[@]}]=${dir}
  done
  [ "${dir}" != / ] || break
  dir=${dir%/*}
  [ -n "${dir}" ] || dir=/
done
cargo_home=${CARGO_HOME:-${HOME:+${HOME}/.cargo}}
if [ -n "${cargo_home}" ] && physical_dir "${cargo_home}"; then
  for file in config config.toml; do
    tomls[${#tomls[@]}]=${physical}/${file}
    kinds[${#kinds[@]}]=config
    dir=${physical%/*}
    bases[${#bases[@]}]=${dir:-/}
  done
elif [ -n "${cargo_home}" ] && { [ -e "${cargo_home}" ] || [ -L "${cargo_home}" ]; }; then
  finish unreadable-config
fi
i=0
while [ "${i}" -lt "${#tomls[@]}" ]; do
  file=${tomls[i]}
  if [ "${i}" -lt "${required_count}" ]; then
    # リポジトリの中のものは symlink でない通常ファイルに限る
    [ -f "${file}" ] && [ ! -L "${file}" ] || finish dependency-override
  elif ! [ -e "${file}" ] && ! [ -L "${file}" ]; then
    i=$((i + 1))
    continue
  else
    [ -f "${file}" ] || finish dependency-override
  fi
  # 大きな入力は toml.jq が遅いので読まない
  size=$(wc -c < "${file}" 2> /dev/null) || finish unreadable-config
  [[ "${size}" =~ ^[[:space:]]*[0-9]+[[:space:]]*$ ]] && [ "$((size))" -le "${TOML_MAX_BYTES}" ] || finish unreadable-config
  HOME=${work_dir} jq -nr --rawfile text "${file}" --arg kind "${kinds[i]}" --arg base "${bases[i]}" --arg root "${root}" \
    --arg mark "${END_MARK}" -f "${here}/toml.jq" > "${work_dir}/toml" 2> /dev/null || finish unreadable-config
  exec 4< "${work_dir}/toml" || finish internal-error
  IFS= read -r status <&4 || finish unreadable-config
  case "${status}" in
    ok) ;;
    override) finish dependency-override ;;
    *) finish unreadable-config ;;
  esac
  # 続く行は設定が指すリポジトリの中のパス。終端の印まで読めたときだけ使う
  ended=0
  while IFS= read -r ref <&4; do
    [ "${ended}" = 0 ] || finish unreadable-config
    if [ "${ref}" = "${END_MARK}" ]; then
      ended=1
      continue
    fi
    reference_path "${ref}" || finish unreadable-config
    [ -n "${ref_rel}" ] || continue
    [[ "${ref_rel}" =~ ${SAFE_PATH_RE} ]] || finish unreadable-config
    hit=0
    shopt -s nocasematch
    for path in ${all_paths[@]+"${all_paths[@]}"}; do
      case "${path}" in
        "${ref_rel}" | "${ref_rel}"/*) hit=1 ;;
      esac
    done
    shopt -u nocasematch
    [ "${hit}" = 0 ] || finish config-reference-changed
  done
  exec 4<&- || finish internal-error
  [ "${ended}" = 1 ] || finish unreadable-config
  i=$((i + 1))
done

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
