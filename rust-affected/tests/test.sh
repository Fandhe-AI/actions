#!/usr/bin/env bash
# affected.sh を検査する。使い方: test.sh <検査対象の bash> <affected.sh>
# cases-json.inc・cases-lock.inc・cases-feature.inc は偽の cargo が返す固定の JSON、cases-cargo.inc は実際の cargo workspace を使う（--offline）。
# cargo の無い環境では RUST_AFFECTED_TEST_NO_CARGO=1 を明示したときだけ後者を省く（黙って省かない）。
set -uo pipefail
SUT_BASH=$(command -v -- "$1") || exit 2
SUT=$(cd "$(dirname -- "$2")" && pwd)/$(basename -- "$2")
HERE=$(cd "$(dirname -- "$0")" && pwd)
NO_CARGO=${RUST_AFFECTED_TEST_NO_CARGO:-0}
ROOT=$(mktemp -d "${TMPDIR:-/tmp}/ra-test.XXXXXX") || exit 2
trap 'rm -rf "$ROOT"' EXIT
ROOT=$(cd "$ROOT" && pwd -P) || exit 2
for name in $(compgen -e); do
  case "$name" in GIT_* | CARGO | CARGO_* | RUSTC* | RUSTFLAGS | RUSTDOC* | RUSTUP_TOOLCHAIN | RUSTUP_AUTO_INSTALL | MAX_PERCENT | MANIFEST_PATH) unset "$name" ;; esac
done
# 呼び出し元の cargo の設定と、~/.jq・~/.gitconfig が検査に効かないようにする（toolchain は RUSTUP_HOME のものを使う）
# RUSTUP_HOME が無ければ rustup の既定の場所（HOME/.rustup）にあり、既定の toolchain が入っている前提。rustup でない cargo では使われない
export RUSTUP_HOME=${RUSTUP_HOME:-$HOME/.rustup}
mkdir -p "$ROOT/home" "$ROOT/cargo-home" || exit 2
export HOME=$ROOT/home CARGO_HOME=$ROOT/cargo-home
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
# 以降でこれらを変えるので、実物の場所を先に控える
REAL_PATH=$PATH
for name in git jq; do
  command -v "$name" > /dev/null || { echo "$name が無い" >&2; exit 2; }
done
[ "$NO_CARGO" = 1 ] || command -v cargo > /dev/null || { echo "cargo が無い" >&2; exit 2; }
export CARGO_NET_OFFLINE=true RUSTUP_AUTO_INSTALL=0 RUSTUP_DIST_SERVER=http://127.0.0.1:9 CARGO_TARGET_DIR=$ROOT/target CARGO_TERM_COLOR=never

n=0 pass=0 fail=0
ok() { pass=$((pass + 1)); }
ng() { fail=$((fail + 1)); printf 'FAIL %s\n' "$*"; }

# 検査ごとに作り直す空のリポジトリ
new_repo() {
  n=$((n + 1))
  R=$ROOT/r$n
  git init -q "$R" || exit 2
  cd "$R" || exit 2
  MANIFEST=Cargo.toml PERCENT=100 TEST_PATH=$REAL_PATH
  RT=$ROOT/rt$n
  mkdir -p "$RT" || exit 2
}

# 変更ファイルの一覧を作る（引数 1 つが 1 行）
changed() {
  LIST=$ROOT/list$n
  printf '%s\n' "$@" > "$LIST" || exit 2
}

run_sut() {
  ERR=$ROOT/err
  OUT=$(PATH=$TEST_PATH CODE_FILES=$LIST MANIFEST_PATH=$MANIFEST MAX_PERCENT=$PERCENT RUNNER_TEMP=$RT \
    "$SUT_BASH" "$SUT" 2> "$ERR")
  RC=$?
  SCOPE=$(sed -n 's/^scope=//p' <<< "$OUT")
  REASON=$(sed -n 's/^reason=//p' <<< "$OUT")
  COUNTS=$(sed -n 's/^affected-count=//p' <<< "$OUT")/$(sed -n 's/^member-count=//p' <<< "$OUT")
}

# 終了コード 0・出力は決まった 4 行だけ・エラー出力なし・一時ファイルが残らない、を毎回確かめる
shape_ok() {
  local lines
  lines=$(cut -d= -f1 <<< "$OUT" | tr '\n' ' ')
  [ "$RC" = 0 ] && [ "$lines" = "scope reason affected-count member-count " ] && [ ! -s "$ERR" ] &&
    [ -z "$(ls -A "$RT" 2> /dev/null)" ]
}

scoped() { # 名前 scope [件数]
  run_sut
  if shape_ok && [ "$REASON" = scoped ] && [ "$SCOPE" = "$2" ] && { [ "$#" -lt 3 ] || [ "$COUNTS" = "$3" ]; }; then
    ok
  else
    ng "$1: rc=$RC reason=$REASON scope=[$SCOPE] counts=$COUNTS err=$(cat "$ERR")"
  fi
}

full() { # 名前 理由 [件数]
  run_sut
  if shape_ok && [ "$REASON" = "$2" ] && [ -z "$SCOPE" ] && [ "$COUNTS" = "${3:-/}" ]; then
    ok
  else
    ng "$1: rc=$RC reason=$REASON scope=[$SCOPE] counts=$COUNTS err=$(cat "$ERR")"
  fi
}

# shellcheck source=/dev/null
. "${HERE}/cases-json.inc"
# shellcheck source=/dev/null
. "${HERE}/cases-lock.inc"
# shellcheck source=/dev/null
. "${HERE}/cases-feature.inc"
if [ "$NO_CARGO" = 1 ]; then
  echo "cargo を使う検査を省いた（RUST_AFFECTED_TEST_NO_CARGO=1）"
else
  # shellcheck source=/dev/null
  . "${HERE}/cases-cargo.inc"
fi
# shellcheck disable=SC2016 # 検査対象の bash に展開させる
printf 'bash=%s jq=%s pass=%s fail=%s\n' "$("$SUT_BASH" -c 'echo $BASH_VERSION')" "$(jq --version)" "$pass" "$fail"
[ "$fail" = 0 ]
