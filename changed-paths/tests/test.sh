#!/usr/bin/env bash
# changed-paths.sh を実際の git 履歴で検査する。使い方: test.sh <検査対象の bash> <changed-paths.sh>
set -uo pipefail
# 読み取り権限を外して失敗を再現するテストがあり、root では権限を無視して読めてしまう
if [ "$(id -u)" = 0 ]; then
  echo "root では実行できない（chmod による読み取り失敗を再現できない）。一般ユーザーで実行する" >&2
  exit 2
fi
SUT_BASH=$1
# 各テストは一時リポジトリへ cd するので、検査対象と読み込むファイルは絶対パスにしておく
SUT=$(cd "$(dirname -- "$2")" && pwd)/$(basename -- "$2")
HERE=$(cd "$(dirname -- "$0")" && pwd)
ROOT=$(mktemp -d "${TMPDIR:-/tmp}/cp-test.XXXXXX") || exit 2
[ -d "$ROOT" ] || exit 2
trap 'rm -rf "$ROOT"' EXIT
# 各テストは cd するので、相対の TMPDIR でも以降のパスが解決できるよう絶対パスにする
ROOT=$(cd "$ROOT" && pwd -P) || exit 2
# 呼び出し元の GIT_*（GIT_TEMPLATE_DIR・GIT_CONFIG_COUNT など）がフィクスチャの作成に効かないようにする
for name in $(compgen -e); do
  case "$name" in GIT_*) unset "$name" ;; esac
done
GIT_BIN=$(command -v git) || exit 2
# ラッパーへ埋め込むので、引用の要らない絶対パスに限る（相対・名前だけだとラッパー自身を再帰で呼ぶ）
[[ "$GIT_BIN" =~ ^/[A-Za-z0-9._/+-]+$ ]] || { echo "git のパスを扱えない: $GIT_BIN" >&2; exit 2; }
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_ATTR_NOSYSTEM=1
# 検査対象は起動時に GIT_* を消すので、上の隔離はテスト対象の中の git には届かない。実 git を呼ぶ直前に
# システム・グローバルの設定と属性を隔離するラッパーを PATH の先頭に置き、以降の git（偽の git が呼ぶ先を含む）は
# すべてこれを通す。検査対象から呼ばれたとき（CP_TEST_SUT=1）は、検査対象が自分で設定するもの以外の
# GIT_* が残っていれば記録し、run_sut が失敗にする（起動時の GIT_* の初期化の検証）
mkdir -p "$ROOT/bin" || exit 2
{
  printf '#!/bin/sh\n'
  printf 'if [ "${CP_TEST_SUT:-}" = 1 ]; then\n'
  printf '  env | grep "^GIT_" | grep -v -e "^GIT_NO_REPLACE_OBJECTS=" -e "^GIT_GRAFT_FILE=" -e "^GIT_INDEX_FILE=" >> "$CP_TEST_LEAK"\n'
  printf 'fi\n'
  printf 'GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_ATTR_NOSYSTEM=1\n'
  printf 'export GIT_CONFIG_NOSYSTEM GIT_CONFIG_GLOBAL GIT_ATTR_NOSYSTEM\n'
  printf 'exec "%s" "$@"\n' "$GIT_BIN"
} > "$ROOT/bin/git" || exit 2
chmod +x "$ROOT/bin/git" || exit 2
REAL_GIT=$ROOT/bin/git
export PATH="$ROOT/bin:$PATH"
export HOME=$ROOT/home XDG_CONFIG_HOME=$ROOT/xdg
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid

DEFAULT_SKIP=$'.agents/**\n.claude/**\nskills-lock.json\nCLAUDE.md\nAGENTS.md'
DEFAULT_ALWAYS=$'.claude/hooks/**\n.claude/settings*.json'
n=0 pass=0 fail=0
SKIP=$DEFAULT_SKIP ALWAYS=$DEFAULT_ALWAYS EVENT=pull_request EXP="" PRH="" TEST_PATH=$PATH

