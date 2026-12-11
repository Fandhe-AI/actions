# shellcheck shell=bash disable=SC2034,SC2163,SC2030,SC2031,SC2154,SC2155,SC2016,SC2153
# verify.sh・publish.sh のケース（test.sh から source する）。名前は index のパスのため 4 文字以上

vf_setup() { # <name>...（既定は core apps）
  new_case
  if [ "$#" -eq 0 ]; then set -- core apps; fi
  plan_write "${V}" "$@"
  export CR_VERSION="${V}"
}

# ---- verify.sh cargo-version ----
(
  vf_setup
  run_sut verify.sh cargo-version
  expect_ok "verify cargo-version: 一致"
  expect_out "verify cargo-version: 表示" "versions match: ${V}"
)
(
  vf_setup
  export STUB_PKGID_FORM=short
  run_sut verify.sh cargo-version
  expect_ok "verify cargo-version: pkgid の短い形式"
)
(
  vf_setup
  export STUB_PKGID_VER=1.0.1
  run_sut verify.sh cargo-version
  expect_fail "verify cargo-version: 不一致" "the package version does not match the input"
  expect_out "verify cargo-version: 期待値が別行" "expected: ${V}"
  expect_out "verify cargo-version: 実際の値が別行" "actual: 1.0.1"
)
(
  vf_setup
  export CR_VERSION=$'1.0.0\n::error::x'
  run_sut verify.sh cargo-version
  expect_fail "verify cargo-version: 不正な version 入力" "invalid version input"
)

# ---- verify.sh published ----
(
  vf_setup
  run_sut verify.sh published
  expect_ok "verify published: 全件が未公開"
  if [ "$(cat "${work}/unpublished")" = "$(printf 'core\napps')" ]; then t_ok "verify published: 公開順に書く"; else t_ng "verify published: 公開順"; fi
  expect_out "verify published: 件数" "unpublished targets: 2"
)
(
  vf_setup
  idx_add core "${V}" "$(crate_sha core "${V}")"
  run_sut verify.sh published
  expect_ok "verify published: 一部が公開済みなら続行"
  expect_out "verify published: notice" "::notice::crates-release: some targets are already published"
  if [ "$(cat "${work}/unpublished")" = "apps" ]; then t_ok "verify published: 未公開だけ残る"; else t_ng "verify published: 未公開だけ"; fi
)
(
  vf_setup core
  idx_add core "${V}" "$(crate_sha core "${V}")"
  run_sut verify.sh published
  expect_fail "verify published: 1 件で公開済み" "all targets are already published at this version"
)
(
  vf_setup
  idx_add core "${V}" "$(crate_sha core "${V}")"
  idx_add apps "${V}" "$(crate_sha apps "${V}")"
  run_sut verify.sh published
  expect_fail "verify published: 全件が公開済み" "all targets are already published at this version"
)
(
  vf_setup
  idx_add core 0.9.0 "$(crate_sha core 0.9.0)"
  run_sut verify.sh published
  expect_ok "verify published: 別の版だけ公開済みなら未公開"
)
(
  vf_setup
  export STUB_CURL_MODE=500
  run_sut verify.sh published
  expect_fail "verify published: index が 500" "unexpected response from the crates.io index"
)
(
  vf_setup
  export STUB_CURL_MODE=fail
  run_sut verify.sh published
  expect_fail "verify published: 取得の失敗" "failed to query the crates.io index"
)
(
  vf_setup
  export STUB_CURL_MODE=empty
  run_sut verify.sh published
  expect_fail "verify published: 空の本文" "unexpected response from the crates.io index"
)
(
  vf_setup
  export STUB_CURL_MODE=html
  run_sut verify.sh published
  expect_fail "verify published: 壊れた本文" "the crates.io index response is malformed"
)

(
  vf_setup
  idx_add core "${V}" "$(crate_sha core "${V}" other)"
  run_sut verify.sh published
  expect_ok "verify published: 1 件で cksum が違っても公開済み（照合は publish ジョブ）"
  if [ "$(cat "${work}/unpublished")" = "apps" ]; then t_ok "verify published: cksum 不一致の 1 件も公開済みに数える"; else t_ng "verify published: cksum 不一致の 1 件"; fi
)
# 同じ版の行が 2 件以上なら、cksum が同じでも違っても公開済みとも未公開ともみなさず失敗する
for dup in same diff; do
  (
    vf_setup
    idx_add core "${V}" "$(crate_sha core "${V}")"
    if [ "${dup}" = same ]; then
      idx_add core "${V}" "$(crate_sha core "${V}")"
    else
      idx_add core "${V}" "$(crate_sha core "${V}" other)"
    fi
    run_sut verify.sh published
    expect_fail "verify published: 同じ版の行が 2 件（cksum ${dup}）は失敗" "the crates.io index has more than one entry for this version"
    expect_absent "verify published: 同じ版の行が 2 件（cksum ${dup}）なら unpublished を書かない" "${work}/unpublished"
  )
done

