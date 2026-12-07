# shellcheck shell=bash disable=SC2034,SC2163,SC2030,SC2031,SC2154,SC2155,SC2016,SC2153
# guard-inputs.sh・config-guard.sh・id-token-guard.sh・rustup-setup.sh・lib.sh のケース（test.sh から source する）

base_inputs() {
  export CR_CRATES="alpha beta" CR_WORKSPACE=false CR_VERSION=1.2.3 CR_MODE=dry-run-only CR_EXPECTED_SHA="" CR_AUTH=oidc
  export CR_ENVIRONMENT=release CR_EVENT_SHA="${SHA40}" CR_EVENT_NAME=pull_request CR_WORKSPACE_DIR=.
  export CR_EVENT_REF=refs/heads/main CR_DEFAULT_BRANCH=main
  export CR_BUILD_SETUP_SCRIPT="" CR_BUILD_CHECK_SCRIPT="" CR_CARGO_CONFIG_SHA256="" CR_RUST_TOOLCHAIN_SHA256=""
  export CR_BUILD_RUNNERS='["ubuntu-latest"]' CR_BUILD_TIMEOUT_MINUTES=30 CR_VERIFY_TIMEOUT_MINUTES=30
  export CR_PUBLISH_TIMEOUT_MINUTES=60 CR_RATE_LIMIT_RETRIES=5 CR_RATE_LIMIT_WAIT_SECONDS=60
}

# gi_ok <desc> [VAR=value...]
gi_ok() {
  local d="$1" kv
  shift
  (
    new_case
    base_inputs
    for kv in "$@"; do export "${kv}"; done
    run_sut guard-inputs.sh
    expect_ok "guard-inputs: ${d}"
  )
}
# gi_bad <desc> <msg> VAR=value...  失敗と固定文、最初の値がログに出ないこと
gi_bad() {
  local d="$1" m="$2" kv first
  shift 2
  first="${1#*=}"
  (
    new_case
    base_inputs
    for kv in "$@"; do export "${kv}"; done
    run_sut guard-inputs.sh
    expect_fail "guard-inputs: ${d}" "${m}"
    if [ "${#first}" -ge 5 ] && [ "${first}" != publish ]; then expect_no_leak "guard-inputs: ${d} (no leak)" "${first}"; fi
  )
}

gi_ok "crates 1 件" CR_CRATES=alpha
gi_ok "workspace: true" CR_WORKSPACE=true CR_CRATES=""
gi_ok "dry-run-only の pull_request"
gi_ok "publish の workflow_dispatch と一致する expected_sha" CR_MODE=publish CR_EVENT_NAME=workflow_dispatch CR_EXPECTED_SHA="${SHA40}" CR_CRATES_IO_OWNERS=relowner
gi_ok "改行区切りの crates" CR_CRATES=$'alpha\nbeta'
gi_ok "sha256 の pin と absent" CR_CARGO_CONFIG_SHA256=absent CR_RUST_TOOLCHAIN_SHA256="$(printf 'b%.0s' $(seq 64))"
gi_ok "build-runners 4 件" CR_BUILD_RUNNERS='["a","b","c","d"]'
gi_ok "サブディレクトリの workspace-dir と script" CR_WORKSPACE_DIR=crates/x CR_BUILD_SETUP_SCRIPT=ci/setup.sh