new_repo() {
  n=$((n + 1))
  R=$ROOT/r$n
  # 準備の失敗は検査の失敗と区別できないので、その場でテスト全体を止める
  "$REAL_GIT" init -q -b main "$R" || exit 2
  cd "$R" || exit 2
  mkdir -p src .claude/hooks .agents/s docs a/x/y || exit 2
  { echo code > src/a.rs && echo doc > .claude/a.md && echo doc > .agents/s/b.md && echo doc > CLAUDE.md &&
    echo doc > docs/CLAUDE.md && echo '{}' > skills-lock.json && echo hook > .claude/hooks/h.sh &&
    echo s > .claude/settings.json; } || exit 2
  git add -A || exit 2
  git commit -qm base || exit 2
  BASE=$(git rev-parse HEAD) || exit 2
  git checkout -q -b pr || exit 2
  SKIP=$DEFAULT_SKIP ALWAYS=$DEFAULT_ALWAYS EVENT=pull_request TEST_PATH=$PATH
}

commit_merge() {
  if [ "${1:-add}" = index ]; then
    # 作業ツリーに作れないパス（gitlink・不正な UTF-8）は index だけで merge commit を作る
    git commit -q --allow-empty -m change || exit 2
    PR=$(git rev-parse HEAD) || exit 2
    MERGE=$(git commit-tree "$(git rev-parse "HEAD^{tree}")" -p "$BASE" -p "$PR" -m merge) || exit 2
    git update-ref --no-deref HEAD "$MERGE" || exit 2
    # 作れるパスは作業ツリーへ書き出して HEAD と揃える（作れないパスの期待値は unsafe-* で先に決まる）
    git checkout-index -a -f 2> /dev/null || true
    EXP=$MERGE PRH=$PR
    return
  fi
  git add -A || exit 2
  git commit -q --allow-empty -m change || exit 2
  PR=$(git rev-parse HEAD) || exit 2
  git checkout -q --detach "$BASE" || exit 2
  git merge -q --no-ff --no-edit "$PR" || exit 2
  MERGE=$(git rev-parse HEAD) || exit 2
  EXP=$MERGE PRH=$PR
}

run_sut() {
  OUT=$ROOT/out.$n.$((pass + fail))
  TMPD=$ROOT/tmp.$n.$((pass + fail))
  : > "$OUT" || exit 2
  mkdir -p "$TMPD" || exit 2
  LEAK=$ROOT/leak.$n.$((pass + fail))
  : > "$LEAK" || exit 2
  LOG=$(PATH=$TEST_PATH GITHUB_OUTPUT=$OUT RUNNER_TEMP=${RT_OVERRIDE-$TMPD} SKIP_GLOBS=$SKIP ALWAYS_RUN_GLOBS=$ALWAYS \
    EVENT_NAME=$EVENT EXPECTED_SHA=$EXP PR_HEAD_SHA=$PRH CP_TEST_SUT=1 CP_TEST_LEAK=$LEAK "$SUT_BASH" "$SUT" 2>&1)
  RC=$?
  RUN=$(sed -n 's/^run=//p' "$OUT")
  # 検査対象の git に GIT_* が残っていたら、期待値と一致しない値にして失敗させる
  if [ -s "$LEAK" ]; then RUN="git-env-leak:$(cut -d= -f1 "$LEAK" | sort -u | tr '\n' ' ')"; fi
  REASON=$(sed -n 's/^reason=//p' "$OUT")
  FILES=$(sed -n 's/^code-files=//p' "$OUT")
}

check() { # name run reason [期待する code-files の中身（改行区切り）]
  local name=$1 want_run=$2 want_reason=$3 ok=1 got
  run_sut
  [ "$RC" = 0 ] && [ "$RUN" = "$want_run" ] && [ "$REASON" = "$want_reason" ] || ok=0
  # 一覧を返すのは non-skip-path だけ。それ以外は出力値そのものが空であることを確かめる（存在しない
  # ファイルや空のファイルを指していても、中身の比較だけでは空の一覧と区別できない）
  if [ "$want_reason" = "non-skip-path" ]; then
    case "$FILES" in "${RT_OVERRIDE-$TMPD}"/changed-paths.*) ;; *) ok=0 ;; esac
    if [ -f "$FILES" ] && ! [ -L "$FILES" ]; then got=$(sort "$FILES"); else ok=0 got=""; fi
    if [ "$#" -ge 4 ]; then [ "$got" = "$4" ] || ok=0; fi
  elif [ -n "$FILES" ]; then
    ok=0
  fi
  if compgen -G "$TMPD/*changed-paths-diff*" > /dev/null; then ok=0; fi
  if [ "$want_reason" != "non-skip-path" ] && compgen -G "$TMPD/changed-paths.*" > /dev/null; then ok=0; fi
  if [ "$ok" = 1 ]; then
    pass=$((pass + 1))
  else
    fail=$((fail + 1))
    printf 'FAIL %s: rc=%s run=%s reason=%s files=%s\n%s\n' "$name" "$RC" "$RUN" "$REASON" "$FILES" "$LOG"
  fi
}

