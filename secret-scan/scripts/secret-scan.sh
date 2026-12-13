#!/usr/bin/env bash
# 秘密情報の混入検査の検出器（secret-scan/README.md）。1 つの commit（tree）の全ファイルの全行を走査する。
#
# 呼び出し:
#   secret-scan.sh [--repo <dir>] [--exclude-from <file>] [--show-paths] <revision>
#     --repo          走査する git リポジトリ（既定はカレントディレクトリ）。bare でも作業ツリーなしでもよい
#                     （オブジェクトだけを読む。作業ツリー・index は見ない）
#     --exclude-from  本文の走査から外すパスの一覧（1 行 1 件の glob の pathspec。空行と # で始まる行は無視）
#     --show-paths    該当ファイルのパスも出す（手元の端末用。公開ログでは使わない）
#     <revision>      走査する commit / tree（例: HEAD・commit の SHA）
#   それ以外の引数は usage を出して終了コード 2。
#
# 規則表（Fandhe-AI/fandhe-auth の scripts/hooks/secret-scan.sh の 7 規則を移植したもの）:
#   env-file         .env 系ファイル（.env.example / .sample / .template は雛形として除外）
#   vendor-token     ベンダー固有トークン形式（sk-・ghp_・github_pat_・AKIA・xox?-・AIza）。いずれも前の文字によらず
#                    検出する。sk- は一致したトークンが `-` 区切りの短い語だけから成るとき（ファイル名の途中など）に限って除く
#   private-key      秘密鍵ヘッダー（RSA・EC・DSA・OPENSSH・PGP・ENCRYPTED を含む）
#   jwt              JWT の形の文字列（ヘッダ・ペイロードの 2 区画が eyJ で始まる）
#   jwk-private      JWK の秘密成分 "d" に base64url の長い値を入れた形
#   credential-url   認証情報入り接続文字列（scheme の後に user:pass 形式の認証情報が付く形）
#   assignment       api key・secret・token・password・passphrase・recovery code の語への、
#                    引用符付きの長い値（base64・base64url・16 進を含む 16 文字以上）の代入
#
# 出力の契約（値・パス・コミットの件名を出さない）: 規則 ID ごとの件数・合計件数・走査したファイル数だけを出す。
# 一致した行・値・値の一部・長さ・パスは出さない（--show-paths のときだけパスを出す）。
# 診断は固定の文言だけで、git・シェルの生の診断（パスを含み得る）は捨てる（--show-paths のときは捨てない）。
#
# 走査範囲: <revision> の tree の全ファイルの全行（空の tree との差分の追加行として読む）。本文は `git diff --text` で
# 受けるため、.gitattributes の binary・-diff 属性や NUL を含むファイルも走査する。NUL は取り除いた版と空白へ
# 置き換えた版の両方で照合する。照合できるのは上の規則表の形式（行内の文字列）だけで、圧縮・エンコード（base64 等）・
# 複数行に分割された値・規則に無い形の値は検出できない。コミット履歴（過去の commit・コミットメッセージ）と
# submodule の中は走査しない。保守的なヒューリスティックであり、網羅的なスキャナの代替ではない。
#
# 除外: --exclude-from の一覧は本文の走査だけに効く（:(top,exclude,glob) の pathspec として git に渡す）。
# env-file の名前の検査は除外より前に全パスへ掛かる。`:` または `!` で始まる行は誤用として 2 にする。
# tree にファイルが無いとき・除外の結果走査するファイルが 0 件のときは 2 にする（fail-closed）。
#
# 終了コード: 0 = 検出なし / 1 = 検出 / 2 = 検査を完了できない（fail-closed）。
# 回帰テストは secret-scan/tests/test.sh。
set -euo pipefail

# パターンは ASCII のみ。UTF-8 ロケールのままだと非 UTF-8 のバイト列を含む行で bash の
# [[ =~ ]] が一致しなくなり（macOS・glibc とも）、同じ行のトークンを見逃すため C ロケールで照合する。
export LC_ALL=C

# fd 4: 元の標準エラー。固定の文言（診断・集計）はすべてここへ出す。--show-paths が無いときは fd 2 を捨てる。
exec 4>&2

