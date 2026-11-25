#!/usr/bin/env bash
# 版と checksum を固定した actionlint バイナリを取得し、そのパスを標準出力へ 1 行だけ出す。
#
# 第三者の action を使わず、公式 release の tarball を取得して SHA-256 を照合する。
# checksum は公式 release の actionlint_<VERSION>_checksums.txt の値（版を上げるときは下の
# 全ビルドを同時に更新し、checksums.txt と照合する）。照合に失敗したら実行しない。
#
# 使い方: ACTIONLINT=$(scripts/ensure-actionlint.sh [取得先ディレクトリ])
set -euo pipefail

VERSION="1.7.12"

case "$(uname -s)/$(uname -m)" in
  Linux/x86_64)
    asset="actionlint_${VERSION}_linux_amd64.tar.gz"
    sha256="8aca8db96f1b94770f1b0d72b6dddcb1ebb8123cb3712530b08cc387b349a3d8"
    ;;
  Linux/aarch64 | Linux/arm64)
    asset="actionlint_${VERSION}_linux_arm64.tar.gz"
    sha256="325e971b6ba9bfa504672e29be93c24981eeb1c07576d730e9f7c8805afff0c6"
    ;;
  Darwin/arm64)
    asset="actionlint_${VERSION}_darwin_arm64.tar.gz"
    sha256="aba9ced2dee8d27fecca3dc7feb1a7f9a52caefa1eb46f3271ea66b6e0e6953f"
    ;;
  Darwin/x86_64)
    asset="actionlint_${VERSION}_darwin_amd64.tar.gz"
    sha256="5b44c3bc2255115c9b69e30efc0fecdf498fdb63c5d58e17084fd5f16324c644"
    ;;
  *)
    echo "::error::未対応の OS/arch: $(uname -s)/$(uname -m)" >&2
    exit 1
    ;;
esac

# 照合から展開までの間に差し替えられないよう、実行ごとに専用の 700 ディレクトリを作る
base="${1:-${RUNNER_TEMP:-${TMPDIR:-/tmp}}}"
mkdir -p -- "${base}"
base=$(CDPATH= cd -- "${base}" && pwd)
dest=$(mktemp -d "${base%/}/actionlint-${VERSION}.XXXXXX")
tarball="${dest}/${asset}"

curl --proto '=https' --proto-redir '=https' --tlsv1.2 -fsSL --retry 3 \
  --connect-timeout 15 --max-time 120 \
  -o "${tarball}" \
  "https://github.com/rhysd/actionlint/releases/download/v${VERSION}/${asset}"

if command -v sha256sum >/dev/null 2>&1; then
  actual=$(sha256sum "${tarball}" | awk '{print $1}')
else
  actual=$(shasum -a 256 "${tarball}" | awk '{print $1}')
fi
if [ "${actual}" != "${sha256}" ]; then
  echo "::error::actionlint の checksum が一致しない (期待 ${sha256} / 実際 ${actual})" >&2
  exit 1
fi

tar -xzf "${tarball}" -C "${dest}" actionlint
echo "${dest}/actionlint"
