#!/usr/bin/env bash
# crates-release のスクリプト（crates-release/scripts/）の回帰テスト。
# 使い方: bash test.sh <検査対象の bash> <scripts ディレクトリ> [reusable workflow の yml]
# cargo・curl・sleep・timeout・rustup はスタブ（$ROOT/bin）に差し替える。本番スクリプトにテスト用の変数は無い。
# ケースごとに新しい作業ディレクトリと環境を作り、サブシェルで実行する。結果は ROOT 配下のファイルに数える。
# shellcheck disable=SC2034,SC2030,SC2031,SC2154
set -uo pipefail

SUT_BASH="${1:?usage: test.sh <bash> <scripts dir> [workflow yml]}"
SCRIPTS="${2:?usage: test.sh <bash> <scripts dir> [workflow yml]}"
WORKFLOW="${3-}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
SCRIPTS="$(cd "${SCRIPTS}" && pwd -P)"
[ -x "${SUT_BASH}" ] || SUT_BASH="$(command -v "${SUT_BASH}")"
if [ "$(id -u)" -eq 0 ]; then
  echo "test.sh must not run as root (permission checks would be meaningless)" >&2
  exit 2
fi
for t in tar gzip find; do
  command -v "${t}" > /dev/null 2>&1 || { echo "missing: ${t}" >&2; exit 2; }
done
command -v sha256sum > /dev/null 2>&1 || command -v shasum > /dev/null 2>&1 || { echo "missing: sha256sum/shasum" >&2; exit 2; }
command -v jq > /dev/null 2>&1 || { echo "missing: jq" >&2; exit 2; }

for v in $(compgen -v); do
  case "${v}" in GIT_* | CR_* | STUB_* | CRATES_RELEASE_* | INDEX_*) unset "${v}" ;; esac
done
unset CARGO_REGISTRY_TOKEN CARGO_TARGET_DIR RUNNER_OS RUNNER_TEMP GITHUB_OUTPUT GITHUB_STEP_SUMMARY
unset ACTIONS_ID_TOKEN_REQUEST_URL ACTIONS_ID_TOKEN_REQUEST_TOKEN

ROOT="$(mktemp -d "${TMPDIR:-/tmp}/crtest.XXXXXX")"
ROOT="$(cd "${ROOT}" && pwd -P)"
trap 'chmod -R u+w "${ROOT}" 2> /dev/null; rm -rf "${ROOT}"' EXIT
export HOME="${ROOT}/home"
mkdir -p "${HOME}" "${ROOT}/bin"
export COPYFILE_DISABLE=1
export STUB_SCRIPTS_DIR="${SCRIPTS}"
REAL_DATE="$(command -v date)"
PATH="${ROOT}/bin:${PATH}"
export PATH
SHA40="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
V=1.0.0

# ---- スタブ ----
cat > "${ROOT}/bin/mkcrate" << 'EOF'
#!/usr/bin/env bash
# mkcrate <out> <name> <ver> <salt>: 決定的な .crate（tar.gz）を作る
out="$1" n="$2" v="$3" salt="$4"
d="$(mktemp -d)"
mkdir "${d}/${n}-${v}"
printf '[package]\nname = "%s"\n# %s\n' "${n}" "${salt}" > "${d}/${n}-${v}/Cargo.toml"
touch -t 200001010000 "${d}/${n}-${v}/Cargo.toml" "${d}/${n}-${v}"
mkdir -p "$(dirname "${out}")"
tar -cf - -C "${d}" "${n}-${v}" | gzip -n > "${out}"
rm -rf "${d}"
EOF

