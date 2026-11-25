#!/usr/bin/env bash
# lint-docs.yml の markdownlint ジョブの changed-only を、workflow から取り出した run をそのまま実行して検査する。
# 使い方: test.sh <検査対象の bash> <lint-docs.yml> [<markdownlint-cli を導入した npm の prefix>]
# prefix を渡さないときは、実物の markdownlint と照合する検査を飛ばす（件数は skip に出す）。
# shellcheck disable=SC2016,SC2088 # 展開させない文字列（偽コマンドの本文とテストの入力）を単一引用符で書く
set -uo pipefail
SUT_BASH=$1
WORKFLOW=$(cd "$(dirname -- "$2")" && pwd)/$(basename -- "$2")
PREFIX=${3:-}
VERSION=none
if [ -n "$PREFIX" ]; then
  PREFIX=$(cd "$PREFIX" && pwd) || exit 2
  VERSION=$("$PREFIX/node_modules/.bin/markdownlint" --version) || exit 2
fi
ROOT=$(mktemp -d "${TMPDIR:-/tmp}/lint-docs-test.XXXXXX") || exit 2
trap 'rm -rf "$ROOT"' EXIT
ROOT=$(cd "$ROOT" && pwd -P) || exit 2
for name in $(compgen -e); do
  case "$name" in GIT_*) unset "$name" ;; esac
done
GIT_BIN=$(command -v git) || exit 2
[[ "$GIT_BIN" =~ ^/[A-Za-z0-9._/+-]+$ ]] || { echo "git のパスを扱えない: $GIT_BIN" >&2; exit 2; }
# 検査対象は起動時に GIT_* を消すので、git の設定の隔離は実 git を呼ぶラッパーで行う
mkdir -p "$ROOT/bin" "$ROOT/steps" "$ROOT/home" || exit 2
{
  printf '#!/bin/sh\n'
  printf 'if [ "${LD_TEST_SUT:-}" = 1 ] && env | grep "^GIT_" | grep -qv -e "^GIT_NO_REPLACE_OBJECTS=" -e "^GIT_GRAFT_FILE="; then\n'
  printf '  echo leak >> "$LD_TEST_LEAK"\nfi\n'
  printf 'GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_ATTR_NOSYSTEM=1\n'
  printf 'export GIT_CONFIG_NOSYSTEM GIT_CONFIG_GLOBAL GIT_ATTR_NOSYSTEM\n'
  printf 'exec "%s" "$@"\n' "$GIT_BIN"
} > "$ROOT/bin/git" || exit 2
chmod +x "$ROOT/bin/git" || exit 2
export PATH="$ROOT/bin:$PATH" HOME=$ROOT/home XDG_CONFIG_HOME=$ROOT/xdg
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid

pass=0 fail=0 skip=0 n=0
ok() { pass=$((pass + 1)); }
ng() {
  fail=$((fail + 1))
  printf 'FAIL %s\n' "$*"
}

# 1 つの step を、名前と何番目の出現かで取り出す（part は run の本文か step の全体）
extract() { # 名前 出現 part
  awk -v want="      - name: $1" -v nth="$2" -v part="$3" '
    /^      - / || /^  [A-Za-z]/ { if (instep) exit }
    $0 == want { seen++; if (seen == nth) instep = 1 }
    !instep { next }
    part == "step" { print; next }
    inrun && /^          / { print substr($0, 11); next }
    inrun && /^$/ { print; next }
    { inrun = ($0 == "        run: |") }
  ' "$WORKFLOW"
}
extract "Resolve checkout depth" 1 run > "$ROOT/steps/depth.sh"
extract "Resolve checkout depth" 2 run > "$ROOT/steps/depth-yamllint.sh"
extract "Detect changed files" 1 run > "$ROOT/steps/detect.sh"
extract "Run markdownlint" 1 run > "$ROOT/steps/run.sh"
for f in depth depth-yamllint detect run; do
  [ -s "$ROOT/steps/$f.sh" ] || { echo "$f の run を取り出せない" >&2; exit 2; }
  case "$(cat "$ROOT/steps/$f.sh")" in
    *'${{'*) ng "$f の run に式が直接書かれている" ;;
    *) ok ;;
  esac