gi_bad "crates と workspace: true の併用" "mutually exclusive" CR_WORKSPACE=true
gi_bad "どちらも無い" "specify crates or workspace" CR_CRATES=""
gi_bad "51 件" "too many crates" "CR_CRATES=$(seq -f 'c%g' 1 51 | tr '\n' ' ')"
gi_bad "不正な名前" "invalid crate name" CR_CRATES='bad;name'
gi_bad "数字始まりの名前" "invalid crate name" CR_CRATES='1abc'
gi_bad "正規化後の重複" "duplicate crate name" CR_CRATES="Foo_bar foo-bar"
gi_bad "完全な重複" "duplicate crate name" CR_CRATES="alpha alpha"
gi_bad "workspace が true/false 以外" "workspace must be true or false" CR_WORKSPACE=yes
gi_bad "複数行の version" "invalid version" CR_VERSION=$'1.2.3\n::error::x'
gi_bad "不正な semver" "invalid version" CR_VERSION=v1.2
gi_bad "不正な mode" "mode must be" CR_MODE=publish-now
gi_bad "不正な auth" "auth must be" CR_AUTH=password
gi_bad "不正な environment" "invalid environment name" CR_ENVIRONMENT='bad env'
gi_bad "publish で expected_sha が空" "expected_sha is required" CR_MODE=publish CR_EVENT_NAME=workflow_dispatch
gi_bad "expected_sha の不一致" "does not match the commit" CR_EXPECTED_SHA=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
gi_bad "expected_sha が大文字" "40 lowercase hex" CR_EXPECTED_SHA=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
gi_bad "expected_sha が 39 桁" "40 lowercase hex" CR_EXPECTED_SHA=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
gi_bad "publish が workflow_dispatch 以外" "only for workflow_dispatch" CR_MODE=publish CR_EXPECTED_SHA="${SHA40}" CR_EVENT_NAME=push
gi_bad "github.sha が不正な形式" "unexpected github.sha format" CR_EVENT_SHA=abc123
gi_bad "workspace-dir の .." "invalid workspace-dir" CR_WORKSPACE_DIR=../outside
gi_bad "workspace-dir が絶対パス" "invalid workspace-dir" CR_WORKSPACE_DIR=/etc
gi_bad "workspace-dir が - 始まり" "invalid workspace-dir" CR_WORKSPACE_DIR=-rf
gi_bad "build-setup-script が ." "invalid build script path" CR_BUILD_SETUP_SCRIPT=.
gi_bad "build-check-script の .." "invalid build script path" CR_BUILD_CHECK_SCRIPT=a/../b
gi_bad "不正な cargo-config-sha256" "invalid sha256 pin" CR_CARGO_CONFIG_SHA256=ABC
gi_bad "不正な rust-toolchain-sha256" "invalid sha256 pin" CR_RUST_TOOLCHAIN_SHA256=zzzz
gi_bad "build-runners が 0 件" "invalid build-runners" CR_BUILD_RUNNERS='[]'
gi_bad "build-runners が 5 件" "invalid build-runners" CR_BUILD_RUNNERS='["a","b","c","d","e"]'
gi_bad "build-runners が配列でない" "invalid build-runners" CR_BUILD_RUNNERS='"ubuntu-latest"'
gi_bad "build-runners の要素に改行" "invalid build-runners" CR_BUILD_RUNNERS='["ubuntu\nlatest"]'
gi_bad "build-runners が JSON でない" "invalid build-runners" CR_BUILD_RUNNERS='ubuntu-latest'
gi_bad "build-timeout が下限未満" "build-timeout-minutes out of range" CR_BUILD_TIMEOUT_MINUTES=9
gi_bad "build-timeout が上限超過" "build-timeout-minutes out of range" CR_BUILD_TIMEOUT_MINUTES=361
gi_bad "verify-timeout が下限未満" "verify-timeout-minutes out of range" CR_VERIFY_TIMEOUT_MINUTES=9
gi_bad "publish-timeout が下限未満" "publish-timeout-minutes out of range" CR_PUBLISH_TIMEOUT_MINUTES=54
gi_bad "publish-timeout が上限超過" "publish-timeout-minutes out of range" CR_PUBLISH_TIMEOUT_MINUTES=361
gi_bad "rate-limit-retries が上限超過" "rate-limit-retries out of range" CR_RATE_LIMIT_RETRIES=21
gi_bad "rate-limit-wait が下限未満" "rate-limit-wait-seconds out of range" CR_RATE_LIMIT_WAIT_SECONDS=29
gi_bad "rate-limit-wait が上限超過" "rate-limit-wait-seconds out of range" CR_RATE_LIMIT_WAIT_SECONDS=901
gi_bad "数値でない timeout" "must be an integer" CR_BUILD_TIMEOUT_MINUTES=abc