cat > "${ROOT}/bin/cargo" << 'EOF'
#!/usr/bin/env bash
echo "cargo $* |token=<${CARGO_REGISTRY_TOKEN:+set}> |target=<${CARGO_TARGET_DIR-}>" >> "${CARGO_LOG:?}"
ver="${STUB_VER:-1.0.0}"
sha() {
  if command -v sha256sum > /dev/null 2>&1; then sha256sum -- "$1" | cut -d' ' -f1; else shasum -a 256 -- "$1" | cut -d' ' -f1; fi
}
add_index() { # name cksum
  local p
  p="$(bash -c '. "$1"; index_path "$2"' _ "${STUB_SCRIPTS_DIR}/lib.sh" "$1")"
  mkdir -p "${STUB_INDEX_DIR}/$(dirname "${p}")"
  jq -n -c --arg n "$1" --arg v "${ver}" --arg c "$2" '{name: $n, vers: $v, cksum: $c}' >> "${STUB_INDEX_DIR}/${p}"
}
case "${1-}" in
  --version) echo "cargo ${STUB_CARGO_VERSION:-1.91.0} (stub)" ;;
  metadata) cat "${STUB_META}" ;;
  pkgid)
    if [ "${STUB_PKGID_FORM-}" = short ]; then
      echo "path+file:///x/$3#${STUB_PKGID_VER:-1.0.0}"
    else
      echo "path+file:///x#$3@${STUB_PKGID_VER:-1.0.0}"
    fi
    ;;
  build) exit "${STUB_BUILD_RC:-0}" ;;
  package)
    shift
    if [ "${1-}" = "--list" ]; then
      [ "${STUB_LIST_RC:-0}" -eq 0 ] || exit "${STUB_LIST_RC}"
      printf '%b' "${STUB_LIST:-Cargo.toml\nsrc/lib.rs\n}"
      exit 0
    fi
    names=()
    while [ $# -gt 0 ]; do
      if [ "$1" = -p ]; then names+=("$2"); shift; fi
      shift
    done
    [ "${STUB_PACKAGE_RC:-0}" -eq 0 ] || { echo "error: package failed"; exit "${STUB_PACKAGE_RC}"; }
    i=0
    for n in "${names[@]}"; do
      i=$((i + 1))
      if [ "${STUB_CRATE_MISSING-}" = 1 ] && [ "${i}" -eq "${#names[@]}" ]; then continue; fi
      mkcrate "${CARGO_TARGET_DIR}/package/${n}-${ver}.crate" "${n}" "${ver}" "${STUB_CRATE_SALT-}"
    done
    if [ "${STUB_CRATE_EXTRA-}" = 1 ]; then mkcrate "${CARGO_TARGET_DIR}/package/zzz-9.9.9.crate" zzz 9.9.9 ""; fi
    echo "Packaged"
    ;;
  publish)
    shift
    dry=0
    name=""
    while [ $# -gt 0 ]; do
      case "$1" in --dry-run) dry=1 ;; -p) name="$2"; shift ;; esac
      shift
    done
    if [ "${dry}" -eq 1 ]; then exit "${STUB_DRY_RC:-0}"; fi
    echo "${CARGO_REGISTRY_TOKEN-}" >> "${STUB_STATE}/pubtokens"
    echo "publish ${name} |idreq=<${ACTIONS_ID_TOKEN_REQUEST_TOKEN-}>" >> "${CARGO_LOG}"
    if [ -n "${STUB_CLOCK-}" ] && [ -f "${STUB_CLOCK}" ]; then
      echo $(($(cat "${STUB_CLOCK}") + ${STUB_PUBLISH_SECONDS:-0})) > "${STUB_CLOCK}"
    fi
    cnt="$(cat "${STUB_STATE}/pubcount" 2> /dev/null || echo 0)"
    cnt=$((cnt + 1))
    echo "${cnt}" > "${STUB_STATE}/pubcount"
    # shellcheck disable=SC2206
    seq=(${STUB_PUBLISH_SEQ:-ok})
    act="${seq[$((cnt - 1))]:-${seq[$((${#seq[@]} - 1))]}}"
    real="$(sha "${CARGO_TARGET_DIR}/package/${name}-${ver}.crate")"
    case "${act}" in
      ok) add_index "${name}" "${real}"; echo "Uploaded ${name}" ;;
      429) echo "error: failed to publish: the remote server responded with an error: status 429 Too Many Requests"; exit 101 ;;
      fail) echo "error: boom"; exit 101 ;;
      failpub) add_index "${name}" "${real}"; echo "error: timed out"; exit 101 ;;
      badsum) add_index "${name}" "0000000000000000000000000000000000000000000000000000000000000000" ;;
      # 同じ版の行を 2 件書く（同じ cksum / 期待値が先 / 期待値が後）
      dupsame) add_index "${name}" "${real}"; add_index "${name}" "${real}"; echo "Uploaded ${name}" ;;
      dupfirst) add_index "${name}" "${real}"; add_index "${name}" "1111111111111111111111111111111111111111111111111111111111111111"; echo "Uploaded ${name}" ;;
      duplast) add_index "${name}" "1111111111111111111111111111111111111111111111111111111111111111"; add_index "${name}" "${real}"; echo "Uploaded ${name}" ;;
      noindex) echo "Uploaded ${name}" ;;
    esac
    ;;
  *) echo "cargo stub: unexpected: $*" >&2; exit 99 ;;