done
# GitHub Actions の shell: bash と同じ起動
step() { "$SUT_BASH" --noprofile --norc -eo pipefail "$ROOT/steps/$1.sh"; }

# --- workflow の宣言
expect() { # 名前 実際 期待
  if [ "$2" = "$3" ]; then ok; else ng "$1: [$2] （期待 [$3]）"; fi
}
expect "changed-only の既定値" "$(awk '/^      changed-only:$/ { on = 1 } on && /^        (type|required|default):/ { print $1 $2 } on && /^        default:/ { exit }' "$WORKFLOW" | tr '\n' ' ')" \
  "type:boolean required:false default:false "
expect "判定は changed-only の PR だけ" "$(extract "Detect changed files" 1 step | grep '^        if:')" \
  "        if: inputs.changed-only && github.event_name == 'pull_request'"
expect "判定の失敗は全件" "$(extract "Detect changed files" 1 step | grep -c '^        continue-on-error: true$')" 1
expect "Setup reviewdog の条件" "$(extract "Setup reviewdog" 1 step | grep '^        if:')" \
  "        if: inputs.reviewdog && steps.changed.outputs.mode != 'none'"
# markdownlint 以外のジョブには効かない（判定の step も出力の参照も無い）
expect "他のジョブは参照しない" "$(awk '/^  editorconfig:$/ { on = 1 } on' "$WORKFLOW" | grep -c -e 'changed-only' -e 'steps.changed' -e 'CHANGED_')" 0

# --- checkout の深さ
depth() { # step reviewdog changed-only event commits 期待
  local out=$ROOT/depth.out
  : > "$out"
  USE_REVIEWDOG=$2 CHANGED_ONLY=$3 EVENT_NAME=$4 PR_COMMITS=$5 GITHUB_OUTPUT=$out step "$1" > /dev/null 2>&1
  expect "depth $*" "$(cat "$out")" "value=$6"
}
for event in pull_request push schedule workflow_dispatch merge_group pull_request_target; do
  depth depth false false "$event" 3 1
done
depth depth true false pull_request 3 5
depth depth true false pull_request '' 1
depth depth true false push 3 1
depth depth false true pull_request 3 2
depth depth false true pull_request '' 2
depth depth true true pull_request 3 5
depth depth true true pull_request 0 2
depth depth true true pull_request '' 2
for event in push schedule workflow_dispatch merge_group pull_request_target; do
  depth depth false true "$event" 3 1
done
depth depth-yamllint false true pull_request 3 1