# 複数ディレクトリの sha256 pin
H1="$(printf 'a%.0s' $(seq 64))"
H2="$(printf 'b%.0s' $(seq 64))"
gi_ok "複数 pin（改行区切り）" "CR_CARGO_CONFIG_SHA256=.=${H1}"$'\n'"servo-host=${H2}"
gi_ok "複数 pin（YAML の | 相当の行頭の空白と末尾改行）" "CR_CARGO_CONFIG_SHA256=  .=${H1}"$'\n'"  servo-host=${H2}"$'\n'
gi_ok "複数 pin（空白区切りの 1 行）" "CR_CARGO_CONFIG_SHA256=.=${H1} servo-host=${H2}"
gi_ok "複数 pin（1 エントリ）" "CR_CARGO_CONFIG_SHA256=.=${H1}"
gi_ok "toolchain の複数 pin" "CR_RUST_TOOLCHAIN_SHA256=a=${H1}"$'\n'".=${H2}"
gi_ok "複数 pin（16 件）" "CR_CARGO_CONFIG_SHA256=$(seq -f "d%g=${H1}" 1 16 | tr '\n' ' ')"
gi_bad "pin の dir に .." "invalid sha256 pin entry" "CR_CARGO_CONFIG_SHA256=../x=${H1}"
gi_bad "pin の dir が末尾 /" "invalid sha256 pin entry" "CR_CARGO_CONFIG_SHA256=a/=${H1}"
gi_bad "pin の dir が空" "invalid sha256 pin entry" "CR_CARGO_CONFIG_SHA256==${H1}"
gi_bad "pin の hash が大文字" "invalid sha256 pin entry" "CR_CARGO_CONFIG_SHA256=a=$(printf 'A%.0s' $(seq 64))"
gi_bad "pin のエントリに absent" "invalid sha256 pin entry" "CR_CARGO_CONFIG_SHA256=a=absent"
gi_bad "pin の hash が 63 桁" "invalid sha256 pin entry" "CR_CARGO_CONFIG_SHA256=a=${H1%a}"
gi_bad "複数 pin に = の無いトークン" "invalid sha256 pin entry" "CR_CARGO_CONFIG_SHA256=.=${H1} ${H2}"
gi_bad "pin の dir の重複" "duplicate directory in sha256 pin" "CR_CARGO_CONFIG_SHA256=a=${H1} a=${H2}"
gi_bad "pin が 17 件" "too many sha256 pin entries (max 16)" "CR_CARGO_CONFIG_SHA256=$(seq -f "d%g=${H1}" 1 17 | tr '\n' ' ')"
gi_bad "toolchain の不正な複数 pin" "invalid sha256 pin entry" "CR_RUST_TOOLCHAIN_SHA256=../x=${H1}"

sha256_stdin() {
  if command -v sha256sum > /dev/null 2>&1; then sha256sum | cut -d' ' -f1; else shasum -a 256 | cut -d' ' -f1; fi
}

# ---- config-guard.sh ----
cg_run() { # <desc> <ok|msg> [VAR=value...]（cwd = $c/co。事前に作った木に対して実行）
  run_sut config-guard.sh
}
cg_case() { # <desc> <期待: ok または失敗文> <setup 関数> [VAR=value...]
  local d="$1" want="$2" setup="$3" kv
  shift 3
  (
    new_case
    export CR_CARGO_CONFIG_SHA256="" CR_RUST_TOOLCHAIN_SHA256=""
    printf '[workspace]\n' > "${CWD}/Cargo.toml"
    : > "${CWD}/Cargo.lock"
    "${setup}"
    for kv in "$@"; do export "${kv}"; done
    cg_run
    if [ "${want}" = ok ]; then expect_ok "config-guard: ${d}"; else expect_fail "config-guard: ${d}" "${want}"; fi
  )
}
s_none() { :; }
s_sub() { mkdir -p "${CWD}/a/b" && printf '[workspace]\n' > "${CWD}/a/b/Cargo.toml" && : > "${CWD}/a/b/Cargo.lock" && rm -f "${CWD}/Cargo.toml"; }
s_nocargo() { rm -f "${CWD}/Cargo.toml"; }
s_cargo_link() { rm -f "${CWD}/Cargo.toml"; printf 'x' > "${CWD}/real.toml"; ln -s real.toml "${CWD}/Cargo.toml"; }
s_nolock() { rm -f "${CWD}/Cargo.lock"; }
s_lock_link() { rm -f "${CWD}/Cargo.lock"; printf 'x' > "${CWD}/real.lock"; ln -s real.lock "${CWD}/Cargo.lock"; }
s_lock_dir() { rm -f "${CWD}/Cargo.lock"; mkdir "${CWD}/Cargo.lock"; }
s_sub_rootlock() { s_sub; : > "${CWD}/Cargo.lock"; rm -f "${CWD}/a/b/Cargo.lock"; }
s_ws_file() { printf 'x' > "${CWD}/afile"; }
s_ws_link() { mkdir "${CWD}/real" && printf '[workspace]\n' > "${CWD}/real/Cargo.toml" && : > "${CWD}/real/Cargo.lock" && ln -s real "${CWD}/linked"; }
s_dotcargo_link() { mkdir "${CWD}/elsewhere" && ln -s elsewhere "${CWD}/.cargo"; }
s_legacy_config() { mkdir "${CWD}/.cargo" && : > "${CWD}/.cargo/config"; }
s_legacy_toolchain() { : > "${CWD}/rust-toolchain"; }
s_config_link() { mkdir "${CWD}/.cargo" && printf x > "${CWD}/real" && ln -s ../real "${CWD}/.cargo/config.toml"; }
s_tc() { printf '[toolchain]\nchannel = "1.91.0"\n' > "${CWD}/rust-toolchain.toml"; }
s_cfg() { mkdir "${CWD}/.cargo" && printf '[build]\n' > "${CWD}/.cargo/config.toml"; }
s_tc_two() { s_sub; printf 'a\n' > "${CWD}/a/rust-toolchain.toml"; printf 'b\n' > "${CWD}/rust-toolchain.toml"; }
s_member_tc() { mkdir "${CWD}/core" && : > "${CWD}/core/rust-toolchain.toml"; }
s_member_cargo() { mkdir -p "${CWD}/core/.cargo"; }