# --- 基本
new_repo; echo x >> .claude/a.md; echo x >> .agents/s/b.md; echo x >> CLAUDE.md; commit_merge
check "skip のみ" false all-skip ""
new_repo; echo x >> src/a.rs; commit_merge
check "コード" true non-skip-path "src/a.rs"
new_repo; echo x >> src/a.rs; echo x >> .claude/a.md; echo y > docs/n.md; commit_merge
check "混在は skip 外だけ一覧" true non-skip-path $'docs/n.md\nsrc/a.rs'
new_repo; git rm -q .claude/a.md; commit_merge
check "skip の削除" false all-skip ""
new_repo; git rm -q src/a.rs; commit_merge
check "コードの削除" true non-skip-path "src/a.rs"
new_repo; git mv src/a.rs .claude/moved.rs; commit_merge
check "コードを skip へ改名" true non-skip-path "src/a.rs"
new_repo; git mv .claude/a.md src/a.md; commit_merge
check "skip をコードへ改名" true non-skip-path "src/a.md"
new_repo; chmod +x .claude/a.md; commit_merge
check "skip のモード変更" false all-skip ""
new_repo; commit_merge
check "変更 0 件" true no-changes
new_repo; echo x >> docs/CLAUDE.md; commit_merge
check "root 限定の glob は下の階層に効かない" true non-skip-path "docs/CLAUDE.md"

# --- 常時実行
new_repo; mkdir -p .github/workflows; echo x > .github/workflows/c.yml; commit_merge
SKIP=$'.github/**\n.claude/**'; check "組み込みは skip-globs で上書き不可" true always-run-path
new_repo; echo '[x]' > .gitmodules; commit_merge
SKIP=$'.gitmodules\n.claude/**'; check ".gitmodules" true always-run-path
new_repo; echo x >> .claude/hooks/h.sh; commit_merge
check "always-run の hooks" true always-run-path
new_repo; echo x >> .claude/settings.json; commit_merge
check "always-run の settings" true always-run-path
new_repo; echo x >> .claude/settings.local.json; commit_merge
check "always-run の settings.local" true always-run-path
new_repo; echo x >> src/a.rs; mkdir -p .github; echo x > .github/z; commit_merge
check "一覧の途中で常時実行に当たると一覧は空" true always-run-path

# --- 種別の変更
new_repo; rm .claude/a.md; ln -s ../src/a.rs .claude/a.md; commit_merge
check "type change" true type-change
new_repo; git update-index --add --cacheinfo "160000,$BASE,.claude/sub"; git commit -qm sub; commit_merge index
check "gitlink の追加" true gitlink-change
new_repo; git update-index --add --cacheinfo "160000,$BASE,.claude/sub"; git commit -qm sub; BASE=$(git rev-parse HEAD); git update-index --cacheinfo "160000,$(git rev-parse HEAD),.claude/sub"; commit_merge index
check "gitlink の変更（M）" false all-skip ""
new_repo; git update-index --add --cacheinfo "160000,$BASE,.claude/sub"; git commit -qm sub; BASE=$(git rev-parse HEAD); git update-index --force-remove .claude/sub; git commit -qm rm; commit_merge
check "gitlink の削除" true gitlink-change