# --- 判定
new_repo() {
  n=$((n + 1))
  R=$ROOT/r$n
  git init -q -b main "$R" || exit 2
  cd "$R" || exit 2
  mkdir -p docs/sub .hidden vendor src || exit 2
  # どのファイルにも違反（MD018）を置き、検査したファイルの集合と診断の集合が一致するようにする
  local seed
  for seed in README.md docs/a.md docs/b.md docs/sub/c.md .hidden/h.md vendor/v.md; do
    echo '#bad' > "$seed" || exit 2
  done
  echo 'vendor/' > .markdownlintignore
  echo code > src/a.rs
  echo '{"MD041": false}' > .markdownlint.json
  git add -A && git commit -qm base || exit 2
  BASE=$(git rev-parse HEAD) || exit 2
  git checkout -q -b pr || exit 2
  GLOBS='**/*.md' EVENT=pull_request TEST_PATH=$PATH FULL_SET="" CHECKED=""
}
commit_base() {
  git add -A && git commit -qm base2 || exit 2
  BASE=$(git rev-parse HEAD) || exit 2
}
commit_merge() {
  if [ "${1:-add}" = index ]; then
    git commit -q --allow-empty -m change || exit 2
    PR=$(git rev-parse HEAD) || exit 2
    MERGE=$(git commit-tree "HEAD^{tree}" -p "$BASE" -p "$PR" -m merge) || exit 2
    git update-ref --no-deref HEAD "$MERGE" || exit 2
    git checkout-index -a -f 2> /dev/null || true
  else
    git add -A && git commit -q --allow-empty -m change || exit 2
    PR=$(git rev-parse HEAD) || exit 2
    git checkout -q --detach "$BASE" && git merge -q --no-ff --no-edit "$PR" || exit 2
    MERGE=$(git rev-parse HEAD) || exit 2
  fi
  EXP=$MERGE PRH=$PR
}
detect() {
  OUT=$ROOT/out.$n TMPD=$ROOT/tmp.$n LEAK=$ROOT/leak.$n
  rm -rf "$TMPD" && mkdir -p "$TMPD" && : > "$OUT" && : > "$LEAK" || exit 2
  LOG=$(PATH=$TEST_PATH GITHUB_OUTPUT=$OUT RUNNER_TEMP=${RT_OVERRIDE-$TMPD} MARKDOWNLINT_GLOBS=$GLOBS EVENT_NAME=$EVENT \
    EXPECTED_SHA=$EXP PR_HEAD_SHA=$PRH LD_TEST_SUT=1 LD_TEST_LEAK=$LEAK GIT_DIR=$ROOT/nonexistent step detect 2>&1)
  RC=$?
  MODE=$(sed -n 's/^mode=//p' "$OUT")
  IGNORE=$(sed -n 's/^ignore-file=//p' "$OUT")
  [ ! -s "$LEAK" ] || MODE="git-env-leak"
}
check() { # 名前 mode reason
  local name=$1 good=1 ignored
  detect
  [ "$RC" = 0 ] && [ "$MODE" = "$2" ] || good=0
  case "$LOG" in *"mode=$2 reason=$3"*) ;; *) good=0 ;; esac
  [ "$(wc -l < "$OUT" | tr -d ' ')" = 2 ] || good=0
  if [ "$2" = changed ]; then [ -f "$IGNORE" ] || good=0; else [ -z "$IGNORE" ] || good=0; fi
  if [ "$good" = 1 ]; then ok; else ng "$name: rc=$RC mode=$MODE ignore=$IGNORE log=$LOG"; fi
  ignored=$IGNORE
  [ "$good" = 1 ] || return 0
  oracle "$name" "$2" "$ignored"
}

# 実物の markdownlint との照合。step の run をそのまま使い、npm だけ導入済みの prefix を置くものに差し替える。
# 全件で検査されるファイルのうち変更したものが、差分でも必ず検査され、差分が全件より広がらないことを確かめる
lint_set() { # mode ignore-file
  local tmp=$ROOT/lint.$n
  rm -rf "$tmp" && mkdir -p "$tmp" || exit 2
  LINT_LOG=$(PATH=$ROOT/npm-real:$PATH RUNNER_TEMP=$tmp MARKDOWNLINT_VERSION=0 MARKDOWNLINT_GLOBS=$GLOBS CHANGED_MODE=$1 \
    CHANGED_IGNORE_FILE=$2 USE_REVIEWDOG=false EVENT_NAME=$EVENT HEAD_REPO=o/r BASE_REPO=o/r RD_REPORTER=local \
    RD_FILTER_MODE=added RD_LEVEL=warning RD_FAIL_LEVEL=none step run 2>&1)
  LINT_RC=$?
  SET=""
  if [ -f "$tmp/markdownlint.out" ]; then
    SET=$(sed -n -E 's/:[0-9]+(:[0-9]+)? error MD.*//p' "$tmp/markdownlint.out" | LC_ALL=C sort -u)
  fi
}
oracle() { # 名前 mode ignore-file
  if [ -z "$PREFIX" ]; then skip=$((skip + 1)); return 0; fi
  local want want_rc=0
  lint_set "" ""
  FULL_SET=$SET
  lint_set "$2" "$3"
  CHECKED=$SET
  git -c core.quotePath=false diff --name-only --no-renames --diff-filter=d "$BASE" "$MERGE" | LC_ALL=C sort -u > "$ROOT/changed.set"
  printf '%s\n' "$FULL_SET" > "$ROOT/full.set"
  printf '%s\n' "$CHECKED" > "$ROOT/checked.set"
  if [ "$2" = full ]; then want=$FULL_SET; else want=$(LC_ALL=C comm -12 "$ROOT/full.set" "$ROOT/changed.set"); fi
  printf '%s\n' "$want" > "$ROOT/want.set"
  [ -z "$(LC_ALL=C comm -23 "$ROOT/want.set" "$ROOT/checked.set")" ] || ng "$1: 変更したファイルの見落とし [$CHECKED]（全件 [$FULL_SET]）"
  [ -z "$(LC_ALL=C comm -13 "$ROOT/full.set" "$ROOT/checked.set")" ] || ng "$1: 全件で検査しないファイルを検査した [$CHECKED]"
  [ -z "$CHECKED" ] || want_rc=1
  if [ "$LINT_RC" = "$want_rc" ]; then ok; else ng "$1: markdownlint の終了コード $LINT_RC（期待 $want_rc）: $LINT_LOG"; fi
}
checked() { # 名前 差分で検査した集合の期待値（実物があるときだけ）
  if [ -z "$PREFIX" ]; then skip=$((skip + 1)); return 0; fi
  expect "$1" "$CHECKED" "$2"
}
mkdir -p "$ROOT/npm-real" "$ROOT/npm-stub" || exit 2
cat > "$ROOT/npm-real/npm" << STUB
#!/bin/sh
[ "\$1 \$2" = "install --prefix" ] || exit 9
mkdir -p "\$3" && ln -s "$PREFIX/node_modules" "\$3/node_modules"
STUB
chmod +x "$ROOT/npm-real/npm"

