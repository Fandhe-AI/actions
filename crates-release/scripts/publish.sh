#!/usr/bin/env bash
# 公開（docs/crates-release.md §4.7・§6.2・§6.5）。作業ディレクトリは workspace-dir。
#   precheck  認証の前。ダイジェストの再照合、crates.io の owner の照合（§7.7）、公開状況の確認。トークンは持たない。
#             CR_PRECHECK_MODE=dry-run（dry-run 専用の precheck ジョブだけが渡す。§4.8）のときに限り、「crates.io に無い
#             クレート（auth: oidc）」と「全件が公開済み」を失敗にせず notice にして続行する。ほかの失敗は変えない。
#   publish   公開順に 1 件ずつ、再確認 → 単独で作り直して照合 → 予算の確認 → cargo publish
#             → index の cksum で事後照合（次の件へ進む前の index 反映待ちを兼ねる）。429 は有界に再試行する。
# トークンは publish の開始直後にシェル変数へ移し、cargo publish の起動時だけ環境に渡す。
# auth: oidc は期限の前に oidc-token.sh で取り直す（§6.5・§6.6）。
set -euo pipefail
export LC_ALL=C
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=oidc-token.sh
. "$(dirname "${BASH_SOURCE[0]}")/oidc-token.sh"

: "${RUNNER_TEMP:?}"
require_cmd cargo jq curl timeout
cd -- "${CR_WORKSPACE_DIR:?}"
# 子の package-digest.sh も同じ値で cd するので、相対パスのままだと workspace-dir の下へもう一度入ってしまう
CR_WORKSPACE_DIR="$(pwd -P)"
export CR_WORKSPACE_DIR

work="${RUNNER_TEMP}/crates-release"
to_publish="${work}/to-publish"
# 1 件のアップロードと事後照合の最悪の所要時間（600 + 30 + 730）と余白（§6.5）
budget_seconds=1360
job_margin=240
oidc_need=$((630 + 60))
renew_max=0
poll_attempts=15
poll_interval=20
dry_run=0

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

# owner の照合（§7.7）。index で公開済みのものも含め全件を、認証より前に照合する。
# dry_run=1（dry-run の precheck）のときだけ、auth: oidc で crates.io に無いクレートの照合を飛ばして続行する
owners_precheck() {
  local n first=1 rc
  [ "${CR_AUTH-}" = "oidc" ] || [ "${CR_AUTH-}" = "token" ] || fail "auth must be oidc or token"
  local owners="${CR_CRATES_IO_OWNERS-}"
  if [ -z "${owners//[[:space:]]/}" ]; then
    [ "${CR_AUTH}" = "token" ] || fail "crates-io-owners is required when auth is oidc"
    echo "::notice::crates-release: crates-io-owners is empty; the owner check is skipped (crates.io checks ownership for token auth)"
    return 0
  fi
  owners_parse "${CR_CRATES_IO_OWNERS}"
  for n in "${PLAN_NAMES[@]}"; do
    [ "${first}" -eq 1 ] || sleep 1
    first=0
    rc=0
    crates_io_owners_check "${n}" || rc=$?
    if [ "${rc}" -eq 1 ]; then
      if [ "${CR_AUTH}" = "oidc" ] && [ "${dry_run}" -eq 1 ]; then
        echo "::notice::crates-release: a target crate does not exist on crates.io; the owner check is skipped for it (dry-run; publish the first version with auth: token)"
        echo "crate: ${n}"
        continue
      fi
      if [ "${CR_AUTH}" = "oidc" ]; then
        echo "::error::crates-release: a target crate does not exist on crates.io; publish the first version with auth: token"
        echo "crate: ${n}"
        exit 1
      fi
      echo "::notice::crates-release: a target crate does not exist on crates.io yet; the owner check is skipped for it (token auth)"
      echo "crate: ${n}"
    fi
  done
}

