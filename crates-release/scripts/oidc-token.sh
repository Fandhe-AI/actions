#!/usr/bin/env bash
# shellcheck disable=SC2034,SC2154 # 変数は source 元の publish.sh と共有する
# OIDC トークンの取り直し（source 専用。docs/crates-release.md §6.5・§6.6・§7.6）。lib.sh を先に読むこと。
# 最初のトークンは認証のステップ（SHA 固定の action）が取る。ここでは期限の前に、自分でもう 1 つ取る。
# 取り直しは「ID トークンの要求 → crates.io のトークンへ交換」の 2 回の curl。値は argv に載せず、
# 0600 の一時ファイル経由で渡し、ログ・応答の本文には出さない。自分が取ったトークンだけを失効させる。
# 呼び出し側が先に ACTIONS_ID_TOKEN_REQUEST_* をシェル変数へ移して unset し、oidc_init に渡す。

oidc_lifetime=1800
oidc_endpoint="https://crates.io/api/v1/trusted_publishing/tokens"

OIDC_REQ_URL=""
OIDC_REQ_TOKEN=""
OIDC_CAN_RENEW=0
OIDC_RENEWALS=0
OIDC_OWN_TOKEN=""
CUR_TOKEN=""

# 取り直せるかを決める。URL は https で制御文字・空白を含まず、要求用トークンは空でないこと
oidc_init() {
  OIDC_CAN_RENEW=0
  OIDC_REQ_URL="${1-}"
  OIDC_REQ_TOKEN="${2-}"
  [[ "${OIDC_REQ_URL}" =~ ^https://[[:graph:]]+$ ]] || return 0
  [[ "${OIDC_REQ_TOKEN}" =~ ^[[:graph:]]+$ ]] || return 0
  OIDC_CAN_RENEW=1
}

# 一時ファイルを作る（0600）。パスを OIDC_TMP に入れる
oidc_tmp() {
  OIDC_TMP="$(umask 077 && mktemp "${work}/oidc.XXXXXX")" || fail "failed to create a temporary file"
}

# curl を 1 回呼ぶ。bearer（空可）はヘッダーのファイル経由。結果は OIDC_CODE（失敗は 000）と OIDC_BODY（呼び出し側が消す）
oidc_http() { # <method> <url> <bearer> [<data file>]
  local method="$1" url="$2" bearer="$3" data="${4-}" hdr code rc=0
  local args=(--silent --show-error --proto '=https' --tlsv1.2 --max-time 30 --request "${method}")
  oidc_tmp
  hdr="${OIDC_TMP}"
  oidc_tmp
  OIDC_BODY="${OIDC_TMP}"
  if [ -n "${bearer}" ]; then printf 'Authorization: %s\n' "${bearer}" > "${hdr}"; else echo 'Accept: application/json' > "${hdr}"; fi
  args+=(--header "@${hdr}" --header 'User-Agent: crates-release (Fandhe-AI/actions)')
  if [ -n "${data}" ]; then
    args+=(--header 'Content-Type: application/json' --data-binary "@${data}")
  fi
  code="$(curl "${args[@]}" -o "${OIDC_BODY}" -w '%{http_code}' "${url}" 2> /dev/null)" || rc=$?
  rm -f -- "${hdr}"
  OIDC_CODE="000"
  if [ "${rc}" -eq 0 ] && [[ "${code}" =~ ^[0-9]{3}$ ]]; then OIDC_CODE="${code}"; fi
  return 0
}

# crates.io のトークンを取って CUR_TOKEN に入れる。失敗は固定文で終了（取り直せないときと同じ扱い）
oidc_fetch_token() {
  local sep="?" jwt body tok
  [[ "${OIDC_REQ_URL}" != *\?* ]] || sep="&"
  oidc_http GET "${OIDC_REQ_URL}${sep}audience=crates.io" "bearer ${OIDC_REQ_TOKEN}"
  if [ "${OIDC_CODE}" != "200" ]; then
    rm -f -- "${OIDC_BODY}"
    echo "OIDC ID token request failed (HTTP ${OIDC_CODE})"
    fail "the OIDC token could not be renewed; re-run the failed jobs"
  fi
  jwt="$(jq -r '.value // empty' "${OIDC_BODY}" 2> /dev/null)" || jwt=""
  rm -f -- "${OIDC_BODY}"
  [[ "${jwt}" =~ ^[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+$ ]] \
    || fail "the OIDC token could not be renewed; re-run the failed jobs"

  oidc_tmp
  body="${OIDC_TMP}"
  # 検証済み（base64url と '.' のみ）なので JSON のエスケープは不要。printf は組み込みで argv に載らない
  printf '{"jwt": "%s"}\n' "${jwt}" > "${body}"
  oidc_http POST "${oidc_endpoint}" "" "${body}"
  rm -f -- "${body}"
  if [ "${OIDC_CODE}" != "200" ] && [ "${OIDC_CODE}" != "201" ]; then
    rm -f -- "${OIDC_BODY}"
    echo "crates.io token exchange failed (HTTP ${OIDC_CODE})"
    fail "the OIDC token could not be renewed; re-run the failed jobs"
  fi
  tok="$(jq -r '.token // empty' "${OIDC_BODY}" 2> /dev/null)" || tok=""
  rm -f -- "${OIDC_BODY}"
  [[ "${tok}" =~ ^[A-Za-z0-9_-]{16,255}$ ]] \
    || fail "the OIDC token could not be renewed; re-run the failed jobs"
  # 他の出力より先に伏せる（認証の action の setSecret と同じ）
  echo "::add-mask::${tok}"
  OIDC_OWN_TOKEN="${tok}"
  CUR_TOKEN="${tok}"
}

# 自分が取ったトークンを失効させる（無ければ何もしない）。失敗しても続ける（30 分で切れる）
oidc_revoke_own() {
  local tok="${OIDC_OWN_TOKEN}"
  [ -n "${tok}" ] || return 0
  OIDC_OWN_TOKEN=""
  oidc_http DELETE "${oidc_endpoint}" "Bearer ${tok}"
  rm -f -- "${OIDC_BODY}"
  [[ "${OIDC_CODE}" =~ ^2[0-9][0-9]$ ]] \
    || echo "::warning::crates-release: failed to revoke the renewed OIDC token; it expires on its own within 30 minutes"
  return 0
}

# 取り直す。旧トークンを失効 → auth-started を現在時刻へ（保守側に、要求の前に書く）→ 取得。上限は $1 回
oidc_renew() {
  local max="$1" tmp
  [ "${OIDC_RENEWALS}" -lt "${max}" ] || fail "the OIDC token renewal limit is reached; re-run the failed jobs"
  oidc_revoke_own
  tmp="$(mktemp "${work}/auth-started.XXXXXX")" || fail "failed to create a temporary file"
  date +%s > "${tmp}"
  mv -f -- "${tmp}" "${work}/auth-started"
  oidc_fetch_token
  OIDC_RENEWALS=$((OIDC_RENEWALS + 1))
  echo "renewed the OIDC token (${OIDC_RENEWALS})"
}
