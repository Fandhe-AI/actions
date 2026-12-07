# shellcheck shell=bash disable=SC2034,SC2163,SC2030,SC2031,SC2154,SC2155,SC2016,SC2153
# resolve.sh・package-digest.sh・build.sh・run-caller-script.sh のケース（test.sh から source する）

# ---- resolve.sh ----
rs_case() { # <desc> <ok|msg> <meta 引数を出す関数> [VAR=value...]
  local d="$1" want="$2" setup="$3" kv
  shift 3
  (
    new_case
    export CR_WORKSPACE=false CR_CRATES="" CR_VERSION="${V}"
    "${setup}"
    for kv in "$@"; do export "${kv}"; done
    run_sut resolve.sh
    if [ "${want}" = ok ]; then expect_ok "resolve: ${d}"; else expect_fail "resolve: ${d}" "${want}"; fi
    # 呼び出し元のサブシェルへ結果を残す
    cp -f "${work}/plan.json" "${c}/../last-plan.json" 2> /dev/null || rm -f "${c}/../last-plan.json"
  )
}
plan_names() { jq -r '[.packages[].name] | join(" ")' "${ROOT}/last-plan.json" 2> /dev/null; }
expect_plan() { # <desc> <names>
  if [ "$(plan_names)" = "$2" ]; then t_ok "$1"; else t_ng "$1" "plan is '$(plan_names)', want '$2'"; fi
}

m_basic() { meta "core|${V}|null" "apps|${V}|[\"crates-io\"]|core" "priv|${V}|[]"; }
m_order() { meta "bbbb|${V}|null" "aaaa|${V}|null" "cccc|${V}|null"; }
m_cycle() { meta "xxxx|${V}|null|yyyy" "yyyy|${V}|null|xxxx"; }
m_dup() { meta "Foo_bar|${V}|null" "foo-bar|${V}|null"; }
m_none() { meta "priv|${V}|[]"; }
m_badname() { meta "9x|${V}|null"; }
m_nometa() { rm -f "${STUB_META}"; }
m_chain() { meta "zzzz|${V}|null" "mmmm|${V}|null|zzzz" "aaaa|${V}|null|mmmm"; }

rs_case "workspace: true（publish = [] を除く・依存順）" ok m_basic CR_WORKSPACE=true
expect_plan "resolve: workspace の計画" "core apps"
rs_case "crates の指定順に依らず依存順" ok m_basic "CR_CRATES=apps core"
expect_plan "resolve: 依存順 core → apps" "core apps"
rs_case "1 件だけ指定" ok m_basic CR_CRATES=apps
expect_plan "resolve: 対象外の依存は辺にしない" "apps"
rs_case "辞書順の安定性" ok m_order CR_WORKSPACE=true
expect_plan "resolve: 辞書順" "aaaa bbbb cccc"
rs_case "指定順を変えても同じ" ok m_order "CR_CRATES=cccc bbbb aaaa"
expect_plan "resolve: 指定順に依らない" "aaaa bbbb cccc"
rs_case "3 段の依存" ok m_chain CR_WORKSPACE=true
expect_plan "resolve: zzzz → mmmm → aaaa" "zzzz mmmm aaaa"
rs_case "publish = [] を指定" "crate is not a publishable workspace member" m_basic CR_CRATES=priv
rs_case "存在しないクレートを指定" "crate is not a publishable workspace member" m_basic CR_CRATES=nothing
rs_case "版の不一致" "version mismatch for" m_basic CR_WORKSPACE=true CR_VERSION=1.0.1
rs_case "循環" "dependency cycle among the release targets" m_cycle CR_WORKSPACE=true
rs_case "正規化後の重複" "duplicate crate name after normalization" m_dup CR_WORKSPACE=true
rs_case "公開できるクレートが無い" "no publishable package found in the workspace" m_none CR_WORKSPACE=true
rs_case "不正なパッケージ名" "unexpected package name in the workspace" m_badname CR_WORKSPACE=true
rs_case "cargo metadata の失敗" "cargo metadata failed" m_nometa CR_WORKSPACE=true
rs_case "2 件で cargo 1.90 は失敗" "cargo 1.91 or later is required" m_basic CR_WORKSPACE=true STUB_CARGO_VERSION=1.90.2
rs_case "2 件で cargo 1.91 は通る" ok m_basic CR_WORKSPACE=true STUB_CARGO_VERSION=1.91.0
rs_case "2 件で cargo 2.0 は通る" ok m_basic CR_WORKSPACE=true STUB_CARGO_VERSION=2.0.0
rs_case "1 件なら cargo 1.80 でも通る" ok m_basic CR_CRATES=core STUB_CARGO_VERSION=1.80.0
rs_case "cargo の版を解釈できない" "cannot parse the cargo version" m_basic CR_WORKSPACE=true STUB_CARGO_VERSION=abc

