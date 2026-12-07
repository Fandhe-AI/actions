#!/usr/bin/env bash
# 公開対象の解決・公開可否・版の一致・公開順・cargo の版の確認（docs/crates-release.md §4.1 の 6）。
# 作業ディレクトリは workspace-dir。結果は ${RUNNER_TEMP}/crates-release/plan.json に書く。
set -euo pipefail
export LC_ALL=C
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

: "${RUNNER_TEMP:?}"
crates="${CR_CRATES-}"
workspace="${CR_WORKSPACE-}"
version="${CR_VERSION-}"
require_cmd cargo jq
cd -- "${CR_WORKSPACE_DIR:?}"

meta="$(cargo metadata --format-version 1 --locked --no-deps)" || fail "cargo metadata failed"

# Cargo は Cargo.lock を workspace のルートから読む。workspace-dir がルートでなければ、config-guard.sh が検査した Cargo.lock は使われない。パスはログへ出さない
ws_abs="$(pwd -P)"
root="$(jq -r '.workspace_root | if type == "string" and startswith("/") and (contains("\n") | not) then . else error("bad") end' <<< "${meta}")" \
  || fail "workspace-dir must be the root of the Cargo workspace"
root_abs="$(cd -- "${root}" 2> /dev/null && pwd -P)" || fail "workspace-dir must be the root of the Cargo workspace"
[ "${root_abs}" = "${ws_abs}" ] || fail "workspace-dir must be the root of the Cargo workspace"

# メンバー側の設定の検査（docs §4.2）。cargo と rustup は実行ディレクトリとその祖先からしか設定を読まず、
# ここまでの cargo / rustup は workspace-dir で動くため、読むのは config-guard.sh が検査済みの範囲だけ。
# 全メンバー（公開対象に限らない）について、メンバーのディレクトリとその配下（workspace-dir 直下の target・.git と、
# Cargo.toml を持つ入れ子のディレクトリ〔別パッケージで .crate に入らない〕を除く）、
# およびメンバーと workspace-dir の間のディレクトリ（直下の項目だけ）に .cargo・rust-toolchain(.toml) があれば失敗する。
# workspace-dir 自身の直下は config-guard.sh の検査と pin の対象なので、ここでは拒否しない。パスはログへ出さない
mps="$(jq -r '.workspace_members as $m | .packages[] | select(.id as $i | $m | index($i)) | .manifest_path
  | if type == "string" and startswith("/") and endswith("/Cargo.toml") and (contains("\n") | not) then .
    else error("bad") end' <<< "${meta}")" || fail "cargo metadata has an unexpected manifest_path"