cg_case "最小の構成" ok s_none
cg_case "サブディレクトリの workspace-dir" ok s_sub CR_WORKSPACE_DIR=a/b
cg_case "Cargo.toml が無い" "workspace-dir/Cargo.toml must be a regular file" s_nocargo
cg_case "Cargo.toml が symlink" "workspace-dir/Cargo.toml must be a regular file" s_cargo_link
cg_case "Cargo.lock が無い" "Cargo.lock is not found in workspace-dir" s_nolock
cg_case "Cargo.lock が symlink" "workspace-dir/Cargo.lock must be a regular file" s_lock_link
cg_case "Cargo.lock がディレクトリ" "workspace-dir/Cargo.lock must be a regular file" s_lock_dir
cg_case "workspace-dir に Cargo.lock が無く祖先にだけある" "Cargo.lock is not found in workspace-dir" s_sub_rootlock CR_WORKSPACE_DIR=a/b
cg_case "workspace-dir がファイル" "workspace-dir is not a directory" s_ws_file CR_WORKSPACE_DIR=afile
cg_case "workspace-dir の symlink 区間" "workspace-dir must not contain symlinks" s_ws_link CR_WORKSPACE_DIR=linked
cg_case "不正な workspace-dir" "invalid workspace-dir" s_none CR_WORKSPACE_DIR=../x
cg_case ".cargo が symlink" ".cargo must not be a symlink" s_dotcargo_link
cg_case "旧 .cargo/config" "legacy .cargo/config is not allowed" s_legacy_config
cg_case "旧 rust-toolchain" "legacy rust-toolchain is not allowed" s_legacy_toolchain
cg_case ".cargo/config.toml が symlink" ".cargo/config.toml must be a regular file" s_config_link
cg_case "toolchain の pin が absent で設定なし" ok s_none CR_RUST_TOOLCHAIN_SHA256=absent
cg_case "toolchain の pin が absent で設定あり" "rust-toolchain.toml must be absent" s_tc CR_RUST_TOOLCHAIN_SHA256=absent
cg_case "cargo の pin が absent で設定あり" ".cargo/config.toml must be absent" s_cfg CR_CARGO_CONFIG_SHA256=absent
cg_case "pin ありで 0 件" "rust-toolchain.toml must exist in exactly one directory" s_none \
  "CR_RUST_TOOLCHAIN_SHA256=$(printf 'c%.0s' $(seq 64))"
cg_case "pin ありで 2 か所" "rust-toolchain.toml must exist in exactly one directory" s_tc_two CR_WORKSPACE_DIR=a/b \
  "CR_RUST_TOOLCHAIN_SHA256=$(printf 'c%.0s' $(seq 64))"
# workspace-dir より下はメンバーの一覧が要るため resolve.sh が検査する（cases-plan.inc）。ここでは拒否しない
cg_case "workspace-dir より下の rust-toolchain.toml は resolve.sh の担当" ok s_member_tc
cg_case "workspace-dir より下の .cargo は resolve.sh の担当" ok s_member_cargo