(
  new_case
  export CR_WORKSPACE=true CR_CRATES="" CR_VERSION="${V}"
  m_basic
  run_sut resolve.sh
  if jq -e '.packages | length == 2 and all(.[]; (keys | sort) == ["name", "version"] and .version == "1.0.0")' "${work}/plan.json" > /dev/null; then
    t_ok "resolve: plan.json の形"
  else
    t_ng "resolve: plan.json の形"
  fi
  expect_out "resolve: 件数の出力" "targets: 2"
  expect_out "resolve: 一覧の出力" "- core ${V}"
)

# メンバー側の設定の検査（docs §4.2。workspace-dir 自身の直下は config-guard.sh の担当）
MEMBER_CFG="member-level config is not allowed"
m_cfg_unrelated() { m_basic; mkdir -p "${CWD}/.agents/skills/x/samples/p/.cargo" && : > "${CWD}/.agents/skills/x/samples/p/.cargo/config.toml" \
  && : > "${CWD}/.agents/skills/x/samples/p/Cargo.toml" && mkdir -p "${CWD}/docs/.cargo" && : > "${CWD}/docs/rust-toolchain.toml"; }
m_cfg_excluded_sibling() { m_basic; mkdir -p "${CWD}/servo-host/.cargo" && : > "${CWD}/servo-host/Cargo.toml" && : > "${CWD}/servo-host/.cargo/config.toml"; }
m_cfg_ws_level() { m_basic; mkdir -p "${CWD}/.cargo" && : > "${CWD}/.cargo/config.toml" && : > "${CWD}/rust-toolchain.toml"; }
m_cfg_member_tc() { m_basic; : > "${CWD}/core/rust-toolchain.toml"; }
m_cfg_member_cargo() { m_basic; mkdir -p "${CWD}/apps/.cargo"; }
m_cfg_member_legacy() { m_basic; : > "${CWD}/core/rust-toolchain"; }
m_cfg_member_deep() { m_basic; mkdir -p "${CWD}/core/src/deep/.cargo"; }
m_cfg_member_target() { m_basic; mkdir -p "${CWD}/core/target" && : > "${CWD}/core/target/rust-toolchain"; }
m_cfg_member_link() { m_basic; mkdir -p "${CWD}/elsewhere" && ln -s ../elsewhere "${CWD}/core/.cargo"; }
m_cfg_private_member() { m_basic; mkdir -p "${CWD}/priv/.cargo"; }
m_cfg_nested_pkg() { m_basic; mkdir -p "${CWD}/core/examples/demo/.cargo" && : > "${CWD}/core/examples/demo/Cargo.toml"; }
m_cfg_between() { meta "core|${V}|null||crates/core" "apps|${V}|null|core|crates/apps"; mkdir -p "${CWD}/crates/.cargo"; }
m_cfg_between_tc() { meta "core|${V}|null||crates/core"; : > "${CWD}/crates/rust-toolchain.toml"; }
m_cfg_between_ok() { meta "core|${V}|null||crates/core" "apps|${V}|null|core|crates/apps"; mkdir -p "${CWD}/.cargo" "${CWD}/other/.cargo"; }
m_cfg_root_pkg() { meta "root|${V}|null||."; mkdir -p "${CWD}/.cargo" "${CWD}/target" "${CWD}/.git/.cargo" "${CWD}/tools/sample/.cargo" \
  && : > "${CWD}/.cargo/config.toml" && : > "${CWD}/rust-toolchain.toml" && : > "${CWD}/target/rust-toolchain" && : > "${CWD}/tools/sample/Cargo.toml"; }