# ---- verify.sh list ----
(
  vf_setup
  export STUB_LIST='a`b\001c\nsrc/lib.rs\n'
  run_sut verify.sh list
  expect_ok "verify list"
  expect_file_has "verify list: 見出し" "${GITHUB_STEP_SUMMARY}" "### core (2 files)"
  expect_file_has "verify list: 制御文字と backtick の除去" "${GITHUB_STEP_SUMMARY}" "a'b?c"
  expect_file_lacks "verify list: backtick が残らない" "${GITHUB_STEP_SUMMARY}" 'a`b'
  expect_out "verify list: 件数の行" "package files: apps: 2"
  expect_no_out "verify list: ファイル名を標準出力に出さない" "src/lib.rs"
)
(
  vf_setup
  export STUB_LIST_RC=1
  run_sut verify.sh list
  expect_fail "verify list: cargo の失敗" "cargo package --list failed"
)

# ---- verify.sh dry-run ----
(
  vf_setup
  printf 'core\napps\n' > "${work}/unpublished"
  export CARGO_REGISTRY_TOKEN="dummy-${RANDOM}"
  run_sut verify.sh dry-run
  expect_ok "verify dry-run"
  expect_file_has "verify dry-run: -p の列" "${CARGO_LOG}" "cargo publish --registry crates-io --dry-run --locked -p core -p apps |token=<>"
)
(
  vf_setup
  printf 'core\n' > "${work}/unpublished"
  export STUB_DRY_RC=1
  run_sut verify.sh dry-run
  if [ "${RC}" -ne 0 ]; then t_ok "verify dry-run: cargo の失敗が伝わる"; else t_ng "verify dry-run: cargo の失敗"; fi
)
(
  vf_setup
  run_sut verify.sh dry-run
  expect_fail "verify dry-run: unpublished が無い" "the unpublished list is missing"
)
(
  vf_setup
  printf 'zzzz\n' > "${work}/unpublished"
  run_sut verify.sh dry-run
  expect_fail "verify dry-run: 不正な名前" "the unpublished list is unexpected"
)
(
  vf_setup
  : > "${work}/unpublished"
  run_sut verify.sh dry-run
  expect_fail "verify dry-run: 空" "the unpublished list is empty"
)
(
  vf_setup
  printf 'core\n' > "${work}/unpublished"
  export CARGO_TARGET_DIR=rel
  run_sut verify.sh dry-run
  expect_fail "verify dry-run: CARGO_TARGET_DIR が相対" "CARGO_TARGET_DIR must be an absolute path"
)
(
  vf_setup
  run_sut verify.sh bogus
  expect_fail "verify: 不明なサブコマンド" "unknown subcommand"
)

# ---- publish.sh precheck ----
(
  pub_setup
  rm -f "${work}/to-publish"
  run_sut publish.sh precheck
  expect_ok "publish precheck: 全件が未公開"
  if [ "$(cat "${work}/to-publish")" = "$(printf 'core\napps')" ]; then t_ok "publish precheck: to-publish"; else t_ng "publish precheck: to-publish"; fi
  expect_out "publish precheck: 件数" "ready to publish: 2 crate(s) (skipped: 0)"
)
(
  pub_setup
  rm -f "${work}/to-publish"
  idx_add core "${V}" "$(crate_sha core "${V}")"
  run_sut publish.sh precheck
  expect_ok "publish precheck: 公開済みで cksum 一致は飛ばす"
  expect_out "publish precheck: skipped の表示" "skipped: core"
  if [ "$(cat "${work}/to-publish")" = "apps" ]; then t_ok "publish precheck: 残りだけ"; else t_ng "publish precheck: 残り"; fi
)
(
  pub_setup
  rm -f "${work}/to-publish"
  idx_add core "${V}" "$(crate_sha core "${V}" other)"
  run_sut publish.sh precheck
  expect_fail "publish precheck: cksum 不一致は認証前に失敗" "the published version differs from the package job digest"
  expect_absent "publish precheck: to-publish を残さない" "${work}/to-publish"
)
(
  pub_setup
  rm -f "${work}/to-publish"
  idx_add core "${V}" "$(crate_sha core "${V}")"
  idx_add apps "${V}" "$(crate_sha apps "${V}")"
  run_sut publish.sh precheck
  expect_fail "publish precheck: 全件が公開済み" "all targets are already published at this version"
)
(
  pub_setup
  rm -f "${work}/to-publish"
  export STUB_CRATE_SALT=changed
  run_sut publish.sh precheck
  expect_fail "publish precheck: ダイジェストの再照合" "package digest mismatch"
)

# 同じ版の行が 2 件以上（同じ cksum / 期待値が先 / 期待値が後）は、先頭が期待値でも認証の前に失敗する
for dup in same first last; do
  (
    pub_setup
    rm -f "${work}/to-publish"
    case "${dup}" in
      same) idx_add core "${V}" "$(crate_sha core "${V}")"; idx_add core "${V}" "$(crate_sha core "${V}")" ;;
      first) idx_add core "${V}" "$(crate_sha core "${V}")"; idx_add core "${V}" "$(crate_sha core "${V}" other)" ;;
      last) idx_add core "${V}" "$(crate_sha core "${V}" other)"; idx_add core "${V}" "$(crate_sha core "${V}")" ;;
    esac
    run_sut publish.sh precheck
    expect_fail "publish precheck: 同じ版の行が 2 件（${dup}）は失敗" "the crates.io index has more than one entry for this version"
    expect_absent "publish precheck: 同じ版の行が 2 件（${dup}）なら to-publish を残さない" "${work}/to-publish"
  )
