#!/usr/bin/env bash
# 公開（docs/crates-release.md §4.7・§6.2・§6.5）。作業ディレクトリは workspace-dir。
#   precheck  認証の前。ダイジェストの再照合と公開状況の確認。トークンは持たない。
#   publish   1 件ずつ、再確認 → 単独で作り直して照合 → 予算の確認 → cargo publish → index の cksum で事後照合。
# 現状は対象 1 件のみ（2 件以上は固定文で失敗。複数クレートと 429 の再試行は #404）。
# トークンは publish の開始直後にシェル変数へ移し、cargo publish の起動時だけ環境に渡す。
set -euo pipefail
export LC_ALL=C
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

: "${RUNNER_TEMP:?}"
require_cmd cargo jq curl timeout
cd -- "${CR_WORKSPACE_DIR:?}"

work="${RUNNER_TEMP}/crates-release"
to_publish="${work}/to-publish"
# 1 件のアップロードと事後照合の最悪の所要時間（600 + 30 + 730）と余白（§6.5）
budget_seconds=1360
job_margin=240
oidc_need=$((630 + 60))
oidc_lifetime=1800
poll_attempts=15
poll_interval=20

# 開始時刻などを書いたファイルの値（epoch 秒）。無い・形式不正は失敗
read_epoch() {
  local f="$1" v
  { [ -f "${f}" ] && [ ! -L "${f}" ]; } || fail "a recorded time is missing"
  v="$(cat -- "${f}")"
  [[ "${v}" =~ ^[0-9]{9,12}$ ]] || fail "a recorded time is malformed"
  printf '%s' "${v}"
}

# crates_json から name の sha256 を返す（検証済みの形式が前提）
expected_sha() {
  printf '%s' "${CR_CRATES_JSON-}" | jq -r --arg n "$1" '.[] | select(.name == $n) | .sha256'
}

only_one_target() {
  [ "${#PLAN_NAMES[@]}" -eq 1 ] || fail "publishing more than one crate is not supported yet"
}

cmd_precheck() {
  local n sha tmp
  plan_load
  only_one_target
  bash "$(dirname "${BASH_SOURCE[0]}")/package-digest.sh" check
  n="${PLAN_NAMES[0]}"
  sha="$(expected_sha "${n}")"
  if index_has_version "${n}" "${PLAN_VERSION}"; then
    [ "${INDEX_CKSUM}" = "${sha}" ] \
      || fail "the published version differs from the package job digest (another commit or toolchain)"
    fail "all targets are already published at this version"
  fi
  tmp="$(mktemp "${to_publish}.XXXXXX")" || fail "failed to create a temporary file"
  printf '%s\n' "${n}" > "${tmp}"
  mv -f -- "${tmp}" "${to_publish}"
  echo "ready to publish: 1 crate"
}

done_list=()
state="not-started"
cur=""

# 異常終了時に、済み・未着手・未確認を Step Summary に残す
summary() {
  local rc=$?
  [ "${rc}" -ne 0 ] || return 0
  {
    echo "### crates-release publish"
    echo "- published and verified: ${done_list[*]:-none}"
    case "${state}" in
      unverified) echo "- unverified (check crates.io and the index): ${cur}" ;;
      *) echo "- not started: ${cur:-none}" ;;
    esac
    echo "- To resume, use Re-run failed jobs (already published crates are skipped)."
  } >> "${GITHUB_STEP_SUMMARY:-/dev/null}" 2> /dev/null || true
}