(
  new_case
  printf '[workspace]\n' > "${CWD}/Cargo.toml"
  : > "${CWD}/Cargo.lock"
  s_tc
  actual="$(sha256_file "${CWD}/rust-toolchain.toml")"
  export CR_RUST_TOOLCHAIN_SHA256="${actual}" CR_CARGO_CONFIG_SHA256=""
  run_sut config-guard.sh
  expect_ok "config-guard: 一致する sha256 の pin"
  export CR_RUST_TOOLCHAIN_SHA256="$(printf 'd%.0s' $(seq 64))"
  run_sut config-guard.sh
  expect_fail "config-guard: pin の不一致" "rust-toolchain.toml sha256 does not match the pin"
  expect_out "config-guard: 期待値が別行" "expected: ${CR_RUST_TOOLCHAIN_SHA256}"
  expect_out "config-guard: 実際の値が別行" "actual:   ${actual}"
)
(
  new_case
  printf '[workspace]\n' > "${CWD}/Cargo.toml"
  : > "${CWD}/Cargo.lock"
  s_cfg
  export CR_CARGO_CONFIG_SHA256="$(sha256_file "${CWD}/.cargo/config.toml")" CR_RUST_TOOLCHAIN_SHA256=""
  run_sut config-guard.sh
  expect_ok "config-guard: cargo config の pin 一致"
)

# 複数ディレクトリの pin（ルートと a/b の 2 か所に設定ファイルがある木。workspace-dir は a/b）
s_two_cfg() { s_sub; mkdir -p "${CWD}/.cargo" "${CWD}/a/b/.cargo"; printf 'root\n' > "${CWD}/.cargo/config.toml"; printf 'ws\n' > "${CWD}/a/b/.cargo/config.toml"; }
s_sub_cfg() { s_sub; mkdir -p "${CWD}/a/b/.cargo"; printf 'ws\n' > "${CWD}/a/b/.cargo/config.toml"; }
s_leak_cfg() { mkdir -p "${CWD}/zzleakdir/.cargo" "${CWD}/.cargo"; printf '[workspace]\n' > "${CWD}/zzleakdir/Cargo.toml"; printf 'r\n' > "${CWD}/.cargo/config.toml"; printf 'z\n' > "${CWD}/zzleakdir/.cargo/config.toml"; : > "${CWD}/zzleakdir/Cargo.lock"; }
cg_multi() { # <desc> <期待> <setup> <root pin hash または '-'> <a/b pin hash または '-'> [VAR=value...]
  local d="$1" want="$2" setup="$3" r="$4" w="$5" kv pin=""
  shift 5
  (
    new_case
    printf '[workspace]\n' > "${CWD}/Cargo.toml"
    "${setup}"
    export CR_WORKSPACE_DIR=a/b CR_RUST_TOOLCHAIN_SHA256=""
    [ "${r}" = - ] || pin=".=${r}"$'\n'
    [ "${w}" = - ] || pin="${pin}a/b=${w}"$'\n'
    export CR_CARGO_CONFIG_SHA256="${pin}"
    for kv in "$@"; do export "${kv}"; done
    run_sut config-guard.sh
    if [ "${want}" = ok ]; then expect_ok "config-guard: ${d}"; else expect_fail "config-guard: ${d}" "${want}"; fi
  )
}
R="$(printf 'root\n' | sha256_stdin)"
W="$(printf 'ws\n' | sha256_stdin)"
cg_multi "複数 pin: 両方一致" ok s_two_cfg "${R}" "${W}"
cg_multi "複数 pin: ルート側が不一致" ".cargo/config.toml sha256 does not match pin entry 1" s_two_cfg "${H1}" "${W}"
cg_multi "複数 pin: a/b 側が不一致" ".cargo/config.toml sha256 does not match pin entry 2" s_two_cfg "${R}" "${H1}"
cg_multi "複数 pin: pin に無い場所に設定がある" ".cargo/config.toml exists in a directory that is not pinned" s_two_cfg - "${W}"
cg_multi "複数 pin: pin した場所にファイルが無い" ".cargo/config.toml is missing in the directory of pin entry 1" s_sub_cfg "${R}" "${W}"
cg_multi "複数 pin: 祖先でない dir" ".cargo/config.toml pin entry 3 is not workspace-dir or its ancestor" s_two_cfg "${R}" "${W}" \
  "CR_CARGO_CONFIG_SHA256=.=${R} a/b=${W} c=${H1}"