m_cfg_root_pkg_bad() { m_cfg_root_pkg; mkdir -p "${CWD}/docs/.cargo"; }
m_cfg_outside() { meta "core|${V}|null||../outside"; }
m_cfg_member_symlink() { m_basic; mkdir -p "${c}/real-apps" && rm -rf "${CWD}/apps" && ln -s ../real-apps "${CWD}/apps"; }
m_cfg_bad_manifest() { printf '{"workspace_root":"%s","workspace_members":["id:core"],"packages":[{"id":"id:core","name":"core","version":"%s","publish":null,"dependencies":[]}]}\n' "${CWD}" "${V}" > "${STUB_META}"; }
m_cfg_version_mismatch() { m_basic; mkdir -p "${CWD}/core/.cargo"; }

rs_case "無関係なディレクトリの .cargo・rust-toolchain.toml は通る" ok m_cfg_unrelated CR_WORKSPACE=true
rs_case "メンバーでない兄弟の workspace の .cargo は通る" ok m_cfg_excluded_sibling CR_WORKSPACE=true
rs_case "workspace-dir 直下の設定は config-guard.sh の担当" ok m_cfg_ws_level CR_WORKSPACE=true
rs_case "メンバー直下の rust-toolchain.toml" "${MEMBER_CFG}" m_cfg_member_tc CR_WORKSPACE=true
rs_case "メンバー直下の .cargo" "${MEMBER_CFG}" m_cfg_member_cargo CR_WORKSPACE=true
rs_case "メンバー直下の旧 rust-toolchain" "${MEMBER_CFG}" m_cfg_member_legacy CR_WORKSPACE=true
rs_case "メンバーの深い配下の .cargo" "${MEMBER_CFG}" m_cfg_member_deep CR_WORKSPACE=true
rs_case "メンバーの target は除外しない" "${MEMBER_CFG}" m_cfg_member_target CR_WORKSPACE=true
rs_case "メンバーの .cargo が symlink" "${MEMBER_CFG}" m_cfg_member_link CR_WORKSPACE=true
rs_case "公開しないメンバーも検査する" "${MEMBER_CFG}" m_cfg_private_member CR_CRATES=core
rs_case "メンバー内の入れ子のパッケージは除く" ok m_cfg_nested_pkg CR_WORKSPACE=true
rs_case "メンバーと workspace-dir の間の .cargo" "found between a workspace member and workspace-dir" m_cfg_between CR_WORKSPACE=true
rs_case "メンバーと workspace-dir の間の rust-toolchain.toml" "found between a workspace member and workspace-dir" m_cfg_between_tc CR_WORKSPACE=true
rs_case "メンバーの祖先でないディレクトリは通る" ok m_cfg_between_ok CR_WORKSPACE=true
rs_case "ルートのパッケージ（直下・target・.git・入れ子のパッケージを除く）" ok m_cfg_root_pkg CR_WORKSPACE=true
rs_case "ルートのパッケージの配下の .cargo" "${MEMBER_CFG}" m_cfg_root_pkg_bad CR_WORKSPACE=true
rs_case "workspace-dir の外のメンバー" "a workspace member is outside workspace-dir" m_cfg_outside CR_WORKSPACE=true
rs_case "外を指す symlink のメンバー" "a workspace member is outside workspace-dir" m_cfg_member_symlink CR_WORKSPACE=true
rs_case "manifest_path が無い" "cargo metadata has an unexpected manifest_path" m_cfg_bad_manifest CR_WORKSPACE=true
rs_case "設定の検査は版の照合より先" "${MEMBER_CFG}" m_cfg_version_mismatch CR_WORKSPACE=true CR_VERSION=1.0.1
m_root_parent() { STUB_META_ROOT="${CWD%/*}" m_basic; }
m_root_missing() { STUB_META_ROOT="${CWD}/nonexistent-dir" m_basic; }
m_root_relative() { STUB_META_ROOT="relative/dir" m_basic; }
m_root_newline() { STUB_META_ROOT="${CWD}"$'\n::error::x' m_basic; }
m_root_symlink() { ln -s "${CWD}" "${c}/root-link" && STUB_META_ROOT="${c}/root-link" m_basic; }
m_root_absent() { m_basic; jq 'del(.workspace_root)' "${STUB_META}" > "${STUB_META}.t" && mv "${STUB_META}.t" "${STUB_META}"; }
ROOT_MSG="workspace-dir must be the root of the Cargo workspace"
rs_case "workspace_root が workspace-dir の親" "${ROOT_MSG}" m_root_parent CR_WORKSPACE=true
rs_case "workspace_root が存在しない" "${ROOT_MSG}" m_root_missing CR_WORKSPACE=true
rs_case "workspace_root が相対パス" "${ROOT_MSG}" m_root_relative CR_WORKSPACE=true
rs_case "workspace_root に改行" "${ROOT_MSG}" m_root_newline CR_WORKSPACE=true
rs_case "workspace_root が無い" "${ROOT_MSG}" m_root_absent CR_WORKSPACE=true
rs_case "workspace_root が workspace-dir への symlink 経由なら物理パスで一致" ok m_root_symlink CR_WORKSPACE=true
(
  new_case
  export CR_WORKSPACE=true CR_CRATES="" CR_VERSION="${V}"
  m_basic
  mkdir -p "${CWD}/core/secret-dir-name/.cargo"
  run_sut resolve.sh
  expect_fail "resolve: メンバー側の設定で失敗" "${MEMBER_CFG}"
  expect_no_out "resolve: 見つけたパスをログに出さない" "secret-dir-name"
  expect_absent "resolve: 失敗時は plan.json を書かない" "${work}/plan.json"
)