done

# workspace-dir がサブディレクトリでも、precheck が起動する package-digest.sh check を含め cargo は全部
# workspace-dir で動く。cargo の実行ディレクトリは cwdbin の wrapper が記録する（decoy は同名の入れ子）
ws_cwd_setup() { # <workspace-dir>
  mkdir -p "${CWD}/$1" "${c}/cwdbin"
  export CR_WORKSPACE_DIR="$1"
  printf '#!/usr/bin/env bash\npwd -P >> "%s"\nexec "%s" "$@"\n' "${c}/cargo.cwd" "${ROOT}/bin/cargo" > "${c}/cwdbin/cargo"
  chmod +x "${c}/cwdbin/cargo"
  SUT_PATH="${c}/cwdbin:${PATH}"
}
expect_cargo_cwd() { # <desc> <workspace-dir>
  local want
  want="$(cd "${CWD}/$2" && pwd -P)"
  if [ -s "${c}/cargo.cwd" ] && [ "$(grep -cvxF -- "${want}" "${c}/cargo.cwd")" -eq 0 ]; then
    t_ok "$1"
  else
    t_ng "$1" "cargo ran outside the workspace-dir"
  fi
}
for label in sub a/b decoy; do
  (
    pub_setup
    rm -f "${work}/to-publish"
    ws="${label}"
    [ "${label}" != decoy ] || ws=sub
    ws_cwd_setup "${ws}"
    [ "${label}" != decoy ] || mkdir -p "${CWD}/sub/sub"
    run_sut publish.sh precheck
    expect_ok "publish precheck: workspace-dir（${label}）"
    expect_out "publish precheck: workspace-dir（${label}）でダイジェストを照合" "digests verified: 2 packages"
    if [ "$(cat "${work}/to-publish" 2> /dev/null)" = "$(printf 'core\napps')" ]; then t_ok "publish precheck: workspace-dir（${label}）の to-publish"; else t_ng "publish precheck: workspace-dir（${label}）の to-publish"; fi
    expect_cargo_cwd "publish precheck: workspace-dir（${label}）で cargo が動く" "${ws}"
  )
done

# mode: dry-run-only の precheck ジョブ（#541）と同じ条件: トークンも ID トークンの要求も無い環境で、workspace-dir が
# サブディレクトリでも、認証の前の検査だけが通り、公開（cargo publish）も書き込みの API も呼ばない
for auth in oidc token; do
  (
    pub_setup
    rm -f "${work}/to-publish"
    unset CARGO_REGISTRY_TOKEN ACTIONS_ID_TOKEN_REQUEST_URL ACTIONS_ID_TOKEN_REQUEST_TOKEN
    export CR_AUTH="${auth}"
    ws_cwd_setup a/b
    run_sut publish.sh precheck
    expect_ok "publish precheck（dry-run の条件・${auth}）: トークンなしで通る"
    expect_out "publish precheck（dry-run の条件・${auth}）: ダイジェストを照合" "digests verified: 2 packages"
    expect_cargo_cwd "publish precheck（dry-run の条件・${auth}）: workspace-dir で cargo が動く" a/b
    if [ -f "${CARGO_LOG}" ] && ! grep -q '^cargo publish' "${CARGO_LOG}" && ! grep -q 'token=<set>' "${CARGO_LOG}"; then
      t_ok "publish precheck（dry-run の条件・${auth}）: cargo publish を呼ばず、トークンも渡らない"
    else
      t_ng "publish precheck（dry-run の条件・${auth}）: cargo の呼び出し" "$(cat "${CARGO_LOG}" 2> /dev/null)"
    fi
    if ! grep -qE '^curl (POST|PUT|DELETE|PATCH) ' "${STUB_STATE}/curl.log" 2> /dev/null; then
      t_ok "publish precheck（dry-run の条件・${auth}）: 書き込みの要求をしない"
    else
      t_ng "publish precheck（dry-run の条件・${auth}）: 書き込みの要求" "$(cat "${STUB_STATE}/curl.log")"
    fi
  )
done

