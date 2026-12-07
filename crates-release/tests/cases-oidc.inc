# publish.sh の OIDC トークンの取り直し（docs/crates-release.md §6.5・§6.6）。test.sh から source する。
# 時計は STUB_CLOCK のファイル（date +%s・cargo publish・sleep のスタブが進める）。
# shellcheck shell=bash

nlines() { # <file>。無ければ 0
  if [ -f "$1" ]; then wc -l < "$1" | tr -d ' '; else echo 0; fi
}
expect_eq() { # <desc> <expected> <actual>
  if [ "$2" = "$3" ]; then t_ok "$1"; else t_ng "$1" "expected '$2', got '$3'"; fi
}

# oidc_setup <name>...: 公開対象を並べ、時計と ID トークンの要求用の変数を置く
oidc_setup() {
  pub_setup
  plan_write "${V}" "$@"
  CR_CRATES_JSON="$(crates_json "${V}" "$@")"
  export CR_CRATES_JSON CR_PUBLISH_TIMEOUT_MINUTES=360
  printf '%s\n' "$@" > "${work}/to-publish"
  export STUB_CLOCK="${c}/clock"
  "${REAL_DATE}" +%s > "${STUB_CLOCK}"
  export ACTIONS_ID_TOKEN_REQUEST_URL='https://idtoken.test/req?api-version=2.0' ACTIONS_ID_TOKEN_REQUEST_TOKEN=reqtok-dummy-1
  export STUB_PUBLISH_SECONDS=1200
}
published_count() { nlines "${STUB_STATE}/pubtokens"; }

(
  oidc_setup core apps util
  first="$(cat "${work}/auth-started")"
  run_sut publish.sh publish
  expect_ok "oidc: 期限をまたいで公開が続く"
  expect_eq "oidc: 3 件を公開する" 3 "$(published_count)"
  expect_eq "oidc: 取り直しは 2 回" 2 "$(cat "${STUB_STATE}/exchanges")"
  expect_eq "oidc: 1 件目は初期トークン" "${TOKEN}" "$(sed -n 1p "${STUB_STATE}/pubtokens")"
  expect_eq "oidc: 2 件目は取り直したトークン" renewed-token-1-abcdefghij "$(sed -n 2p "${STUB_STATE}/pubtokens")"
  expect_eq "oidc: 3 件目は 2 回目のトークン" renewed-token-2-abcdefghij "$(sed -n 3p "${STUB_STATE}/pubtokens")"
  expect_eq "oidc: 自前のトークンだけを順に失効する" "renewed-token-1-abcdefghij renewed-token-2-abcdefghij" "$(tr '\n' ' ' < "${STUB_STATE}/revoked" | sed 's/ $//')"
  expect_file_lacks "oidc: 初期トークンは失効しない" "${STUB_STATE}/revoked" "${TOKEN}"
  if [ "$(cat "${work}/auth-started")" -ge $((first + 2400)) ]; then t_ok "oidc: auth-started を取り直しの時刻へ更新する"; else t_ng "oidc: auth-started を取り直しの時刻へ更新する"; fi
  expect_file_has "oidc: Summary に取り直しの回数" "${GITHUB_STEP_SUMMARY}" "OIDC token renewals: 2"
  expect_out "oidc: 取り直しの固定文" "renewed the OIDC token (2)"
  # 漏えいの検査
  for tk in "${TOKEN}" renewed-token-1-abcdefghij renewed-token-2-abcdefghij reqtok-dummy-1 aaa.bbb.ccc; do
    n="$(grep -F -- "${tk}" "${OUT}" | grep -vc "^::add-mask::${tk}\$")"
    expect_eq "oidc: ${tk%%-abc*} がマスク行以外に出ない" 0 "${n}"
    for f in "${CARGO_LOG}" "${STUB_STATE}/curl.log" "${GITHUB_STEP_SUMMARY}" "${GITHUB_OUTPUT}"; do
      expect_file_lacks "oidc: ${tk%%-abc*} が $(basename "${f}") に出ない" "${f}" "${tk}"
    done
  done
  expect_out "oidc: 取り直したトークンを伏せる" "::add-mask::renewed-token-1-abcdefghij"
  if grep -q 'idreq=<[^>]' "${CARGO_LOG}"; then t_ng "oidc: cargo の環境に ID トークンの要求用の値が無い"; else t_ok "oidc: cargo の環境に ID トークンの要求用の値が無い"; fi
  expect_absent "oidc: curl の環境にも ID トークンの要求用の変数が無い" "${STUB_STATE}/leak.log"
)
(
  oidc_setup core apps
  run_sut publish.sh publish
  expect_ok "oidc: 2 件で 1 回取り直す"
  expect_eq "oidc: 失効は 1 件" 1 "$(nlines "${STUB_STATE}/revoked")"
)
(
  # 件数が少なく期限内なら取り直さない
  oidc_setup core apps
  export STUB_PUBLISH_SECONDS=10
  run_sut publish.sh publish
  expect_ok "oidc: 期限内は取り直さない"
  expect_absent "oidc: 交換しない" "${STUB_STATE}/exchanges"
  expect_file_has "oidc: 回数 0" "${GITHUB_STEP_SUMMARY}" "OIDC token renewals: 0"
)
(
  # 429 の待ちで期限をまたぐ。取り直せるなら止まらず、待ちの後に取り直す
  oidc_setup core apps
  export STUB_PUBLISH_SEQ="429 ok ok" STUB_PUBLISH_SECONDS=1 CR_RATE_LIMIT_WAIT_SECONDS=400
  echo $(($(cat "${STUB_CLOCK}") - 1100)) > "${work}/auth-started"
  run_sut publish.sh publish
  expect_ok "oidc: 429 の待ちで期限をまたいでも続く"
  expect_eq "oidc: 待ちの後に取り直す" 1 "$(cat "${STUB_STATE}/exchanges")"
)
(
  oidc_setup core apps
  unset ACTIONS_ID_TOKEN_REQUEST_URL
  export STUB_PUBLISH_SEQ="429 ok ok" STUB_PUBLISH_SECONDS=1 CR_RATE_LIMIT_WAIT_SECONDS=400
  echo $(($(cat "${STUB_CLOCK}") - 1100)) > "${work}/auth-started"
  run_sut publish.sh publish
  expect_fail "oidc: 取り直せないときは 429 の待ちの前に止まる" "the OIDC token would expire while waiting for the rate limit"
)
(
  oidc_setup core apps
  unset ACTIONS_ID_TOKEN_REQUEST_URL
  run_sut publish.sh publish
  expect_fail "oidc: 取り直せないときは今までどおり止まる" "the OIDC token is about to expire"
  expect_eq "oidc: 2 件目は公開しない" 1 "$(published_count)"
  expect_file_has "oidc: Summary の未着手" "${GITHUB_STEP_SUMMARY}" "not started: apps"
  expect_absent "oidc: 交換しない" "${STUB_STATE}/exchanges"
)
(
  oidc_setup core apps
  export ACTIONS_ID_TOKEN_REQUEST_URL='http://idtoken.test/req?x=1'
  run_sut publish.sh publish
  expect_fail "oidc: https でない URL は取り直さない" "the OIDC token is about to expire"
)
for mode in "STUB_IDTOKEN_MODE=fail" "STUB_IDTOKEN_MODE=500" "STUB_IDTOKEN_MODE=bad" \
  "STUB_EXCHANGE_MODE=403" "STUB_EXCHANGE_MODE=badtoken" "STUB_EXCHANGE_MODE=inject"; do
  (
    oidc_setup core apps
    export "${mode}"
    run_sut publish.sh publish
    expect_fail "oidc: 取り直しの失敗（${mode}）で止まる" "the OIDC token could not be renewed"
    expect_eq "oidc: ${mode} 2 件目は公開しない" 1 "$(published_count)"
    expect_no_out "oidc: ${mode} 応答の本文を出さない" "LEAKMARK"
    expect_file_has "oidc: ${mode} Summary の未着手" "${GITHUB_STEP_SUMMARY}" "not started: apps"
    expect_file_lacks "oidc: ${mode} secret に戻さない" "${STUB_STATE}/pubtokens" "renewed"
  )