esac
EOF

cat > "${ROOT}/bin/curl" << 'EOF'
#!/usr/bin/env bash
out="" url="" method=GET hdrfile="" data=""
echo "curl-args $*" >> "${STUB_STATE}/curl.args"
while [ $# -gt 0 ]; do
  case "$1" in
    -o) out="$2"; shift ;;
    -X | --request) method="$2"; shift ;;
    -H | --header) case "$2" in @*) hdrfile="${2#@}" ;; esac; shift ;;
    --data-binary | -d) data="${2#@}"; shift ;;
    -w | --max-time | --proto | -A) shift ;;
    -*) ;;
    *) url="$1" ;;
  esac
  shift
done
echo "curl ${method} ${url}" >> "${STUB_STATE}/curl.log"
if [ -n "${ACTIONS_ID_TOKEN_REQUEST_URL-}" ]; then echo "leak: id env in curl" >> "${STUB_STATE}/leak.log"; fi
case "${url}" in
  https://crates.io/api/v1/crates/*/owners)
    n="${url#https://crates.io/api/v1/crates/}"
    n="${n%/owners}"
    echo "${n}" >> "${STUB_STATE}/owners.log"
    cnt="$(cat "${STUB_STATE}/owners.count" 2> /dev/null || echo 0)"
    echo $((cnt + 1)) > "${STUB_STATE}/owners.count"
    mode="${STUB_OWNERS_MODE-}"
    # fail1 / 500x1 / 429x1: 最初の 1 回だけ失敗する
    case "${mode}" in
      *x1) if [ "${cnt}" -eq 0 ]; then mode="${mode%x1}"; else mode=""; fi ;;
    esac
    case "${mode}" in
      fail) exit 6 ;;
      500) echo oops > "${out}"; printf '500'; exit 0 ;;
      429) echo slow > "${out}"; printf '429'; exit 0 ;;
      302) : > "${out}"; printf '302'; exit 0 ;;
      403) echo no > "${out}"; printf '403'; exit 0 ;;
      empty) : > "${out}"; printf '200'; exit 0 ;;
      html) echo '<html>not json</html>' > "${out}"; printf '200'; exit 0 ;;
    esac
    if [ -f "${STUB_OWNERS_DIR}/${n}" ]; then cp "${STUB_OWNERS_DIR}/${n}" "${out}"; printf '200'; else : > "${out}"; printf '404'; fi
    exit 0
    ;;
esac
if [ -f "${STUB_STATE}/curl.fail" ] && [ "$(cat "${STUB_STATE}/curl.fail")" -gt 0 ]; then
  echo $(($(cat "${STUB_STATE}/curl.fail") - 1)) > "${STUB_STATE}/curl.fail"
  exit 6
