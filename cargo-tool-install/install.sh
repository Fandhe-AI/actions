#!/usr/bin/env bash
# cargo ツールを版ごとのディレクトリへ導入する。共有の CARGO_HOME/bin は書き換えない
# （runner の /opt/cargo はリポジトリ間で共有され、版の違う呼び出し元が上書きし合うため）。
# prebuilt.tsv に組があれば配布バイナリを SHA256 検証して置き、無ければ cargo install --locked でビルドする。
#
# 入力（環境変数）: TOOL / VERSION / BINARY_NAME / BUILD_TOOLCHAIN / GITHUB_PATH / GITHUB_OUTPUT
set -euo pipefail

TOOL="${TOOL:-}"
VERSION="${VERSION:-}"
BINARY_NAME="${BINARY_NAME:-}"
BUILD_TOOLCHAIN="${BUILD_TOOLCHAIN:-}"
table="$(dirname -- "${BASH_SOURCE[0]}")/prebuilt.tsv"

# 入力の形式検証（fail-closed）。grep は行単位で照合するため、改行入りの値を通さない [[ =~ ]] を使う。
# 値は `::error::` 行に混ぜない（workflow command の注入を避ける）。
name_re='^[0-9A-Za-z_-]+$'
version_re='^[0-9]+\.[0-9]+\.[0-9]+[0-9A-Za-z.+-]*$'
if [[ ! "${TOOL}" =~ ${name_re} ]]; then
  echo "::error::tool が不正です（英数字・ハイフン・アンダースコアのみ許容）"
  exit 1
fi
if [[ ! "${VERSION}" =~ ${version_re} ]]; then
  echo "::error::version が不正です（semver 形式のみ許容）"
  exit 1
fi
if [ -n "${BINARY_NAME}" ] && [[ ! "${BINARY_NAME}" =~ ${name_re} ]]; then
  echo "::error::binary-name が不正です（英数字・ハイフン・アンダースコアのみ許容）"
  exit 1
fi
toolchain_re='^[0-9A-Za-z][0-9A-Za-z._-]*$'
if [ -n "${BUILD_TOOLCHAIN}" ] && [[ ! "${BUILD_TOOLCHAIN}" =~ ${toolchain_re} ]]; then
  echo "::error::build-toolchain が不正です"
  exit 1
fi

binary="${BINARY_NAME:-${TOOL}}"

# `cargo-<sub>` クレートは cargo サブコマンド形式で呼び出す
# （例: cargo-nextest → `cargo nextest --version`）。それ以外は直接呼び出す。
if [[ "${binary}" == cargo-* ]]; then
  cmd=(cargo "${binary#cargo-}")
else
  cmd=("${binary}")
fi

# 未導入・取得失敗は空文字にして、後段の厳密一致で「要導入」へ倒す。
get_installed_version() {
  "${cmd[@]}" --version 2>/dev/null \
    | head -n 1 \
    | grep -oE '[0-9]+\.[0-9]+\.[0-9]+[0-9A-Za-z.+-]*' \
    | head -n 1 \
    || true
}

installed="$(get_installed_version)"
if [ "${installed}" = "${VERSION}" ]; then
  echo "${TOOL} ${VERSION} は導入済み。インストールをスキップします"
  exit 0
fi

case "$(uname -s)" in
  Linux) os=linux ;;
  Darwin) os=macos ;;
  MINGW* | MSYS* | CYGWIN*) os=windows ;;
  *) os=unknown ;;
esac
case "$(uname -m)" in
  x86_64 | amd64) arch=x86_64 ;;
  aarch64 | arm64) arch=aarch64 ;;
  *) arch=unknown ;;
esac
platform="${os}-${arch}"

share_dir="${HOME}/.local/share/cargo-tool-install/${TOOL}"
dest="${share_dir}/${VERSION}-${platform}"

# cargo はサブコマンドを探すとき、CARGO_HOME/bin が PATH に無いと PATH より先に見る。
# PATH に無ければ足してから dest を前に置き、共有の bin の別の版が勝たないようにする。
cargo_bin="${CARGO_HOME:-${HOME}/.cargo}/bin"
if command -v cygpath > /dev/null 2>&1; then
  cargo_bin="$(cygpath -u "${cargo_bin}")"
fi
path_add=()
case ":${PATH}:" in
  *":${cargo_bin}:"*) ;;
  *) path_add+=("${cargo_bin}") ;;
esac
path_add+=("${dest}")
for d in "${path_add[@]}"; do
  PATH="${d}:${PATH}"
done
export PATH

exe=""
if [ "${os}" = windows ]; then exe=".exe"; fi

export_path() {
  local d
  for d in "${path_add[@]}"; do
    if command -v cygpath > /dev/null 2>&1; then
      d="$(cygpath -w "${d}")"
    fi
    printf '%s\n' "${d}" >> "${GITHUB_PATH}"
  done
  printf 'install-dir=%s\n' "${dest}" >> "${GITHUB_OUTPUT}"
}

if [ -x "${dest}/${binary}${exe}" ] && [ "$(get_installed_version)" = "${VERSION}" ]; then
  export_path
  echo "${TOOL} ${VERSION} (${platform}) は導入済み。ダウンロードをスキップします"
  exit 0