# ---- package-digest.sh ----
pd_setup() { # <version> <name>...
  new_case
  local v="$1"
  shift
  plan_write "${v}" "$@"
  export STUB_VER="${v}"
}

(
  pd_setup "${V}" core apps
  run_sut package-digest.sh emit
  expect_ok "digest emit: 2 件"
  json="$(sed -n 's/^crates_json=//p' "${GITHUB_OUTPUT}")"
  want="$(crates_json "${V}" core apps)"
  if [ "${json}" = "${want}" ]; then t_ok "digest emit: crates_json が形式どおり・公開順"; else t_ng "digest emit: crates_json" "got ${json}"; fi
  expect_out "digest emit: sha256 の行" "crates-release-sha256 core ${V} $(crate_sha core "${V}")"
)
(
  pd_setup "${V}" core
  mkdir -p "${CARGO_TARGET_DIR}/package"
  run_sut package-digest.sh emit
  expect_fail "digest emit: package/ が既にあれば失敗" "the package output directory already exists"
)
(
  pd_setup "${V}" core apps
  export STUB_CRATE_EXTRA=1
  run_sut package-digest.sh emit
  expect_fail "digest emit: .crate が多い" "unexpected number of packaged .crate files"
)
(
  pd_setup "${V}" core apps
  export STUB_CRATE_MISSING=1
  run_sut package-digest.sh emit
  expect_fail "digest emit: .crate が足りない" "unexpected number of packaged .crate files"
)
(
  pd_setup "${V}" core
  export CARGO_TARGET_DIR=relative/target
  run_sut package-digest.sh emit
  expect_fail "digest emit: CARGO_TARGET_DIR が相対" "CARGO_TARGET_DIR must be an absolute path"
)
(
  pd_setup "${V}" core
  run_sut package-digest.sh bogus
  expect_fail "digest: 不明なサブコマンド" "unknown subcommand"
)
(
  pd_setup "${V}" core
  export CR_CRATES_JSON="$(crates_json "${V}" core)"
  run_sut package-digest.sh extract
  expect_ok "digest extract: 1 件"
  d="${work}/extract"
  expect_exists "digest extract: 展開した Cargo.toml" "${d}/core-${V}/Cargo.toml"
  if [ ! -w "${d}/core-${V}" ] && [ ! -w "${d}/core-${V}/Cargo.toml" ]; then t_ok "digest extract: 読み取り専用"; else t_ng "digest extract: 読み取り専用"; fi
)
(
  pd_setup "${V}" core
  export CR_CRATES_JSON="$(crates_json "${V}" core)"
  mkdir -p "${work}/extract"
  run_sut package-digest.sh extract
  expect_fail "digest extract: 展開先が既にある" "the extraction directory already exists"
)
(
  pd_setup "${V}" core apps
  export CR_CRATES_JSON="$(crates_json "${V}" core apps)"
  run_sut package-digest.sh extract
  expect_ok "digest extract: 2 件"
  expect_out "digest extract: 展開しない" "(not extracted)"
  expect_absent "digest extract: 展開先なし" "${work}/extract"
)
(
  pd_setup "${V}" core apps
  export CR_CRATES_JSON="$(crates_json "${V}" core apps)" STUB_CRATE_SALT=changed
  run_sut package-digest.sh extract
  expect_fail "digest extract: ダイジェスト不一致" "package digest mismatch"
  expect_out "digest extract: 期待値が別行" "expected: $(crate_sha core "${V}")"
  expect_out "digest extract: 実際の値が別行" "actual:   $(crate_sha core "${V}" changed)"
  expect_out "digest extract: 対象の名前" "crate: apps"
)
(
  pd_setup "${V}" core
  export CR_CRATES_JSON=""
  run_sut package-digest.sh extract
  expect_fail "digest extract: crates_json が空" "crates_json from the package job is missing or malformed"
)
(
  pd_setup "${V}" core
  export CR_CRATES_JSON='[{"name":"core","version":"1.0.0","sha256":"abc"}]'
  run_sut package-digest.sh extract
  expect_fail "digest extract: sha256 の形式が不正" "crates_json from the package job is missing or malformed"
)
(
  pd_setup "${V}" core apps
  export CR_CRATES_JSON="$(crates_json "${V}" core)"
  run_sut package-digest.sh extract
  expect_fail "digest extract: 対象と件数が違う" "crates_json from the package job is missing or malformed"
)
(
  pd_setup "${V}" core apps
  export CR_CRATES_JSON="$(crates_json "${V}" apps core)"
  run_sut package-digest.sh extract
  expect_fail "digest extract: 順序が違う" "crates_json from the package job is missing or malformed"
)
(
  pd_setup "${V}" core apps
  export CR_CRATES_JSON="$(crates_json "${V}" core apps)"
  run_sut package-digest.sh check
  expect_ok "digest check: 一致"
  expect_out "digest check: 件数" "digests verified: 2 packages"
  expect_absent "digest check: 展開しない" "${work}/extract"
)
(
  pd_setup "${V}" core
  export CR_CRATES_JSON="$(crates_json "${V}" core)" STUB_CRATE_SALT=x
  run_sut package-digest.sh check
  expect_fail "digest check: 不一致" "package digest mismatch"
)