# 想定外の失敗（set -e 相当）は検出（1）と取り違えないよう、すべて検査不能（2）として止める（fail-closed）。
set -E
trap 'echo "secret-scan: internal error; aborting" >&4; exit 2' ERR
# bash 3.2 はコマンド置換の中でも ERR の trap を実行する（失敗を || で受けても内部エラーの文言が出る）ため、
# 失敗し得るコマンド置換は先頭で trap - ERR を置く。
# ERR の trap が効かない失敗（set -u の未定義変数など）でシェルが 1 で終わると、検出（1）と取り違える。
# 集計を出し終えた（reported=1）ときだけ 0 / 1 を返し、それ以外の 0 / 1 での終了は検査不能（2）にする。
reported=0
tmp_dir=""
# shellcheck disable=SC2329 # trap からの間接の呼び出し
on_exit() {
  local rc=$?
  if [ -n "${tmp_dir}" ]; then
    rm -rf -- "${tmp_dir}" || true
  fi
  if [ "${rc}" -le 1 ] && [ "${reported}" -ne 1 ]; then
    echo "secret-scan: internal error; aborting" >&4
    exit 2
  fi
  exit "${rc}"
}
trap on_exit EXIT

usage() {
  echo "usage: secret-scan.sh [--repo <dir>] [--exclude-from <file>] [--show-paths] <revision>" >&4
  exit 2
}

repo="."
exclude_from=""
show_paths=0
rev=""
rev_set=0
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
    --show-paths)
      show_paths=1
      shift
      ;;
    -*) usage ;;
    *)
      [ "${rev_set}" -eq 0 ] || usage
      rev="$1"
      rev_set=1
      shift
      ;;
  esac
done
[ "${rev_set}" -eq 1 ] && [ -n "${rev}" ] && [ -n "${repo}" ] || usage

# 公開ログ用（既定）では、シェル自身と外部コマンドの診断を含む標準エラー全体を捨てる（診断はパス・値を含み得る）。
if [ "${show_paths}" -eq 0 ]; then
  exec 2> /dev/null
fi

# 外部コマンドは使う前にすべて確かめる（欠けていれば検査不能（2）。fail-closed）。
for _c in git mktemp rm tr cmp; do
  if ! command -v "${_c}" > /dev/null 2>&1; then
    echo "secret-scan: required command not found on PATH: ${_c}; aborting" >&4
    exit 2
  fi
done
unset _c

# 呼び出し元の GIT_*（GIT_DIR・GIT_CONFIG_PARAMETERS・GIT_*_PATHSPECS 等）で走査対象・pathspec の解釈・
# 出力形式が変わらないよう、すべて外す。システム・グローバルの設定も読まない（diff.relative・diff.external 等）。
for _v in $(compgen -e); do
  case "${_v}" in
    GIT_*) unset "${_v}" ;;
  esac
done
unset _v
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_ATTR_NOSYSTEM=1
# 置換参照（refs/replace/）でオブジェクトの中身が差し替わると、検査対象と実際の内容が食い違う。無効にする。
export GIT_NO_REPLACE_OBJECTS=1
# git の呼び出しは、設定で外部プログラムを起動し得る経路（hooks・fsmonitor）を無効にして通す。
g() {
  git -c core.hooksPath=/dev/null -c core.fsmonitor=false "$@"
}