# dry-run の precheck（CR_PRECHECK_MODE=dry-run。dry-run 専用の precheck ジョブだけが渡す。設計 §4.8）: crates.io に無い
# クレート（auth: oidc）は owner の照合を飛ばして続行する。指定が無ければ従来どおり失敗する。全件が公開済みは指定があっても失敗する
(
  pub_setup
  rm -f "${work}/to-publish"
  rm -f "${STUB_OWNERS_DIR}/apps"
  export CR_PRECHECK_MODE=dry-run
  run_sut publish.sh precheck
  expect_ok "dry-run precheck: oidc で crates.io に無いクレートは続行"
  expect_out "dry-run precheck: owner の照合を飛ばした notice" "::notice::crates-release: a target crate does not exist on crates.io; the owner check is skipped for it (dry-run"
  expect_out "dry-run precheck: 飛ばしたクレート名" "crate: apps"
  expect_no_out "dry-run precheck: error を出さない" "::error::"
  expect_file_has "dry-run precheck: 存在するクレートの owner は照合する" "${c}/owners.log" "core"
  if [ "$(cat "${work}/to-publish" 2> /dev/null)" = "$(printf 'core\napps')" ]; then t_ok "dry-run precheck: 無いクレートも公開対象に残る"; else t_ng "dry-run precheck: to-publish"; fi
)
(
  pub_setup
  rm -f "${work}/to-publish"
  rm -f "${STUB_OWNERS_DIR}/apps"
  run_sut publish.sh precheck
  expect_fail "dry-run precheck の指定なし: oidc で crates.io に無いクレートは失敗" "does not exist on crates.io; publish the first version with auth: token"
)
# dry-run の指定があっても、全件が公開済み（verify の published も同じ条件で失敗する）・ほかの失敗は従来どおり失敗する
for mode in dry-run ""; do
  (
    pub_setup
    rm -f "${work}/to-publish"
    idx_add core "${V}" "$(crate_sha core "${V}")"
    idx_add apps "${V}" "$(crate_sha apps "${V}")"
    export CR_PRECHECK_MODE="${mode}"
    run_sut publish.sh precheck
    expect_fail "dry-run precheck（指定: ${mode:-なし}）: 全件が公開済みは失敗" "all targets are already published at this version"
    expect_absent "dry-run precheck（指定: ${mode:-なし}）: 全件が公開済みなら to-publish を書かない" "${work}/to-publish"
  )
done
(
  pub_setup
  rm -f "${work}/to-publish"
  idx_add core "${V}" "$(crate_sha core "${V}")"
  export CR_PRECHECK_MODE=dry-run
  run_sut publish.sh precheck
  expect_ok "dry-run precheck: 一部が公開済み（cksum 一致）は続行"
  expect_out "dry-run precheck: 残りだけ" "ready to publish: 1 crate(s) (skipped: 1)"
)
(
  pub_setup
  rm -f "${work}/to-publish"
  export CR_PRECHECK_MODE=dry-run STUB_CRATE_SALT=changed
  run_sut publish.sh precheck
  expect_fail "dry-run precheck: ダイジェストの不一致は失敗" "package digest mismatch"
)
(
  pub_setup
  rm -f "${work}/to-publish"
  export CR_PRECHECK_MODE=dry-run
  idx_add core "${V}" "$(crate_sha core "${V}" other)"
  idx_add apps "${V}" "$(crate_sha apps "${V}")"
  run_sut publish.sh precheck
  expect_fail "dry-run precheck: 公開済みの cksum の不一致は失敗" "the published version differs from the package job digest"
)
(
  pub_setup
  rm -f "${work}/to-publish"
  export CR_PRECHECK_MODE=dry-run
  owners_set apps relowner stranger
  run_sut publish.sh precheck
  expect_fail "dry-run precheck: owner の不一致は失敗" "a target crate has an owner that is not in crates-io-owners"
)
(
  pub_setup
  rm -f "${work}/to-publish"
  export CR_PRECHECK_MODE=dry-run CR_CRATES_IO_OWNERS=""
  run_sut publish.sh precheck
  expect_fail "dry-run precheck: oidc で crates-io-owners が空は失敗" "crates-io-owners is required when auth is oidc"
)
(
  pub_setup
  rm -f "${work}/to-publish"
  export CR_PRECHECK_MODE=dry-run
  ws_cwd_setup a/b
  rm -rf "${CWD}/a"
  run_sut publish.sh precheck
  if [ "${RC}" -ne 0 ]; then t_ok "dry-run precheck: workspace-dir に cd できなければ失敗"; else t_ng "dry-run precheck: cd の失敗"; fi
)
(
  pub_setup
  rm -f "${work}/to-publish"
  export CR_PRECHECK_MODE=yes
  run_sut publish.sh precheck
  expect_fail "dry-run precheck: 不明な CR_PRECHECK_MODE は失敗" "invalid precheck mode"
)
# publish サブコマンドは CR_PRECHECK_MODE を見ない（指定があっても公開の挙動は変わらない）
(
  pub_setup
  export CR_PRECHECK_MODE=dry-run
  run_sut publish.sh publish
  expect_ok "dry-run precheck: publish は CR_PRECHECK_MODE の影響を受けない"
  if [ "$(grep -c 'cargo publish --registry crates-io -p' "${CARGO_LOG}")" -eq 2 ]; then t_ok "dry-run precheck: publish は 2 件を公開する"; else t_ng "dry-run precheck: publish の件数"; fi
)