# ---- build.sh ----
(
  new_case
  plan_write "${V}" core
  d="${work}/extract/core-${V}"
  mkdir -p "${d}"
  printf '[package]\n' > "${d}/Cargo.toml"
  run_sut build.sh
  expect_ok "build: 1 件は展開した木をビルド"
  expect_file_has "build: --manifest-path" "${CARGO_LOG}" "cargo build --locked --manifest-path ${d}/Cargo.toml"
)
(
  new_case
  plan_write "${V}" core apps
  run_sut build.sh
  expect_ok "build: 2 件は cargo package"
  expect_file_has "build: package の引数" "${CARGO_LOG}" "cargo package --registry crates-io --locked -p core -p apps"
)
(
  new_case
  plan_write "${V}" core
  run_sut build.sh
  expect_fail "build: 展開先が無い" "the extracted package directory is missing or unexpected"
)
(
  new_case
  plan_write "${V}" core
  mkdir -p "${c}/real" "${work}/extract"
  printf '[package]\n' > "${c}/real/Cargo.toml"
  ln -s "${c}/real" "${work}/extract/core-${V}"
  run_sut build.sh
  expect_fail "build: 展開先が symlink" "the extracted package directory is missing or unexpected"
)
(
  new_case
  plan_write "${V}" core apps
  export CARGO_TARGET_DIR=rel
  run_sut build.sh
  expect_fail "build: CARGO_TARGET_DIR が相対" "CARGO_TARGET_DIR must be an absolute path"
)