# 差分あり・0 件・削除・リネーム
new_repo; echo x >> docs/a.md; commit_merge
check "md の変更" changed files=1; checked "md の変更の検査対象" docs/a.md
new_repo; echo x >> src/a.rs; commit_merge
check "md 以外だけの変更は 0 件" none no-target
new_repo; commit_merge
check "差分が空" none no-target
new_repo; git rm -q docs/a.md; commit_merge
check "削除だけは 0 件" none no-target
new_repo; git rm -q docs/a.md; echo x >> docs/b.md; commit_merge
check "削除と変更" changed files=1; checked "削除したファイルを渡さない" docs/b.md
new_repo; git mv docs/a.md docs/moved.md; commit_merge
check "リネーム" changed files=1; checked "リネーム先を検査" docs/moved.md
new_repo; chmod +x docs/a.md; git add -A; git update-index --chmod=+x docs/a.md; commit_merge index
check "実行ビットだけの変更" changed files=1
new_repo; echo x >> docs/a.md; commit_merge; git checkout -q main; echo x >> docs/b.md; git add -A; git commit -qm m
BASE=$(git rev-parse HEAD); git merge -q --no-ff --no-edit "$PR"; MERGE=$(git rev-parse HEAD); EXP=$MERGE
check "base が進んだ PR" changed files=1; checked "base 側の変更は検査しない" docs/a.md

# ignore と glob を尊重する
new_repo; echo x >> vendor/v.md; commit_merge
check "変更したファイルがすべて除外" changed files=1; checked "除外を尊重する" ""
new_repo; echo x >> .hidden/h.md; commit_merge
check "隠しディレクトリ" changed files=1; checked "glob の範囲外は検査しない" ""
new_repo; GLOBS='docs/*.md'; echo x >> docs/sub/c.md; echo x >> README.md; echo x >> docs/a.md; commit_merge
check "狭い glob" changed files=3; checked "glob に一致するものだけ" docs/a.md
new_repo; GLOBS=$'README.md\n  docs/sub/*.md  \n'; echo x >> docs/sub/c.md; echo x >> docs/a.md; commit_merge
check "複数の glob" changed files=2; checked "複数の glob の検査対象" docs/sub/c.md
new_repo; GLOBS='docs'; echo x >> docs/a.md; echo x >> src/a.rs; commit_merge
check "ディレクトリの指定" changed files=2; checked "ディレクトリの指定の検査対象" docs/a.md
new_repo; GLOBS='**/*.{md,txt}'; echo '#bad' > docs/t.txt; commit_merge
check "md 以外の拡張子の glob" changed files=1; checked "md 以外の拡張子の検査対象" docs/t.txt
new_repo; GLOBS='.hidden/*.md'; echo x >> .hidden/h.md; commit_merge
check "隠しディレクトリの明示" changed files=1; checked "隠しディレクトリの明示の検査対象" .hidden/h.md
new_repo; printf 'docs/*\n!docs/b.md' > .markdownlintignore; commit_base; echo x >> docs/a.md; echo x >> docs/b.md; commit_merge
check "否定を含む除外" changed files=2; checked "否定を含む除外の検査対象" docs/b.md
new_repo; printf '\xef\xbb\xbfdocs/\r\n' > .markdownlintignore; commit_base; echo x >> docs/a.md; echo x >> README.md; commit_merge
check "BOM と CRLF の除外" changed files=2; checked "BOM と CRLF の除外の検査対象" README.md
new_repo; printf 'vendor/' > .markdownlintignore; commit_base; echo x >> vendor/v.md; echo x >> docs/a.md; commit_merge
check "末尾の改行が無い除外" changed files=2; checked "末尾の改行が無い除外の検査対象" docs/a.md
new_repo; rm .markdownlintignore; commit_base; echo x >> vendor/v.md; commit_merge
check "除外の指定なし" changed files=1; checked "除外の指定なしの検査対象" vendor/v.md