fi
case "${url}" in
  https://idtoken.test/*)
    grep -qF 'Authorization: bearer reqtok-dummy' "${hdrfile}" || { : > "${out}"; printf '401'; exit 0; }
    case "${url}" in *audience=crates.io) ;; *) : > "${out}"; printf '400'; exit 0 ;; esac
    case "${STUB_IDTOKEN_MODE-}" in
      fail) exit 6 ;;
      500) echo 'LEAKMARK-body' > "${out}"; printf '500'; exit 0 ;;
      bad) echo '{"value":"not a jwt LEAKMARK"}' > "${out}"; printf '200'; exit 0 ;;
    esac
    echo '{"value":"aaa.bbb.ccc"}' > "${out}"; printf '200'; exit 0
    ;;
  https://crates.io/api/v1/trusted_publishing/tokens)
    case "${method}" in
      POST)
        grep -qF '"jwt": "aaa.bbb.ccc"' "${data}" || { echo 'LEAKMARK-body' > "${out}"; printf '400'; exit 0; }
        case "${STUB_EXCHANGE_MODE-}" in
          403) echo 'LEAKMARK-body' > "${out}"; printf '403'; exit 0 ;;
          badtoken) echo '{"token":"bad token LEAKMARK"}' > "${out}"; printf '200'; exit 0 ;;
          inject) echo '{"token":"abcdefgh::error::LEAKMARKxx"}' > "${out}"; printf '200'; exit 0 ;;
        esac
        n="$(cat "${STUB_STATE}/exchanges" 2> /dev/null || echo 0)"
        n=$((n + 1))
        echo "${n}" > "${STUB_STATE}/exchanges"
        echo "{\"token\":\"renewed-token-${n}-abcdefghij\"}" > "${out}"
        printf '200'
        exit 0
        ;;
      DELETE)
        sed -n 's/^Authorization: Bearer //p' "${hdrfile}" >> "${STUB_STATE}/revoked"
        : > "${out}"
        printf '204'
        exit 0
        ;;
    esac
    ;;
esac
case "${STUB_CURL_MODE-}" in
  fail) exit 6 ;;
  500) echo oops > "${out}"; printf '500'; exit 0 ;;
  empty) : > "${out}"; printf '200'; exit 0 ;;
  html) echo '<html>not json</html>' > "${out}"; printf '200'; exit 0 ;;
esac
f="${STUB_INDEX_DIR}/${url#https://index.crates.io/}"
if [ -f "${f}" ]; then cp "${f}" "${out}"; printf '200'; else : > "${out}"; printf '404'; fi
EOF

cat > "${ROOT}/bin/date" << EOF
#!/usr/bin/env bash
if [ "\${1-}" = "+%s" ] && [ -n "\${STUB_CLOCK-}" ] && [ -f "\${STUB_CLOCK}" ]; then
  cat "\${STUB_CLOCK}"
  exit 0
fi
exec "${REAL_DATE}" "\$@"
EOF

cat > "${ROOT}/bin/sleep" << 'EOF'
#!/usr/bin/env bash
echo "$*" >> "${STUB_STATE}/sleep.log"
if [ -n "${STUB_CLOCK-}" ] && [ -f "${STUB_CLOCK}" ]; then echo $(($(cat "${STUB_CLOCK}") + $1)) > "${STUB_CLOCK}"; fi
EOF

cat > "${ROOT}/bin/timeout" << 'EOF'
#!/usr/bin/env bash
while [ $# -gt 0 ]; do
  case "$1" in --*) shift ;; *) break ;; esac