# 行に対する規則（bash 3.2 互換のため添字配列を並べる）。nocase_from 以降は大文字小文字を区別しない。
rule_ids=(vendor-token private-key jwt jwk-private credential-url assignment)
rule_pats=(
  # sk- 以外のベンダー形式。前の文字で除外しない（英数字・`_` に続けたトークンも検出する）。sk- は下の sk_pattern で別に見る
  'ghp_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|AKIA[0-9A-Z]{16}|xox[baprs]-[A-Za-z0-9-]{10,}|AIza[0-9A-Za-z_-]{35}'
  'BEGIN (RSA |EC |DSA |OPENSSH |PGP |ENCRYPTED )?PRIVATE KEY'
  'eyJ[A-Za-z0-9_-]{8,}\.eyJ[A-Za-z0-9_-]{8,}\.'
  '"d"[[:space:]]*:[[:space:]]*"[A-Za-z0-9_-]{40,}"'
  # 本ファイル自身が自分の規則に一致しないよう、`://` を分割して書く
  # パスワード部が `$` で始まるもの（`${TOKEN}`・`$TOKEN` などの変数の参照）は値ではないので一致させない（移植元との差分）
  '[a-zA-Z][a-zA-Z0-9+.-]*:''//[^[:space:]/@:]+:[^[:space:]/@$][^[:space:]/@]*@'
  '(api[_-]?key|secret|token|password|passphrase|recovery[_-]?codes?)["'"'"']?[[:space:]]*[:=][[:space:]]*["'"'"'][A-Za-z0-9_+/=-]{16,}'
)
nocase_from=5
rule_count="${#rule_ids[@]}"
# vendor-token の sk-。前の文字では除外しない（前の境界を置くと `abc`・`x_`・`ta` などに続けたキーが通る）。
# 誤検知の除外は一致したトークン自体の形だけで決める: sk- 以降が `-` 区切りの短い区間（各 1〜15 文字で、
# 英小文字だけ・数字だけのどちらか）だけから成るもの（`task-548-…` のようなファイル名・kebab-case の語の途中）だけを
# 除き、大文字・`_`・英字と数字の混在・16 文字以上の区間・空の区間を含むものは検出する。トークンは最長一致で取るので、
# 語の並びにキーを連結しても全体が検出側に倒れる。
# 2 つの式は .github/workflows/ai-review.yml の「Scan output for credentials」の sk_pattern・sk_benign と同じ文字列に
# 保つ（変えるときは両方を変える。一致は secret-scan/tests/test.sh と ai-review/scripts/preflight-decide.test.mjs が確かめる）。
# sk_benign はトークン全体に当てる（ai-review は grep -x、ここでは ^( )$ で囲む）。大文字小文字を区別して照合する。
sk_pattern='sk-[A-Za-z0-9_-]{20,}'
sk_benign='sk-([a-z]{1,15}|[0-9]{1,15})(-([a-z]{1,15}|[0-9]{1,15}))*'
# 早道: 大文字小文字を区別する規則をまとめた 1 つの正規表現と、区別しない規則をまとめた 1 つの正規表現。
# どちらにも一致しない行（ほとんどの行）は規則ごとの照合を省く。一致した行は規則ごとの照合で最初の規則を決める
# （判定は規則ごとの照合と同じ。早道は照合の回数を減らすだけ）。
cs_any="(${sk_pattern})" ci_any=""
for ((i = 0; i < rule_count; i++)); do
  if [ "${i}" -lt "${nocase_from}" ]; then
    cs_any="${cs_any:+${cs_any}|}(${rule_pats[i]})"
  else
    ci_any="${ci_any:+${ci_any}|}(${rule_pats[i]})"
  fi
done

# sk_suspect <line>: 行の中の sk- のトークンを左から順に（grep -o と同じく最左最長で重ならずに）取り出し、
# 除外の形に当たらないものが 1 つでもあれば 0・無ければ 1。照合の失敗（[[ =~ ]] の 2）は終了コード 2 で止める。
# 呼び出し元は nocasematch を外した状態で呼ぶ（付いていると [a-z] が大文字に当たり、キーを除外してしまう）。
sk_suspect() {
  local rest="$1" tok rc
  while :; do
    rc=0
    # shellcheck disable=SC2319 # 取りたいのは [[ =~ ]] 自体の終了状態（0 / 1 / 2）
    [[ "${rest}" =~ ${sk_pattern} ]] || rc=$?
    if [ "${rc}" -eq 1 ]; then
      return 1
    elif [ "${rc}" -gt 1 ]; then
      echo "secret-scan: regex evaluation failed; aborting" >&4
      exit 2
    fi
    tok="${BASH_REMATCH[0]}"
    if [ -z "${tok}" ]; then
      echo "secret-scan: regex evaluation failed; aborting" >&4
      exit 2
    fi
    rc=0
    # shellcheck disable=SC2319
    [[ "${tok}" =~ ^(${sk_benign})$ ]] || rc=$?
    if [ "${rc}" -eq 1 ]; then
      return 0
    elif [ "${rc}" -gt 1 ]; then
      echo "secret-scan: regex evaluation failed; aborting" >&4
      exit 2
    fi
    # 除外の形のトークン。その後ろから次のトークンを探す（最左の一致なので、最初の出現がこのトークン）
    rest="${rest#*"${tok}"}"
  done
}

