#!/usr/bin/env bash
# crates-release の共通関数（source 専用）。set -euo pipefail は呼び出し側で設定する。

# 固定文だけを ::error:: に出して終了する。不正な値そのものは渡さない
fail() {
  echo "::error::crates-release: $1"
  exit 1
}

require_cmd() {
  local c
  for c in "$@"; do
    command -v "${c}" > /dev/null 2>&1 || fail "required command not found: ${c}"
  done
}

sha256_of() {
  if command -v sha256sum > /dev/null 2>&1; then
    sha256sum -- "$1" | cut -d' ' -f1
  else
    shasum -a 256 -- "$1" | cut -d' ' -f1
  fi
}

# checkout のルートからの相対パスの形式検査（成功 0 / 失敗 1。出力しない）。
# 許可文字のみ・先頭が / でも - でもない・空 / "." / ".." の区間なし（値が "." 単体の場合を除く）
check_rel_path() {
  local rest="$1" seg
  [[ "${rest}" =~ ^[A-Za-z0-9._/-]+$ ]] || return 1
  [[ "${rest}" != /* && "${rest}" != -* ]] || return 1
  [ "${rest}" != "." ] || return 0
  while :; do
    seg="${rest%%/*}"
    case "${seg}" in "" | "." | "..") return 1 ;; esac
    [[ "${rest}" == */* ]] || break
    rest="${rest#*/}"
  done
  return 0
}

# <root> 配下の <rel> の各区間が symlink でないこと（成功 0 / 失敗 1）。"." は常に成功
check_no_symlink_segments() {
  local root="$1" rest="$2" cur seg
  [ "${rest}" != "." ] || return 0
  cur="${root}"
  while :; do
    seg="${rest%%/*}"
    cur="${cur}/${seg}"
    [ ! -L "${cur}" ] || return 1
    [[ "${rest}" == */* ]] || break
    rest="${rest#*/}"
  done
  return 0
}

# resolve.sh が書いた plan.json（公開順）を読み、PLAN_NAMES（配列）と PLAN_VERSION に入れる。
# サブシェルで呼ばないこと（fail の出力が捕まる）。形式が崩れていれば失敗する
plan_load() {
  local f n
  : "${RUNNER_TEMP:?}"
  f="${RUNNER_TEMP}/crates-release/plan.json"
  { [ -f "${f}" ] && [ ! -L "${f}" ]; } || fail "plan.json is missing"
  jq -e '(.packages | type == "array" and length >= 1)
    and all(.packages[]; (keys | sort) == ["name", "version"]
      and (.name | type == "string" and test("\\A[A-Za-z][A-Za-z0-9_-]{0,63}\\z"))
      and (.version | type == "string"))' "${f}" > /dev/null 2>&1 || fail "plan.json is malformed"
  PLAN_NAMES=()
  while IFS= read -r n; do
    PLAN_NAMES+=("${n}")
  done < <(jq -r '.packages[].name' "${f}")
  # shellcheck disable=SC2034 # 呼び出し側のスクリプトが使う
  PLAN_VERSION="$(jq -r '.packages[0].version' "${f}")"
}

# package ジョブの crates_json（$1）が形式どおりで、plan.json の対象と一致するか（成功 0 / 失敗 1）。plan_load の後に呼ぶ
crates_json_valid() {
  printf '%s' "$1" | jq -e --slurpfile plan "${RUNNER_TEMP}/crates-release/plan.json" '
    type == "array" and length == ($plan[0].packages | length)
    and all(.[]; type == "object" and (keys | sort) == ["name", "sha256", "version"]
      and (.name | type == "string" and test("\\A[A-Za-z][A-Za-z0-9_-]{0,63}\\z"))
      and (.version | type == "string")
      and (.sha256 | type == "string" and test("\\A[0-9a-f]{64}\\z")))
    and ([.[] | {name, version}] == $plan[0].packages)' > /dev/null 2>&1
}

# crates.io の sparse index でのパス（名前は小文字にして計算する。純関数）。不正な名前は失敗する
index_path() {
  local n
  [[ "$1" =~ ^[A-Za-z][A-Za-z0-9_-]{0,63}$ ]] || fail "invalid crate name for the index"
  n="$(printf '%s' "$1" | tr 'A-Z' 'a-z')"
  case "${#n}" in
    1 | 2) echo "${#n}/${n}" ;;
    3) echo "3/${n:0:1}/${n}" ;;
    *) echo "${n:0:2}/${n:2:2}/${n}" ;;
  esac
}

