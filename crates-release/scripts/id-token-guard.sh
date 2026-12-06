#!/usr/bin/env bash
# publish ジョブで、auth: oidc なのに ID トークンを要求できない（呼び出し側のジョブに id-token: write が
# 無い）ときに、認証より前に固定文で止める（docs/crates-release.md §7.5）。auth: token では何もしない。
# 値（URL・リクエスト用トークン）はログへ出さない。
set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

case "${CR_AUTH-}" in
  token) exit 0 ;;
  oidc) ;;
  *) fail "invalid auth input" ;;
esac
if [ -z "${ACTIONS_ID_TOKEN_REQUEST_URL-}" ] || [ -z "${ACTIONS_ID_TOKEN_REQUEST_TOKEN-}" ]; then
  fail "auth is oidc but the job cannot request an ID token; grant id-token: write on the calling job"
fi
echo "id-token: available"