# ---- publish.sh publish ----
(
  pub_setup
  run_sut publish.sh publish
  expect_ok "publish: 2 件を依存順に公開"
  if [ "$(grep -c 'cargo publish --registry crates-io -p' "${CARGO_LOG}")" -eq 2 ] \
    && [ "$(grep 'cargo publish' "${CARGO_LOG}" | sed -n 1p | grep -c -- '-p core')" -eq 1 ] \
    && [ "$(grep 'cargo publish' "${CARGO_LOG}" | sed -n 2p | grep -c -- '-p apps')" -eq 1 ]; then
    t_ok "publish: 1 件ずつ・順序"
  else
    t_ng "publish: 1 件ずつ・順序"
  fi
  if grep -q '^cargo publish .*|token=<set>' "${CARGO_LOG}" && [ "$(grep -c '|token=<set>' "${CARGO_LOG}")" -eq 2 ]; then
    t_ok "publish: token は cargo publish の環境にだけ渡る"
  else
    t_ng "publish: token の範囲"
  fi
  expect_no_leak "publish: token がログに出ない" "${TOKEN}"
  expect_file_lacks "publish: token が記録に出ない" "${CARGO_LOG}" "${TOKEN}"
  expect_file_has "publish: Step Summary" "${GITHUB_STEP_SUMMARY}" "| core | ${V} | $(crate_sha core "${V}") | published |"
  expect_exists "publish: 公開後に index へ版が現れる" "$(idx_file apps)"
)
(
  pub_setup
  ws_cwd_setup a/b
  run_sut publish.sh publish
  expect_ok "publish: workspace-dir がサブディレクトリでも公開する"
  expect_cargo_cwd "publish: workspace-dir（a/b）で cargo が動く" a/b
)
(
  pub_setup
  idx_add core "${V}" "$(crate_sha core "${V}")"
  run_sut publish.sh publish
  expect_ok "publish: 直前の確認で公開済みなら飛ばす"
  expect_out "publish: 飛ばした表示" "already published with a matching digest: skipped"
  expect_file_has "publish: Step Summary の skipped" "${GITHUB_STEP_SUMMARY}" "| core | ${V} | $(crate_sha core "${V}") | skipped |"
)
(
  pub_setup
  export STUB_PUBLISH_SEQ="429 ok"
  run_sut publish.sh publish
  expect_ok "publish: 429 のあと再試行"
  expect_out "publish: 待ちの表示" "rate limited (429): waiting 30s (retry 1/2)"
  expect_file_has "publish: sleep は待ち秒数" "${c}/sleep.log" "30"
)
(
  pub_setup
  export STUB_PUBLISH_SEQ="429" CR_RATE_LIMIT_RETRIES=1
  run_sut publish.sh publish
  expect_fail "publish: 429 の再試行の上限" "rate limited (429) and the retry limit is reached"
  expect_file_has "publish: 途中失敗の Summary（未着手）" "${GITHUB_STEP_SUMMARY}" "not started: core apps"
)
(
  pub_setup
  export STUB_PUBLISH_SEQ="429"
  echo $(($(date +%s) - 1700)) > "${RUNNER_TEMP}/crates-release-started"
  run_sut publish.sh publish
  expect_fail "publish: 429 の待ちに予算が足りない" "not enough time left in the job to wait for the rate limit"
)
(
  pub_setup
  echo $(($(date +%s) - 3500)) > "${RUNNER_TEMP}/crates-release-started"
  run_sut publish.sh publish
  expect_fail "publish: 予算が足りない" "not enough time left in the job to publish"
  expect_no_out "publish: 公開しない" "Uploaded"
)
(
  pub_setup
  echo $(($(date +%s) - 1790)) > "${work}/auth-started"
  run_sut publish.sh publish
  expect_fail "publish: OIDC の token の期限が近い" "the OIDC token is about to expire"
)
(
  pub_setup
  export CR_AUTH=token
  echo $(($(date +%s) - 1790)) > "${work}/auth-started"
  run_sut publish.sh publish
  expect_ok "publish: auth: token では OIDC の期限を見ない"
)
(
  pub_setup
  export STUB_CRATE_SALT=changed
  run_sut publish.sh publish
  expect_fail "publish: 作り直しのダイジェスト不一致" "the rebuilt package differs from the package job digest; not published"
  expect_out "publish: 期待値が別行" "expected: $(crate_sha core "${V}")"
  expect_out "publish: 実際の値が別行" "actual:   $(crate_sha core "${V}" changed)"
  expect_no_out "publish: 公開しない" "Uploaded"
)
(
  pub_setup
  export STUB_PUBLISH_SEQ=fail
  run_sut publish.sh publish
  expect_fail "publish: 版が現れなければ未確認" "could not confirm that the crate was published"
  expect_file_has "publish: Summary の未確認" "${GITHUB_STEP_SUMMARY}" "unverified (check crates.io and the index): core"
  if [ "$(wc -l < "${c}/sleep.log" | tr -d ' ')" -eq 14 ]; then t_ok "publish: 事後照合は 15 回（待ちは 14 回）"; else t_ng "publish: 待ちの回数"; fi
)
(
  pub_setup
  export STUB_PUBLISH_SEQ=failpub
  run_sut publish.sh publish
  expect_fail "publish: cargo が失敗でも版が現れたら再公開しない" "do not publish it again"
  expect_file_has "publish: Summary の済み" "${GITHUB_STEP_SUMMARY}" "published and verified: core"
)
(
  pub_setup
  export STUB_PUBLISH_SEQ=badsum
  run_sut publish.sh publish
  expect_fail "publish: 事後照合の cksum 不一致" "the published digest does not match"
  if [ "$(grep -c 'cargo publish --registry' "${CARGO_LOG}")" -eq 1 ]; then t_ok "publish: 不一致のあとは公開しない"; else t_ng "publish: 以降の公開"; fi
)
(
  pub_setup
  echo 1 > "${c}/curl.fail"
  export STUB_PUBLISH_SEQ=ok
  # 公開前の確認の取得失敗は致命的（soft は事後照合だけ）
  run_sut publish.sh publish
  expect_fail "publish: 公開前の index 取得失敗は失敗" "failed to query the crates.io index"
)
(
  pub_setup
  export CARGO_REGISTRY_TOKEN=""
  run_sut publish.sh publish
  expect_fail "publish: token が空" "the registry token is empty"
)
(
  pub_setup
  export CR_AUTH=bogus
  run_sut publish.sh publish
  expect_fail "publish: 不正な auth" "invalid auth input"
)
(
  pub_setup
  export CR_RATE_LIMIT_WAIT_SECONDS=10
  run_sut publish.sh publish
  expect_fail "publish: 不正な wait" "invalid rate-limit wait input"
)
(
  pub_setup
  export CR_RATE_LIMIT_RETRIES=21
  run_sut publish.sh publish
  expect_fail "publish: 不正な retries" "invalid rate-limit retries input"
)
(
  pub_setup
  export CR_PUBLISH_TIMEOUT_MINUTES=5
  run_sut publish.sh publish
  expect_fail "publish: 不正な timeout" "invalid publish timeout input"
)
(
  pub_setup
  printf 'zzzz\n' > "${work}/to-publish"
  run_sut publish.sh publish
  expect_fail "publish: to-publish が計画と合わない" "the publish list is unexpected"
)
(
  pub_setup
  printf 'apps\ncore\n' > "${work}/to-publish"
  run_sut publish.sh publish
  expect_fail "publish: to-publish が公開順でない" "the publish list is unexpected"
)
(
  pub_setup
  rm -f "${work}/to-publish"
  run_sut publish.sh publish
  expect_fail "publish: to-publish が無い" "the publish list is missing"
)
(
  pub_setup
  mkdir -p "${CARGO_TARGET_DIR}/package"
  run_sut publish.sh publish
  expect_fail "publish: package/ が既にある" "the package output directory already exists"
)
(
  pub_setup
  export CR_CRATES_JSON='[]'
  run_sut publish.sh publish
  expect_fail "publish: crates_json が不正" "crates_json from the package job is missing or malformed"
)
(
  pub_setup
  printf 'core\n' > "${work}/to-publish"
  run_sut publish.sh publish
  expect_ok "publish: to-publish が部分列なら残りを skipped にする"
  expect_file_has "publish: Summary の skipped" "${GITHUB_STEP_SUMMARY}" "| apps | ${V} | $(crate_sha apps "${V}") | skipped |"
)