# classify_line <line>: 一致した最初の規則の添字を hit に入れて 0・どれにも一致しなければ 1。
# 判定は bash の [[ =~ ]]（POSIX ERE）で行い、grep の実装差による fail-open 経路を持たない。
# [[ =~ ]] の 2（正規表現のコンパイル失敗）を「一致なし」と同一視すると検査できないまま合格するため、
# その場で終了コード 2 で止める。追加行ごとに呼ばれるため、プロセス起動（サブシェル・コマンド置換）を使わない。
hit=-1
classify_line() {
  local i rc
  hit=-1
  rc=0
  # shellcheck disable=SC2319 # 取りたいのは [[ =~ ]] 自体の終了状態（0 / 1 / 2）
  [[ "$1" =~ ${cs_any} ]] || rc=$?
  if [ "${rc}" -eq 1 ]; then
    rc=0
    shopt -s nocasematch
    # shellcheck disable=SC2319
    [[ "$1" =~ ${ci_any} ]] || rc=$?
    shopt -u nocasematch
    [ "${rc}" -ne 1 ] || return 1
  fi
  if [ "${rc}" -gt 1 ]; then
    echo "secret-scan: regex evaluation failed; aborting" >&4
    exit 2
  fi
  for ((i = 0; i < rule_count; i++)); do
    if [ "${i}" -eq "${nocase_from}" ]; then
      shopt -s nocasematch
    fi
    rc=0
    # shellcheck disable=SC2319 # 取りたいのは [[ =~ ]] 自体の終了状態（0 / 1 / 2）
    [[ "$1" =~ ${rule_pats[i]} ]] || rc=$?
    # vendor-token の sk- は形で判定する（nocase_from より前なので nocasematch は外れている）
    if [ "${rc}" -eq 1 ] && [ "${i}" -eq 0 ] && sk_suspect "$1"; then
      rc=0
    fi
    if [ "${rc}" -eq 0 ]; then
      hit="${i}"
      break
    elif [ "${rc}" -gt 1 ]; then
      shopt -u nocasematch
      echo "secret-scan: regex evaluation failed; aborting" >&4
      exit 2
    fi
  done
  shopt -u nocasematch
  [ "${hit}" -ge 0 ]
}

# 自己テスト: 正規表現が実装差・ロケールで機能しない環境では検査結果を信用できないため止める。
# 一致させたい例示値は実行時に組み立て、本ファイル自体が検出されないようにする。
q='"' at='@' dash='-----' hi=$'\xe9'
jwk_d="Abcdefghij""Abcdefghij""Abcdefghij""Abcdefghij""Abcdefghij"
selftest_fail() {
  echo "secret-scan: self-test failed (regex engine / locale mismatch?); aborting" >&4
  exit 2
}
# expect_rule <規則 ID> <行>: その規則に分類されること
expect_rule() {
  classify_line "$2" || selftest_fail
  [ "${rule_ids[hit]}" = "$1" ] || selftest_fail
}
# expect_none <行>: どの規則にも一致しないこと
expect_none() {
  if classify_line "$1"; then selftest_fail; fi
}
expect_rule vendor-token "+caf${hi} gh""p_abcdefghijklmnopqrstuvwx"
expect_rule private-key "+${dash}BEGIN OPENSSH PRIVATE"" KEY${dash}"
expect_rule private-key "+${dash}BEGIN ENCRYPTED PRIVATE"" KEY${dash}"
expect_rule jwt "+x = eyJ""hbGciOiJFUzI1NiJ9.eyJ""zdWIiOiJ1c2VyMSJ9.abc"
expect_rule jwk-private "+{${q}d${q}: ${q}${jwk_d}${q}}"
expect_rule credential-url "+db: postgres:""//user:pass${at}host:5432/db"
expect_rule assignment "+password = ${q}Hunter2Hunter2Hunter2${q}"
expect_rule assignment "+API_KEY: ${q}abcdefghijklmnop1234${q}"
expect_rule assignment "+recovery_codes = ${q}Abcd1234-Efgh5678-Ijkl${q}"
expect_rule assignment "+${q}passphrase${q}: ${q}abc_DEF+ghi/JKL=mno-pqr${q}"
# shellcheck disable=SC2016 # ${DB_PASSWORD} は展開させない例示値
expect_none '+password = "${DB_PASSWORD}"'
expect_none '+token = "<placeholder-value-here>"'
expect_none '+see https://example.com/path'
expect_none "+  sha256: $(printf 'ab%.0s' {1..32})"
expect_none "+password = ${q}short${q}"
expect_none "+ask-this-question-about-everything-here"
expect_rule vendor-token "+key=s""k-abcdefghijklmnopqrstuvwx"
# sk- は前の文字によらず検出し、`-` 区切りの短い語だけから成るトークン（ファイル名の途中など）だけを除く
expect_none "+see docs/x/tas""k-548-deployment-form-comparison.md"
expect_rule vendor-token "+abcs""k-Zq9Xw2Zq9Xw2Zq9Xw2Zq9Xw2"
expect_rule vendor-token "+x_s""k-proj-Ab3dEf7HAb3dEf7HAb3dEf7H"
expect_rule vendor-token "+tas""k-548-deployment-form-comparison.md tas""k-0a1b2c3d0a1b2c3d0a1b2c3d0a1b2c3d"
expect_rule vendor-token "+tas""k-548-deployment-s""k-ant-api03-Ab_C-d9xAb_C-d9xAb_C-d9x"
expect_rule assignment "+tas""k-548-deployment-form token = ${q}Hunter2Hunter2Hunter2${q}"
expect_rule vendor-token "+xgh""p_abcdefghijklmnopqrstuvwx"
expect_rule vendor-token "+gh""p_abcdefghijklmnopqrstuvwx"
expect_none "+url = https:""//x-access-token:\${TOKEN}${at}github.com/o/r.git"
expect_rule credential-url "+url = https:""//x-access-token:v\${TOKEN}${at}github.com/o/r.git"