fi

mkdir -p "${share_dir}"
# rename で配置できるよう、配置先と同じファイルシステムに作る
tmp="$(mktemp -d "${share_dir}/.tmp-XXXXXX")"
trap 'rm -rf "${tmp}"' EXIT
stage="${tmp}/bin"

entry="$(awk -F '\t' -v t="${TOOL}" -v v="${VERSION}" -v p="${platform}" \
  '$1 == t && $2 == v && $3 == p { print $4 "\t" $5; exit }' "${table}")"

if [ -n "${entry}" ]; then
  sha256="${entry%%$'\t'*}"
  url="${entry#*$'\t'}"
  archive="${tmp}/${url##*/}"
  echo "${TOOL} ${VERSION} (${platform}) の配布バイナリを取得します"
  echo "ダウンロード元: ${url}"
  # 取得・検証・展開のどれが失敗しても止める（配布のある組はソースビルドへ落とさない）
  curl --proto '=https' --tlsv1.2 -sSfL --retry 3 --retry-delay 2 -o "${archive}" "${url}"
  if command -v sha256sum > /dev/null 2>&1; then
    actual="$(sha256sum < "${archive}")"
  elif command -v shasum > /dev/null 2>&1; then
    actual="$(shasum -a 256 < "${archive}")"
  else
    echo "::error::SHA256 を検証できません（sha256sum / shasum のいずれもありません）"
    exit 1
  fi
  if [ "${actual%% *}" != "${sha256}" ]; then
    echo "::error::SHA256 が一致しません。導入を中止します"
    echo "期待: ${sha256} / 実際: ${actual%% *}"
    exit 1
  fi
  mkdir -p "${tmp}/extract" "${stage}"
  case "${archive}" in
    *.tar.gz | *.tgz) tar -xzf "${archive}" -C "${tmp}/extract" ;;
    *.zip)
      if command -v unzip > /dev/null 2>&1; then
        unzip -q "${archive}" -d "${tmp}/extract"
      else
        tar -xf "${archive}" -C "${tmp}/extract"
      fi
      ;;
    *) cp "${archive}" "${tmp}/extract/${binary}${exe}" ;; # 単体のバイナリ
  esac
  found="$(find "${tmp}/extract" -type f -name "${binary}${exe}" | head -n 1)"
  if [ -z "${found}" ]; then
    echo "::error::アーカイブに想定したバイナリがありません"
    exit 1
  fi
  mv "${found}" "${stage}/${binary}${exe}"
  chmod +x "${stage}/${binary}${exe}"
else
  echo "${TOOL} ${VERSION} (${platform}) の配布バイナリの定義が無いため、ソースからビルドします"
  if [ -n "${BUILD_TOOLCHAIN}" ]; then
    # 呼び出し側の rust-toolchain.toml が古くてもビルドできるように別の toolchain を使う。
    # 導入済みの toolchain は更新せず、無いときだけ導入する（docs/runner-policy.md §6）。
    if ! rustc_version="$(rustup run "${BUILD_TOOLCHAIN}" rustc --version 2>/dev/null)" \
      || ! rustup run "${BUILD_TOOLCHAIN}" cargo --version > /dev/null 2>&1; then
      rustup toolchain install "${BUILD_TOOLCHAIN}" --profile minimal
      rustc_version="$(rustup run "${BUILD_TOOLCHAIN}" rustc --version)"
    fi
    echo "ビルドに使う ${BUILD_TOOLCHAIN}: ${rustc_version}"
  fi
  # 指定の toolchain はこのビルドにだけ効かせる（呼び出し側の RUSTUP_TOOLCHAIN は残す）
  if ! (
    if [ -n "${BUILD_TOOLCHAIN}" ]; then export RUSTUP_TOOLCHAIN="${BUILD_TOOLCHAIN}"; fi
    cargo install --locked --root "${tmp}" "${TOOL}@${VERSION}"
  ); then
    echo "::error::${TOOL} のインストールに失敗しました。直前のログが rustc の版の不足を示す場合は runner の toolchain を更新してください（self-hosted はイメージの作り直し）"
    exit 1
  fi
fi

# ディレクトリごと rename して置く。並列のジョブが先に置いていたら、その成果物を使う
if [ -e "${dest}" ] && [ "$(get_installed_version)" != "${VERSION}" ]; then
  rm -rf "${dest}" # 壊れた配置は置き直す
fi
if [ ! -e "${dest}" ]; then
  mv "${stage}" "${dest}" 2>/dev/null || true
  # 判定と mv の間に他のジョブが置くと、dest の中へ入れ子になる
  if [ -d "${dest}/bin" ]; then
    rm -rf "${dest:?}/bin"
  fi
fi

installed="$(get_installed_version)"
if [ "${installed}" != "${VERSION}" ]; then
  echo "::error::インストール後の ${binary} のバージョンが期待値と一致しません（期待: ${VERSION} / 実際: ${installed:-取得失敗}）"
  exit 1
fi
export_path
echo "${TOOL} ${VERSION} のインストールが完了しました"
echo "配置先: ${dest}"