cg_multi "複数 pin: workspace-dir より下の dir" ".cargo/config.toml pin entry 3 is not workspace-dir or its ancestor" s_two_cfg "${R}" "${W}" \
  "CR_CARGO_CONFIG_SHA256=.=${R} a/b=${W} a/b/c=${H1}"
cg_multi "複数 pin: 不正なエントリは単体でも止まる" "invalid sha256 pin entry" s_two_cfg "${R}" "${W}" "CR_CARGO_CONFIG_SHA256=.=${R} ../x=${W}"
cg_multi "複数 pin: 行頭の空白と末尾改行つきの値" ok s_two_cfg "${R}" "${W}" "CR_CARGO_CONFIG_SHA256=  .=${R}"$'\n'"  a/b=${W}"$'\n'
(
  new_case
  printf '[workspace]\n' > "${CWD}/Cargo.toml"
  s_two_cfg
  export CR_WORKSPACE_DIR=a/b CR_CARGO_CONFIG_SHA256=".=${H1}"$'\n'"a/b=${W}" CR_RUST_TOOLCHAIN_SHA256=""
  run_sut config-guard.sh
  expect_fail "config-guard: 複数 pin の不一致" "sha256 does not match pin entry 1"
  expect_out "config-guard: 複数 pin の期待値が別行" "expected: ${H1}"
  expect_out "config-guard: 複数 pin の実際の値が別行" "actual:   ${R}"
)
(
  new_case
  s_leak_cfg
  export CR_WORKSPACE_DIR=zzleakdir CR_CARGO_CONFIG_SHA256="zzleakdir=${H1}"$'\n'".=${H2}" CR_RUST_TOOLCHAIN_SHA256=""
  run_sut config-guard.sh
  expect_fail "config-guard: 複数 pin の不一致（パス名）" "does not match pin entry"
  expect_no_leak "config-guard: 複数 pin の不一致でパス名が出ない" "zzleakdir"
  export CR_CARGO_CONFIG_SHA256="zzleakdir=${H1}"
  run_sut config-guard.sh
  expect_fail "config-guard: 複数 pin の未 pin（パス名）" "exists in a directory that is not pinned"
  expect_no_leak "config-guard: 複数 pin の未 pin でパス名が出ない" "zzleakdir"
)
(
  new_case
  printf '[workspace]\n' > "${CWD}/Cargo.toml"
  : > "${CWD}/Cargo.lock"
  s_cfg
  export CR_WORKSPACE_DIR=. CR_CARGO_CONFIG_SHA256=".=$(printf '[build]\n' | sha256_stdin)" CR_RUST_TOOLCHAIN_SHA256=""
  run_sut config-guard.sh
  expect_ok "config-guard: workspace-dir が . の 1 エントリ"
)
(
  new_case
  printf '[workspace]\n' > "${CWD}/Cargo.toml"
  s_tc_two
  export CR_WORKSPACE_DIR=a/b CR_CARGO_CONFIG_SHA256=""
  A="$(sha256_file "${CWD}/a/rust-toolchain.toml")"
  B="$(sha256_file "${CWD}/rust-toolchain.toml")"
  export CR_RUST_TOOLCHAIN_SHA256="a=${A}"$'\n'".=${B}"
  run_sut config-guard.sh
  expect_ok "config-guard: toolchain の複数 pin 一致"
  export CR_RUST_TOOLCHAIN_SHA256="a=${A}"$'\n'".=${H1}"
  run_sut config-guard.sh
  expect_fail "config-guard: toolchain の複数 pin の不一致" "rust-toolchain.toml sha256 does not match pin entry 2"
)

