#!/usr/bin/env bash
# action.yml の本体。同じディレクトリの affected.sh の判定を、mode に従って $GITHUB_OUTPUT へ書く。
# affected.sh の出力は信頼せず形（crate 名の昇順と重複の無さを含む）を確かめ直し、0 以外で終わるか形が違えば
# 全体実行（空の cargo-scope）にする。
# bash 3.2 互換。
#
# 入力（環境変数）:
#   MODE           observe（cargo-scope は常に空）か on（判定を cargo-scope に出す）。完全一致だけを受け付け、
#                  それ以外は affected.sh を起動せずに全体実行（invalid-mode）
#   CODE_FILES / MANIFEST_PATH / MAX_PERCENT / FEATURE_ARGS / EVENT_NAME / EXPECTED_SHA / PR_HEAD_SHA / RUNNER_TEMP
#                  affected.sh へそのまま渡す（意味は affected.sh の先頭）
# 出力（$GITHUB_OUTPUT。1 回の書き込み）: cargo-scope / observed-scope / reason / affected-count / member-count
#   observed-scope は mode によらず判定の scope。cargo-scope は mode が on のときだけ同じ値で、それ以外は空
#   reason は affected.sh の理由か、この script の理由（invalid-mode・affected-failed）
# $GITHUB_OUTPUT に書けなければ step を失敗させる（output が欠けても、空の cargo-scope は全体実行）
set -euo pipefail
export LC_ALL=C
unset CDPATH
shopt -u nocasematch

: "${GITHUB_OUTPUT:?GITHUB_OUTPUT is required}"

readonly SCOPE_RE='^-p [A-Za-z0-9_][A-Za-z0-9_-]*( -p [A-Za-z0-9_][A-Za-z0-9_-]*)*$'
# 件数は 9 桁まで（比べるときに桁あふれしない）
readonly COUNT_RE='^[1-9][0-9]{0,8}$'
readonly LINES_RE=$'^scope=([^\n]*)\nreason=([^\n]*)\naffected-count=([^\n]*)\nmember-count=([^\n]*)\n$'
# affected.sh が返してよい理由（affected.sh の先頭の一覧と同じ。README の一覧と tests で照合する）
readonly AFFECTED_REASONS='scoped
no-code-files invalid-code-files unsafe-path invalid-max-percent invalid-manifest-path
missing-tool repo-root-failed internal-error manifest-changed build-config-changed special-file
metadata-failed metadata-invalid lockfile-invalid symlinked-path graph-failed feature-args
not-pull-request unverified-diff diff-failed code-files-mismatch skipped-source dependency-override
config-reference-changed unreadable-config unowned-link
invalid-crate-name ambiguous-crate-name unmapped-path external-required-feature max-percent'

is_affected_reason() {
  local word
  [[ "$1" =~ ^[a-z][a-z-]*$ ]] || return 1
  for word in ${AFFECTED_REASONS}; do
    [ "${word}" != "$1" ] || return 0
  done
  return 1
}

# affected.sh の出力を確かめて scope・reason・affected・members に入れる。形が違えば 1
parse() {
  local out=$1 words=() i
  [[ "${out}" =~ ${LINES_RE} ]] || return 1
  scope=${BASH_REMATCH[1]} reason=${BASH_REMATCH[2]} affected=${BASH_REMATCH[3]} members=${BASH_REMATCH[4]}
  is_affected_reason "${reason}" || return 1
  [ -z "${affected}" ] || [[ "${affected}" =~ ${COUNT_RE} ]] || return 1
  [ -z "${members}" ] || [[ "${members}" =~ ${COUNT_RE} ]] || return 1
  # 件数は両方あるか両方無いか。あれば affected-count は member-count を超えない
  if [ -n "${affected}" ] || [ -n "${members}" ]; then
    [ -n "${affected}" ] && [ -n "${members}" ] && [ "${affected}" -le "${members}" ] || return 1
  fi
  if [ "${reason}" = scoped ]; then
    # scope の crate の数と affected-count が一致する
    [[ "${scope}" =~ ${SCOPE_RE} ]] && [ -n "${affected}" ] || return 1
    read -r -a words <<< "${scope}" || return 1
    [ "$((${#words[@]} / 2))" = "${affected}" ] || return 1
    # crate 名は昇順（LC_ALL=C のバイト順で狭義単調増加）。重複と順序の乱れは形の誤り
    for ((i = 3; i < ${#words[@]}; i += 2)); do
      [[ "${words[i - 2]}" < "${words[i]}" ]] || return 1
    done
  else
    [ -z "${scope}" ] || return 1
  fi
  return 0
}

here=$(cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
scope="" reason="" affected="" members=""
case "${MODE-}" in
  observe | on)
    rc=0
    # 終了コードを捕まえる（set -e で step を落とさず全体実行に倒す。pipefail で affected.sh の失敗も拾う）。末尾の
    # 改行を残すため印を付ける。コマンド置換は NUL を黙って落とす（bash 4.4 以降は警告も出す）ので、検証で必ず
    # 外れる制御文字に置き換える。affected.sh のエラー出力には Cargo.toml の中身が出うる（workflow command に
    # なりうる）ので捨てる
    out=$("${BASH}" "${here}/affected.sh" < /dev/null 2> /dev/null | tr '\000' '\001' && printf x) || rc=$?
    if [ "${rc}" = 0 ] && [ "${out%x}" != "${out}" ] && parse "${out%x}"; then
      :
    else
      scope="" reason=affected-failed affected="" members=""
    fi
    ;;
  *)
    reason=invalid-mode
    ;;
esac

cargo_scope=""
[ "${MODE-}" != on ] || cargo_scope=${scope}
printf 'cargo-scope=%s\nobserved-scope=%s\nreason=%s\naffected-count=%s\nmember-count=%s\n' \
  "${cargo_scope}" "${scope}" "${reason}" "${affected}" "${members}" >> "${GITHUB_OUTPUT}" || exit 1
# 値は確かめた文字だけ（入力の mode は出さない）
printf 'rust-affected: reason=%s cargo-scope=[%s] observed-scope=[%s] affected-count=%s member-count=%s\n' \
  "${reason}" "${cargo_scope}" "${scope}" "${affected}" "${members}" || true