done
(
  oidc_setup core apps
  export CR_AUTH=token
  run_sut publish.sh publish
  expect_ok "oidc: auth: token は期限をまたいでも取り直さない"
  expect_file_lacks "oidc: token では crates.io のトークンの API を呼ばない" "${STUB_STATE}/curl.log" "trusted_publishing"
  expect_file_lacks "oidc: token では ID トークンを要求しない" "${STUB_STATE}/curl.log" "idtoken.test"
  expect_eq "oidc: token の値のまま公開する" 2 "$(grep -cFx -- "${TOKEN}" "${STUB_STATE}/pubtokens")"
)
(
  # 公開済み（cksum 一致）は期限を越えていても取り直さず飛ばす
  oidc_setup core apps util
  idx_add apps "${V}" "$(crate_sha apps "${V}")"
  idx_add util "${V}" "$(crate_sha util "${V}")"
  run_sut publish.sh publish
  expect_ok "oidc: 公開済みを飛ばす"
  expect_eq "oidc: 飛ばした分は公開しない" 1 "$(published_count)"
  expect_absent "oidc: 飛ばすだけなら取り直さない" "${STUB_STATE}/exchanges"
  expect_out "oidc: 飛ばした旨" "already published with a matching digest: skipped"
)
(
  oidc_setup core apps util
  idx_add util "${V}" "$(crate_sha util "${V}")"
  run_sut publish.sh publish
  expect_ok "oidc: 取り直しの後の残りの公開済みも飛ばす"
  expect_eq "oidc: 公開は 2 件" 2 "$(published_count)"
  expect_eq "oidc: 取り直しは 1 回" 1 "$(cat "${STUB_STATE}/exchanges")"
)
(
  oidc_setup core apps util
  export STUB_PUBLISH_SEQ="ok ok fail"
  run_sut publish.sh publish
  if [ "${RC}" -ne 0 ]; then t_ok "oidc: 取り直しの後の失敗で止まる"; else t_ng "oidc: 取り直しの後の失敗で止まる"; fi
  expect_eq "oidc: 失敗しても自前のトークンを失効する" "renewed-token-1-abcdefghij renewed-token-2-abcdefghij" "$(tr '\n' ' ' < "${STUB_STATE}/revoked" | sed 's/ $//')"
  expect_file_has "oidc: Summary の公開済み" "${GITHUB_STEP_SUMMARY}" "published and verified: core apps"
  expect_file_has "oidc: Summary の未確認" "${GITHUB_STEP_SUMMARY}" "unverified (check crates.io and the index): util"
)