# ---- publish.sh publish: index の当該版の行の件数 ----
# 公開直前の再確認で同じ版の行が 2 件以上なら、公開せずに失敗する
for dup in same first last; do
  (
    pub_setup
    case "${dup}" in
      same) idx_add core "${V}" "$(crate_sha core "${V}")"; idx_add core "${V}" "$(crate_sha core "${V}")" ;;
      first) idx_add core "${V}" "$(crate_sha core "${V}")"; idx_add core "${V}" "$(crate_sha core "${V}" other)" ;;
      last) idx_add core "${V}" "$(crate_sha core "${V}" other)"; idx_add core "${V}" "$(crate_sha core "${V}")" ;;
    esac
    run_sut publish.sh publish
    expect_fail "publish: 直前の確認で同じ版の行が 2 件（${dup}）は失敗" "the crates.io index has more than one entry for this version"
    if ! grep -q 'cargo publish --registry' "${CARGO_LOG}"; then t_ok "publish: 直前の確認で 2 件（${dup}）なら公開しない"; else t_ng "publish: 直前の確認で 2 件（${dup}）でも公開した"; fi
    expect_no_out "publish: 直前の確認で 2 件（${dup}）を飛ばさない" "already published with a matching digest: skipped"
  )
done
# 事後照合で同じ版の行が 2 件以上なら、待たずにすぐ失敗し、残りを公開しない（先頭が期待値でも成功にしない）
for dup in dupsame dupfirst duplast; do
  (
    pub_setup
    export STUB_PUBLISH_SEQ="${dup}"
    run_sut publish.sh publish
    expect_fail "publish: 事後照合で同じ版の行が 2 件（${dup}）は失敗" "the crates.io index has more than one entry for this version"
    if [ ! -s "${c}/sleep.log" ]; then t_ok "publish: 事後照合で 2 件（${dup}）は待たずに失敗"; else t_ng "publish: 事後照合で 2 件（${dup}）なのに待った"; fi
    if [ "$(grep -c 'cargo publish --registry' "${CARGO_LOG}")" -eq 1 ]; then t_ok "publish: 事後照合で 2 件（${dup}）のあとは公開しない"; else t_ng "publish: 事後照合で 2 件（${dup}）のあとの公開"; fi
    expect_no_out "publish: 事後照合で 2 件（${dup}）を照合済みにしない" "published and verified"
    expect_file_has "publish: 事後照合で 2 件（${dup}）は Summary で未確認" "${GITHUB_STEP_SUMMARY}" "unverified (check crates.io and the index): core"
  )