# ---- run-caller-script.sh ----
cs_setup() { # 呼び出し側のスクリプトを置く
  new_case
  plan_write "${V}" core apps
  mkdir -p "${CWD}/ci"
  printf '#!/usr/bin/env bash\necho "$CRATES_RELEASE_PHASE|$CRATES_RELEASE_PACKAGES|$RUNNER_OS|${CRATES_RELEASE_TARGET_DIR-}" > "$DUMP"\n' > "${CWD}/ci/s.sh"
  export DUMP="${c}/dump" CR_PHASE=build
}
(
  cs_setup
  run_sut run-caller-script.sh setup
  expect_ok "caller: 未指定は何もしない"
  expect_out "caller: 未指定の表示" "caller script (setup): not specified"
)
(
  cs_setup
  export CR_BUILD_SETUP_SCRIPT=ci/s.sh
  run_sut run-caller-script.sh setup
  expect_ok "caller: setup"
  expect_file_has "caller: setup の環境変数" "${DUMP}" "build|core apps|Linux|"
)
(
  cs_setup
  export CR_BUILD_CHECK_SCRIPT=ci/s.sh CR_PHASE=verify CRATES_RELEASE_TARGET_DIR="${c}/target"
  run_sut run-caller-script.sh check
  expect_ok "caller: check"
  expect_file_has "caller: check の環境変数" "${DUMP}" "verify|core apps|Linux|${c}/target"
)
(
  cs_setup
  export CR_BUILD_CHECK_SCRIPT=ci/s.sh
  run_sut run-caller-script.sh check
  expect_fail "caller: check に TARGET_DIR が無い" "CRATES_RELEASE_TARGET_DIR must be an absolute path"
)
(
  cs_setup
  export CR_BUILD_CHECK_SCRIPT=ci/s.sh CRATES_RELEASE_TARGET_DIR=rel
  run_sut run-caller-script.sh check
  expect_fail "caller: TARGET_DIR が相対" "CRATES_RELEASE_TARGET_DIR must be an absolute path"
)
(
  cs_setup
  ln -s s.sh "${CWD}/ci/link.sh"
  export CR_BUILD_SETUP_SCRIPT=ci/link.sh
  run_sut run-caller-script.sh setup
  expect_fail "caller: script が symlink" "caller script path must not contain symlinks"
)
(
  cs_setup
  mkdir -p "${CWD}/realdir"
  cp "${CWD}/ci/s.sh" "${CWD}/realdir/s.sh"
  ln -s realdir "${CWD}/linkdir"
  export CR_BUILD_SETUP_SCRIPT=linkdir/s.sh
  run_sut run-caller-script.sh setup
  expect_fail "caller: 区間が symlink" "caller script path must not contain symlinks"
)
(
  cs_setup
  mkdir -p "${CWD}/ci/dir.sh"
  export CR_BUILD_SETUP_SCRIPT=ci/dir.sh
  run_sut run-caller-script.sh setup
  expect_fail "caller: 通常ファイルでない" "caller script is not a regular file"
)
(
  cs_setup
  export CR_BUILD_SETUP_SCRIPT=ci/missing.sh
  run_sut run-caller-script.sh setup
  expect_fail "caller: 存在しない" "caller script is not a regular file"
)
(
  cs_setup
  export CR_BUILD_SETUP_SCRIPT=../evil.sh
  run_sut run-caller-script.sh setup
  expect_fail "caller: .. を含むパス" "invalid caller script path"
)
(
  cs_setup
  export CR_BUILD_SETUP_SCRIPT=.
  run_sut run-caller-script.sh setup
  expect_fail "caller: ." "invalid caller script path"
)
(
  cs_setup
  export CR_PHASE=other CR_BUILD_SETUP_SCRIPT=ci/s.sh
  run_sut run-caller-script.sh setup
  expect_fail "caller: 不正な phase" "invalid phase"
)
(
  cs_setup
  run_sut run-caller-script.sh bogus
  expect_fail "caller: 不明なサブコマンド" "unknown subcommand"
)