cmd_publish() {
  local token="${CARGO_REGISTRY_TOKEN-}" prc n sha now started limit crates rc=0 out i actual
  unset CARGO_REGISTRY_TOKEN
  case "${CR_AUTH-}" in
    oidc | token) ;;
    *) fail "invalid auth input" ;;
  esac
  [ -n "${token}" ] || fail "the registry token is empty"
  [[ "${CR_PUBLISH_TIMEOUT_MINUTES-}" =~ ^[0-9]{2,3}$ ]] || fail "invalid publish timeout input"
  [[ "${CARGO_TARGET_DIR-}" == /* ]] || fail "CARGO_TARGET_DIR must be an absolute path"

  plan_load
  only_one_target
  crates_json_valid "${CR_CRATES_JSON-}" || fail "crates_json from the package job is missing or malformed"
  { [ -f "${to_publish}" ] && [ ! -L "${to_publish}" ]; } || fail "the publish list is missing"
  [ "$(cat -- "${to_publish}")" = "${PLAN_NAMES[0]}" ] || fail "the publish list is unexpected"

  n="${PLAN_NAMES[0]}"
  cur="${n}"
  sha="$(expected_sha "${n}")"
  trap summary EXIT

  # precheck からの間に公開されていないか
  if index_has_version "${n}" "${PLAN_VERSION}"; then
    [ "${INDEX_CKSUM}" = "${sha}" ] || fail "the published version differs from the package job digest"
    echo "already published with a matching digest: skipped"
    done_list+=("${n}")
    cur=""
    return 0
  fi

  # このクレートだけを単独で作り直して照合する（公開の直前）
  { [ ! -e "${CARGO_TARGET_DIR}/package" ] && [ ! -L "${CARGO_TARGET_DIR}/package" ]; } \
    || fail "the package output directory already exists"
  timeout --kill-after=10s 300s cargo package --no-verify --locked -p "${n}" \
    || fail "failed to rebuild the package before publishing"
  crates=("${CARGO_TARGET_DIR}/package/"*.crate)
  { [ "${#crates[@]}" -eq 1 ] && [ -f "${crates[0]}" ] && [ ! -L "${crates[0]}" ] \
    && [ "${crates[0]}" = "${CARGO_TARGET_DIR}/package/${n}-${PLAN_VERSION}.crate" ]; } \
    || fail "unexpected packaged .crate file"
  actual="$(sha256_of "${crates[0]}")"
  if [ "${actual}" != "${sha}" ]; then
    echo "::error::crates-release: the rebuilt package differs from the package job digest; not published"
    echo "crate: ${n}"
    echo "expected: ${sha}"
    echo "actual:   ${actual}"
    exit 1
  fi

  # 時間の予算（§6.5）
  now="$(date +%s)"
  started="$(read_epoch "${RUNNER_TEMP}/crates-release-started")"
  limit=$((started + CR_PUBLISH_TIMEOUT_MINUTES * 60))
  [ $((now + budget_seconds + job_margin)) -le "${limit}" ] \
    || fail "not enough time left in the job to publish; re-run the failed jobs"
  if [ "${CR_AUTH}" = "oidc" ]; then
    [ $((now + oidc_need)) -le $(($(read_epoch "${work}/auth-started") + oidc_lifetime)) ] \
      || fail "the OIDC token is about to expire; re-run the failed jobs"
  fi

  # 公開。トークンはこの 1 コマンドの環境にだけ渡す
  state="unverified"
  out="$(mktemp "${work}/publish-out.XXXXXX")" || fail "failed to create a temporary file"
  CARGO_REGISTRY_TOKEN="${token}" timeout --kill-after=30s 600s \
    cargo publish --registry crates-io -p "${n}" --locked --no-verify > "${out}" 2>&1 || rc=$?
  # cargo の出力は workflow command に解釈されないよう整形して出す
  tr -c '[:print:]\n' '?' < "${out}" | sed 's/::/: :/g'
  rm -f -- "${out}"

  # 事後照合（20 秒間隔で最大 15 回）
  for ((i = 1; i <= poll_attempts; i++)); do
    prc=0
    # 一時的な取得失敗（戻り値 2）は、この回の確認を飛ばして次の回へ進む（上限は poll_attempts）
    INDEX_SOFT=1 index_has_version "${n}" "${PLAN_VERSION}" || prc=$?
    if [ "${prc}" -eq 0 ]; then
      if [ "${INDEX_CKSUM}" != "${sha}" ]; then
        fail "the published digest does not match; it cannot be undone, the owner must decide whether to yank"
      fi
      state="done"
      done_list+=("${n}")
      cur=""
      if [ "${rc}" -ne 0 ]; then
        fail "cargo publish failed but the version is published and verified; do not publish it again"
      fi
      {
        echo "### crates-release publish"
        echo "| crate | version | cksum |"
        echo "|---|---|---|"
        echo "| ${n} | ${PLAN_VERSION} | ${sha} |"
      } >> "${GITHUB_STEP_SUMMARY:-/dev/null}"
      echo "published and verified: ${n} ${PLAN_VERSION}"
      return 0
    fi
    [ "${i}" -eq "${poll_attempts}" ] || sleep "${poll_interval}"
  done
  fail "could not confirm that the crate was published; the owner must check crates.io and the index"
}

case "${1:-}" in
  precheck) cmd_precheck ;;
  publish) cmd_publish ;;
  *) fail "unknown subcommand" ;;
esac