# index に <name> の <version> があるか。0 = 公開済み（yanked 含む）、1 = 未公開。INDEX_CKSUM に cksum を入れる。
# 公開済みは当該版の行がちょうど 1 件のときだけ。0 件は未公開、2 件以上は cksum が同じでも失敗にする（再試行しない）。
# INDEX_SOFT=1 のとき、取得の失敗・非 2xx・空の本文（一時的な不調）は 2 を返す（呼び出し側が上限付きで再試行する）。
# 404 以外の失敗・解析不能・形式不正は失敗にする（「未公開」とみなさない）。サブシェルで呼ばないこと
index_has_version() {
  local name="$1" version="$2" path tmp code found
  : "${RUNNER_TEMP:?}"
  path="$(index_path "${name}")" || fail "failed to compute the crates.io index path"
  [ -n "${path}" ] || fail "failed to compute the crates.io index path"
  INDEX_CKSUM=""
  mkdir -p -- "${RUNNER_TEMP}/crates-release" || fail "failed to create the work directory"
  tmp="$(mktemp "${RUNNER_TEMP}/crates-release/index.XXXXXX")" || fail "failed to create a temporary file"
  code="$(curl --silent --show-error --proto '=https' --tlsv1.2 --max-time 30 \
    -o "${tmp}" -w '%{http_code}' "https://index.crates.io/${path}" 2> /dev/null)" || {
    rm -f -- "${tmp}"
    [ "${INDEX_SOFT-}" = "1" ] && return 2
    fail "failed to query the crates.io index"
  }
  if [ "${code}" = "404" ]; then
    rm -f -- "${tmp}"
    return 1
  fi
  if ! [[ "${code}" =~ ^2[0-9][0-9]$ ]] || [ ! -s "${tmp}" ]; then
    rm -f -- "${tmp}"
    [ "${INDEX_SOFT-}" = "1" ] && return 2
    fail "unexpected response from the crates.io index"
  fi
  # 当該版の行が 0 件は ""、1 件は cksum、2 件以上は cksum になり得ない目印 "multiple" を出す
  found="$(jq -s -r --arg v "${version}" '
    if length > 0 and all(.[]; type == "object" and (.vers | type == "string")
      and (.cksum | type == "string" and test("\\A[0-9a-f]{64}\\z")))
    then [.[] | select(.vers == $v) | .cksum]
      | if length == 0 then "" elif length == 1 then .[0] else "multiple" end
    else error("malformed") end' "${tmp}" 2> /dev/null)" || {
    rm -f -- "${tmp}"
    fail "the crates.io index response is malformed"
  }
  rm -f -- "${tmp}"
  [ "${found}" != "multiple" ] \
    || fail "the crates.io index has more than one entry for this version; the owner must check crates.io and the index"
  INDEX_CKSUM="${found}"
  [ -n "${INDEX_CKSUM}" ]
}

# crates-io-owners（空白・改行区切り）を検証し、OWNERS_EXPECTED に小文字化した "kind<TAB>login" を改行区切りで入れる。
# user は GitHub login、team は github:<org>:<team>。1〜10 件・重複なし。不正な値そのものは出さない。サブシェルで呼ばないこと
owners_parse() {
  local raw="$1" o kind key seen=$'\n'
  local -a items
  OWNERS_EXPECTED=""
  set -f
  # shellcheck disable=SC2206 # 既定の IFS で分割する
  items=(${raw})
  set +f
  [ "${#items[@]}" -ge 1 ] || fail "crates-io-owners is empty"
  [ "${#items[@]}" -le 10 ] || fail "too many crates-io-owners (max 10)"
  for o in "${items[@]}"; do
    if [[ "${o}" =~ ^github:[A-Za-z0-9-]{1,39}:[A-Za-z0-9_-]{1,100}$ ]]; then
      kind=team
    elif [[ "${o}" =~ ^[A-Za-z0-9](-?[A-Za-z0-9]){0,38}$ ]]; then
      kind=user
    else
      fail "invalid crates-io-owners entry"
    fi
    key="$(printf '%s' "${o}" | tr 'A-Z' 'a-z')"
    case "${seen}" in
      *$'\n'"${kind}"$'\t'"${key}"$'\n'*) fail "duplicate crates-io-owners entry" ;;
    esac
    seen="${seen}${kind}"$'\t'"${key}"$'\n'
    OWNERS_EXPECTED="${OWNERS_EXPECTED}${kind}"$'\t'"${key}"$'\n'
  done
}

