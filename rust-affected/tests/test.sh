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
  case "$name" in GIT_* | CARGO | CARGO_* | RUSTC* | RUSTFLAGS | RUSTDOC* | RUSTUP_TOOLCHAIN | RUSTUP_AUTO_INSTALL | MAX_PERCENT | MANIFEST_PATH | QUOTING_STYLE | CLICOLOR | CLICOLOR_FORCE | LS_COLORS) unset "$name" ;; esac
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
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
export CARGO_NET_OFFLINE=true RUSTUP_AUTO_INSTALL=0 RUSTUP_DIST_SERVER=http://127.0.0.1:9 CARGO_TARGET_DIR=$ROOT/target CARGO_TERM_COLOR=never

n=0 pass=0 fail=0 HIST_N=0
# 各検査ファイルの件数の下限（検査を足したら上げる。減ったら失敗にする）。環境（rustup の有無など）で件数が変わる
# 検査があるので、macOS と Linux の少ないほうに合わせる
MIN_JSON=923 MIN_LOCK=189 MIN_FEATURE=63 MIN_CARGO=137
ok() { pass=$((pass + 1)); }
ng() { fail=$((fail + 1)); printf 'FAIL %s\n' "$*"; }

# 検査ごとに作り直す空のリポジトリ
new_repo() {
  n=$((n + 1))
  R=$ROOT/r$n
  git init -q "$R" || exit 2
  cd "$R" || exit 2
  MANIFEST=Cargo.toml PERCENT=100 FEAT="" TEST_PATH=$REAL_PATH
  EVENT=pull_request HIST=auto HIST_KEY="" SKIPPED="" DIFF_LINKS="" DIFF_GITLINKS="" DIFF_NEWLINKS="" EXP_FORCE="" PRH_FORCE="" QSTYLE="" QCOLOR=""
  RT=$ROOT/rt$n
  mkdir -p "$RT" || exit 2
}

# 変更ファイルの一覧を作る（引数 1 つが 1 行）
changed() {
  LIST=$ROOT/list$n
  printf '%s\n' "$@" > "$LIST" || exit 2
}

# 判定の基準になる履歴（テストマージコミット）を作り、EVENT_NAME・EXPECTED_SHA・PR_HEAD_SHA を渡す。
# 作業ツリーとインデックスには触れず、HEAD だけを付け替える。差分は「一覧の各パス」と SKIPPED（skip-globs で除外された
# 変更の代わり）の変更で、DIFF_LINKS は通常ファイルから symlink への変更（T）、DIFF_GITLINKS は submodule の追加（A）。
# DIFF_NEWLINKS は symlink の追加（A）。HIST=manual のテストは EXP と PRH を自分で決める。作れないパス（一覧の検証で先に止まるもの）は基準を作らない
ensure_hist() {
  local key p blob_a blob_b blob_l base_tree head_tree base pr merge idx
  export EVENT_NAME=$EVENT
  if [ "$HIST" = manual ]; then
    export EXPECTED_SHA=$EXP PR_HEAD_SHA=$PRH
    return 0
  fi
  key="$R|$(if [ -f "${LIST:-}" ]; then cksum < "$LIST"; fi)|$SKIPPED|$DIFF_LINKS|$DIFF_GITLINKS|$DIFF_NEWLINKS"
  if [ "$key" != "$HIST_KEY" ]; then
    HIST_KEY=$key EXP="" PRH="" HIST_N=$((HIST_N + 1))
    blob_a=$(printf a | git -C "$R" hash-object -w --stdin 2> /dev/null) &&
      blob_b=$(printf b | git -C "$R" hash-object -w --stdin 2> /dev/null) &&
      blob_l=$(printf target | git -C "$R" hash-object -w --stdin 2> /dev/null) && {
      {
        if [ -f "${LIST:-}" ]; then cat < "$LIST"; echo; fi
        printf '%s\n' "$SKIPPED"
      } > "$ROOT/hist-paths"
      idx=$ROOT/hist-index.$HIST_N.base
      { while IFS= read -r p; do [ -z "$p" ] || printf '100644 %s\t%s\0' "$blob_a" "$p"; done < "$ROOT/hist-paths"
        while IFS= read -r p; do [ -z "$p" ] || printf '100644 %s\t%s\0' "$blob_a" "$p"; done <<< "$DIFF_LINKS"; } |
        GIT_INDEX_FILE=$idx git -C "$R" update-index -z --add --index-info 2> /dev/null &&
        base_tree=$(GIT_INDEX_FILE=$idx git -C "$R" write-tree 2> /dev/null) && idx=$ROOT/hist-index.$HIST_N.head &&
        { while IFS= read -r p; do [ -z "$p" ] || printf '100644 %s\t%s\0' "$blob_b" "$p"; done < "$ROOT/hist-paths"
          while IFS= read -r p; do [ -z "$p" ] || printf '120000 %s\t%s\0' "$blob_l" "$p"; done <<< "$DIFF_LINKS"
          while IFS= read -r p; do [ -z "$p" ] || printf '160000 %s\t%s\0' "$blob_l" "$p"; done <<< "$DIFF_GITLINKS"
          while IFS= read -r p; do [ -z "$p" ] || printf '120000 %s\t%s\0' "$blob_l" "$p"; done <<< "$DIFF_NEWLINKS"; } |
        GIT_INDEX_FILE=$idx git -C "$R" update-index -z --add --index-info 2> /dev/null &&
        head_tree=$(GIT_INDEX_FILE=$idx git -C "$R" write-tree 2> /dev/null) &&
        base=$(git -C "$R" commit-tree -m base "$base_tree" 2> /dev/null) &&
        pr=$(git -C "$R" commit-tree -m pr -p "$base" "$head_tree" 2> /dev/null) &&
        merge=$(git -C "$R" commit-tree -m merge -p "$base" -p "$pr" "$head_tree" 2> /dev/null) &&
        git -C "$R" update-ref --no-deref HEAD "$merge" 2> /dev/null && EXP=$merge PRH=$pr
    }
  fi
  export EXPECTED_SHA=${EXP_FORCE:-$EXP} PR_HEAD_SHA=${PRH_FORCE:-$PRH}
}