# 使えない glob は全件（オプション・リポジトリの外を指しうる）
for bad in '--config=x.json' '-c' '!docs/a.md' '/abs/*.md' '../*.md' 'docs/../*.md' '~/x.md' 'a\b.md' 'C:/x.md'; do
  new_repo; GLOBS=$'**/*.md\n'"$bad"; echo x >> docs/a.md; commit_merge
  detect; expect "使えない glob: $bad" "$MODE" full
done
for bad in '' $'\n  \n'; do
  new_repo; GLOBS=$bad; echo x >> docs/a.md; commit_merge
  detect; expect "空の glob" "$MODE" full
done

# 設定ファイルの変更（追加・削除・変更・リネーム・大文字小文字・サブディレクトリ）
for f in .markdownlint.json .markdownlint.jsonc .markdownlint.yaml .markdownlint.yml .markdownlintrc .markdownlintignore \
  .markdownlint-cli2.jsonc docs/.markdownlint.json docs/sub/.markdownlintignore .Markdownlint.JSON .gitattributes \
  docs/.gitattributes .gitmodules .github/workflows/ci.yml .github/actions/x/action.yml .GitHub/x.md; do
  new_repo; mkdir -p "$(dirname "$f")"; printf '{"default":true}\n' > "$f"; commit_merge
  check "設定の変更: $f" full config-change
done
new_repo; git rm -q .markdownlintignore; commit_merge
check "設定の削除" full config-change
new_repo; git mv .markdownlint.json docs/x.md; commit_merge
check "設定のリネーム" full config-change
new_repo; echo x >> docs/a.md; echo '{}' > .editorconfig; echo x > .yamllint; commit_merge
check "markdownlint が読まない設定は関係しない" changed files=1

# extends は任意のファイルを読むので全件。読めない設定・リンクの設定も全件
new_repo; echo '{"extends":"./base.json"}' > .markdownlint.json; echo '{}' > base.json; commit_base
echo '{"MD018":false}' > base.json; echo x >> docs/a.md; commit_merge
check "extends の参照先の変更" full config-extends
for f in .markdownlintrc .markdownlint.jsonc .markdownlint.yaml .markdownlint.yml; do
  new_repo; rm .markdownlint.json; printf 'extends: base.yaml\n' > "$f"; commit_base; echo x >> docs/a.md; commit_merge
  check "extends: $f" full config-extends
done
new_repo; printf '{"\\u0065xtends":"./base.json"}\n' > .markdownlint.json; commit_base; echo x >> docs/a.md; commit_merge
detect; expect "エスケープした extends" "$MODE" full
new_repo; mkdir cfg; mv .markdownlint.json cfg/m.json; ln -s cfg/m.json .markdownlint.json; commit_base
echo '{"MD018":false}' > cfg/m.json; echo x >> docs/a.md; commit_merge
check "リンクの設定" full config-unreadable
new_repo; mv .markdownlintignore ig; ln -s ig .markdownlintignore; commit_base; echo 'docs/' > ig; echo x >> docs/a.md; commit_merge
check "リンクの除外指定" full config-unreadable