cmd_precheck() {
  local n sha tmp skipped=0 count=0
  # dry-run の precheck ジョブだけが dry-run を渡す（publish ジョブは渡さない。値は空か dry-run だけ）
  dry_run=0
  case "${CR_PRECHECK_MODE-}" in
    "") ;;
    dry-run) dry_run=1 ;;
    *) fail "invalid precheck mode" ;;
  esac
  plan_load
  bash "$(dirname "${BASH_SOURCE[0]}")/package-digest.sh" check
  owners_precheck
  tmp="$(mktemp "${to_publish}.XXXXXX")" || fail "failed to create a temporary file"
  for n in "${PLAN_NAMES[@]}"; do
    sha="$(expected_sha "${n}")"
    if index_has_version "${n}" "${PLAN_VERSION}"; then
      [ "${INDEX_CKSUM}" = "${sha}" ] || {
        rm -f -- "${tmp}"
        fail "the published version differs from the package job digest (another commit or toolchain)"
      }
      echo "::notice::crates-release: a target is already published with a matching digest; it will be skipped"
      echo "skipped: ${n}"
      skipped=$((skipped + 1))
    else
      printf '%s\n' "${n}" >> "${tmp}"
      count=$((count + 1))
    fi
  done
  if [ "${count}" -eq 0 ]; then
    rm -f -- "${tmp}"
    if [ "${dry_run}" -eq 1 ]; then
      echo "::notice::crates-release: nothing to publish: all targets are already published at this version (dry-run)"
      echo "ready to publish: 0 crate(s) (skipped: ${skipped})"
      return 0
    fi
    fail "all targets are already published at this version"
  fi
  mv -f -- "${tmp}" "${to_publish}"
  echo "ready to publish: ${count} crate(s) (skipped: ${skipped})"
}

done_list=()
skipped_list=()
pending_list=()
state="not-started"
cur=""

# 異常終了時に、済み・飛ばした・未確認・未着手を Step Summary に残す。$1 = 終了コード
summary() {
  local rc="$1"
  [ "${rc}" -ne 0 ] || return 0
  {
    echo "### crates-release publish"
    echo "- OIDC token renewals: ${OIDC_RENEWALS}"
    echo "- published and verified: ${done_list[*]:-none}"
    echo "- skipped (already published): ${skipped_list[*]:-none}"
    if [ "${state}" = "unverified" ]; then
      echo "- unverified (check crates.io and the index): ${cur}"
      echo "- not started: ${pending_list[*]:-none}"
    elif [ -n "${cur}" ]; then
      echo "- not started: ${cur} ${pending_list[*]:-}"
    else
      echo "- not started: ${pending_list[*]:-none}"
    fi
    echo "- To resume, use Re-run failed jobs (already published crates are skipped)."
  } >> "${GITHUB_STEP_SUMMARY:-/dev/null}" 2> /dev/null || true
}

# 終了時: 自分が取ったトークンの失効 → Summary
on_exit() {
  local rc=$?
  oidc_revoke_own || true
  summary "${rc}"
}

# OIDC の期限（auth-started + 1800）に、今から $1 秒後の公開の開始が収まるか
oidc_fits() {
  [ $(($1 + oidc_need)) -le $(($(read_epoch "${work}/auth-started") + oidc_lifetime)) ]
}

# 時間の予算の確認。$1 = 追加で待つ秒数（0 可）。OIDC は足りなければ取り直し、取り直せなければ止める
check_budget() {
  local wait="$1" now started limit
  now="$(date +%s)"
  started="$(read_epoch "${RUNNER_TEMP}/crates-release-started")"
  limit=$((started + CR_PUBLISH_TIMEOUT_MINUTES * 60))
  if [ "${wait}" -gt 0 ]; then
    # 待ちのあとに作り直し（300 + 10）と公開 1 回分が収まるか
    [ $((now + wait + 310 + budget_seconds + job_margin)) -le "${limit}" ] \
      || fail "not enough time left in the job to wait for the rate limit; re-run the failed jobs"
    # 取り直せるなら待ちの後の判定で取り直す
    if [ "${CR_AUTH}" = "oidc" ] && [ "${OIDC_CAN_RENEW}" -ne 1 ]; then
      oidc_fits $((now + wait + 310)) \
        || fail "the OIDC token would expire while waiting for the rate limit; re-run the failed jobs"
    fi
    return 0
  fi
  if [ "${CR_AUTH}" = "oidc" ] && ! oidc_fits "${now}"; then
    [ "${OIDC_CAN_RENEW}" -eq 1 ] || fail "the OIDC token is about to expire; re-run the failed jobs"
    oidc_renew "${renew_max}"
    now="$(date +%s)"
    oidc_fits "${now}" || fail "the OIDC token is about to expire; re-run the failed jobs"
  fi
  [ $((now + budget_seconds + job_margin)) -le "${limit}" ] \
    || fail "not enough time left in the job to publish; re-run the failed jobs"
}