# --- 差分の基準
new_repo; echo x >> .claude/a.md; commit_merge
EVENT=push; check "push" true not-pull-request
EVENT=schedule; check "schedule" true not-pull-request
EVENT=workflow_dispatch; check "dispatch" true not-pull-request
EVENT=merge_group; check "merge_group" true not-pull-request
EVENT=pull_request_target; check "pull_request_target" true not-pull-request
EVENT=pull_request
SAVE=$EXP; EXP=$BASE; check "HEAD と github.sha が不一致" true unverified-diff; EXP=""; check "github.sha が空" true unverified-diff; EXP=$SAVE
SAVE=$PRH; PRH=$BASE; check "HEAD^2 と PR head が不一致" true unverified-diff; PRH="x"; check "PR head が不正" true unverified-diff; PRH=$SAVE
new_repo; echo x >> .claude/a.md; git add -A; git commit -qm c; EXP=$(git rev-parse HEAD) PRH=$EXP
check "親が 1 つ" true unverified-diff
new_repo; echo x >> .claude/a.md; git add -A; git commit -qm c; P1=$(git rev-parse HEAD); git checkout -q -b p2 "$BASE"; echo y >> .agents/s/b.md; git add -A; git commit -qm d; P2=$(git rev-parse HEAD); git checkout -q --detach "$BASE"; git merge -q --no-ff --no-edit "$P1" "$P2"; EXP=$(git rev-parse HEAD) PRH=$P1
check "親が 3 つ" true unverified-diff
new_repo; echo x >> .claude/a.md; commit_merge; git branch m; git clone -q --no-local --depth 1 --branch m "file://$R" "$R-d1" 2> /dev/null; cd "$R-d1" || exit 2
check "fetch-depth 1" true unverified-diff
new_repo; echo x >> .claude/a.md; commit_merge; git branch m; git clone -q --no-local --depth 2 --branch m "file://$R" "$R-d2" 2> /dev/null; cd "$R-d2" || exit 2
check "fetch-depth 2" false all-skip ""

# --- 特殊なパス
new_repo; printf x > ".claude/a"$'\n'"b.md"; commit_merge
check "改行入りのパス" true unsafe-path
new_repo; printf x > ".claude/a"$'\t'"b.md"; commit_merge
check "タブ入りのパス" true unsafe-path
new_repo; printf x > ".claude/a"$'\x7f'"b.md"; commit_merge
check "DEL 入りのパス" true unsafe-path
new_repo; printf x > ".claude/日本語 ファイル.md"; commit_merge
check "日本語と空白（skip）" true unsafe-path
new_repo; printf x > "src/日本語 ファイル.rs"; commit_merge
check "日本語と空白（コード）" true unsafe-path
new_repo; BLOB=$(printf x | git hash-object -w --stdin); git update-index --add --cacheinfo "100644,$BLOB,.claude/"$'\xff'".md"; commit_merge index
check "不正な UTF-8（skip）" true unsafe-path
new_repo; printf x > "-rf.md"; commit_merge
check "- で始まるパス" true non-skip-path "-rf.md"

# --- glob の意味
glob_case() { # 名前 glob パス 期待（skip=一致 / run=不一致）
  new_repo
  mkdir -p "$(dirname -- "$3")"
  echo x >> "$3"
  commit_merge
  SKIP=$2 ALWAYS=""
  if [ "$4" = skip ]; then check "glob: $1" false all-skip ""; else check "glob: $1" true non-skip-path "$3"; fi
}
glob_case "末尾 **" '.agents/**' .agents/s/deep/c.md skip
glob_case "末尾 ** は接頭辞だけの別名に効かない" '.agents/**' .agentsX/c.md run
glob_case "** はディレクトリ自身の名のファイルに効かない" 'zz/**' zz run
glob_case "先頭 **" '**/*.md' README.md skip
glob_case "先頭 ** の深い階層" '**/*.md' a/x/y/R.md skip
glob_case "中間 ** の 0 階層" 'a/**/b.md' a/b.md skip
glob_case "中間 ** の複数階層" 'a/**/b.md' a/x/y/b.md skip
glob_case "* は / をまたがない" 'a/*.md' a/x/b.md run
glob_case "? は 1 文字" 'a/?.md' a/b.md skip
glob_case "? は / に一致しない" 'a?b.md' a/b.md run
glob_case ". は文字どおり" 'ab.md' aXbYmd run
glob_case ". は文字どおり 2" 'a.b' aXb run
glob_case "+ は文字どおり" 'c++.md' c++.md skip
glob_case "+ は繰り返しにならない" 'c+.md' cc.md run
glob_case "全体一致に部分一致しない" 'b.md' xb.md run

# --- 不正な glob
for bad in '/abs' '!neg' '../up' 'a/../b' './a' 'a/./b' 'a//b' 'a/' '**' '*' '?' '*/*' '**/*' '**/**' 'a b' 'a**' '**a' '[ab]' '{a,b}' 'a|b' '(a)' '$x' 'a\b' 'あ'; do
  new_repo; echo x >> .claude/a.md; commit_merge
  SKIP=$'.claude/**\n'"$bad"; check "不正な skip-glob: $bad" true invalid-glob
  ALWAYS="$bad"; SKIP=$DEFAULT_SKIP; check "不正な always-glob: $bad" true invalid-glob
  ALWAYS=$DEFAULT_ALWAYS