# 設定ではない名前（部分一致しない）
new_repo; echo '#bad' > docs/x.markdownlint.md; echo '#bad' > docs/gitattributes; mkdir docs/.githubx; echo '#bad' > docs/.githubx/a.md; commit_merge
check "設定に似た名前" changed files=2

# シンボリックリンク: 変更は全件。変えていないリンクは、指し先の変更を見落とさない
new_repo; ln -s ../README.md docs/l.md; commit_merge
check "リンクの追加" full symlink-change
new_repo; ln -s README.md l.md; commit_base; rm l.md; ln -s docs/a.md l.md; commit_merge
check "リンクの変更" full symlink-change
new_repo; rm docs/a.md; ln -s ../README.md docs/a.md; commit_merge
check "ファイルからリンクへの変更" full type-change
new_repo; mkdir real; echo '#bad' > real/a.txt; ln -s ../real/a.txt docs/l.md; commit_base; echo x >> real/a.txt; commit_merge
check "ファイルのリンクの指し先（md 以外）" changed files=0; checked "リンクの名前で検査" docs/l.md
new_repo; GLOBS='skills/**/*.md'; mkdir -p .agents/skills/s; echo '#bad' > .agents/skills/s/SKILL.md; ln -s .agents/skills skills; commit_base
echo x >> .agents/skills/s/SKILL.md; commit_merge
check "ディレクトリのリンクの先の変更" changed files=1; checked "リンクの先のパスで検査" skills/s/SKILL.md
new_repo; mkdir -p .agents/skills/s; echo '#bad' > .agents/skills/s/SKILL.md; ln -s .agents/skills skills; commit_base
echo x >> src/a.rs; commit_merge
check "ディレクトリのリンクがあっても 0 件" none no-target
new_repo; mkdir real; echo '#bad' > real/a.txt; ln -s a.txt real/x.md; ln -s real lnk; commit_base; echo x >> real/a.txt; commit_merge
check "リンクの先のリンク" changed files=0; checked "リンクの先のリンクの検査対象" $'lnk/x.md\nreal/x.md'

# submodule の参照の変更・種別の変更
new_repo; git update-index --add --cacheinfo "160000,$BASE,sub"; commit_merge index
check "submodule の追加" full gitlink-change

# ファイル名（字のまま扱えないものは全件、それ以外は検査される）
for f in '-x.md' '#x.md' '!x.md' 'a b.md' '$(id).md' '`id`.md' ';x.md' "q'x.md" '"x".md' '{a,b}.md' '(g)/x.md' 'a+b.md' '日本語/説明.md' \
  '::error::x.md' '%0A.md' 'a|b.md' 'a&b.md' '^a$.md' ' lead.md' 'd /x.md' '--config.md' '@x/y.md' '~x.md' 'x.md.md'; do
  new_repo; mkdir -p "$(dirname -- "./$f")"; echo '#bad' > "./$f"; commit_merge
  check "名前: $f" changed files=1; checked "名前の検査対象: $f" "$f"
  case "$LOG$(cat "$OUT")" in *"$f"*) ng "名前がログか出力に出た: $f" ;; *) ok ;; esac
done
for f in 'a[1].md' 'a]b.md' 'a*b.md' 'a?b.md' 'a\b.md' $'a\nb.md' $'a\n!*.md' $'a\tb.md' $'a\rb.md' $'a\001b.md'; do
  new_repo; echo '#bad' > "./$f"; commit_merge
  detect; expect "全件にする名前: $f" "$MODE" full
  expect "出力の行数: $f" "$(wc -l < "$OUT" | tr -d ' ')" 2
done
new_repo; GLOBS='docs'; echo x > 'docs/trail.md '; commit_merge
check "末尾が空白の名前" full unsafe-path
new_repo; git update-index --add --cacheinfo "100644,$(echo '#other' | git hash-object -w --stdin),docs/A.md"; commit_merge index
detect; expect "大文字小文字だけ違う名前" "$MODE" changed
# 対象にならない名前（.md を含まない）は、扱えない文字があっても結果を変えない
new_repo; mkdir -p 'app/[id]'; echo x > 'app/[id]/p.ts'; echo x >> docs/a.md; commit_merge
check "対象外の名前の特殊文字" changed files=1