# 複数ディレクトリの sha256 pin（`<dir>=<64 桁の 16 進>` を空白・改行区切りで 1〜16 件）を PIN_DIRS / PIN_HASHES へ入れる。
# 不正・重複・件数超過は固定文で失敗にし、値は出さない。サブシェルで呼ばないこと（fail の出力が捕まる）
pin_parse() { # <raw>
  local raw="$1" t i pd ph
  local -a items
  PIN_DIRS=()
  PIN_HASHES=()
  set -f
  # shellcheck disable=SC2206 # 既定の IFS で分割する
  items=(${raw})
  set +f
  [ "${#items[@]}" -ge 1 ] || fail "invalid sha256 pin entry"
  [ "${#items[@]}" -le 16 ] || fail "too many sha256 pin entries (max 16)"
  for t in "${items[@]}"; do
    [[ "${t}" =~ ^([A-Za-z0-9._/-]+)=([0-9a-f]{64})$ ]] || fail "invalid sha256 pin entry"
    pd="${BASH_REMATCH[1]}"
    ph="${BASH_REMATCH[2]}"
    check_rel_path "${pd}" || fail "invalid sha256 pin entry"
    for ((i = 0; i < ${#PIN_DIRS[@]}; i++)); do
      [ "${PIN_DIRS[i]}" != "${pd}" ] || fail "duplicate directory in sha256 pin"
    done
    PIN_DIRS[${#PIN_DIRS[@]}]="${pd}"
    PIN_HASHES[${#PIN_HASHES[@]}]="${ph}"
  done
}

# crates.io の owners API で <name> の owner を OWNERS_EXPECTED（owners_parse 済み）と照合する。認証なし・リダイレクトは追わない。
# 0 = owner が 1 件以上あり、全員が期待の集合に含まれる、1 = クレートが無い（404）。
# 不一致・取得失敗（有界に再試行）・形式不正は失敗にする。応答の値はログに出さない。サブシェルで呼ばないこと
crates_io_owners_check() {
  local name="$1" tmp code attempt=0 lines line extra=0
  : "${RUNNER_TEMP:?}"
  [[ "${name}" =~ ^[A-Za-z][A-Za-z0-9_-]{0,63}$ ]] || fail "invalid crate name for the owners query"
  mkdir -p -- "${RUNNER_TEMP}/crates-release" || fail "failed to create the work directory"
  tmp="$(mktemp "${RUNNER_TEMP}/crates-release/owners.XXXXXX")" || fail "failed to create a temporary file"
  while :; do
    attempt=$((attempt + 1))
    code="$(curl --silent --show-error --proto '=https' --tlsv1.2 --max-time 30 \
      -H 'Accept: application/json' -A 'crates-release-owner-check' \
      -o "${tmp}" -w '%{http_code}' "https://crates.io/api/v1/crates/${name}/owners" 2> /dev/null)" || code="000"
    if [ "${code}" = "000" ] || [ "${code}" = "429" ] || [[ "${code}" =~ ^5[0-9][0-9]$ ]]; then
      if [ "${attempt}" -ge 3 ]; then
        rm -f -- "${tmp}"
        fail "failed to query the crates.io owners"
      fi
      sleep 2
      continue
    fi
    break
  done
  if [ "${code}" = "404" ]; then
    rm -f -- "${tmp}"
    return 1
  fi
  if [ "${code}" != "200" ] || [ ! -s "${tmp}" ]; then
    rm -f -- "${tmp}"
    fail "unexpected response from the crates.io owners API"
  fi
  lines="$(jq -r '
    if type == "object" and (.users | type == "array" and length >= 1)
      and all(.users[]; type == "object"
        and (.kind == "user" or .kind == "team")
        and (.login | type == "string")
        and (if .kind == "team" then (.login | test("\\Agithub:[A-Za-z0-9-]{1,39}:[A-Za-z0-9_-]{1,100}\\z"))
             else (.login | test("\\A[A-Za-z0-9](-?[A-Za-z0-9]){0,38}\\z")) end))
    then .users[] | .kind + "\t" + (.login | ascii_downcase)
    else error("malformed") end' "${tmp}" 2> /dev/null)" || {
    rm -f -- "${tmp}"
    fail "the crates.io owners response is malformed"
  }
  rm -f -- "${tmp}"
  while IFS= read -r line; do
    case $'\n'"${OWNERS_EXPECTED}" in
      *$'\n'"${line}"$'\n'*) ;;
      *) extra=$((extra + 1)) ;;
    esac
  done <<< "${lines}"
  if [ "${extra}" -gt 0 ]; then
    echo "::error::crates-release: a target crate has an owner that is not in crates-io-owners"
    echo "crate: ${name}"
    echo "unexpected owners: ${extra}"
    exit 1
  fi
  return 0
}
