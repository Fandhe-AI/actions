#!/usr/bin/env bash
# cargo-tool-install/install.sh を、偽の uname / curl / rustup / cargo で実行して検査する（通信もビルドもしない）。
# 使い方: test.sh <検査対象の bash> <install.sh>
# shellcheck disable=SC2016 # 展開させない文字列（偽コマンドの本文）を単一引用符で書く
set -uo pipefail
SUT_BASH=$1
SUT=$(cd "$(dirname -- "$2")" && pwd)/$(basename -- "$2")
TABLE=$(dirname -- "$SUT")/prebuilt.tsv
ROOT=$(mktemp -d "${TMPDIR:-/tmp}/cargo-tool-install-test.XXXXXX") || exit 2
trap 'rm -rf "$ROOT"' EXIT
ROOT=$(cd "$ROOT" && pwd -P) || exit 2

pass=0 fail=0 skip=0
ok() { pass=$((pass + 1)); }
ng() {
  fail=$((fail + 1))
  printf 'FAIL %s\n' "$*"
}
expect() { # 名前 実際 期待
  if [ "$2" = "$3" ]; then ok; else ng "$1: got=[$2] want=[$3]"; fi
}
sha_of() {
  if command -v sha256sum > /dev/null 2>&1; then sha256sum < "$1"; else shasum -a 256 < "$1"; fi | awk '{ print $1 }'
}

# ---- 同梱の表の形 ----
rows=$(grep -v '^#' "$TABLE")
expect "表: 5 列でない行" "$(printf '%s\n' "$rows" | awk -F '\t' 'NF != 5' | grep -c .)" 0
expect "表: sha256 が 64 桁の小文字 hex でない行" \
  "$(printf '%s\n' "$rows" | awk -F '\t' 'length($4) != 64 || $4 !~ /^[0-9a-f]+$/' | grep -c .)" 0
expect "表: 未知の platform" \
  "$(printf '%s\n' "$rows" | awk -F '\t' '$3 !~ /^(linux|macos|windows)-(x86_64|aarch64)$/' | grep -c .)" 0
expect "表: 重複した組" "$(printf '%s\n' "$rows" | cut -f 1-3 | sort | uniq -d | grep -c .)" 0
expect "表: GitHub の release の版が一致する URL でない行" \
  "$(printf '%s\n' "$rows" | awk -F '\t' 'index($5, "https://github.com/") != 1 || index($5, "/releases/download/") == 0 || index($5, $2) == 0' | grep -c .)" 0
# cargo-deny の既定版（rust-base-ci）は 5 つの platform すべてを持つ
expect "表: cargo-deny 0.20.2 の platform の数" \
  "$(printf '%s\n' "$rows" | awk -F '\t' '$1 == "cargo-deny" && $2 == "0.20.2"' | grep -c .)" 5

# ---- 偽のコマンドと配布物 ----
mkdir -p "$ROOT/sys" "$ROOT/fake" "$ROOT/dist/fake-tool-1.2.3" || exit 2
printf '#!/bin/sh\necho "cargo-fake 1.2.3"\n' > "$ROOT/dist/fake-tool-1.2.3/cargo-fake"
chmod +x "$ROOT/dist/fake-tool-1.2.3/cargo-fake"
tar -czf "$ROOT/dist/fake.tar.gz" -C "$ROOT/dist" fake-tool-1.2.3 || exit 2
printf '#!/bin/sh\necho "rawtool 1.2.3"\n' > "$ROOT/dist/rawtool-linux"
good=$(sha_of "$ROOT/dist/fake.tar.gz")
rawsum=$(sha_of "$ROOT/dist/rawtool-linux")
bad=0000000000000000000000000000000000000000000000000000000000000000
url=https://github.com/x/y/releases/download/1.2.3

cat > "$ROOT/fake/uname" <<'EOS'
#!/bin/sh
case "$1" in -s) echo "${FAKE_OS:-Linux}" ;; -m) echo "${FAKE_ARCH:-x86_64}" ;; esac
EOS
cat > "$ROOT/fake/curl" <<'EOS'
#!/bin/sh
out=""
while [ $# -gt 0 ]; do
  case "$1" in -o) out=$2; shift ;; https://*) u=$1 ;; esac
  shift