# 件数の上限
new_repo; mkdir many; for i in $(seq 1 1000); do echo '# t' > "many/f$i.md"; done; commit_merge
detect; expect "1000 件" "$MODE" changed
new_repo; mkdir many; for i in $(seq 1 1001); do echo '# t' > "many/f$i.md"; done; commit_merge
check "1001 件" full too-many-files

# 差分の基準を確かめられないときは全件
for event in push schedule workflow_dispatch merge_group pull_request_target ''; do
  new_repo; echo x >> docs/a.md; commit_merge; EVENT=$event
  check "イベント: $event" full not-pull-request
done
new_repo; echo x >> docs/a.md; commit_merge; EXP=$PR
check "HEAD が github.sha と違う" full unverified-diff
EXP=$MERGE PRH=$BASE; check "第 2 親が PR の head と違う" full unverified-diff
PRH=""; check "PR の head が空" full unverified-diff
PRH=$PR EXP='$(touch x)'; check "github.sha の形式" full unverified-diff
new_repo; echo x >> docs/a.md; commit_merge; git checkout -q "$PR"; EXP=$PR MERGE=$PR
check "マージコミットでない" full unverified-diff
new_repo; echo x >> docs/a.md; commit_merge; git clone -q --depth 1 -c advice.detachedHead=false "file://$R" "$R-shallow"; cd "$R-shallow" || exit 2
detect; expect "depth 1（親が無い）" "$MODE" full
new_repo; echo x >> docs/a.md; commit_merge; git clone -q --depth 2 -c advice.detachedHead=false "file://$R" "$R-shallow"; cd "$R-shallow" || exit 2
check "depth 2" changed files=1; checked "depth 2 の検査対象" docs/a.md
new_repo; echo x >> docs/a.md; commit_merge; cd docs || exit 2
detect; expect "リポジトリのルートでない" "$MODE" full
new_repo; echo x >> docs/a.md; commit_merge; mkdir "$ROOT/nogit.$n"; cd "$ROOT/nogit.$n" || exit 2
detect; expect "git のリポジトリでない" "$MODE" full

# 内部エラーは全件。step が失敗して output が無いときも Run step は全件になる（後述の mode が空の検査）
FAKE=$ROOT/fake; mkdir -p "$FAKE"
fake() { # サブコマンド 動作
  { printf '#!/bin/sh\nif [ "$1" = %s ]; then %s; fi\nexec "%s" "$@"\n' "$1" "$2" "$ROOT/bin/git"; } > "$FAKE/git"
  chmod +x "$FAKE/git"
  new_repo; echo x >> docs/a.md; commit_merge
  TEST_PATH=$FAKE:$PATH
}
Z=0000000000000000000000000000000000000000
for body in 'exit 1' "printf ':100644 100644 $Z $Z M'; exit 0" "printf ':100644 100644 $Z $Z M\\0docs/a.md'; exit 0" \
  "printf ':100644 100644 $Z $Z R100\\0a\\0b\\0'; exit 0" "printf 'junk\\0a\\0'; exit 0" "printf ':10064 100644 $Z $Z M\\0a\\0'; exit 0"; do
  fake diff "$body"; check "git diff の異常: $body" full diff-failed
done
fake ls-tree 'exit 1'; check "git ls-tree の失敗" full diff-failed
fake ls-tree "printf '120000 blob $Z'; exit 0"; check "git ls-tree が途中で切れた" full diff-failed
fake ls-tree "printf '120000 blob $Z\\0'; exit 0"; check "git ls-tree の形式" full diff-failed
new_repo; echo x >> docs/a.md; commit_merge
RT_OVERRIDE=""; check "RUNNER_TEMP が空" full no-temp-dir
RT_OVERRIDE=$ROOT/none; check "RUNNER_TEMP が無い" full no-temp-dir
unset RT_OVERRIDE
git config diff.renames copies; git config diff.external /bin/false; git config core.quotePath true; git config diff.noprefix true
check "git の設定に左右されない" changed files=1