# QSTYLE が空でなければ、検査対象にだけ QUOTING_STYLE として渡す（GNU ls が名前を引用して出す設定）。QCOLOR が
# 空でなければ、ls に色を付けさせる設定（BSD の CLICOLOR・CLICOLOR_FORCE、GNU の LS_COLORS）を渡す
run_sut() {
  ERR=$ROOT/err
  ensure_hist
  OUT=$([ -z "$QSTYLE" ] || export QUOTING_STYLE=$QSTYLE
    [ -z "$QCOLOR" ] || export CLICOLOR=1 CLICOLOR_FORCE=1 LS_COLORS='di=01;34:fi=01;32'
    PATH=$TEST_PATH CODE_FILES=$LIST MANIFEST_PATH=$MANIFEST MAX_PERCENT=$PERCENT FEATURE_ARGS=$FEAT RUNNER_TEMP=$RT \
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

# 検査ファイルを読み込む。無い・途中で止まった（構文エラーなど。各ファイルの最後の行で INC_END を自分の名前にする）・
# 検査の件数が下限に満たない、のどれかならテスト全体を失敗にする（読み込みの失敗で fail が増えないまま通らないように）
load() { # 名前 件数の下限
  local before=$((pass + fail))
  INC_END=""
  [ -f "${HERE}/$1.inc" ] || { echo "検査ファイルが無い: $1" >&2; exit 2; }
  # shellcheck source=/dev/null
  . "${HERE}/$1.inc"
  [ "$INC_END" = "$1" ] || { echo "検査ファイルを最後まで読めていない: $1" >&2; exit 2; }
  [ "$((pass + fail - before))" -ge "$2" ] || { echo "検査の件数が足りない: $1 $((pass + fail - before)) < $2" >&2; exit 2; }
  printf '%s: %s 件\n' "$1" "$((pass + fail - before))"
  cd "$ROOT" || exit 2
}
load cases-json "$MIN_JSON"
load cases-lock "$MIN_LOCK"
load cases-feature "$MIN_FEATURE"
if [ "$NO_CARGO" = 1 ]; then
  echo "cargo を使う検査を省いた（RUST_AFFECTED_TEST_NO_CARGO=1）"
else
  load cases-cargo "$MIN_CARGO"
fi
# shellcheck disable=SC2016 # 検査対象の bash に展開させる
printf 'bash=%s jq=%s pass=%s fail=%s\n' "$("$SUT_BASH" -c 'echo $BASH_VERSION')" "$(jq --version)" "$pass" "$fail"
[ "$fail" = 0 ] && [ "$pass" -gt 0 ]