# ---- id-token-guard.sh ----
it_case() { # <desc> <期待: ok または失敗文> [VAR=value...]
  local d="$1" want="$2" kv
  shift 2
  (
    new_case
    unset ACTIONS_ID_TOKEN_REQUEST_URL ACTIONS_ID_TOKEN_REQUEST_TOKEN
    for kv in "$@"; do export "${kv}"; done
    run_sut id-token-guard.sh
    if [ "${want}" = ok ]; then expect_ok "id-token-guard: ${d}"; else expect_fail "id-token-guard: ${d}" "${want}"; fi
    expect_no_leak "id-token-guard: ${d} (no leak)" "secret-request-token-value"
    expect_no_leak "id-token-guard: ${d} (no leak url)" "https://token.example.invalid"
  )
}
IT_URL="ACTIONS_ID_TOKEN_REQUEST_URL=https://token.example.invalid/x?api-version=1"
IT_TOKEN="ACTIONS_ID_TOKEN_REQUEST_TOKEN=secret-request-token-value"
it_case "oidc で URL とトークンがある" ok CR_AUTH=oidc "${IT_URL}" "${IT_TOKEN}"
it_case "oidc で両方とも無い" "cannot request an ID token" CR_AUTH=oidc
it_case "oidc で URL だけ" "cannot request an ID token" CR_AUTH=oidc "${IT_URL}"
it_case "oidc でトークンだけ" "cannot request an ID token" CR_AUTH=oidc "${IT_TOKEN}"
it_case "oidc で空の値" "cannot request an ID token" CR_AUTH=oidc ACTIONS_ID_TOKEN_REQUEST_URL= ACTIONS_ID_TOKEN_REQUEST_TOKEN=
it_case "token では無くてよい" ok CR_AUTH=token
it_case "token で余計に渡されていても同じ" ok CR_AUTH=token "${IT_URL}" "${IT_TOKEN}"
it_case "不正な auth" "invalid auth input" CR_AUTH=password
it_case "auth が無い" "invalid auth input"

# ---- rustup-setup.sh ----
(
  new_case
  mkdir "${c}/rbin"
  printf '#!/usr/bin/env bash\necho "rustup $*" >> "%s/rustup.log"\n' "${c}" > "${c}/rbin/rustup"
  printf '#!/usr/bin/env bash\necho "cargo 1.0.0"\n' > "${c}/rbin/cargo"
  chmod +x "${c}/rbin/rustup" "${c}/rbin/cargo"
  PATH="${c}/rbin:${PATH}"
  run_sut rustup-setup.sh
  expect_ok "rustup-setup: rustup show を呼ぶ"
  expect_file_has "rustup-setup: show の記録" "${c}/rustup.log" "rustup show"
)
(
  new_case
  mkdir "${c}/rbin"
  printf '#!/usr/bin/env bash\necho "rustup $*" >> "%s/rustup.log"\n[ "$1 $2" = "show active-toolchain" ] && echo "stable-x86_64-unknown-linux-gnu (overridden by rust-toolchain.toml)"\nexit 0\n' "${c}" > "${c}/rbin/rustup"
  printf '#!/usr/bin/env bash\necho "cargo 1.0.0"\n' > "${c}/rbin/cargo"
  chmod +x "${c}/rbin/rustup" "${c}/rbin/cargo"
  PATH="${c}/rbin:${PATH}"
  run_sut rustup-setup.sh
  expect_ok "rustup-setup: stable なら最新へ揃える"
  expect_file_has "rustup-setup: stable の更新" "${c}/rustup.log" "rustup toolchain install stable --profile minimal"
)
(
  new_case
  mkdir "${c}/minbin"
  ln -s "$(command -v dirname)" "${c}/minbin/dirname"
  SUT_PATH="${c}/minbin"
  run_sut rustup-setup.sh
  expect_fail "rustup-setup: rustup が無ければ失敗" "rustup not found on this runner"
)

# ---- lib.sh ----
lib_call() { # <fn> <arg> -> RC, OUT
  "${SUT_BASH}" -c '. "$1"; "$2" "$3"' _ "${SCRIPTS}/lib.sh" "$1" "$2" > "${c}/lib.out" 2>&1
  RC=$?
  OUT="${c}/lib.out"
}
(
  new_case
  for pair in "a:1/a" "ab:2/ab" "abc:3/a/abc" "Core:co/re/core" "serde:se/rd/serde" "my-crate_x:my/-c/my-crate_x"; do
    lib_call index_path "${pair%%:*}"
    if [ "${RC}" -eq 0 ] && [ "$(cat "${OUT}")" = "${pair#*:}" ]; then t_ok "lib: index_path ${pair%%:*}"; else t_ng "lib: index_path ${pair%%:*}" "got $(cat "${OUT}")"; fi
  done
  lib_call index_path "1abc"
  expect_fail "lib: index_path が不正な名前を拒否" "invalid crate name for the index"
  for p in a a/b a-b/c.d_e . x/y/z; do
    lib_call check_rel_path "${p}"
    expect_ok "lib: check_rel_path 許可 '${p}'"
  done
  for p in "" /a -a a/../b a//b .. a/. "a b" a/ '$x' 'a;b'; do
    lib_call check_rel_path "${p}"
    if [ "${RC}" -ne 0 ]; then t_ok "lib: check_rel_path 拒否 '${p}'"; else t_ng "lib: check_rel_path 拒否 '${p}'"; fi
  done
)