done
echo "curl $u" >> "$REC"
[ -z "${CURL_FAIL:-}" ] || exit 22
cp "$DIST/${u##*/}" "$out"
EOS
cat > "$ROOT/fake/rustup" <<'EOS'
#!/bin/sh
echo "rustup $*" >> "$REC"
case "$1 $2" in
  "run stable")
    [ -e "$STATE/stable" ] || exit 1
    if [ "$3" = cargo ] && [ -e "$STATE/no-cargo" ]; then exit 1; fi
    echo "$3 1.100.0" ;;
  "toolchain install")
    [ ! -e "$STATE/install-fails" ] || exit 1
    : > "$STATE/stable" ;;
esac
EOS
# cargo: サブコマンドは PATH の cargo-<sub> へ回す。install は --root の bin に置く
cat > "$ROOT/fake/cargo" <<'EOS'
#!/bin/sh
if [ "$1" != install ]; then
  sub=$1; shift
  [ -z "${NEED_TC:-}" ] || [ "${RUSTUP_TOOLCHAIN:-}" = "$NEED_TC" ] || exit 1
  command -v "cargo-$sub" > /dev/null 2>&1 || exit 101
  exec "cargo-$sub" "$@"
fi
echo "cargo[${RUSTUP_TOOLCHAIN:-}] $1 $2 $3 $5" >> "$REC"
[ -z "${BUILD_FAIL:-}" ] || exit 101
root=$4
spec=$5
mkdir -p "$root/bin"
printf '#!/bin/sh\necho "%s %s"\n' "${spec%@*}" "${BUILT_VERSION:-${spec#*@}}" > "$root/bin/${spec%@*}"
chmod +x "$root/bin/${spec%@*}"
EOS
chmod +x "$ROOT"/fake/* || exit 2

# 表は試験用のものに差し替えた写しで実行する
mkdir -p "$ROOT/sut" || exit 2
cp "$SUT" "$ROOT/sut/install.sh" || exit 2
{
  printf '# comment\n'
  printf 'cargo-fake\t1.2.3\tlinux-x86_64\t%s\t%s/fake.tar.gz\n' "$good" "$url"
  printf 'cargo-fake\t1.2.3\tlinux-aarch64\t%s\t%s/fake.tar.gz\n' "$bad" "$url"
  printf 'rawtool\t1.2.3\tlinux-x86_64\t%s\t%s/rawtool-linux\n' "$rawsum" "$url"
} > "$ROOT/sut/prebuilt.tsv"

HOME_DIR=$ROOT/home REC=$ROOT/rec LOG=$ROOT/log GHPATH=$ROOT/ghpath GHOUT=$ROOT/ghout STATE=$ROOT/state
reset() { # 状態のファイル（空白区切り）
  rm -rf "$HOME_DIR" "$STATE"
  mkdir -p "$HOME_DIR/.cargo/bin" "$STATE" || exit 2
  local f
  for f in ${1:-}; do : > "$STATE/$f"; done
}
run() { # 環境変数の代入...
  : > "$REC"; : > "$GHPATH"; : > "$GHOUT"
  env -i PATH="$ROOT/fake:/usr/bin:/bin" HOME="$HOME_DIR" REC="$REC" STATE="$STATE" DIST="$ROOT/dist" \
    GITHUB_PATH="$GHPATH" GITHUB_OUTPUT="$GHOUT" "$@" "$SUT_BASH" "$ROOT/sut/install.sh" > "$LOG" 2>&1
  RC=$?
}
shared() { (cd "$HOME_DIR/.cargo/bin" && ls -A); }
INST=$HOME_DIR/.local/share/cargo-tool-install

# ---- 配布バイナリ ----
reset
run TOOL=cargo-fake VERSION=1.2.3
expect "配布: 終了コード" "$RC" 0
expect "配布: ビルドしない" "$(cat "$REC")" "curl $url/fake.tar.gz"
expect "配布: 版ごとのディレクトリ" "$([ -x "$INST/cargo-fake/1.2.3-linux-x86_64/cargo-fake" ] && echo yes)" yes
expect "配布: 共有の CARGO_HOME/bin を書き換えない" "$(shared)" ""
expect "配布: PATH は版のディレクトリが最後（最優先）" "$(cat "$GHPATH")" "$HOME_DIR/.cargo/bin
$INST/cargo-fake/1.2.3-linux-x86_64"
expect "配布: output" "$(cat "$GHOUT")" "install-dir=$INST/cargo-fake/1.2.3-linux-x86_64"
run TOOL=cargo-fake VERSION=1.2.3
expect "配布: 2 回目は取得しない" "$RC:$(cat "$REC")" "0:"
expect "配布: 2 回目も PATH に足す" "$(grep -c '1.2.3-linux-x86_64$' "$GHPATH")" 1
expect "配布: 一時ディレクトリを残さない" "$(find "$INST/cargo-fake" -name '.tmp-*' | grep -c .)" 0

printf '#!/bin/sh\necho "cargo-fake 9.9.9"\n' > "$INST/cargo-fake/1.2.3-linux-x86_64/cargo-fake"
run TOOL=cargo-fake VERSION=1.2.3
expect "壊れた配置は置き直す" "$RC:$(cat "$REC")" "0:curl $url/fake.tar.gz"

reset
printf '#!/bin/sh\necho "cargo-fake 0.1.0"\n' > "$HOME_DIR/.cargo/bin/cargo-fake"
chmod +x "$HOME_DIR/.cargo/bin/cargo-fake"
run TOOL=cargo-fake VERSION=1.2.3 PATH="$HOME_DIR/.cargo/bin:$ROOT/fake:/usr/bin:/bin"
expect "共有の bin に別の版があっても版のディレクトリが勝つ" "$RC" 0
expect "共有の bin の別の版は残る" "$("$HOME_DIR/.cargo/bin/cargo-fake")" "cargo-fake 0.1.0"
expect "PATH に共有の bin があれば足し直さない" "$(cat "$GHPATH")" "$INST/cargo-fake/1.2.3-linux-x86_64"

reset
printf '#!/bin/sh\necho "cargo-fake 1.2.3"\n' > "$HOME_DIR/.cargo/bin/cargo-fake"
chmod +x "$HOME_DIR/.cargo/bin/cargo-fake"
run TOOL=cargo-fake VERSION=1.2.3 PATH="$HOME_DIR/.cargo/bin:$ROOT/fake:/usr/bin:/bin"
expect "導入済みなら何もしない" "$RC:$(cat "$REC"):$(cat "$GHPATH")" "0::"

reset
run TOOL=rawtool VERSION=1.2.3
expect "単体のバイナリ" "$RC:$("$INST/rawtool/1.2.3-linux-x86_64/rawtool")" "0:rawtool 1.2.3"

# ---- 失敗は止める（ソースビルドへ落とさない） ----
reset
run TOOL=cargo-fake VERSION=1.2.3 FAKE_ARCH=aarch64
expect "SHA256 の不一致で失敗" "$RC:$(grep -c '^::error::SHA256 が一致しません' "$LOG")" "1:1"
expect "SHA256 の不一致でビルドも配置もしない" "$(grep -c '^cargo' "$REC"):$(find "$INST" -type f | grep -c .):$(cat "$GHPATH")" "0:0:"
reset
run TOOL=cargo-fake VERSION=1.2.3 CURL_FAIL=1
expect "取得の失敗で止まる" "$([ "$RC" != 0 ] && echo ng):$(grep -c '^cargo' "$REC"):$(cat "$GHPATH")" "ng:0:"

# ---- 配布の定義が無い組はソースビルド ----
BUILD='cargo[] install --locked --root cargo-fake@1.2.3'
reset
run TOOL=cargo-fake VERSION=1.2.3 FAKE_OS=Darwin FAKE_ARCH=arm64
expect "定義の無い platform はビルド" "$RC:$(cat "$REC")" "0:$BUILD"
expect "ビルドも版のディレクトリへ" "$([ -x "$INST/cargo-fake/1.2.3-macos-aarch64/cargo-fake" ] && echo yes):$(shared)" "yes:"
reset
run TOOL=cargo-fake VERSION=2.0.0
expect "定義の無い版はビルド" "$RC:$(cat "$REC")" "0:cargo[] install --locked --root cargo-fake@2.0.0"
reset
run TOOL=cargo-fake VERSION=2.0.0 BUILT_VERSION=1.9.9
expect "ビルドした版が違えば失敗" "$RC:$(grep -c '^::error::インストール後の' "$LOG"):$(cat "$GHPATH")" "1:1:"

# build-toolchain: 導入済みの stable は更新せず、無いときだけ導入する
BUILD='cargo[stable] install --locked --root cargo-fake@1.2.3'
build_case() { # 名前 状態 cargo install の失敗（空か 1）
  reset "$2"
  run TOOL=cargo-fake VERSION=1.2.3 FAKE_OS=Darwin BUILD_TOOLCHAIN=stable BUILD_FAIL="${3:-}"
}
reset
printf '#!/bin/sh\necho "cargo-fake 1.2.3"\n' > "$HOME_DIR/.cargo/bin/cargo-fake"
chmod +x "$HOME_DIR/.cargo/bin/cargo-fake"
run TOOL=cargo-fake VERSION=1.2.3 BUILD_TOOLCHAIN=stable PATH="$HOME_DIR/.cargo/bin:$ROOT/fake:/usr/bin:/bin"
expect "cargo-deny が導入済みなら rustup を呼ばない" "$RC:$(cat "$REC")" "0:"
build_case "導入済みの stable は更新しない" "stable"
expect "導入済みの stable は更新しない" "$RC:$(cat "$REC")" "0:rustup run stable rustc --version
rustup run stable cargo --version
$BUILD"
build_case "stable なし" ""
expect "stable が無ければ導入する" "$RC:$(cat "$REC")" "0:rustup run stable rustc --version
rustup toolchain install stable --profile minimal
rustup run stable rustc --version
$BUILD"
build_case "cargo の無い stable" "stable no-cargo"
expect "cargo が動かなければ導入する" "$RC:$(grep -c '^rustup toolchain install stable --profile minimal$' "$REC")" "0:1"
build_case "stable の導入失敗" "install-fails"
expect "stable の導入に失敗したらビルドしない" "$RC:$(grep -c '^cargo' "$REC")" "1:0"
build_case "ビルド失敗" "stable" 1
expect "cargo install の失敗で止まる" "$RC:$(grep -c '^::error::cargo-fake のインストールに失敗しました' "$LOG")" "1:1"
expect "失敗しても stable を更新しない" "$(grep -c 'toolchain install' "$REC")" 0

# 呼び出し側の RUSTUP_TOOLCHAIN はビルド後の版の確認にも残す
reset "stable"
run TOOL=cargo-fake VERSION=1.2.3 FAKE_OS=Darwin RUSTUP_TOOLCHAIN=pinned NEED_TC=pinned
expect "呼び出し側の toolchain を残す" "$RC:$(cat "$REC")" "0:cargo[pinned] install --locked --root cargo-fake@1.2.3"
reset "stable"
run TOOL=cargo-fake VERSION=1.2.3 FAKE_OS=Darwin RUSTUP_TOOLCHAIN=pinned NEED_TC=pinned BUILD_TOOLCHAIN=stable
expect "build-toolchain はビルドにだけ効く" "$RC:$(grep -c '^cargo\[stable\] install' "$REC")" "0:1"

# ---- 入力の検証 ----
input_case() { # 名前 代入...
  local name=$1
  shift
  reset
  run "$@"
  expect "不正な入力: $name" "$RC:$(cat "$REC"):$(grep -c '^::warning::' "$LOG")" "1::0"
}
input_case "tool が空" TOOL= VERSION=1.2.3
input_case "tool にパス" TOOL=../x VERSION=1.2.3
input_case "tool に改行" TOOL=$'a\n::warning::x' VERSION=1.2.3
input_case "version が 2 要素" TOOL=cargo-fake VERSION=1.2
input_case "version に改行" TOOL=cargo-fake VERSION=$'1.2.3\n::warning::x'
input_case "binary-name にパス" TOOL=cargo-fake VERSION=1.2.3 BINARY_NAME=a/b
input_case "build-toolchain が - 始まり" TOOL=cargo-fake VERSION=1.2.3 BUILD_TOOLCHAIN=-x

if command -v shellcheck > /dev/null 2>&1; then
  if shellcheck "$SUT" "${BASH_SOURCE[0]}" > "$LOG" 2>&1; then ok; else ng "shellcheck"; cat "$LOG"; fi
else
  skip=$((skip + 1))
fi

printf 'bash=%s pass=%s fail=%s skip=%s\n' "$("$SUT_BASH" -c 'echo $BASH_VERSION')" "$pass" "$fail" "$skip"
[ "$fail" = 0 ]