[ -n "${mps}" ] || fail "no workspace member found"
while IFS= read -r mp; do
  md="$(cd -- "${mp%/Cargo.toml}" 2> /dev/null && pwd -P)" || fail "cannot resolve a workspace member directory"
  case "${md}" in
    "${ws_abs}" | "${ws_abs}"/*) ;;
    *) fail "a workspace member is outside workspace-dir" ;;
  esac
  hit="$(find "${md}" \( -path "${ws_abs}/target" -o -path "${ws_abs}/.git" \
    -o \( -type d ! -path "${md}" -exec test -f '{}/Cargo.toml' ';' \) \) -prune -o \
    \( -name .cargo -o -name rust-toolchain -o -name rust-toolchain.toml \) \
    ! -path "${ws_abs}/.cargo" ! -path "${ws_abs}/rust-toolchain" ! -path "${ws_abs}/rust-toolchain.toml" \
    -print)" || fail "failed to scan a workspace member directory"
  [ -z "${hit}" ] || fail "rust-toolchain / .cargo found in a workspace member (member-level config is not allowed)"
  cur="${md}"
  while [ "${cur}" != "${ws_abs}" ]; do
    for e in .cargo rust-toolchain rust-toolchain.toml; do
      { [ ! -e "${cur}/${e}" ] && [ ! -L "${cur}/${e}" ]; } \
        || fail "rust-toolchain / .cargo found between a workspace member and workspace-dir (member-level config is not allowed)"
    done
    cur="${cur%/*}"
  done
done <<< "${mps}"

# workspace のメンバーのうち crates.io へ公開できるもの（publish = false は []）
cands="$(jq -r '.workspace_members as $m
  | .packages[] | select(.id as $i | $m | index($i))
  | select(.publish == null or (.publish | index("crates-io")))
  | [.name, .version] | @tsv' <<< "${meta}")"

selected=()
if [ "${workspace}" = "true" ]; then
  while IFS=$'\t' read -r n _; do
    [ -z "${n}" ] || selected+=("${n}")
  done <<< "${cands}"
  [ "${#selected[@]}" -ge 1 ] || fail "no publishable package found in the workspace"
else
  set -f
  # shellcheck disable=SC2206 # 既定の IFS で分割する（検証は guard-inputs.sh 済み）
  want=(${crates})
  set +f
  for w in "${want[@]}"; do
    hit=""
    while IFS=$'\t' read -r n _; do
      [ "${n}" != "${w}" ] || hit="${n}"
    done <<< "${cands}"
    [ -n "${hit}" ] || fail "crate is not a publishable workspace member: ${w}"
    selected+=("${hit}")
  done
fi

# crates.io は大文字小文字と - / _ を同一視する。正規化後に重複する対象は拒否する（guard-inputs.sh と同じ規則）
seen=$'\n'
for n in "${selected[@]}"; do
  key="$(printf '%s' "${n}" | tr 'A-Z-' 'a-z_')"
  case "${seen}" in
    *$'\n'"${key}"$'\n'*) fail "duplicate crate name after normalization (case / - / _): ${n}" ;;
  esac
  seen="${seen}${key}"$'\n'
done

# 版の一致（名前は cargo 由来なので形式を確かめてから出力する）
targets=""
for n in "${selected[@]}"; do
  [[ "${n}" =~ ^[A-Za-z][A-Za-z0-9_-]{0,63}$ ]] || fail "unexpected package name in the workspace"
  v="$(jq -r --arg n "${n}" '.packages[] | select(.name == $n) | .version' <<< "${meta}" | head -n 1)"
  [ "${v}" = "${version}" ] || fail "version mismatch for ${n} (Cargo.toml differs from the version input)"
  targets="${targets}${n}"$'\n'
done
sorted="$(printf '%s' "${targets}" | sort -u)"
total="$(printf '%s\n' "${sorted}" | grep -c . || true)"

# 依存の辺 "<pkg> <dep>"（dep を先に公開する）。対象同士・path 依存・normal/build と版指定のある dev
names_json="$(printf '%s\n' "${sorted}" | jq -R . | jq -s .)"
edges="$(jq -r --argjson t "${names_json}" '.packages[] | select(.name as $n | $t | index($n))
  | .name as $p | .dependencies[]
  | select(.path != null and (.name as $d | $t | index($d)) and .name != $p)
  | select(.kind != "dev" or .req != "*")
  | "\($p) \(.name)"' <<< "${meta}" | sort -u)"

# Kahn 法（辞書順で最小の取り出し可能な対象を順に選ぶ）
order=()
emitted=" "
while [ "${#order[@]}" -lt "${total}" ]; do
  picked=""
  while IFS= read -r c; do
    case "${emitted}" in *" ${c} "*) continue ;; esac
    ready=1
    while read -r p d; do
      [ "${p}" = "${c}" ] || continue
      case "${emitted}" in *" ${d} "*) ;; *) ready=0 ;; esac
    done <<< "${edges}"
    if [ "${ready}" -eq 1 ]; then
      picked="${c}"
      break
    fi
  done <<< "${sorted}"
  [ -n "${picked}" ] || fail "dependency cycle among the release targets"
  order+=("${picked}")
  emitted="${emitted}${picked} "
done

# 2 件以上は cargo 1.91 以上が必要（§6）
if [ "${total}" -ge 2 ]; then
  cv="$(cargo --version)"
  re='^cargo ([0-9]+)\.([0-9]+)\.'
  [[ "${cv}" =~ ${re} ]] || fail "cannot parse the cargo version"
  { [ "${BASH_REMATCH[1]}" -gt 1 ] || { [ "${BASH_REMATCH[1]}" -eq 1 ] && [ "${BASH_REMATCH[2]}" -ge 91 ]; }; } \
    || fail "cargo 1.91 or later is required to publish 2 or more packages"
fi

plan_dir="${RUNNER_TEMP}/crates-release"
mkdir -p -- "${plan_dir}"
tmp="$(mktemp "${plan_dir}/plan.json.XXXXXX")"
printf '%s\n' "${order[@]}" | jq -R --arg v "${version}" '{name: ., version: $v}' | jq -s '{packages: .}' > "${tmp}"
mv -f -- "${tmp}" "${plan_dir}/plan.json"

echo "targets: ${total}"
for n in "${order[@]}"; do
  echo "- ${n} ${version}"
done