# crates-io-owners
gi_ok "owners: 改行区切りと team" CR_CRATES_IO_OWNERS=$'alice\ngithub:Org:Team_1'
gi_ok "owners: dry-run-only で空" CR_CRATES_IO_OWNERS=""
gi_ok "owners: token の publish で空" CR_MODE=publish CR_AUTH=token CR_EVENT_NAME=workflow_dispatch CR_EXPECTED_SHA="${SHA40}"
gi_bad "owners: oidc の publish で空" "crates-io-owners is required" CR_MODE=publish CR_EVENT_NAME=workflow_dispatch CR_EXPECTED_SHA="${SHA40}" CR_CRATES_IO_OWNERS=""
gi_bad "owners: 不正な形式" "invalid crates-io-owners entry" "CR_CRATES_IO_OWNERS=bad;owner"
gi_bad "owners: team の形式不正" "invalid crates-io-owners entry" "CR_CRATES_IO_OWNERS=github:org"
gi_bad "owners: 40 文字の login" "invalid crates-io-owners entry" "CR_CRATES_IO_OWNERS=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
gi_bad "owners: 11 件" "too many crates-io-owners" "CR_CRATES_IO_OWNERS=a1 a2 a3 a4 a5 a6 a7 a8 a9 a10 a11"
gi_bad "owners: 重複（大文字小文字違い）" "duplicate crates-io-owners entry" "CR_CRATES_IO_OWNERS=Alice alice"

# publish は呼び出し側の default branch の ref からだけ（#480）
gi_ok "dry-run-only は default branch 以外の ref でも通る" CR_EVENT_REF=refs/pull/1/merge
gi_ok "dry-run-only は ref と default branch が空でも通る" CR_EVENT_REF="" CR_DEFAULT_BRANCH=""
gi_ok "dry-run-only は default branch が不正な形式でも通る" CR_DEFAULT_BRANCH="ma in"
gi_ok "publish で default branch が main 以外" CR_MODE=publish CR_EVENT_NAME=workflow_dispatch CR_EXPECTED_SHA="${SHA40}" CR_DEFAULT_BRANCH=trunk CR_EVENT_REF=refs/heads/trunk CR_CRATES_IO_OWNERS=relowner
gi_bad "publish を feature branch から" "only from the default branch" CR_EVENT_REF=refs/heads/feature-x CR_MODE=publish CR_EVENT_NAME=workflow_dispatch CR_EXPECTED_SHA="${SHA40}"
gi_bad "publish を tag から" "only from the default branch" CR_EVENT_REF=refs/tags/v1.2.3 CR_MODE=publish CR_EVENT_NAME=workflow_dispatch CR_EXPECTED_SHA="${SHA40}"
gi_bad "publish で ref が前方一致するだけ" "only from the default branch" CR_EVENT_REF=refs/heads/main-evil CR_MODE=publish CR_EVENT_NAME=workflow_dispatch CR_EXPECTED_SHA="${SHA40}"
gi_bad "publish で ref が空" "only from the default branch" CR_EVENT_REF="" CR_MODE=publish CR_EVENT_NAME=workflow_dispatch CR_EXPECTED_SHA="${SHA40}"
gi_bad "publish で default branch が空" "could not determine the default branch" CR_DEFAULT_BRANCH="" CR_MODE=publish CR_EVENT_NAME=workflow_dispatch CR_EXPECTED_SHA="${SHA40}"
gi_bad "publish で default branch が不正な形式" "could not determine the default branch" CR_DEFAULT_BRANCH="ma in" CR_MODE=publish CR_EVENT_NAME=workflow_dispatch CR_EXPECTED_SHA="${SHA40}"