done
# 事後照合で当該版の行が 0 件（別の版の行だけがある 200）なら、上限まで待って未確認で失敗する
(
  pub_setup
  idx_add core 0.9.0 "$(crate_sha core 0.9.0)"
  export STUB_PUBLISH_SEQ=noindex
  run_sut publish.sh publish
  expect_fail "publish: 事後照合で当該版の行が 0 件なら未確認" "could not confirm that the crate was published"
  if [ "$(wc -l < "${c}/sleep.log" | tr -d ' ')" -eq 14 ]; then t_ok "publish: 当該版の行が 0 件なら 15 回まで再試行（待ちは 14 回）"; else t_ng "publish: 0 件の待ちの回数"; fi
)

# ---- publish.sh precheck: crates.io の owner の照合（設計 §7.7）----
# ow_case <desc> <成否 ok|ng> <固定文> [VAR=value...]: pub_setup の後に VAR を設定して precheck を走らせる
ow_case() {
  local d="$1" want="$2" msg="$3" kv
  shift 3
  (
    pub_setup
    rm -f "${work}/to-publish"
    for kv in "$@"; do export "${kv}"; done
    run_sut publish.sh precheck
    if [ "${want}" = ok ]; then
      expect_ok "owner: ${d}"
    else
      expect_fail "owner: ${d}" "${msg}"
      expect_absent "owner: ${d}（to-publish を残さない）" "${work}/to-publish"
    fi
    expect_no_leak "owner: ${d}（token を出さない）" "${TOKEN}"
    expect_no_out "owner: ${d}（応答の name を出さない）" "Leaky Name"
  )
}
ow_case "一致（user）" ok ""
(
  pub_setup
  rm -f "${work}/to-publish"
  run_sut publish.sh precheck
  expect_ok "owner: precheck 成功"
  if grep -q -i -E 'authorization|(^| )-L( |$)|--location' "${c}/curl.args"; then t_ng "owner: Authorization / -L が無い"; else t_ok "owner: Authorization / -L が無い"; fi
  expect_file_has "owner: owners API を引く" "${c}/owners.log" "core"
  expect_file_has "owner: 2 件目も引く" "${c}/owners.log" "apps"
  expect_file_has "owner: クレートの間に sleep 1" "${c}/sleep.log" "1"
)
# 照合が通ったことのログ（「owners verified: N crate(s)」。N は照合して一致した数。飛ばしたクレートは数えない。owner の値は出さない）
(
  pub_setup
  rm -f "${work}/to-publish"
  run_sut publish.sh precheck
  expect_ok "owner: 通ったことをログに出す（precheck 成功）"
  expect_out "owner: 照合した件数を出す（2 件）" "owners verified: 2 crate(s)"
  expect_no_out "owner: 通ったログに owner の値を出さない" "relowner"
)
(
  pub_setup
  rm -f "${work}/to-publish"
  export CR_PRECHECK_MODE=dry-run
  rm -f "${STUB_OWNERS_DIR}/apps"
  run_sut publish.sh precheck
  expect_ok "owner: dry-run で 1 件を飛ばしても続行"
  expect_out "owner: 飛ばしたクレートは数えない（1 件）" "owners verified: 1 crate(s)"
)
(
  pub_setup
  rm -f "${work}/to-publish"
  export CR_AUTH=token
  rm -f "${STUB_OWNERS_DIR}/apps"
  run_sut publish.sh precheck
  expect_ok "owner: token で 1 件が crates.io に無くても続行"
  expect_out "owner: token で飛ばしたクレートは数えない（1 件）" "owners verified: 1 crate(s)"
)
(
  pub_setup
  rm -f "${work}/to-publish"
  export CR_AUTH=token CR_CRATES_IO_OWNERS=""
  run_sut publish.sh precheck
  expect_ok "owner: token で owners が空なら続行"
  expect_no_out "owner: token で owners が空なら通ったログを出さない" "owners verified"
)
(
  pub_setup
  rm -f "${work}/to-publish"
  owners_set core intruder
  run_sut publish.sh precheck
  expect_fail "owner: 不一致のとき失敗" "has an owner that is not in crates-io-owners"
  expect_no_out "owner: 失敗したら通ったログを出さない" "owners verified"
)
(
  pub_setup
  rm -f "${work}/to-publish"
  owners_set core RelOwner team:github:Org:Core
  export CR_CRATES_IO_OWNERS=$'relowner\ngithub:org:core'
  run_sut publish.sh precheck
  expect_ok "owner: team を含み大文字小文字を吸収する"
)
(
  pub_setup
  rm -f "${work}/to-publish"
  export CR_CRATES_IO_OWNERS="relowner otherone"
  run_sut publish.sh precheck
  expect_ok "owner: 期待の一部だけが owner でも成功（部分集合）"
)
(
  pub_setup
  rm -f "${work}/to-publish"
  owners_set core intruder
  run_sut publish.sh precheck
  expect_fail "owner: 期待外の owner だけ" "has an owner that is not in crates-io-owners"
  expect_out "owner: 件数だけを出す" "unexpected owners: 1"
  expect_no_out "owner: 期待外の login を出さない" "intruder"
  expect_absent "owner: to-publish を残さない" "${work}/to-publish"
)
(
  pub_setup
  rm -f "${work}/to-publish"
  owners_set apps relowner intruder
  run_sut publish.sh precheck
  expect_fail "owner: 共同 owner の追加を検出" "has an owner that is not in crates-io-owners"
  expect_no_out "owner: 共同 owner の login を出さない" "intruder"
)
(
  pub_setup
  rm -f "${work}/to-publish"
  owners_set core team:github:relowner:core
  run_sut publish.sh precheck
  expect_fail "owner: kind の食い違い" "has an owner that is not in crates-io-owners"
)
for body in '{"users":[]}' '{"x":1}' '[]' '{"users":[{"kind":"user","login":"bad;login"}]}' '{"users":[{"kind":"bot","login":"relowner"}]}' '{"users":["relowner"]}'; do
  (
    pub_setup
    rm -f "${work}/to-publish"
    printf '%s' "${body}" > "${STUB_OWNERS_DIR}/core"
    run_sut publish.sh precheck
    expect_fail "owner: 形式不正 ${body}" "the crates.io owners response is malformed"
  )