# $1 を単独で作り直し、sha256 $2 と照合する。cargo publish も package/ を作るため毎回先に消す
rebuild_and_check() {
  local n="$1" sha="$2" crates actual pkg="${CARGO_TARGET_DIR}/package"
  if [ -L "${pkg}" ]; then fail "the package output directory is a symlink"; fi
  if [ -e "${pkg}" ]; then
    [ -d "${pkg}" ] || fail "the package output path is not a directory"
    rm -rf -- "${pkg}"
  fi
  timeout --kill-after=10s 300s cargo package --no-verify --locked -p "${n}" \
    || fail "failed to rebuild the package before publishing"
  crates=("${pkg}/"*.crate)
  { [ "${#crates[@]}" -eq 1 ] && [ -f "${crates[0]}" ] && [ ! -L "${crates[0]}" ] \
    && [ "${crates[0]}" = "${pkg}/${n}-${PLAN_VERSION}.crate" ]; } \
    || fail "unexpected packaged .crate file"
  actual="$(sha256_of "${crates[0]}")"
  if [ "${actual}" != "${sha}" ]; then
    echo "::error::crates-release: the rebuilt package differs from the package job digest; not published"
    echo "crate: ${n}"
    echo "expected: ${sha}"
    echo "actual:   ${actual}"
    exit 1
  fi
}

# to-publish を読み、PLAN_NAMES の順序の部分列であることを確かめて PUBLISH_NAMES に入れる
load_publish_list() {
  local line i=0
  PUBLISH_NAMES=()
  { [ -f "${to_publish}" ] && [ ! -L "${to_publish}" ]; } || fail "the publish list is missing"
  while IFS= read -r line; do
    while [ "${i}" -lt "${#PLAN_NAMES[@]}" ] && [ "${PLAN_NAMES[${i}]}" != "${line}" ]; do
      i=$((i + 1))
    done
    [ "${i}" -lt "${#PLAN_NAMES[@]}" ] || fail "the publish list is unexpected"
    PUBLISH_NAMES+=("${line}")
    i=$((i + 1))
  done < "${to_publish}"
  [ "${#PUBLISH_NAMES[@]}" -ge 1 ] || fail "the publish list is unexpected"
}

# 1 件を公開して照合する。成功で 0（fail は exit）
publish_one() {
  local n="$1" sha prc rc i out attempt=0
  sha="$(expected_sha "${n}")"

  # 直前の確認から公開されていないか
  if index_has_version "${n}" "${PLAN_VERSION}"; then
    [ "${INDEX_CKSUM}" = "${sha}" ] || fail "the published version differs from the package job digest"
    echo "already published with a matching digest: skipped"
    skipped_list+=("${n}")
    cur=""
    return 0
  fi

  while :; do
    rebuild_and_check "${n}" "${sha}"
    check_budget 0

    # 公開。トークンはこの 1 コマンドの環境にだけ渡す
    state="unverified"
    rc=0
    out="$(mktemp "${work}/publish-out.XXXXXX")" || fail "failed to create a temporary file"
    CARGO_REGISTRY_TOKEN="${CUR_TOKEN}" timeout --kill-after=30s 600s \
      cargo publish --registry crates-io -p "${n}" --locked --no-verify > "${out}" 2>&1 || rc=$?
    # 429 の判定は整形前の出力で行う
    local is429=0
    if [ "${rc}" -ne 0 ] && grep -qF -e 'status 429 Too Many Requests' -e 'failed to get a 200 OK response, got 429' "${out}"; then
      is429=1
    fi
    # cargo の出力は workflow command に解釈されないよう整形して出す
    tr -c '[:print:]\n' '?' < "${out}" | sed 's/::/: :/g'
    rm -f -- "${out}"

    if [ "${is429}" -eq 1 ]; then
      prc=0
      INDEX_SOFT=1 index_has_version "${n}" "${PLAN_VERSION}" || prc=$?
      if [ "${prc}" -eq 1 ]; then
        # 版が無い = 受理されていない。再試行の対象
        state="not-started"
        [ "${attempt}" -lt "${CR_RATE_LIMIT_RETRIES}" ] \
          || fail "rate limited (429) and the retry limit is reached; re-run the failed jobs later"
        check_budget "${CR_RATE_LIMIT_WAIT_SECONDS}"
        attempt=$((attempt + 1))
        echo "rate limited (429): waiting ${CR_RATE_LIMIT_WAIT_SECONDS}s (retry ${attempt}/${CR_RATE_LIMIT_RETRIES})"
        sleep "${CR_RATE_LIMIT_WAIT_SECONDS}"
        continue
      fi
    fi
    break
  done

  # 事後照合（20 秒間隔で最大 15 回）
  for ((i = 1; i <= poll_attempts; i++)); do
    prc=0
    # 一時的な取得失敗（戻り値 2）は、この回の確認を飛ばして次の回へ進む（上限は poll_attempts）。
    # 当該版の行が 2 件以上なら index_has_version が待たずに失敗させる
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
      echo "published and verified: ${n} ${PLAN_VERSION}"
      return 0
    fi
    [ "${i}" -eq "${poll_attempts}" ] || sleep "${poll_interval}"
  done
  fail "could not confirm that the crate was published; the owner must check crates.io and the index"
}