# 走査対象のリポジトリへ移る。CDPATH で別のディレクトリを選ばないよう先に外す。
unset CDPATH
# --exclude-from の相対パスは、起動時のカレントディレクトリを基準にする（cd の前に絶対パスにする）。
case "${exclude_from}" in
  '' | /*) ;;
  *) exclude_from="${PWD}/${exclude_from}" ;;
esac
case "${repo}" in
  /*) ;;
  *) repo="./${repo}" ;;
esac
if ! cd -- "${repo}"; then
  echo "secret-scan: cannot enter the repository; aborting" >&4
  exit 2
fi
if ! g rev-parse --git-dir > /dev/null; then
  echo "secret-scan: not a git repository; aborting" >&4
  exit 2
fi

# 走査する tree を 1 回だけ解決して固定する（以降はこの ID だけを使う）。`-` で始まる revision はオプションと
# 取り違えないよう拒否する。
case "${rev}" in
  -*)
    echo "secret-scan: cannot resolve the revision; aborting" >&4
    exit 2
    ;;
esac
tree_id=""
if ! tree_id="$(trap - ERR; g rev-parse --verify --quiet --end-of-options "${rev}^{tree}")" ||
  ! [[ "${tree_id}" =~ ^[0-9a-f]{40}([0-9a-f]{24})?$ ]]; then
  echo "secret-scan: cannot resolve the revision; aborting" >&4
  exit 2
fi
empty_tree=""
if ! empty_tree="$(trap - ERR; g hash-object -t tree --stdin < /dev/null)" ||
  ! [[ "${empty_tree}" =~ ^[0-9a-f]{40}([0-9a-f]{24})?$ ]]; then
  echo "secret-scan: failed to resolve the empty tree; aborting" >&4
  exit 2
fi

if ! tmp_dir="$(trap - ERR; mktemp -d "${TMPDIR:-/tmp}/secret-scan.XXXXXX")" || [ -z "${tmp_dir}" ]; then
  tmp_dir=""
  echo "secret-scan: mktemp failed; aborting" >&4
  exit 2
fi

# 本文の走査の pathspec。先頭は tree 全体（:(top) でカレントディレクトリに依らない）で、除外を後ろに足す。
# 配列は空にならない（bash 3.2 の set -u で空配列の展開が落ちる経路を作らない）。
pathspecs=(":(top)")
exclude_invalid() {
  echo "secret-scan: invalid exclude pattern; aborting" >&4
  exit 2
}
if [ -n "${exclude_from}" ]; then
  if [ ! -f "${exclude_from}" ] || [ ! -r "${exclude_from}" ]; then
    echo "secret-scan: cannot read the exclude list; aborting" >&4
    exit 2
  fi
  while IFS= read -r pat || [ -n "${pat}" ]; do
    pat="${pat%$'\r'}"
    # 前後の空白・タブを外す（bash 3.2 で動く形。外部コマンドを起こさない）
    pat="${pat#"${pat%%[![:space:]]*}"}"
    pat="${pat%"${pat##*[![:space:]]}"}"
    case "${pat}" in
      '' | '#'*) continue ;;
      ':'* | '!'*) exclude_invalid ;;
    esac
    pathspecs+=(":(top,exclude,glob)${pat}")
  done < "${exclude_from}" || {
    echo "secret-scan: cannot read the exclude list; aborting" >&4
    exit 2
  }
fi

# 利用者の git 設定で出力形式が変わると追加行・ファイル名を取りこぼすため固定する。
#   --no-color: color.diff / color.ui = always で行頭に色コードが付き `+` 行を検出できなくなる
#   --no-ext-diff / --no-textconv: diff.external・textconv ドライバが本文を差し替える
#   --text: .gitattributes の binary・-diff 属性で本文が検査から外れるのを防ぐ。NUL を含むファイルも本文を走査する
#   --no-renames: リネームの検出を使わない（空の tree との差分では全部が追加になる）
#   --no-relative: diff.relative でカレントディレクトリの下だけに絞られない
#   core.quotePath=false: 非 ASCII のパスをヘッダで 8 進に引用させない（--show-paths の表示用）
#   --src-prefix / --dst-prefix: diff.noprefix・diff.mnemonicPrefix でヘッダが `+++ b/` 以外になる
# リビジョンの後ろは `--` で区切る。
tree_diff() {
  g -c core.quotePath=false diff --no-color --no-ext-diff --no-textconv --text --no-renames --no-relative \
    --submodule=short --src-prefix=a/ --dst-prefix=b/ "${empty_tree}" "${tree_id}" "$@"
}

# git の出力は一度ファイルへ書き出してから読む。`done <<< "$(git ...)"` やパイプでは git の失敗が
# set -e / pipefail に掛からず「対象なし」として合格してしまう（fail-open）。

# 検出の集計。規則ごとの件数（rule_hits の添字は rule_ids と同じ）・env-file の件数・該当ファイル。
rule_hits=()
for ((i = 0; i < rule_count; i++)); do
  rule_hits+=(0)
done
env_hits=0
flagged_files=""
flagged_count=0
add_flagged() {
  if [[ "${flagged_files}" != *"  $1"$'\n'* ]]; then
    flagged_files+="  $1"$'\n'
    flagged_count=$((flagged_count + 1))
  fi
}

# 1. .env 系ファイル（除外より前に全パスへ掛ける）。-z で受け、非 ASCII を含むパスが引用されて末尾一致しなくなるのを防ぐ。
if ! tree_diff --name-only -z -- ":(top)" > "${tmp_dir}/names-all"; then
  echo "secret-scan: failed to list files; aborting" >&4
  exit 2
fi
all_files=0
while IFS= read -r -d '' path; do
  [ -n "${path}" ] || continue
  all_files=$((all_files + 1))
  if [[ "${path}" =~ (^|/)\.env(\..+)?$ ]] && ! [[ "${path}" =~ \.(example|sample|template)$ ]]; then
    env_hits=$((env_hits + 1))
    add_flagged "${path}"
  fi
done < "${tmp_dir}/names-all"
if [ "${all_files}" -eq 0 ]; then
  echo "secret-scan: the revision has no files to scan; aborting" >&4
  exit 2
fi

# 2. 本文を走査するファイル（除外を適用した後）。取り違えで「対象なし」を合格にしないため、0 件なら止める。
#    ただし env-file を既に検出しているときは、検査不能（2）にせず検出（1）として報告する（本文の走査は空になる）。
if ! tree_diff --name-only -z -- "${pathspecs[@]}" > "${tmp_dir}/names"; then
  echo "secret-scan: failed to list files; aborting" >&4
  exit 2
fi
checked_files=0
while IFS= read -r -d '' path; do
  [ -n "${path}" ] || continue
  checked_files=$((checked_files + 1))
done < "${tmp_dir}/names"
if [ "${checked_files}" -eq 0 ] && [ "${env_hits}" -eq 0 ]; then
  echo "secret-scan: no files were selected for scanning; aborting" >&4
  exit 2
fi

# 3. 本文（全行が追加行になる）。
if [ "${checked_files}" -eq 0 ]; then
  : > "${tmp_dir}/diff"
elif ! tree_diff -- "${pathspecs[@]}" > "${tmp_dir}/diff"; then
  echo "secret-scan: failed to read diff; aborting" >&4
  exit 2
fi

# bash の read は NUL を保持できず（実装により NUL 以降を切る・NUL だけを捨てる）、NUL を含む行で
# 後ろの秘密値や NUL で分割された語を見落とし得る（fail-open）。NUL を取り除いた版を作り、元と違えば
# （NUL を含めば）空白へ置き換えた版も作って両方を走査する（行番号は同じ。同じ行は二重に数えない）。
if ! tr -d '\000' < "${tmp_dir}/diff" > "${tmp_dir}/diff.del"; then
  echo "secret-scan: failed to normalize diff; aborting" >&4
  exit 2
fi
cmp_rc=0
cmp -s -- "${tmp_dir}/diff" "${tmp_dir}/diff.del" || cmp_rc=$?
if [ "${cmp_rc}" -eq 1 ]; then
  if ! tr '\000' ' ' < "${tmp_dir}/diff" > "${tmp_dir}/diff.sp"; then
    echo "secret-scan: failed to normalize diff; aborting" >&4
    exit 2
  fi
fi

# scan_pass <file>: `+++ b/<path>` のファイルヘッダは `diff --git` から最初の `@@` までの間でだけ解釈する。
# hunk 内の追加行の本文が `++ b/...`・`++...` で始まると diff 上は `+++...` になるため、
# 行頭だけで判定するとヘッダと誤認して走査から漏れる。ヘッダ区間以外の `+` 行はすべて走査する。
# 再走査が要る（NUL がある）ときだけ、1 回目に検出した行番号を seen に記録する（bash 3.2 の添字配列）。
seen=()
record_seen=0
scan_pass() {
  local in_header=0 current_file="" line lineno=0
  while IFS= read -r line || [ -n "${line}" ]; do
    lineno=$((lineno + 1))
    case "${line}" in
      'diff --git '*)
        in_header=1
        current_file=""
        continue
        ;;
      '@@'*)
        in_header=0
        continue
        ;;
    esac
    if [ "${in_header}" -eq 1 ]; then
      case "${line}" in
        '+++ "b/'*)
          # 制御文字等を含むパスは git が二重引用符で囲む（表示用に外すのみ）
          current_file="${line#+++ \"b/}"
          current_file="${current_file%\"}"
          ;;
        '+++ b/'*)
          # 空白を含むパスには git が末尾にタブを付ける
          current_file="${line#+++ b/}"
          current_file="${current_file%$'\t'}"
          ;;
      esac
      continue
    fi
    case "${line}" in
      '+'*)
        if [ -n "${seen[lineno]:-}" ]; then
          continue
        fi
        if classify_line "${line}"; then
          if [ "${record_seen}" -eq 1 ]; then
            seen[lineno]=1
          fi
          rule_hits[hit]=$((rule_hits[hit] + 1))
          add_flagged "${current_file:-(unknown)}"
        fi
        ;;
    esac
  done < "$1"
}
# cmp の終了状態は 0 = 同じ（NUL なし）/ 1 = 違う（NUL あり）/ 2 以上 = エラー。後者は検査不能として止める。
case "${cmp_rc}" in
  0)
    scan_pass "${tmp_dir}/diff.del"
    ;;
  1)
    record_seen=1
    scan_pass "${tmp_dir}/diff.del"
    record_seen=0
    scan_pass "${tmp_dir}/diff.sp"
    ;;
  *)
    echo "secret-scan: failed to compare normalized diff; aborting" >&4
    exit 2
    ;;
esac

# 合計件数で判定する。出力は規則 ID ごとの件数・合計・ファイル数だけで、値は出さない。
total="${env_hits}"
for ((i = 0; i < rule_count; i++)); do
  total=$((total + rule_hits[i]))
done

if [ "${total}" -gt 0 ]; then
  echo "secret-scan: findings detected" >&4
  if [ "${env_hits}" -gt 0 ]; then
    echo "secret-scan: env-file: ${env_hits} file(s)" >&4
  fi
  for ((i = 0; i < rule_count; i++)); do
    if [ "${rule_hits[i]}" -gt 0 ]; then
      echo "secret-scan: ${rule_ids[i]}: ${rule_hits[i]} line(s)" >&4
    fi
  done
  echo "secret-scan: total: ${total} finding(s) in ${flagged_count} file(s)" >&4
  if [ "${show_paths}" -eq 1 ]; then
    printf '%s' "${flagged_files}" >&4
  fi
  echo "secret-scan: replace the values with a placeholder or an environment variable reference, or remove the file." >&4
  reported=1
  exit 1
fi

echo "secret-scan: total: 0 finding(s) (${checked_files} file(s) checked)"
reported=1
exit 0