done
(
  pub_setup
  rm -f "${work}/to-publish"
  export STUB_OWNERS_MODE=html
  run_sut publish.sh precheck
  expect_fail "owner: HTML の応答" "the crates.io owners response is malformed"
)
(
  pub_setup
  rm -f "${work}/to-publish"
  export STUB_OWNERS_MODE=empty
  run_sut publish.sh precheck
  expect_fail "owner: 本文が空" "unexpected response from the crates.io owners API"
)
for m in 302 403; do
  (
    pub_setup
    rm -f "${work}/to-publish"
    export STUB_OWNERS_MODE="${m}"
    run_sut publish.sh precheck
    expect_fail "owner: HTTP ${m} は失敗" "unexpected response from the crates.io owners API"
    if [ "$(cat "${c}/owners.count")" = 1 ]; then t_ok "owner: HTTP ${m} は再試行しない"; else t_ng "owner: HTTP ${m} は再試行しない"; fi
  )
done
for m in fail 500 429; do
  (
    pub_setup
    rm -f "${work}/to-publish"
    export STUB_OWNERS_MODE="${m}"
    run_sut publish.sh precheck
    expect_fail "owner: ${m} が続くと失敗" "failed to query the crates.io owners"
    if [ "$(cat "${c}/owners.count")" = 3 ]; then t_ok "owner: ${m} は 3 回で打ち切る"; else t_ng "owner: ${m} の試行回数"; fi
    expect_file_has "owner: ${m} の再試行の間に sleep 2" "${c}/sleep.log" "2"
    expect_absent "owner: ${m} で to-publish を残さない" "${work}/to-publish"
  )
  (
    pub_setup
    rm -f "${work}/to-publish"
    export STUB_OWNERS_MODE="${m}x1"
    run_sut publish.sh precheck
    expect_ok "owner: ${m} の後に成功すれば続行"
  )
done
(
  pub_setup
  rm -f "${work}/to-publish"
  rm -f "${STUB_OWNERS_DIR}/apps"
  run_sut publish.sh precheck
  expect_fail "owner: oidc の 404 は失敗" "does not exist on crates.io; publish the first version with auth: token"
  expect_out "owner: 404 のクレート名" "crate: apps"
  expect_absent "owner: 404 で to-publish を残さない" "${work}/to-publish"
)
(
  pub_setup
  rm -f "${work}/to-publish"
  rm -f "${STUB_OWNERS_DIR}/apps"
  export CR_AUTH=token
  run_sut publish.sh precheck
  expect_ok "owner: token の 404 は続行"
  expect_out "owner: token の 404 の notice" "does not exist on crates.io yet"
)
(
  pub_setup
  rm -f "${work}/to-publish"
  export CR_AUTH=token CR_CRATES_IO_OWNERS=""
  run_sut publish.sh precheck
  expect_ok "owner: token で空なら照合を飛ばす"
  expect_out "owner: 飛ばす notice" "the owner check is skipped"
  expect_file_lacks "owner: curl を呼ばない" "${c}/curl.log" "crates.io/api"
)
(
  pub_setup
  rm -f "${work}/to-publish"
  export CR_CRATES_IO_OWNERS=""
  run_sut publish.sh precheck
  expect_fail "owner: oidc で空は失敗" "crates-io-owners is required when auth is oidc"
)
(
  pub_setup
  rm -f "${work}/to-publish"
  export CR_AUTH=bogus
  run_sut publish.sh precheck
  expect_fail "owner: auth の不正値は失敗" "auth must be oidc or token"
)
(
  pub_setup
  rm -f "${work}/to-publish"
  idx_add core "${V}" "$(crate_sha core "${V}")"
  owners_set core intruder
  run_sut publish.sh precheck
  expect_fail "owner: 公開済みで飛ばすクレートも照合する" "has an owner that is not in crates-io-owners"
)