done
new_repo; echo x >> .claude/a.md; commit_merge
SKIP=""; check "skip-globs が空" true invalid-glob
SKIP=$'# c\n\n   \n'; check "コメントと空行だけ" true invalid-glob
SKIP=$'  # c\r\n\r\n  .claude/**  \r\n'; check "CRLF・字下げ・コメント" false all-skip ""
SKIP=$DEFAULT_SKIP; ALWAYS=""; check "always-run が空" false all-skip ""

# --- 内部エラーは全体実行
new_repo; echo x >> .claude/a.md; commit_merge
RT_OVERRIDE=""; check "RUNNER_TEMP が空" true list-write-failed
RT_OVERRIDE=$ROOT/none; check "RUNNER_TEMP が無い" true list-write-failed
unset RT_OVERRIDE
FAKE=$ROOT/fake; mkdir -p "$FAKE"
fake_diff() {
  { printf '#!/bin/sh\nif [ "$1" = diff ]; then %s; fi\nexec "%s" "$@"\n' "$1" "$REAL_GIT"; } > "$FAKE/git"
  chmod +x "$FAKE/git"
  TEST_PATH=$FAKE:$PATH
}
fake_diff 'exit 1'; check "git diff 失敗" true diff-failed
fake_diff "printf ':100644 100644 a b M'; exit 0"; check "途中で切れた（meta）" true diff-failed
fake_diff "printf ':100644 100644 a b M\\0.claude/a.md'; exit 0"; check "途中で切れた（path）" true diff-failed
fake_diff "printf ':100644 100644 a b R100\\0.claude/a\\0.claude/b\\0'; exit 0"; check "想定外の status" true diff-failed
fake_diff "printf 'junk\\0.claude/a\\0'; exit 0"; check "想定外の行" true diff-failed
fake_diff "printf ':10064 100644 a b M\\0.claude/a\\0'; exit 0"; check "想定外の mode" true diff-failed
TEST_PATH=$PATH

# --- output が書けないときは step を失敗させる
new_repo; echo x >> .claude/a.md; commit_merge
LOG=$(GITHUB_OUTPUT=$ROOT/no/such RUNNER_TEMP=$ROOT SKIP_GLOBS=$SKIP ALWAYS_RUN_GLOBS='' EVENT_NAME=pull_request EXPECTED_SHA=$EXP PR_HEAD_SHA=$PRH "$SUT_BASH" "$SUT" 2>&1)
if [ "$?" != 0 ]; then pass=$((pass + 1)); else fail=$((fail + 1)); echo "FAIL output 書き込み失敗で成功した"; fi
LOG=$(env -u GITHUB_OUTPUT RUNNER_TEMP=$ROOT SKIP_GLOBS=$SKIP "$SUT_BASH" "$SUT" 2>&1)
if [ "$?" != 0 ]; then pass=$((pass + 1)); else fail=$((fail + 1)); echo "FAIL GITHUB_OUTPUT 無しで成功した"; fi

# --- ログにファイル名を出さない / git の設定に左右されない
new_repo; printf x > "src/secret-name.rs"; commit_merge
check "ログ確認の前提" true non-skip-path "src/secret-name.rs"
case "$LOG" in *secret-name*) fail=$((fail + 1)); echo "FAIL ログにファイル名が出た" ;; *) pass=$((pass + 1)) ;; esac
new_repo; git mv src/a.rs .claude/moved.rs; commit_merge
git config diff.renames copies; git config diff.ignoreSubmodules all; git config diff.external /bin/false; git config core.quotePath true
check "git の設定を無視する" true non-skip-path "src/a.rs"
new_repo; git update-index --add --cacheinfo "160000,$BASE,.claude/sub"; git commit -qm sub; commit_merge index
git config diff.ignoreSubmodules all
check "diff.ignoreSubmodules で gitlink を隠せない" true gitlink-change

. "${HERE}/cases-1.inc"

# --- 大きい差分
new_repo; mkdir -p .claude/many; for i in $(seq 1 3000); do echo x > ".claude/many/f$i.md"; done; commit_merge
START=$(date +%s); check "3000 ファイル" false all-skip ""; ELAPSED=$(($(date +%s) - START))
printf 'bash=%s pass=%s fail=%s large_diff=%ss\n' "$("$SUT_BASH" -c 'echo $BASH_VERSION')" "$pass" "$fail" "$ELAPSED"
[ "$fail" = 0 ]