cmd_publish() {
  local token="${CARGO_REGISTRY_TOKEN-}" idreq_url="${ACTIONS_ID_TOKEN_REQUEST_URL-}" idreq_token="${ACTIONS_ID_TOKEN_REQUEST_TOKEN-}" idx n sha
  # cargo・curl（index）の子プロセスに渡さない
  unset CARGO_REGISTRY_TOKEN ACTIONS_ID_TOKEN_REQUEST_URL ACTIONS_ID_TOKEN_REQUEST_TOKEN
  case "${CR_AUTH-}" in
    oidc | token) ;;
    *) fail "invalid auth input" ;;
  esac
  [ -n "${token}" ] || fail "the registry token is empty"
  [[ "${CR_PUBLISH_TIMEOUT_MINUTES-}" =~ ^[0-9]{2,3}$ ]] || fail "invalid publish timeout input"
  [[ "${CR_RATE_LIMIT_RETRIES-}" =~ ^([0-9]|1[0-9]|20)$ ]] || fail "invalid rate-limit retries input"
  [[ "${CR_RATE_LIMIT_WAIT_SECONDS-}" =~ ^(3[0-9]|[4-9][0-9]|[1-8][0-9]{2}|900)$ ]] \
    || fail "invalid rate-limit wait input"
  [[ "${CARGO_TARGET_DIR-}" == /* ]] || fail "CARGO_TARGET_DIR must be an absolute path"

  plan_load
  crates_json_valid "${CR_CRATES_JSON-}" || fail "crates_json from the package job is missing or malformed"
  load_publish_list
  { [ ! -e "${CARGO_TARGET_DIR}/package" ] && [ ! -L "${CARGO_TARGET_DIR}/package" ]; } \
    || fail "the package output directory already exists"
  CUR_TOKEN="${token}"
  # token では取り直さない（値は捨てる）。上限は 429 の再試行を含めた公開の試行の数
  if [ "${CR_AUTH}" = "oidc" ]; then oidc_init "${idreq_url}" "${idreq_token}"; fi
  idreq_url="" idreq_token=""
  renew_max=$((${#PUBLISH_NAMES[@]} * (CR_RATE_LIMIT_RETRIES + 1)))
  pending_list=("${PUBLISH_NAMES[@]}")
  # precheck で公開済みと判定され to-publish に無い対象は skipped に記録する
  for n in "${PLAN_NAMES[@]}"; do
    [[ " ${PUBLISH_NAMES[*]} " == *" ${n} "* ]] || skipped_list+=("${n}")
  done
  trap on_exit EXIT

  for idx in "${!PUBLISH_NAMES[@]}"; do
    n="${PUBLISH_NAMES[${idx}]}"
    cur="${n}"
    pending_list=("${PUBLISH_NAMES[@]:$((idx + 1))}")
    publish_one "${n}"
  done
  pending_list=()

  {
    echo "### crates-release publish"
    echo "OIDC token renewals: ${OIDC_RENEWALS}"
    echo
    echo "| crate | version | cksum | status |"
    echo "|---|---|---|---|"
    for n in "${PLAN_NAMES[@]}"; do
      sha="$(expected_sha "${n}")"
      if [[ " ${done_list[*]:-} " == *" ${n} "* ]]; then
        echo "| ${n} | ${PLAN_VERSION} | ${sha} | published |"
      else
        echo "| ${n} | ${PLAN_VERSION} | ${sha} | skipped |"
      fi
    done
  } >> "${GITHUB_STEP_SUMMARY:-/dev/null}"
}

case "${1:-}" in
  precheck) cmd_precheck ;;
  publish) cmd_publish ;;
  *) fail "unknown subcommand" ;;
esac