# --- 実行コマンド（引数を記録する偽の markdownlint）
cat > "$ROOT/npm-stub/npm" << 'STUB'
#!/bin/sh
printf 'npm' >> "$LD_REC"; printf ' [%s]' "$@" >> "$LD_REC"; printf '\n' >> "$LD_REC"
mkdir -p "$3/node_modules/.bin"
cat > "$3/node_modules/.bin/markdownlint" << 'BIN'
#!/bin/sh
printf 'markdownlint' >> "$LD_REC"; printf ' [%s]' "$@" >> "$LD_REC"; printf '\n' >> "$LD_REC"
echo stdout-line
echo 'a.md:1 error MD000' >&2
exit "${LD_STUB_RC:-1}"
BIN
chmod +x "$3/node_modules/.bin/markdownlint"
STUB
chmod +x "$ROOT/npm-stub/npm"
command_of() { # mode ignore-file
  REC=$ROOT/rec RT=$ROOT/run-temp
  rm -rf "$RT" && mkdir -p "$RT" && : > "$REC" || exit 2
  LOG=$(PATH=$ROOT/npm-stub:$PATH LD_REC=$REC RUNNER_TEMP=$RT MARKDOWNLINT_VERSION=1.2.3 MARKDOWNLINT_GLOBS=$'**/*.md\n docs/*.md ' \
    CHANGED_MODE=$1 CHANGED_IGNORE_FILE=$2 USE_REVIEWDOG=${3:-false} EVENT_NAME=${4:-pull_request} HEAD_REPO=o/r BASE_REPO=o/r \
    RD_REPORTER=${5:-local} RD_FILTER_MODE=added RD_LEVEL=warning RD_FAIL_LEVEL=none step run 2>&1)
  RC=$?
}
NPM_LINE="npm [install] [--prefix] [$ROOT/run-temp/markdownlint-cli] [--no-save] [--no-audit] [--no-fund] [markdownlint-cli@1.2.3]"
BEFORE="$NPM_LINE
markdownlint [**/*.md] [docs/*.md]"
: > "$ROOT/ig"
# changed-only を指定しないと mode は空。full・想定外の値・ignore が無いときも同じコマンドになる
for mode in '' full unknown; do
  command_of "$mode" "$ROOT/ig"; expect "mode=[$mode] のコマンド" "$(cat "$REC")" "$BEFORE"; expect "mode=[$mode] の終了コード" "$RC" 1
  case "$LOG" in *stdout-line*'a.md:1 error MD000'*) ok ;; *) ng "mode=[$mode] の出力: $LOG" ;; esac
done
command_of changed "$ROOT/no-such"; expect "ignore が無ければ全件" "$(cat "$REC")" "$BEFORE"
command_of changed ""; expect "ignore が空なら全件" "$(cat "$REC")" "$BEFORE"
command_of changed "$ROOT/ig"; expect "changed のコマンド" "$(cat "$REC")" "$NPM_LINE
markdownlint [--ignore-path=$ROOT/ig] [**/*.md] [docs/*.md]"
expect "changed の終了コード" "$RC" 1
case "$LOG" in *stdout-line*) ng "changed で stdout を捨てていない" ;; *'a.md:1 error MD000'*) ok ;; *) ng "changed の診断が出ない: $LOG" ;; esac
LD_STUB_RC=0 command_of changed "$ROOT/ig"; expect "changed で違反なし" "$RC" 0
command_of none ""; expect "none は何も実行しない" "$(cat "$REC")" ""; expect "none の終了コード" "$RC" 0
# none でも入力の検証は省略しない
command_of none "" true push; expect "none でも reviewdog のイベント検証" "$RC" 1
command_of none "" true pull_request bad; expect "none でも reporter の検証" "$RC" 1
command_of none "" true; expect "none では reviewdog を呼ばない" "$RC" 0

printf 'bash=%s pass=%s fail=%s skip=%s markdownlint=%s\n' "$("$SUT_BASH" -c 'echo $BASH_VERSION')" "$pass" "$fail" "$skip" \
  "$VERSION"
[ "$fail" = 0 ]