done
shift
exec "$@"
EOF
chmod +x "${ROOT}"/bin/*

# ---- 共通関数 ----
t_ok() {
  echo "ok - $1"
  echo x >> "${ROOT}/pass"
}
t_ng() {
  echo "not ok - $1"
  [ -z "${2-}" ] || echo "    $2"
  if [ -f "${OUT-}" ]; then sed 's/^/    | /' "${OUT}" | head -15; fi
  echo x >> "${ROOT}/failed"
}

new_case() {
  c="$(mktemp -d "${ROOT}/case.XXXXXX")"
  export RUNNER_TEMP="${c}/rt" CARGO_TARGET_DIR="${c}/target" STUB_INDEX_DIR="${c}/index" STUB_OWNERS_DIR="${c}/owners" STUB_META="${c}/meta.json"
  export CARGO_LOG="${c}/cargo.log" STUB_STATE="${c}" GITHUB_OUTPUT="${c}/gh-output" GITHUB_STEP_SUMMARY="${c}/summary"
  export RUNNER_OS=Linux CR_WORKSPACE_DIR=.
  work="${RUNNER_TEMP}/crates-release"
  mkdir -p "${work}" "${STUB_INDEX_DIR}" "${STUB_OWNERS_DIR}" "${c}/co"
  : > "${CARGO_LOG}"
  : > "${GITHUB_OUTPUT}"
  : > "${GITHUB_STEP_SUMMARY}"
  CWD="${c}/co"
  OUT="${c}/out"
  RC=0
}

run_sut() { # <script> [args...]
  local s="$1"
  shift
  (cd "${CWD}" && PATH="${SUT_PATH:-${PATH}}" "${SUT_BASH}" "${SCRIPTS}/${s}" "$@") > "${OUT}" 2>&1
  RC=$?
}

expect_ok() {
  if [ "${RC}" -eq 0 ]; then t_ok "$1"; else t_ng "$1" "expected exit 0, got ${RC}"; fi
}
expect_fail() { # <desc> <::error:: の固定文の一部>
  if [ "${RC}" -ne 0 ] && grep -F -- "::error::crates-release: " "${OUT}" | grep -qF -- "$2"; then
    t_ok "$1"
  else
    t_ng "$1" "expected failure with '$2' (rc=${RC})"
  fi
}
expect_out() {
  if grep -qF -- "$2" "${OUT}"; then t_ok "$1"; else t_ng "$1" "output lacks '$2'"; fi
}
expect_no_out() {
  if grep -qF -- "$2" "${OUT}"; then t_ng "$1" "output unexpectedly has '$2'"; else t_ok "$1"; fi
}
expect_file_has() { # <desc> <file> <text>
  if grep -qF -- "$3" "$2" 2> /dev/null; then t_ok "$1"; else t_ng "$1" "$2 lacks '$3'"; fi
}
expect_file_lacks() {
  if [ -f "$2" ] && grep -qF -- "$3" "$2"; then t_ng "$1" "$2 unexpectedly has '$3'"; else t_ok "$1"; fi
}
expect_exists() {
  if [ -e "$2" ] || [ -L "$2" ]; then t_ok "$1"; else t_ng "$1" "$2 does not exist"; fi
}
expect_absent() {
  if [ -e "$2" ] || [ -L "$2" ]; then t_ng "$1" "$2 exists"; else t_ok "$1"; fi
}
# 入力値そのものがログに出ないこと（改行入りは対象外）
expect_no_leak() {
  case "$2" in *$'\n'*) return 0 ;; esac
  if grep -qF -- "$2" "${OUT}"; then t_ng "$1" "the value leaked into the log"; else t_ok "$1"; fi
}

sha256_file() {
  if command -v sha256sum > /dev/null 2>&1; then sha256sum -- "$1" | cut -d' ' -f1; else shasum -a 256 -- "$1" | cut -d' ' -f1; fi
}

# cargo metadata のスタブ JSON。引数は "name|version|publish(JSON)|dep,dep|manifest のディレクトリ（$CWD からの相対。既定は name）"。
# manifest のディレクトリは作る（Cargo.toml は置かない。入れ子のパッケージの扱いを変えないため）
meta() {
  local a d
  for a in "$@"; do
    d="$(printf '%s' "${a}" | cut -d'|' -f5)"
    mkdir -p "${CWD}/${d:-${a%%|*}}"
  done
  printf '%s\n' "$@" | jq -R -s --arg cwd "${CWD}" --arg root "${STUB_META_ROOT-}" '
    split("\n") | map(select(length > 0) | split("|")) as $r
    | {workspace_root: (if $root == "" then $cwd else $root end), workspace_members: [$r[] | "id:" + .[0]],
       packages: [$r[] | {id: ("id:" + .[0]), name: .[0], version: .[1], publish: (.[2] | fromjson),
         manifest_path: ($cwd + "/" + (if (.[4] // "") == "" then .[0] elif .[4] == "." then "" else .[4] end)
           | rtrimstr("/") + "/Cargo.toml"),
         dependencies: [((.[3] // "") | split(",") | .[] | select(length > 0)) | {name: ., path: "/x", kind: null, req: "^1.0.0"}]}]}' \
    > "${STUB_META}"
}

# plan.json（公開順）を書く: plan_write <version> <name>...
plan_write() {
  local v="$1"
  shift
  printf '%s\n' "$@" | jq -R --arg v "${v}" '{name: ., version: $v}' | jq -s '{packages: .}' > "${work}/plan.json"
}

# スタブと同じ方法で作った .crate の sha256
crate_sha() { # <name> <version> [salt]
  local f="${c}/tmpcrate.$$"
  mkcrate "${f}" "$1" "$2" "${3-}"
  sha256_file "${f}"
  rm -f -- "${f}"
}

# crates_json を作る: crates_json <version> <name>...
crates_json() {
  local v="$1" n
  shift
  for n in "$@"; do
    printf '%s\t%s\n' "${n}" "$(crate_sha "${n}" "${v}")"
  done | jq -R -s -c --arg v "${v}" 'split("\n") | map(select(length > 0) | split("\t") | {name: .[0], version: $v, sha256: .[1]})'
}

# 4 文字以上の名前だけを扱う index のパス（本番の index_path とは別実装の期待値）
idx_file() { # <name>
  local n="$1"
  case "${#n}" in
    3) echo "${STUB_INDEX_DIR}/3/${n:0:1}/${n}" ;;
    *) echo "${STUB_INDEX_DIR}/${n:0:2}/${n:2:2}/${n}" ;;
  esac
}
idx_add() { # <name> <version> <cksum>
  local f
  f="$(idx_file "$1")"
  mkdir -p "$(dirname "${f}")"
  jq -n -c --arg n "$1" --arg v "$2" --arg c "$3" '{name: $n, vers: $v, cksum: $c}' >> "${f}"
}

# owners API の応答を作る: owners_set <crate> <kind:login>...（kind 省略は user）
owners_set() {
  local n="$1" o
  shift
  for o in "$@"; do
    case "${o}" in
      user:* | team:*) printf '%s\t%s\n' "${o%%:*}" "${o#*:}" ;;
      *) printf 'user\t%s\n' "${o}" ;;
    esac
  done | jq -R -s -c '{users: (split("\n") | map(select(length > 0) | split("\t") | {id: 1, kind: .[0], login: .[1], name: "Leaky Name", avatar: "x", url: "x"}))}' > "${STUB_OWNERS_DIR}/${n}"
}

# 公開系のスクリプトの前提（plan・crates_json・開始時刻・環境）。名前は 4 文字以上（index のパスのため）
pub_setup() {
  new_case
  plan_write "${V}" core apps
  CR_CRATES_JSON="$(crates_json "${V}" core apps)"
  export CR_CRATES_JSON CR_VERSION="${V}" CR_AUTH=oidc CR_PUBLISH_TIMEOUT_MINUTES=60 CR_RATE_LIMIT_RETRIES=2 CR_RATE_LIMIT_WAIT_SECONDS=30
  owners_set core relowner
  owners_set apps relowner
  export CR_CRATES_IO_OWNERS=relowner
  printf 'core\napps\n' > "${work}/to-publish"
  date +%s > "${RUNNER_TEMP}/crates-release-started"
  date +%s > "${work}/auth-started"
  TOKEN="dummy-token-$(date +%s)-${RANDOM}"
  export CARGO_REGISTRY_TOKEN="${TOKEN}"
}

# ---- ケース ----
for f in guard plan release oidc workflow template; do
  # shellcheck source=/dev/null
  . "${HERE}/cases-${f}.inc"
done

pass=0
failed=0
[ ! -f "${ROOT}/pass" ] || pass="$(wc -l < "${ROOT}/pass" | tr -d ' ')"
[ ! -f "${ROOT}/failed" ] || failed="$(wc -l < "${ROOT}/failed" | tr -d ' ')"
echo "passed: ${pass}, failed: ${failed}"
[ "${failed}" -eq 0 ] || exit 1
[ "${pass}" -gt 0 ] || { echo "no assertions ran" >&2; exit 2; }
