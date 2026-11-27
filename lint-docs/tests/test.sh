#!/usr/bin/env bash
# lint-docs.yml の markdownlint ジョブの changed-only を、workflow から取り出した run をそのまま実行して検査する。
# 使い方: test.sh <検査対象の bash> <lint-docs.yml> [<markdownlint-cli を導入した npm の prefix> [<yamllint を導入した python>]]
# prefix・python を渡さないときは、実物の markdownlint・yamllint と照合する検査を飛ばす（件数は skip に出す）。
# 偽の linter の検査にも node（markdownlint の診断の JSON の検査）と python3（yamllint の差し替え）を使う。
# linter を動かす step と、トークンを持つ reviewdog の step は、ジョブと同じに順に動かす（後述の step）。
# shellcheck disable=SC2016,SC2088 # 展開させない文字列（偽コマンドの本文とテストの入力）を単一引用符で書く
set -uo pipefail
SUT_BASH=$1
WORKFLOW=$(cd "$(dirname -- "$2")" && pwd)/$(basename -- "$2")
PREFIX=${3:-}
YL_PYTHON=${4:-}
VERSION=none YL_VERSION=none
if [ -n "$PREFIX" ]; then
  PREFIX=$(cd "$PREFIX" && pwd) || exit 2
  VERSION=$("$PREFIX/node_modules/.bin/markdownlint" --version) || exit 2
fi
if [ -n "$YL_PYTHON" ]; then
  YL_VERSION=$("$YL_PYTHON" -I -c 'from yamllint import APP_VERSION; print(APP_VERSION)') || exit 2
fi
command -v node > /dev/null 2>&1 || { echo "node が無い" >&2; exit 2; }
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

# 検査対象は LC_ALL=C に固定する。runner の locale に左右されないことを見るため、UTF-8 の locale で起動する
SUT_LC=$(locale -a 2> /dev/null | grep -i -E '^(C|en_US)\.utf-?8$' | head -n 1)
SUT_LC=${SUT_LC:-C}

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
extract "Report markdownlint to reviewdog" 1 run > "$ROOT/steps/run-report.sh"
extract "Run yamllint" 1 run > "$ROOT/steps/yamllint.sh"
extract "Report yamllint to reviewdog" 1 run > "$ROOT/steps/yamllint-report.sh"
# UTF-8 の判定の正規表現を、python3 の厳密な decode を正解として、ランダムなバイト列の名前で照合する
utf8_unit() {
  local re names valid got
  if ! command -v python3 > /dev/null 2>&1; then skip=$((skip + 1)); return 0; fi
  re=$(grep -E "^readonly UTF8_RE=" "$ROOT/steps/detect.sh") || { ng "UTF8_RE の定義が無い"; return 0; }
  eval "${re#readonly }"
  names=$ROOT/utf8.names valid=$ROOT/utf8.valid
  local made=0
  python3 - "$names" "$valid" << 'PYTHON' || made=$?
import random, sys
r = random.Random(256)
names, valid = open(sys.argv[1], 'wb'), open(sys.argv[2], 'w')
edge = [0x41, 0x7f, 0x80, 0x8f, 0x90, 0x9f, 0xa0, 0xbf, 0xc0, 0xc1, 0xc2, 0xdf, 0xe0, 0xe1, 0xec, 0xed, 0xee, 0xef,
        0xf0, 0xf1, 0xf3, 0xf4, 0xf5, 0xf7, 0xf8, 0xfe, 0xff]
def piece():
    k = r.random()
    if k < .35: return bytes(r.choice(edge) for _ in range(r.randint(1, 4)))
    if k < .5: return bytes(r.randint(1, 255) for _ in range(r.randint(1, 4)))
    if k < .85: return chr(r.choice([r.randint(0x80, 0x7ff), r.randint(0x800, 0xd7ff), r.randint(0xe000, 0xffff),
                                      r.randint(0x10000, 0x10ffff)])).encode()
    return bytes([r.randint(0x20, 0x7e)])
cases = []
# 正しい並びを間に挟んだもの（間を取り除くと正しく見える）
for a in [b'\xe3', b'\xf0\x9f', b'\xc3', b'\xe0\xa0', b'\xed', b'\xf4']:
    for mid in ['\u00e9', '\u3042', '\U0001f600', '\u00df', '\u00e9\u3042']:
        for b in [b'\x81\x82', b'\x80', b'\xa9\x80', b'\x8f\xbf\xbf']:
            cases.append(a + mid.encode() + b)
cases += [bytes([x]) for x in range(1, 256) if x != 10]
# 先頭バイトと、続くバイトの境界の値の組み合わせをすべて
edge2 = [0x7f, 0x80, 0x8f, 0x90, 0x9f, 0xa0, 0xbf, 0xc0]
cases += [bytes([a, b]) for a in range(0x80, 0x100) for b in edge2]
cases += [bytes([a, b, c]) for a in range(0xe0, 0xf0) for b in edge2 for c in [0x7f, 0x80, 0xbf, 0xc0]]
cases += [bytes([a, b, c, d]) for a in range(0xf0, 0xf8) for b in edge2 for c in [0x80, 0xbf, 0xc0] for d in [0x80, 0xbf, 0xc0]]
cases += [b''.join(piece() for _ in range(r.randint(1, 6))) for _ in range(5000)]
for i, c in enumerate(cases, 1):
    c = c.replace(b'\n', b'n').replace(b'\0', b'z')
    try:
        c.decode('utf-8')
        valid.write('%d\n' % i)
    except UnicodeDecodeError:
        pass
    names.write(c + b'\n')
PYTHON
  # 作れなければ、空どうしの比較で通らないよう失敗にする
  if [ "$made" != 0 ] || [ "$(wc -l < "$names" | tr -d ' ')" -lt 7000 ] || [ "$(wc -l < "$valid" | tr -d ' ')" -lt 1000 ]; then
    ng "UTF-8 の照合の名前を作れない"
    return 0
  fi
  got=$(LC_ALL=C grep -aExn -- "${UTF8_RE}" "$names" | LC_ALL=C sed -n 's/^\([0-9]*\):.*/\1/p') || got=""
  expect "UTF-8 の判定と python3 の decode（$(wc -l < "$names" | tr -d ' ') 件）" "$got" "$(cat "$valid")"
  expect "UTF-8 の判定で不正なもの" "$(LC_ALL=C grep -aEvxc -- "${UTF8_RE}" "$names")" \
    "$(($(wc -l < "$names") - $(wc -l < "$valid")))"
}
for f in depth depth-yamllint detect run run-report yamllint yamllint-report; do
  [ -s "$ROOT/steps/$f.sh" ] || { echo "$f の run を取り出せない" >&2; exit 2; }
  case "$(cat "$ROOT/steps/$f.sh")" in
    *'${{'*) ng "$f の run に式が直接書かれている" ;;
    *) ok ;;
  esac
done
# GitHub Actions の shell: bash と同じ起動
step1() { "$SUT_BASH" --noprofile --norc -eo pipefail "$ROOT/steps/$1.sh"; }
# linter の step（run・yamllint）には、ジョブと同じに reviewdog の step を続ける。reviewdog の step は reviewdog: true の
# ときだけ（if: inputs.reviewdog）、前の step が成功したときだけ（状態の関数が無いので success()）動き、ジョブの成否は
# 失敗した step か最後の step の終了コードになる（if と continue-on-error が無いことは下の配線の検査で固定する）
step() {
  step1 "$1" || return
  case "$1:${USE_REVIEWDOG:-}" in
    run:true | yamllint:true) step1 "$1-report" ;;
  esac
}

# --- workflow の宣言
expect() { # 名前 実際 期待
  if [ "$2" = "$3" ]; then ok; else ng "$1: [$2] （期待 [$3]）"; fi
}
utf8_unit
expect "changed-only の既定値" "$(awk '/^      changed-only:$/ { on = 1 } on && /^        (type|required|default):/ { print $1 $2 } on && /^        default:/ { exit }' "$WORKFLOW" | tr '\n' ' ')" \
  "type:boolean required:false default:false "
# markdownlint・yamllint ジョブの、run の本文とコメントを除いたすべて（step の順序・id・if・env・with など）を固定する
wiring() { # ジョブ
  awk -v job="  $1:" '
    $0 == job { on = 1; print; next }
    on && /^  [A-Za-z]/ { exit }
    !on || /^ *#/ || /^ *$/ { next }
    inrun && /^          / { next }
    { print; inrun = ($0 == "        run: |") }
  ' "$WORKFLOW"
}
expect "markdownlint ジョブの配線" "$(wiring markdownlint)" "$(cat << 'YAML'
  markdownlint:
    name: markdownlint
    if: inputs.markdownlint
    runs-on: ${{ inputs.runner-label }}
    timeout-minutes: ${{ inputs.timeout-minutes }}
    steps:
      - name: Resolve checkout depth
        id: depth
        env:
          USE_REVIEWDOG: ${{ inputs.reviewdog }}
          CHANGED_ONLY: ${{ inputs.changed-only }}
          EVENT_NAME: ${{ github.event_name }}
          PR_COMMITS: ${{ github.event.pull_request.commits }}
        shell: bash
        run: |
      - name: Checkout code
        uses: actions/checkout@df4cb1c069e1874edd31b4311f1884172cec0e10 # v6.0.3
        with:
          persist-credentials: false
          fetch-depth: ${{ steps.depth.outputs.value }}
      - name: Detect changed files
        id: changed
        if: inputs.changed-only && github.event_name == 'pull_request'
        continue-on-error: true
        timeout-minutes: 3
        env:
          MARKDOWNLINT_GLOBS: ${{ inputs.markdownlint-globs }}
          EVENT_NAME: ${{ github.event_name }}
          EXPECTED_SHA: ${{ github.sha }}
          PR_HEAD_SHA: ${{ github.event.pull_request.head.sha }}
        shell: bash
        run: |
      - name: Setup Node.js
        uses: actions/setup-node@820762786026740c76f36085b0efc47a31fe5020 # v7.0.0
        with:
          node-version: ${{ inputs.node-version }}
      - name: Setup reviewdog
        if: inputs.reviewdog
        uses: reviewdog/action-setup@d8a7baabd7f3e8544ee4dbde3ee41d0011c3a93f # v1.5.0
        with:
          reviewdog_version: ${{ inputs.reviewdog-version }}
      - name: Run markdownlint
        env:
          MARKDOWNLINT_VERSION: ${{ inputs.markdownlint-version }}
          MARKDOWNLINT_GLOBS: ${{ inputs.markdownlint-globs }}
          CHANGED_MODE: ${{ steps.changed.outputs.mode }}
          CHANGED_IGNORE_FILE: ${{ steps.changed.outputs.ignore-file }}
          USE_REVIEWDOG: ${{ inputs.reviewdog }}
          EVENT_NAME: ${{ github.event_name }}
          HEAD_REPO: ${{ github.event.pull_request.head.repo.full_name }}
          BASE_REPO: ${{ github.repository }}
          RD_REPORTER: ${{ inputs.reviewdog-reporter }}
          RD_LEVEL: ${{ inputs.reviewdog-level }}
          RD_FAIL_LEVEL: ${{ inputs.reviewdog-fail-level }}
        shell: bash
        run: |
      - name: Report markdownlint to reviewdog
        if: inputs.reviewdog
        env:
          RD_REPORTER: ${{ inputs.reviewdog-reporter }}
          RD_FILTER_MODE: ${{ inputs.reviewdog-filter-mode }}
          RD_LEVEL: ${{ inputs.reviewdog-level }}
          RD_FAIL_LEVEL: ${{ inputs.reviewdog-fail-level }}
          REVIEWDOG_GITHUB_API_TOKEN: ${{ secrets.GITHUB_TOKEN }}
          REVIEWDOG_SKIP_GIT_FETCH: 'true'
        shell: bash
        run: |
YAML
)"
expect "yamllint ジョブの配線" "$(wiring yamllint)" "$(cat << 'YAML'
  yamllint:
    name: yamllint
    if: inputs.yamllint
    runs-on: ${{ inputs.runner-label }}
    timeout-minutes: ${{ inputs.timeout-minutes }}
    steps:
      - name: Resolve checkout depth
        id: depth
        env:
          USE_REVIEWDOG: ${{ inputs.reviewdog }}
          EVENT_NAME: ${{ github.event_name }}
          PR_COMMITS: ${{ github.event.pull_request.commits }}
        shell: bash
        run: |
      - name: Checkout code
        uses: actions/checkout@df4cb1c069e1874edd31b4311f1884172cec0e10 # v6.0.3
        with:
          persist-credentials: false
          fetch-depth: ${{ steps.depth.outputs.value }}
      - name: Setup Python
        uses: actions/setup-python@5fda3b95a4ea91299a34e894583c3862153e4b97 # v7.0.0
        with:
          python-version: ${{ inputs.python-version }}
      - name: Setup reviewdog
        if: inputs.reviewdog
        uses: reviewdog/action-setup@d8a7baabd7f3e8544ee4dbde3ee41d0011c3a93f # v1.5.0
        with:
          reviewdog_version: ${{ inputs.reviewdog-version }}
      - name: Run yamllint
        env:
          YAMLLINT_VERSION: ${{ inputs.yamllint-version }}
          YAMLLINT_TARGETS: ${{ inputs.yamllint-targets }}
          YAMLLINT_CONFIG: ${{ inputs.yamllint-config }}
          USE_REVIEWDOG: ${{ inputs.reviewdog }}
          EVENT_NAME: ${{ github.event_name }}
          HEAD_REPO: ${{ github.event.pull_request.head.repo.full_name }}
          BASE_REPO: ${{ github.repository }}
          RD_REPORTER: ${{ inputs.reviewdog-reporter }}
          RD_LEVEL: ${{ inputs.reviewdog-level }}
          RD_FAIL_LEVEL: ${{ inputs.reviewdog-fail-level }}
        shell: bash
        run: |
      - name: Report yamllint to reviewdog
        if: inputs.reviewdog
        env:
          RD_REPORTER: ${{ inputs.reviewdog-reporter }}
          RD_FILTER_MODE: ${{ inputs.reviewdog-filter-mode }}
          RD_LEVEL: ${{ inputs.reviewdog-level }}
          RD_FAIL_LEVEL: ${{ inputs.reviewdog-fail-level }}
          REVIEWDOG_GITHUB_API_TOKEN: ${{ secrets.GITHUB_TOKEN }}
          REVIEWDOG_SKIP_GIT_FETCH: 'true'
        shell: bash
        run: |
YAML
)"
# トークン: 資格情報を式（secrets・github.token など）で参照するのは、workflow 全体で markdownlint・yamllint ジョブの
# reviewdog の step だけ（workflow・ジョブの env や他の step には無い）。コメントの行は除く
token_refs() {
  awk '
    /^ *#/ { next }
    /^jobs:$/ { injobs = 1; where = "(jobs)"; next }
    injobs && /^  [A-Za-z][A-Za-z0-9_-]*:$/ { job = substr($1, 1, length($1) - 1); where = job "/(job)" }
    injobs && /^      - / { where = job "/(step)" }
    injobs && /^      - name: / { where = job "/" substr($0, 15) }
    tolower($0) ~ /secrets|github[.]token|github *\[|tojson *\( *github/ { print (injobs ? where : "(workflow)") }
  ' "$WORKFLOW"
}
expect "トークンを参照する step" "$(token_refs)" "markdownlint/Report markdownlint to reviewdog
yamllint/Report yamllint to reviewdog"
# linter を動かす step の env と run には、トークンの名前も無い（コメントの行を除く）。reviewdog の step にはある
for name in "Run markdownlint" "Run yamllint"; do
  expect "$name の step のトークン" "$(extract "$name" 1 step | grep -v '^ *#' | grep -ci 'token')" 0
done
for name in "Report markdownlint to reviewdog" "Report yamllint to reviewdog"; do
  expect "$name の step のトークン" "$(extract "$name" 1 step | grep -c '^          REVIEWDOG_GITHUB_API_TOKEN: \${{ secrets.GITHUB_TOKEN }}$')" 1
done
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
  # git init の -b は 2.28 より古い git に無い
  git init -q "$R" || exit 2
  cd "$R" || exit 2
  git symbolic-ref HEAD refs/heads/main || exit 2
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
    EXPECTED_SHA=$EXP PR_HEAD_SHA=$PRH LC_ALL=$SUT_LC LD_TEST_SUT=1 LD_TEST_LEAK=$LEAK GIT_DIR=$ROOT/nonexistent step detect 2>&1)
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
  # 一時ファイルを残さない（changed のときの ignore ファイルだけが残る）
  [ "$(find "$TMPD" -mindepth 1)" = "$IGNORE" ] || good=0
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
  SET="" LINT_OK=0
  # 0 は診断なしで成功、1 は error の診断が 1 件以上あるときだけ、集合を比べてよい。stderr があれば異常終了
  # （検査するファイルが無いときは診断のファイルを作らない）
  if [ -f "$tmp/markdownlint.err" ] && [ ! -s "$tmp/markdownlint.err" ]; then
    SET=$(node -e 'const fs = require("fs"); const f = process.argv[1];
      const t = fs.existsSync(f) ? fs.readFileSync(f, "utf8") : "";
      for (const r of t.trim() === "" ? [] : JSON.parse(t)) if (r.severity !== "warning") console.log(r.fileName);' \
      "$tmp/markdownlint.json" | LC_ALL=C sort -u) || SET=unreadable
    case "$LINT_RC:$SET" in
      *:unreadable) ;;
      0:) LINT_OK=1 ;;
      1:?*) LINT_OK=1 ;;
    esac
  fi
}
oracle() { # 名前 mode ignore-file
  # full のコマンドが未指定のときと同じことは、引数を記録する偽の markdownlint で確かめる（後述）
  [ "$2" = changed ] || return 0
  if [ -z "$PREFIX" ]; then skip=$((skip + 1)); return 0; fi
  local want want_rc=0
  lint_set "" ""
  FULL_SET=$SET FULL_RC=$LINT_RC
  if [ "$LINT_OK" != 1 ]; then
    ng "$1: 全件の検査が診断の形で終わらない（終了コード ${LINT_RC}）: $LINT_LOG"
    return 0
  fi
  lint_set "$2" "$3"
  CHECKED=$SET
  if [ "$LINT_OK" != 1 ]; then
    ng "$1: 差分の検査が診断の形で終わらない（終了コード ${LINT_RC}）: $LINT_LOG"
    return 0
  fi
  # 設定に誤りが無ければ、差分のまま検査する
  case "$LINT_LOG" in *'確かめられないため全件'*) ng "$1: 全件に倒れた" ;; esac
  # changed の ignore ファイルは、使い終わったら消える
  [ ! -e "$3" ] || ng "$1: ignore ファイルが残った"
  if ! GIT_NO_REPLACE_OBJECTS=1 git diff --name-only --no-renames --diff-filter=d -z "$BASE" "$MERGE" > "$ROOT/changed.z"; then
    ng "$1: 変更したファイルの一覧を作れない"
    return 0
  fi
  tr '\000' '\n' < "$ROOT/changed.z" | LC_ALL=C sort -u > "$ROOT/changed.set"
  printf '%s\n' "$FULL_SET" > "$ROOT/full.set"
  printf '%s\n' "$CHECKED" > "$ROOT/checked.set"
  want=$(LC_ALL=C comm -12 "$ROOT/full.set" "$ROOT/changed.set")
  printf '%s\n' "$want" > "$ROOT/want.set"
  [ -z "$(LC_ALL=C comm -23 "$ROOT/want.set" "$ROOT/checked.set")" ] || ng "$1: 変更したファイルの見落とし [$CHECKED]（全件 [$FULL_SET]）"
  [ -z "$(LC_ALL=C comm -13 "$ROOT/full.set" "$ROOT/checked.set")" ] || ng "$1: 全件で検査しないファイルを検査した [$CHECKED]"
  # リンクが無ければ、検査するのは「全件で検査するもの」のうち変更したものに限る（リンクは個別に確かめる）
  if ! git ls-files -s | grep -q '^120000 '; then
    [ -z "$(LC_ALL=C comm -13 "$ROOT/want.set" "$ROOT/checked.set")" ] || ng "$1: 変更していないファイルを検査した [$CHECKED]"
  fi
  [ -z "$CHECKED" ] || want_rc=1
  if [ "$LINT_RC" = "$want_rc" ]; then ok; else ng "$1: markdownlint の終了コード ${LINT_RC}（期待 ${want_rc}）: $LINT_LOG"; fi
}
# ファイルごとの違反以外で全件の実行が失敗するとき、差分でも終了コードと診断が全件と同じになる
same_as_full() { # 名前 判定の mode
  local rc out
  detect; expect "$1: 判定" "$MODE" "$2"
  if [ -z "$PREFIX" ]; then skip=$((skip + 1)); return 0; fi
  lint_set "" ""
  if [ ! -f "$ROOT/lint.$n/markdownlint.err" ]; then
    ng "$1: 全件の検査が markdownlint の実行まで届かない: $LINT_LOG"
    return 0
  fi
  rc=$LINT_RC out=$(lint_out)
  FULL_RC=$rc
  lint_set "$MODE" "$IGNORE"
  [ -f "$ROOT/lint.$n/markdownlint.err" ] || ng "$1: 差分の検査が markdownlint の実行まで届かない: $LINT_LOG"
  expect "$1: 終了コード" "$LINT_RC" "$rc"
  expect "$1: 診断" "$(lint_out)" "$out"
}
# 実行した markdownlint の stderr と診断の JSON
lint_out() { cat "$ROOT/lint.$n/markdownlint.err" "$ROOT/lint.$n/markdownlint.json" 2> /dev/null; }
full_rc() { # 名前 全件の終了コードの期待値（前提の確認）
  if [ -z "$PREFIX" ]; then skip=$((skip + 1)); return 0; fi
  expect "$1: 全件の終了コード" "$FULL_RC" "$2"
}
checked() { # 名前 差分で検査した集合の期待値（実物があるときだけ）
  if [ -z "$PREFIX" ]; then skip=$((skip + 1)); return 0; fi
  expect "$1" "$CHECKED" "$2"
}
# 名前を同一視する FS か（大文字小文字、または正規化・畳み込みで ASCII になる文字）
mkdir "$ROOT/probe" || exit 2
echo x > "$ROOT/probe/case"; echo x > "$ROOT/probe/K"
same() { [ -e "$ROOT/probe/$1" ]; }
FOLDS=0
if same CASE || same $'\xe2\x84\xaa'; then FOLDS=1; fi
# ASCII 以外の名前を差分で検査できるのは、名前を同一視しない FS だけ
# 文字の範囲は locale の照合順で変わるので、C の locale で比べる（`local LC_ALL` は関数を抜けると戻る）
non_ascii() { local LC_ALL=C; [[ "$1" == *[!\ -~]* ]]; }
check_name() { # 名前 パス 検査対象の期待値
  if [ "$FOLDS" = 1 ] && non_ascii "$2"; then
    check "$1" full ambiguous-name
  else
    check "$1" changed files=1; checked "$1 の検査対象" "$3"
  fi
}
mkdir -p "$ROOT/npm-real" "$ROOT/npm-stub" || exit 2
cat > "$ROOT/npm-real/npm" << STUB
#!/bin/sh
[ "\$1 \$2" = "install --prefix" ] || exit 9
mkdir -p "\$3" && ln -s "$PREFIX/node_modules" "\$3/node_modules"
STUB
chmod +x "$ROOT/npm-real/npm"

alias_file() { # パス 内容（index に直接入れて書き出す）
  git config core.precomposeunicode false
  git update-index --add --cacheinfo "100644,$(printf '%s\n' "$2" | git hash-object -w --stdin),$1" || exit 2
}

# 差分あり・0 件・削除・リネーム
new_repo; echo x >> docs/a.md; commit_merge
check "md の変更" changed files=1; checked "md の変更の検査対象" docs/a.md
new_repo; echo x >> src/a.rs; commit_merge
check "md 以外だけの変更は 0 件" changed files=0
new_repo; echo '#bad' >> README.md; echo '#bad' > docs/README.md; commit_base; echo x >> README.md; commit_merge
check "ルートのファイル" changed files=1; checked "同じ名前の別のファイルを検査しない" README.md
new_repo; mkdir foo.md; echo '#bad' > foo.md/x.markdown; commit_base; GLOBS='foo.md'; echo x >> foo.md/x.markdown; commit_merge
check "名前が .md で終わるディレクトリの指定" changed files=1; checked "名前が .md で終わるディレクトリの検査対象" foo.md/x.markdown
new_repo; echo '#bad' > docs/UP.MD; commit_merge
check "大文字の拡張子" changed files=1
# .md を含まない変更を対象外にできるのは、英数字と . _ / * - だけで書かれ、.md で終わる glob だけ
for g in 'docs' '{docs,a}/**/*.md' 'docs/?.md' 'a b/*.md' $'**/*.md\ndocs' '**/*.mdx' '**/*'; do
  new_repo; GLOBS=$g; echo x >> src/a.rs; commit_merge
  check "md 以外だけの変更: $g" changed files=1
done
for g in '**/*.md' 'docs/*.md' './docs/a-b_c.md' $'README.md\ndocs/**/*.md'; do
  new_repo; GLOBS=$g; echo x >> src/a.rs; commit_merge
  check "md 以外だけの変更は 0 件: $g" changed files=0
done
new_repo; commit_merge
check "差分が空" changed files=0
new_repo; git rm -q docs/a.md; commit_merge
check "削除だけは 0 件" changed files=0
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
new_repo; echo x >> vendor/v.md; echo x >> docs/a.md; commit_merge
check "変更したファイルの一部が除外" changed files=2; checked "除外されないものだけ検査する" docs/a.md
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
# 否定の行は、変更していないファイルの除外も解くので全件にする。迷うものも全件、字のままの `!` は差分のまま
BOM=$'\xef\xbb\xbf'
for body in '!docs/b.md' $'docs/*\n!docs/b.md' ' !x' $'\t!x' "$BOM!x" "$BOM !x" $'a\r\n!x' $'a\r!x' $'\xe3\x80\x80!x' '[!a].md' '"!x' $'a\n\n  !x\nb'; do
  new_repo; printf '%s\n' "$body" > .markdownlintignore; commit_base; echo x >> docs/a.md; commit_merge
  check "否定の行: $body" full ignore-negation
done
for body in '\!x' '# !x' '#!x' 'a!b' 'vendor/!x' '/!x' '-!x' ']!x' '*!x' '?!x' '.!x' '_!' $'\r\n' ''; do
  new_repo; printf '%s\n' "$body" > .markdownlintignore; commit_base; echo x >> docs/a.md; commit_merge
  check "否定でない行: $body" changed files=1; checked "否定でない行の検査対象: $body" docs/a.md
done
for body in 'a\0!x\n' 'a\001\n'; do
  new_repo; printf '%b' "$body" > .markdownlintignore; commit_base; echo x >> docs/a.md; commit_merge
  check "制御文字を含む除外の指定: $body" full config-unreadable
done
new_repo; printf '\xef\xbb\xbfdocs/\r\n' > .markdownlintignore; commit_base; echo x >> docs/a.md; echo x >> README.md; commit_merge
check "BOM と CRLF の除外" changed files=2; checked "BOM と CRLF の除外の検査対象" README.md
new_repo; printf 'vendor/' > .markdownlintignore; commit_base; echo x >> vendor/v.md; echo x >> docs/a.md; commit_merge
check "末尾の改行が無い除外" changed files=2; checked "末尾の改行が無い除外の検査対象" docs/a.md
new_repo; rm .markdownlintignore; commit_base; echo x >> vendor/v.md; commit_merge
check "除外の指定なし" changed files=1; checked "除外の指定なしの検査対象" vendor/v.md

# 使えない glob は全件（オプション・リポジトリの外を指しうる）
for bad in '--config=x.json' '-c' '!docs/a.md' '/abs/*.md' '../*.md' 'docs/../*.md' '~/x.md' 'a\b.md' 'C:/x.md' \
  '{/abs,docs}/*.md' '{docs,/abs}/*.md' '@(/abs|docs)/*.md' '@(docs|/abs)/*.md' \
  '日本/*.md' $'\xe3\x82\xab\xe3\x82\x99/*.md' $'\xe3\x80\x80--config=x.json' $'\xc2\xa0--config=x.json' $'--rules\xe3\x80\x80' \
  $'docs/*.md\xe2\x80\x83' $'a\tb.md' $'a\x7fb.md' $'a\xff.md'; do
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
for body in '{"\u0065xtends":"./base.json"}' '"\x65xtends": base.json' $'? "ext\\\n  ends"\n: ./base.yaml' $'? "ext\\\r\n  ends"\r\n: ./base.yaml' \
  $'MD041: false\r\nextends: base.yaml\r\n' '"extends" = "base.toml"' 'a: {extends: base.yaml}'; do
  for f in .markdownlint.json .markdownlint.yaml .markdownlintrc; do
    new_repo; rm .markdownlint.json; printf '%s\n' "$body" > "$f"; commit_base; echo x >> docs/a.md; commit_merge
    detect; expect "extends の書き方: $f $body" "$MODE:${LOG##*reason=}" full:config-extends
  done
done
for f in .markdownlint.json .markdownlint.yaml .markdownlintrc .markdownlintignore; do
  new_repo; rm -f "$f"; ln -s nowhere "$f"; commit_base; echo x >> docs/a.md; commit_merge
  detect; expect "指し先の無いリンクの設定: $f" "$MODE:${LOG##*reason=}" full:config-unreadable
  new_repo; rm -f "$f"; mkdir "$f"; echo x > "$f/x"; commit_base; echo x >> docs/a.md; commit_merge
  detect; expect "ディレクトリの設定: $f" "$MODE:${LOG##*reason=}" full:config-unreadable
done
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
new_repo; ln -s README.md l.md; commit_base; rm l.md; commit_merge
check "リンクの削除" full symlink-change
new_repo; mkdir 'd[x]'; echo '#bad' > 'd[x]/a.txt'; ln -s a.txt 'd[x]/l.md'; commit_base; echo x >> 'd[x]/a.txt'; commit_merge
check "扱えない名前のリンク" full unsafe-path
new_repo; rm docs/a.md; ln -s ../README.md docs/a.md; commit_merge
check "ファイルからリンクへの変更" full type-change
new_repo; mkdir real; echo '#bad' > real/a.txt; ln -s ../real/a.txt docs/l.md; commit_base; echo x >> real/a.txt; commit_merge
check "ファイルのリンクの指し先（md 以外）" changed files=1; checked "リンクの名前で検査" docs/l.md
new_repo; GLOBS='skills/**/*.md'; mkdir -p .agents/skills/s .agents/skills/t; echo '#bad' > .agents/skills/s/SKILL.md; echo '#bad' > .agents/skills/t/SKILL.md
ln -s .agents/skills skills; commit_base; echo x >> .agents/skills/s/SKILL.md; commit_merge
check "ディレクトリのリンクの先の変更" changed files=2; checked "リンクの先の、変更したものだけ検査" skills/s/SKILL.md
new_repo; GLOBS=$'skills/**/*.md\ndocs/*.md'; mkdir -p .agents/skills/s; echo '#bad' > .agents/skills/s/SKILL.md; ln -s .agents/skills skills; ln -s b.md docs/l.md
commit_base; echo x >> docs/a.md; commit_merge
check "変更に関わらないリンク" changed files=1; checked "変更に関わらないリンクは検査しない" docs/a.md
new_repo; GLOBS=$'skills/**/*.md'; mkdir -p .agents/skills/s; echo '#bad' > .agents/skills/s/SKILL.md; ln -s ../../.agents/skills docs/sub/up; ln -s .agents/skills/ skills; commit_base
echo x >> .agents/skills/s/SKILL.md; commit_merge
check "../ で始まる指し先と / で終わる指し先" changed files=3; checked "../ と / の検査対象" skills/s/SKILL.md
new_repo; mkdir docs-x; echo '#bad' > docs-x/b.md; ln -s docs lnk; commit_base; echo x >> docs-x/b.md; commit_merge
check "指し先と名前の前方が同じディレクトリの変更" changed files=1; checked "指し先と名前の前方が同じ検査対象" docs-x/b.md
new_repo; ln -s src lnk; commit_base; echo x >> src/a.rs; commit_merge
check "リンクの先の md でない変更" changed files=0
new_repo; alias_file $'\xe8\xaa\xac/a.txt' x; git update-index --add --cacheinfo "120000,$(printf '\xe8\xaa\xac' | git hash-object -w --stdin),lnk"
git commit -qm link; BASE=$(git rev-parse HEAD); git checkout-index -a -f; alias_file docs/a.md '#changed'; commit_merge index; [ -e .GIT ] || mkdir .GIT
check "名前を同一視する FS の ASCII 以外の指し先" full ambiguous-name
new_repo; mkdir d; for i in $(seq 1 10); do echo '# t' > "d/f$i.md"; done
for i in $(seq 1 101); do ln -s d "l$i"; done; commit_base; for i in $(seq 1 10); do echo x >> "d/f$i.md"; done; commit_merge
check "リンク経由の対象 1010 件" full too-many-files
# 上限は、.md の絞り込みの後の件数と、先に数えた指し先の無いリンクの数で決まる
new_repo; mkdir d; for i in $(seq 1 1001); do echo x > "d/f$i.txt"; done; ln -s d lnk; commit_base
for i in $(seq 1 1001); do echo y >> "d/f$i.txt"; done; commit_merge
check "リンク経由の .md でない変更 1001 件" changed files=0
many_alias() { # 指し先の無いリンクの数 リンク経由の対象の数
  new_repo; mkdir d; for i in $(seq 1 "$2"); do echo '# t' > "d/f$i.md"; done; ln -s d lnk
  for i in $(seq 1 "$1"); do ln -s nowhere "x$i.md"; done; commit_base
  for i in $(seq 1 "$2"); do echo x >> "d/f$i.md"; done; commit_merge
}
new_repo; mkdir d; echo '# t' > d/X.MD; ln -s d lnk; commit_base; echo x >> d/X.MD; commit_merge
check "リンク経由の大文字の拡張子" changed files=2
# `**/*.md` が `.MD` に一致するのは、大文字小文字を区別しない FS だけ（markdownlint-cli の glob の設定）
if same CASE; then want=$'d/X.MD\nlnk/X.MD'; else want=""; fi
checked "リンク経由の大文字の拡張子の検査対象" "$want"
many_alias 5 995; check "指し先の無いリンク 5 件とリンク経由の対象 995 件" changed files=1995
many_alias 5 996; check "指し先の無いリンク 5 件とリンク経由の対象 996 件" full too-many-files
new_repo; mkdir -p .agents/skills/s; echo '#bad' > .agents/skills/s/SKILL.md; ln -s .agents/skills skills; commit_base
echo x >> src/a.rs; commit_merge
check "ディレクトリのリンクがあっても 0 件" changed files=0
new_repo; ln -s . docs/self; commit_base; echo x >> src/a.rs; commit_merge
detect; expect "自分のディレクトリを指すリンク" "$MODE:${LOG##*reason=}" full:link-target
for t in / /etc/hosts ../../x ../.. ./a.md a.md/. sub/../a.md sub//c.md x/./y .. $'a\tb' ..//b.md ../..//x.md .//b.md //b.md b.md// ../ ; do
  new_repo; ln -s "$t" docs/l.md; commit_base; echo x >> docs/b.md; commit_merge
  # 指し先はこのテストの外かもしれないので、全件の検査とは照合しない
  detect; expect "解決しない指し先: $t" "$MODE:${LOG##*reason=}" full:link-target
done
new_repo; BLOB=$(printf 'a.md\0x' | git hash-object -w --stdin); git update-index --add --cacheinfo "120000,$BLOB,docs/l.md"; git commit -qm nul
BASE=$(git rev-parse HEAD); git checkout-index -a -f 2> /dev/null; echo x >> docs/b.md; git add docs/b.md; git commit -qm c; PR=$(git rev-parse HEAD)
MERGE=$(git commit-tree "HEAD^{tree}" -p "$BASE" -p "$PR" -m merge); git update-ref --no-deref HEAD "$MERGE"; EXP=$MERGE PRH=$PR
check "NUL を含む指し先" full link-target
new_repo; mkdir real; echo '#bad' > real/a.txt; ln -s a.txt real/x.md; ln -s real lnk; commit_base; echo x >> real/a.txt; commit_merge
check "リンクを含む指し先" full link-chain
# `../` を取り除くと空のセグメントが先頭の `/` に見える指し先（取り除いた後だけを見ると、変更を見落とす）
new_repo; echo '#bad' > x.txt; ln -s ..//x.txt docs/l.md; commit_base; echo y >> x.txt; commit_merge
detect; expect "取り除くと / で始まる指し先" "$MODE:${LOG##*reason=}" full:link-target
new_repo; mkdir real; echo '#bad' > real/a.md; ln -s real d1; ln -s d1/a.md l.md; commit_base; echo x >> real/a.md; commit_merge
check "リンクを経由する指し先" changed files=3; checked "リンクを経由する指し先の検査対象" $'d1/a.md\nl.md\nreal/a.md'
new_repo; mkdir real; echo '#bad' > real/a.md; echo '#bad' > real/b.md; ln -s real d1; ln -s d1 d2; mkdir deep; ln -s ../d2 deep/d3; commit_base; echo x >> real/a.md; commit_merge
check "3 段のリンク" changed files=4; checked "3 段のリンクの検査対象" $'d1/a.md\nd2/a.md\ndeep/d3/a.md\nreal/a.md'
# 組織のリポジトリにある形: 隠しディレクトリのリンクと、それを経由するリンク（どちらも glob の範囲外）
new_repo; mkdir -p .agents/skills/s/scripts .claude/skills .claude/workflows; echo '#bad' > .agents/skills/s/SKILL.md; echo x > .agents/skills/s/scripts/s.js
ln -s ../../.agents/skills/s .claude/skills/s; ln -s ../skills/s/scripts/s.js .claude/workflows/s.js; commit_base; echo x >> docs/a.md; commit_merge
check "隠しディレクトリのリンクを経由するリンク" changed files=1; checked "隠しディレクトリのリンクを経由するリンクの検査対象" docs/a.md
new_repo; mkdir docs-x; ln -s ../docs/b.md docs-x/l.md; ln -s docs lnk; commit_base; echo x >> docs/a.md; commit_merge
check "指し先と名前の前方が同じディレクトリのリンク" changed files=2; checked "前方が同じディレクトリのリンクの検査対象" $'docs/a.md\nlnk/a.md'
new_repo; mkdir Real; echo '#bad' > Real/a.txt; ln -s a.txt Real/x.md; ln -s REAL lnk; commit_base; echo x >> Real/a.txt; commit_merge
detect; expect "綴りの違う、リンクを含む指し先" "$MODE:${LOG##*reason=}" full:link-chain
new_repo; mkdir real; echo '#bad' > real/a.md; ln -s real D1; ln -s d1/a.md l.md; commit_base; echo x >> real/a.md; commit_merge
# 区別する FS では l.md は指し先が無く、リンク自身としても対象に残る
if same CASE; then check "綴りの違うリンクの経由" changed files=3; else check "綴りの違うリンクの経由" changed files=4; fi
new_repo; ln -s l2.md docs/l1.md; ln -s l1.md docs/l2.md; commit_base; echo x >> docs/b.md; commit_merge
check "循環するリンク" full link-chain
many_hops() { # 段数
  new_repo; ln -s docs/b.md h0; for i in $(seq 1 "$1"); do ln -s "h$((i - 1))" "h$i"; done; commit_base; GLOBS='docs'; echo x >> docs/b.md; commit_merge
}
many_hops 20; check "リンク 21 本の経由" changed files=22; checked "リンク 21 本の経由の検査対象" docs/b.md
many_hops 41; check "リンク 42 本の経由" full link-chain
new_repo; ln -s b.md docs/l1.md; ln -s l1.md docs/l2.md; commit_base; echo x >> docs/b.md; commit_merge
check "リンクを指すリンク" changed files=3; checked "リンクを指すリンクの検査対象" $'docs/b.md\ndocs/l1.md\ndocs/l2.md'
new_repo; ln -s l.md docs/l.md; commit_base; echo x >> docs/b.md; commit_merge
check "自分を指すリンク" full link-chain
new_repo; ln -s b.md docs/b; ln -s ../docs-x/b.md docs/c.md; mkdir docs-x; echo '#bad' > docs-x/b.md; commit_base; echo x >> docs-x/b.md; commit_merge
check "名前の前方一致は経由とみなさない" changed files=2; checked "前方一致の検査対象" $'docs-x/b.md\ndocs/c.md'
new_repo; mkdir -p 'real'; echo '#bad' > 'real/[x].txt'; ln -s real x.md; commit_base; GLOBS='x.md'; echo x >> 'real/[x].txt'; commit_merge
detect; expect "リンクの先の扱えない名前" "$MODE:${LOG##*reason=}" full:unsafe-path
new_repo; mkdir Real; echo '#bad' > Real/x.md; ln -s REAL lnk; commit_base; GLOBS='lnk/*.md'; echo x >> Real/x.md; commit_merge
check "綴りの違う指し先" changed files=2
if same CASE; then checked "綴りの違う指し先の検査対象" lnk/x.md; else checked "綴りの違う指し先の検査対象" ""; fi
new_repo; mkdir real; echo '#bad' > real/x.md; ln -s real lnk; commit_base; GLOBS='lnk/*.md'; git rm -q real/x.md; mkdir -p real; echo '#bad' > real/y.md; commit_merge
check "リンクの先の削除" changed files=2; checked "リンクの先の削除と追加" lnk/y.md

# --- ファイルごとの違反以外で全件の実行が失敗する条件: 差分（0 件・すべて除外・差分あり）でも全件と同じ結果になる
kinds='none ignored changed'
change_for() { # 0 件 / すべて除外 / 差分あり
  case "$1" in
    none) echo x >> src/a.rs ;;
    ignored) echo x >> vendor/v.md ;;
    changed) echo x >> docs/b.md ;;
  esac
  commit_merge
}
for kind in $kinds; do
  for f in .markdownlint.json .markdownlint.jsonc .markdownlint.yaml .markdownlint.yml; do
    new_repo; rm .markdownlint.json; printf '{"MD041": false,\n' > "$f"; [ "$f" != .markdownlint.yaml ] || printf 'a: [\n' > "$f"; commit_base; change_for "$kind"
    same_as_full "構文不正な ${f}（${kind}）" changed
  done
  new_repo; printf '{' > .markdownlintrc; commit_base; change_for "$kind"
  same_as_full "構文不正な .markdownlintrc（${kind}）" changed; full_rc "構文不正な .markdownlintrc（${kind}）" 4
  # 選ばれる順（.jsonc → .json → .yaml → .yml）。読めないものは飛ばして次が使われる
  new_repo; printf '{' > .markdownlint.jsonc; commit_base; change_for "$kind"
  same_as_full "先の設定だけ構文不正（${kind}）" changed
  new_repo; printf '{' > .markdownlint.yml; commit_base; change_for "$kind"
  same_as_full "後の設定だけ構文不正（${kind}）" changed
  # 構文は正しいが、値の誤りで落ちる設定（front matter・リンク・参照の定義があるファイルで落ちる）
  for body in '{"MD025":{"front_matter_title":"("}}' '{"MD041":{"front_matter_title":"["}}' '{"MD051":{"ignored_pattern":"("}}' \
    '{"MD053":{"ignored_definitions":5}}' '{"MD059":{"prohibited_texts":5}}' '{"MD044":{"names":[5]}}' '{"MD052":{"ignored_labels":5}}'; do
    new_repo; printf '%s\n' "$body" > .markdownlint.json
    printf -- '---\ntitle: x\n---\n\n# t\n\n[a](#t) [b][c]\n\n[c]: http://x.example\n' > docs/fm.md; commit_base; change_for "$kind"
    same_as_full "値の誤りで落ちる設定 ${body}（${kind}）" changed; full_rc "値の誤りで落ちる設定 ${body}（${kind}）" 4
  done
  # 誤りの無い設定（末尾のカンマとコメントのある JSONC・YAML・TOML として読めるもの・空）は差分のまま
  for pair in '.markdownlint.jsonc|{"MD041": false, /* c */ }' '.markdownlint.yaml|MD041: false' '.markdownlint.json|{"default": true, "MD013": {"line_length": 10}}' \
    '.markdownlint.yml|MD041 = false' '.markdownlint.json|' '.markdownlintrc|{"MD041": false}' '.markdownlintrc|MD041=false'; do
    new_repo; rm .markdownlint.json; printf '%s\n' "${pair#*|}" > "${pair%%|*}"; commit_base; change_for "$kind"
    check "誤りの無い設定 ${pair}（${kind}）" changed files=
  done
  # 指し先の無いリンクを glob が名指しすると、全件は開けずに失敗する（base から無い・PR で無くなる）
  new_repo; GLOBS=$'l.md\ndocs/*.md'; ln -s nowhere l.md; commit_base; change_for "$kind"
  same_as_full "指し先の無いリンク（${kind}）" changed; full_rc "指し先の無いリンク（${kind}）" 4
  new_repo; GLOBS=$'l.md\ndocs/*.md'; ln -s docs/a.md l.md; commit_base; git rm -q docs/a.md; change_for "$kind"
  same_as_full "PR で指し先が無くなるリンク（${kind}）" changed; full_rc "PR で指し先が無くなるリンク（${kind}）" 4
  # ディレクトリを指すリンクを glob が名指しすると、全件はファイルとして開いて失敗する
  new_repo; GLOBS=$'lnk\ndocs/*.md'; ln -s vendor lnk; rm .markdownlintignore; commit_base; change_for "$kind"
  same_as_full "ディレクトリを指すリンクの名指し（${kind}）" changed; full_rc "ディレクトリを指すリンクの名指し（${kind}）" 4
  new_repo; GLOBS='lnk/*.md'; ln -s docs lnk; commit_base; echo x >> docs/b.md; change_for none
  check "ディレクトリを指すリンクの配下（${kind}）" changed files=2; checked "ディレクトリを指すリンクの、変更した配下だけ（${kind}）" lnk/b.md
  # 崩れた glob
  for g in 'docs/[' '{docs' '(docs/*.md' 'docs/*.md)' '[]' '**/*.{md'; do
    new_repo; rm -f docs/a.md docs/b.md docs/sub/c.md README.md .hidden/h.md vendor/v.md; commit_base; GLOBS=$g
    mkdir -p docs vendor src; change_for "$kind"
    same_as_full "崩れた glob ${g}（${kind}）" changed
  done
done
# 検査するファイルが 1 つも無いリポジトリでは、全件は設定を読まずに成功する
new_repo; git rm -qr docs README.md .hidden vendor; printf '{' > .markdownlintrc; commit_base; echo x >> src/a.rs; commit_merge
same_as_full "md の無いリポジトリの構文不正な設定" changed; full_rc "md の無いリポジトリの構文不正な設定" 0

# 作業ツリーの種別がツリーと違う（core.symlinks=false の checkout など）。読む内容が判定と食い違うので全件
new_repo; ln -s docs/a.md alias.md; commit_base; echo x >> docs/a.md; commit_merge
# 書き出し済みのリンクは index と一致するので、消してから書き出す
rm -f alias.md && git -c core.symlinks=false checkout-index -- alias.md || exit 2
[ -f alias.md ] && [ ! -L alias.md ] || exit 2
check "通常ファイルとして展開されたリンク" full worktree-mismatch
new_repo; ln -s docs lnk; commit_base; echo x >> docs/a.md; commit_merge
# 書き出し済みのリンクは index と一致するので、消してから書き出す
rm -f lnk && git -c core.symlinks=false checkout-index -- lnk || exit 2
[ -f lnk ] && [ ! -L lnk ] || exit 2
check "通常ファイルとして展開されたディレクトリのリンク" full worktree-mismatch
new_repo; ln -s docs/a.md alias.md; commit_base; echo x >> docs/a.md; commit_merge; rm alias.md; ln -s docs/b.md alias.md
check "指し先の違うリンク" full worktree-mismatch
new_repo; ln -s docs lnk; commit_base; echo x >> docs/a.md; commit_merge; rm lnk; ln -s docs/ lnk
check "指し先の綴りの違うリンク" full worktree-mismatch
new_repo; ln -s docs lnk; commit_base; echo x >> docs/a.md; commit_merge; rm lnk; mkdir lnk
check "ディレクトリになったリンク" full path-mismatch
new_repo; echo x >> docs/a.md; commit_merge; rm docs/a.md; ln -s b.md docs/a.md
check "シンボリックリンクになった対象" full worktree-mismatch
new_repo; echo x >> docs/a.md; commit_merge; rm docs/a.md; mkfifo docs/a.md
check "FIFO になった対象" full worktree-mismatch
new_repo; mkdir real; echo '#bad' > real/a.md; ln -s real lnk; commit_base; echo x >> real/a.md; commit_merge; rm real/a.md; ln -s ../docs/b.md real/a.md
check "シンボリックリンクになったリンクの先の対象" full worktree-mismatch
new_repo; mkdir real; echo '#bad' > real/a.txt; ln -s real/a.txt x.md; commit_base; echo x >> real/a.txt; commit_merge
rm real/a.txt; ln -s ../docs/b.md real/a.txt
check "シンボリックリンクになった、リンク経由の .md でない対象" full worktree-mismatch
# 種別が同じなら差分のまま（末尾の / を含む指し先も、同じ綴りなら一致する）
new_repo; ln -s docs/ lnk; ln -s docs/a.md alias.md; commit_base; echo x >> docs/a.md; commit_merge
check "作業ツリーでも同じリンク" changed files=3; checked "作業ツリーでも同じリンクの検査対象" $'alias.md\ndocs/a.md\nlnk/a.md'
# submodule の参照の変更・種別の変更
new_repo; git update-index --add --cacheinfo "160000,$BASE,sub"; commit_merge index
check "submodule の追加" full gitlink-change
new_repo; git update-index --add --cacheinfo "160000,$BASE,sub"; git commit -qm sub; BASE=$(git rev-parse HEAD)
git update-index --force-remove sub; commit_merge index
check "submodule の削除" full gitlink-change
new_repo; git update-index --add --cacheinfo "160000,$BASE,sub"; git commit -qm sub; FIRST=$BASE; BASE=$(git rev-parse HEAD)
[ "$FIRST" != "$BASE" ] || exit 2
git update-index --cacheinfo "160000,$BASE,sub"; commit_merge index; git config diff.ignoreSubmodules all
check "diff.ignoreSubmodules で参照の更新を隠せない" full gitlink-change

# ファイル名（字のまま扱えないものは全件、それ以外は検査される）
for f in '-x.md' '#x.md' '!x.md' 'a b.md' '$(id).md' '`id`.md' ';x.md' "q'x.md" '"x".md' '{a,b}.md' '(g)/x.md' 'a+b.md' '日本語/説明.md' \
  '::error::x.md' '%0A.md' 'a|b.md' 'a&b.md' '^a$.md' ' lead.md' 'd /x.md' '--config.md' '@x/y.md' '~x.md' 'x.md.md' \
  $'\xe3\x82\xac\xe3\x82\xa4\xe3\x83\x89.md' $'\xea\xb0\x80/\xed\x95\x9c.md' $'\xef\xbc\xb2\xef\xbc\xa5\xef\xbc\xa1\xef\xbc\xa4.md' \
  $'\xf0\x9f\x98\x80.md' $'\xf0\x9f\x91\xa8\xe2\x80\x8d\xf0\x9f\x91\xa9\xe2\x80\x8d\xf0\x9f\x91\xa7/\xe2\x9d\xa4\xef\xb8\x8f.md' \
  $'\xc3\xa9\xc3\x9f\xc5\xbf\xc4\xb0\xc4\xb1.md' $'a\xc2\xa0b.md' $'a\xe3\x80\x80.md' $'a\xe2\x80\x8bb.md' $'\xd7\xa9\xd7\x9c.md' \
  $'\xef\xbb\xbfb.md' $'\xe3\x80\x80lead.md' $'a\xe2\x80\xaeb.md'; do
  new_repo; mkdir -p "$(dirname -- "./$f")"; echo '#bad' > "./$f"; commit_merge
  check_name "名前: $f" "$f" "$f"
  case "$LOG$(cat "$OUT")" in *"$f"*) ng "名前がログか出力に出た: $f" ;; *) ok ;; esac
done
# U+2028 を含む名前は `**` に一致しない（全件でも検査されない）
new_repo; f=$'\xe2\x80\xa8a.md'; echo '#bad' > "./$f"; commit_merge
check_name "U+2028 の名前（全件でも検査されない）" "$f" ""
# 分解形（NFD）の名前。git add は macOS で合成形に直すので、index に直接入れて書き出す
for f in $'\xe3\x82\xab\xe3\x82\x99\xe3\x82\xa4\xe3\x83\x88\xe3\x82\x99.md' $'\xe3\x82\xab\xe3\x82\x99/e\xcc\x81.md' \
  $'\xe1\x84\x92\xe1\x85\xa1\xe1\x86\xab.md' $'a\xcc\xa7\xcc\x81.md' $'a\xcc\x81\xcc\xa7.md' $'\xe2\x84\xaa.md'; do
  new_repo; git config core.precomposeunicode false
  git update-index --add --cacheinfo "100644,$(echo '#bad' | git hash-object -w --stdin),$f"; commit_merge index
  check_name "分解形の名前: $f" "$f" "$f"
done
# 綴りだけが違う名前が 1 つのファイルになる FS（macOS など）では、commit のパスとディスクの名前がずれるので全件
collide() { # 名前 base にあるパス PR で変えるパス
  new_repo; git config core.precomposeunicode false; git config core.ignorecase false
  BLOB=$(echo '#bad' | git hash-object -w --stdin)
  git update-index --add --cacheinfo "100644,$BLOB,$2" && git commit -qm base2 || exit 2
  BASE=$(git rev-parse HEAD) || exit 2
  # ディスクの名前を base 側の綴りで先に作る
  git checkout-index -f -- "$2" || exit 2
  git update-index --add --cacheinfo "100644,$BLOB,$3"; commit_merge index
  if [ "$4" = CASE ]; then
    check "$1" full case-collision
  elif same "$4" && ! non_ascii "$3"; then
    check "${1}（区別しない FS）" full path-mismatch
  else
    check_name "$1" "$3" "$3"
  fi
}
echo x > "$ROOT/probe/"$'\xe3\x82\xac'
collide "大文字小文字だけ違うディレクトリ" up/x.md UP/y.md CASE
collide "NFC と NFD のディレクトリ" $'\xe3\x82\xac/x.md' $'\xe3\x82\xab\xe3\x82\x99/y.md' $'\xe3\x82\xab\xe3\x82\x99'
collide "NFD と NFC のディレクトリ" $'\xe3\x82\xab\xe3\x82\x99/x.md' $'\xe3\x82\xac/y.md' $'\xe3\x82\xab\xe3\x82\x99'
collide "ケルビン記号と k のディレクトリ" $'\xe2\x84\xaa/x.md' k/y.md $'\xe2\x84\xaa'
# ignore の照合は大文字小文字を区別しない。対象と綴りだけ違う名前が tree にあれば全件（FS によらない）
twin() { # 名前 変えていないパス 変えるパス mode reason
  new_repo; git config core.precomposeunicode false; git config core.ignorecase false
  BLOB=$(echo '#bad' | git hash-object -w --stdin)
  for f in "$2" "$3"; do git update-index --add --cacheinfo "100644,$BLOB,$f" || exit 2; done
  git commit -qm base2; BASE=$(git rev-parse HEAD); git checkout-index -a -f
  git update-index --add --cacheinfo "100644,$(echo '#changed' | git hash-object -w --stdin),$3"; commit_merge index
  if [ "$FOLDS" = 1 ] && non_ascii "$3"; then check "$1" full ambiguous-name; return; fi
  check "$1" "$4" "$5"
  [ "$4" = full ] || checked "$1 の検査対象" "$3"
}
twin "ファイルの綴り違い" docs/A.md docs/a.md full case-collision
twin "拡張子の綴り違い" docs/a.MD docs/a.md full case-collision
twin "ディレクトリの綴り違い" DOCS/x.md docs/a.md full case-collision
twin "ファイルとディレクトリの綴り違い" DOCS docs/a.md full case-collision
twin "途中のディレクトリの綴り違い" docs/SUB/x.md docs/sub/c.md full case-collision
twin "関係しない綴り違い" other/Q.txt docs/a.md changed files=1
twin "名前の前方一致" docs/A.md.txt docs/a.md changed files=1
twin "é と É" $'docs/\xc3\x89.md' $'docs/\xc3\xa9.md' full case-collision
twin "判定できない文字だけが違う名前" $'docs/\xc3\xa8.md' $'docs/\xc3\xa9.md' full case-collision
twin "全角の英字" $'docs/\xef\xbc\xa1.md' $'docs/\xef\xbd\x81.md' full case-collision
twin "キリル文字" $'docs/\xd0\x94.md' $'docs/\xd0\xb4.md' full case-collision
twin "判定できない文字の数が違う名前" $'docs/\xc3\xa8\xc3\xa8.md' $'docs/\xc3\xa9.md' changed files=1
twin "日本語どうし" $'docs/\xe8\xaa\xac.md' $'docs/\xe6\x89\x8b.md' changed files=1
twin "絵文字どうし" $'docs/\xf0\x9f\x98\x80.md' $'docs/\xf0\x9f\x98\x81.md' changed files=1
twin "日本語のディレクトリの ASCII の綴り違い" $'\xe8\xaa\xac/A.md' $'\xe8\xaa\xac/a.md' full case-collision
new_repo; BLOB=$(echo '#bad' | git hash-object -w --stdin); for f in other/Q.txt other/q.txt; do git update-index --add --cacheinfo "100644,$BLOB,$f"; done
git commit -qm b; BASE=$(git rev-parse HEAD); git checkout-index -a -f; echo x >> docs/a.md; git add docs/a.md; git commit -qm c; PR=$(git rev-parse HEAD)
MERGE=$(git commit-tree "HEAD^{tree}" -p "$BASE" -p "$PR" -m merge); git update-ref --no-deref HEAD "$MERGE"; EXP=$MERGE PRH=$PR
check "対象に関わらない綴り違いの組" changed files=1; checked "対象に関わらない綴り違いの組の検査対象" docs/a.md
link_twin() { # 名前 リンク 指し先 綴り違い 変えるパス
  new_repo; git config core.ignorecase false; BLOB=$(echo '#bad' | git hash-object -w --stdin)
  git update-index --add --cacheinfo "120000,$(printf '%s' "$3" | git hash-object -w --stdin),$2"
  for f in "$4" "$5"; do git update-index --add --cacheinfo "100644,$BLOB,$f"; done
  git commit -qm b; BASE=$(git rev-parse HEAD); git checkout-index -a -f 2> /dev/null
  git update-index --add --cacheinfo "100644,$(echo '#changed' | git hash-object -w --stdin),$5"; commit_merge index
  check "$1" full case-collision
}
link_twin "リンクの綴り違い" lnk docs LNK docs/a.md
link_twin "リンクの先の綴り違い" x.md real real/Q.txt real/q.txt
# ASCII 以外の名前が ASCII の設定・glob と同一視される FS（区別する FS では関係しない名前として扱う）
other() { # 名前 区別する FS での mode と reason
  if [ "$FOLDS" = 1 ]; then check "$1" full ambiguous-name; else check "$1" "$2" "$3"; fi
}
for f in $'.mar\xe2\x84\xaadownlint.json' $'.markdownlint.j\xc5\xbfon'; do
  new_repo; git rm -q .markdownlint.json; alias_file "$f" '{"MD018":false,"MD041":false}'; git commit -qm base2; BASE=$(git rev-parse HEAD)
  git checkout-index -a -f; alias_file "$f" '{"MD041":false}'; commit_merge index
  if [[ "$f" == .markdownlint* ]]; then check "設定の別名: $f" full config-change; else other "設定の別名: $f" changed files=0; fi
  new_repo; git rm -q .markdownlint.json; alias_file "$f" '{"MD018":false}'; git commit -qm base2; BASE=$(git rev-parse HEAD)
  git checkout-index -a -f; git update-index --force-remove "$f"; commit_merge index
  if [[ "$f" == .markdownlint* ]]; then check "設定の別名の削除: $f" full config-change; else other "設定の別名の削除: $f" changed files=0; fi
done
for pair in $'docs/s.md docs/\xc5\xbf.md' $'docs/ss.md docs/\xc3\x9f.md' $'docs/fi.md docs/\xef\xac\x81.md' $'\x6b/*.md \xe2\x84\xaa/x.md'; do
  new_repo; GLOBS=${pair%% *}; alias_file "${pair#* }" '#bad'; commit_merge index
  check_name "glob の別名: $pair" "${pair#* }" ""
done
new_repo; alias_file $'src/\xe8\xaa\xac.rs' x; commit_merge index; other "md でない ASCII 以外の名前" changed files=0
new_repo; BLOB=$(printf 'docs/b.md' | git hash-object -w --stdin); git update-index --add --cacheinfo "120000,$BLOB,"$'s\xe2\x84\xaa.md'
git commit -qm link; BASE=$(git rev-parse HEAD); git checkout-index -a -f; alias_file docs/a.md '#changed'; commit_merge index
other "変えていない ASCII 以外の名前のリンク" changed files=1
new_repo; alias_file $'docs/\xe8\xaa\xac.md' '#bad'; git commit -qm base2; BASE=$(git rev-parse HEAD); git checkout-index -a -f
alias_file docs/a.md '#changed'; commit_merge index
check "変えていない ASCII 以外の名前は差分のまま" changed files=1; checked "変えていない ASCII 以外の名前の検査対象" docs/a.md
# 名前を同一視する FS の見分け方（.git と、一時ディレクトリに置いた名前）を、区別する FS でも確かめる
new_repo; alias_file $'docs/\xe8\xaa\xac.md' '#bad'; commit_merge index; [ -e .GIT ] || mkdir .GIT
check "大文字小文字を区別しない作業ツリー" full ambiguous-name
new_repo; echo '#bad' > 'docs/~a z~.md'; commit_merge; [ -e .GIT ] || mkdir .GIT
check "大文字小文字を区別しない作業ツリーの ASCII の端の文字" changed files=1; checked "ASCII の端の文字の検査対象" 'docs/~a z~.md'
new_repo; alias_file $'src/\xe8\xaa\xac.rs' x; commit_merge index; [ -e .GIT ] || mkdir .GIT
check "大文字小文字を区別しない作業ツリーの md でない名前" full ambiguous-name
new_repo; alias_file $'.mar\xe2\x84\xaadownlint.json' x; git commit -qm base2; BASE=$(git rev-parse HEAD)
git update-index --force-remove $'.mar\xe2\x84\xaadownlint.json'; commit_merge index; [ -e .GIT ] || mkdir .GIT
check "大文字小文字を区別しない作業ツリーの削除" full ambiguous-name
new_repo; BLOB=$(printf 'docs/b.md' | git hash-object -w --stdin); git update-index --add --cacheinfo "120000,$BLOB,"$'s\xe2\x84\xaa.md'
git commit -qm link; BASE=$(git rev-parse HEAD); git checkout-index -a -f; alias_file docs/a.md '#changed'; commit_merge index; [ -e .GIT ] || mkdir .GIT
check "大文字小文字を区別しない作業ツリーのリンク" full ambiguous-name
new_repo; echo x >> docs/a.md; commit_merge; [ -e .GIT ] || mkdir .GIT
check "大文字小文字を区別しない作業ツリーの ASCII の名前" changed files=1; checked "大文字小文字を区別しない作業ツリーの検査対象" docs/a.md
new_repo; echo x >> docs/a.md; commit_merge; rm docs/a.md
check "ディスクに無いファイル" full path-mismatch
new_repo; ln -s docs/b.md l.md; commit_base; echo x >> docs/a.md; commit_merge; rm l.md
check "ディスクに無いリンク" full path-mismatch
new_repo; mkdir real; echo x > real/a.txt; ln -s real x.md; commit_base; echo y >> real/a.txt; commit_merge; rm real/a.txt
check "ディスクに無い、リンクの先の変更" full path-mismatch
new_repo; git update-index --add --cacheinfo "100644,$(echo x | git hash-object -w --stdin),"$'src/a\nb.rs'
git commit -qm newline; BASE=$(git rev-parse HEAD); git checkout-index -a -f; echo x >> docs/a.md; commit_merge
check "改行を含む変更していない名前" full unsafe-path
for f in 'a[1].md' 'a]b.md' 'a*b.md' 'a?b.md' 'a\b.md' $'a\nb.md' $'a\n!*.md' $'a\tb.md' $'a\rb.md' $'a\001b.md'; do
  new_repo; echo '#bad' > "./$f"; commit_merge
  detect; expect "全件にする名前: $f" "$MODE" full
  expect "出力の行数: $f" "$(wc -l < "$OUT" | tr -d ' ')" 2
done
for tail in ' ' $'\xe3\x80\x80' $'\xc2\xa0' $'\xe1\x9a\x80' $'\xe2\x80\x83' $'\xe2\x80\xaf' $'\xe2\x81\x9f' $'\xe2\x80\xa8' $'\xef\xbb\xbf' $'\xc2\x85' $'\xe8\xaa\xac'; do
  new_repo; GLOBS='docs'; alias_file "docs/trail.md$tail" '#bad'; commit_merge index
  if [ "$tail" = ' ' ] || [ "$FOLDS" = 0 ]; then want=unsafe-path; else want=ambiguous-name; fi
  check "末尾の文字: [$tail]" full "$want"
  new_repo; BLOB=$(printf 'docs' | git hash-object -w --stdin); git update-index --add --cacheinfo "120000,$BLOB,ln$tail"
  git commit -qm link; BASE=$(git rev-parse HEAD); git checkout-index -a -f; alias_file docs/a.md '#changed'; commit_merge index
  check "リンクの末尾の文字: [$tail]" full "$want"
done
for f in 'docs/a~' 'docs/a!' 'docs/aZ' 'docs/a0'; do
  new_repo; GLOBS='docs'; echo x > "$f"; commit_merge
  check "末尾に許す文字: $f" changed files=1
done
# UTF-8 でない名前は、全件の検査が開けずに失敗するので全件にする（変更していなくても）。正しい並びを間に挟んで、
# 取り除くと正しく見える並び（\xe3 + é + \x81\x82 など）も含める。正しい UTF-8 の端の値は差分のまま
for f in $'\xff.md' $'\x80.md' $'\xc0\xaf.md' $'\xc3.md' $'\xe0\x9f\xbf.md' $'\xe3\x81.md' $'\xed\xa0\x80.md' $'\xf0\x8f\xbf\xbf.md' $'\xf4\x90\x80\x80.md' \
  $'\xf5\x80\x80\x80.md' $'src/\xff.rs' $'\xff/x.rs' \
  $'\xe3\xc3\xa9\x81\x82.md' $'\xf0\xc3\xa9\x9f\x98\x80.md' $'\xe3\xe3\x81\x82\x81\x82.md' $'\xc3\xc3\xa9\xa9.md' $'\xed\xc3\xa9\x9f\xbf.md' \
  $'\xf4\xe3\x81\x82\x8f\xbf\xbf.md' $'a\xe3\x81\x82\xc3.md'; do
  new_repo; git update-index --add --cacheinfo "100644,$(echo x | git hash-object -w --stdin),$f"; git commit -qm bytes; BASE=$(git rev-parse HEAD)
  git update-index --add --cacheinfo "100644,$(echo '#changed' | git hash-object -w --stdin),docs/a.md"; commit_merge index; git checkout-index -f docs/a.md
  detect; expect "UTF-8 でない名前: $f" "$MODE:${LOG##*reason=}" full:unsafe-path
done
for f in $'\xc2\x80x' $'\xdf\xbfx' $'\xe0\xa0\x80x' $'\xec\xbf\xbfx' $'\xed\x9f\xbfx' $'\xee\x80\x80x' $'\xef\xbf\xbdx' $'\xf0\x90\x80\x80x' $'\xf3\xbf\xbf\xbdx' $'\xf4\x8f\xbf\xbdx'; do
  new_repo; alias_file "src/$f" x; git commit -qm bytes; BASE=$(git rev-parse HEAD); git checkout-index -f docs/a.md
  alias_file docs/a.md '#changed'; commit_merge index
  detect; expect "正しい UTF-8 の名前: $f" "$MODE" changed
done
new_repo; echo x > $'src/a\tb.rs'; commit_merge
check "対象外の名前の制御文字" full unsafe-path
# 対象にならない名前（.md を含まない）は、扱えない文字があっても結果を変えない
new_repo; mkdir -p 'app/[id]'; echo x > 'app/[id]/p.ts'; echo x >> docs/a.md; commit_merge
check "対象外の名前の特殊文字" changed files=1

# 件数の上限
new_repo; mkdir many; for i in $(seq 1 1000); do echo '# t' > "many/f$i.md"; done; commit_merge
detect; expect "1000 件" "$MODE" changed
new_repo; mkdir many; for i in $(seq 1 1001); do echo '# t' > "many/f$i.md"; done; commit_merge
check "1001 件" full too-many-files

many_links() { # 件数
  new_repo; BLOB=$(printf '../docs/b.md' | git hash-object -w --stdin)
  for i in $(seq 1 "$1"); do printf '120000 %s\tln/l%s\n' "$BLOB" "$i"; done | git update-index --index-info
  git commit -qm links; BASE=$(git rev-parse HEAD); git checkout-index -a -f; echo x >> docs/a.md; commit_merge
}
many_links 1000; detect; expect "リンク 1000 件" "$MODE" changed
many_links 1001; check "リンク 1001 件" full too-many-files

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
detect; expect "リポジトリのルートでない" "$MODE:${LOG##*reason=}" full:unverified-diff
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
# 終端マーカーの後にデータがある・マーカーまで読めない・小文字の status
fake diff "printf 'lint-docs:end\\0:100644 100644 $Z $Z M\\0docs/a.md\\0'; exit 0"; check "git diff のマーカーの後" full diff-failed
fake diff "printf ':100644 100644 $Z $Z M\\0docs/a.md\\0:100644 100644 $Z $Z m\\0docs/b.md\\0'; exit 0"; check "git diff の小文字の status" full diff-failed
fake ls-tree "printf '100644 blob $Z\\tdocs/a.m'; exit 0"; check "git ls-tree が途中で切れた（通常ファイル）" full diff-failed
fake ls-tree "printf 'lint-docs:end\\000100644 blob $Z\\ta\\0'; exit 0"; check "git ls-tree のマーカーの後" full diff-failed
# rev-list が別の commit の親を返しても（第 1 親と第 2 親は正しくても）信用しない
fake rev-list 'echo "'"$Z"' $("'"$ROOT"'/bin/git" rev-parse HEAD^1) $("'"$ROOT"'/bin/git" rev-parse HEAD^2)"; exit 0'
check "git rev-list が別の commit を返す" full unverified-diff
fake cat-file 'exit 1'; check "リンクが無ければ cat-file を使わない" changed files=1
fake ls-tree 'case "$*" in *--name-only*) exit 1 ;; esac'; check "git ls-tree（名前だけ）の失敗" full diff-failed
for body in 'exit 1' 'case "$2" in -s) exit 1 ;; esac' 'case "$2" in blob) exit 1 ;; esac'; do
  fake cat-file "$body"; new_repo; ln -s b.md docs/l.md; commit_base; echo x >> docs/a.md; commit_merge; TEST_PATH=$FAKE:$PATH
  check "git cat-file の失敗: $body" full diff-failed
done
fake ls-tree 'exit 1'; check "git ls-tree の失敗" full diff-failed
fake ls-tree "printf '120000 blob $Z'; exit 0"; check "git ls-tree が途中で切れた" full diff-failed
fake ls-tree "printf '120000 blob $Z\\0'; exit 0"; check "git ls-tree の形式" full diff-failed
new_repo; echo x >> docs/a.md; commit_merge
RT_OVERRIDE=""; check "RUNNER_TEMP が空" full no-temp-dir
RT_OVERRIDE=$ROOT/none; check "RUNNER_TEMP が無い" full no-temp-dir
mkdir "$ROOT/"$'nl\nx'; RT_OVERRIDE=$ROOT/$'nl\nx'; check "RUNNER_TEMP に制御文字" full no-temp-dir
unset RT_OVERRIDE
git config diff.renames copies; git config diff.external /bin/false; git config core.quotePath true; git config diff.noprefix true
git config diff.relative true
check "git の設定に左右されない" changed files=1; checked "git の設定に左右されない検査対象" docs/a.md
new_repo; mkdir -p zz; echo x >> docs/a.md; commit_merge; git config diff.relative true
check "diff.relative" changed files=1; checked "diff.relative の検査対象" docs/a.md
# 置き換えの ref で差分を消せない
new_repo; echo x >> docs/a.md; commit_merge; git replace "$BASE^{tree}" "$MERGE^{tree}" || exit 2
check "git replace" changed files=1
# 親を差し替えた grafts で差分を消せない
new_repo; echo x >> docs/a.md; commit_merge
git config advice.graftFileDeprecated false
mkdir -p .git/info && printf '%s %s %s\n' "$MERGE" "$PR" "$PR" > .git/info/grafts || exit 2
[ "$(git rev-parse "$MERGE^1" 2> /dev/null)" = "$PR" ] || ng "grafts の前提"
check "git の grafts" changed files=1
# 設定を読めない（grep の失敗）、find・sort の失敗
MKTEMP=$(command -v mktemp) || exit 2
tool() { # コマンド 本文
  rm -f "$FAKE"/*; printf '#!/bin/sh\n%s\n' "$2" > "$FAKE/$1"; chmod +x "$FAKE/$1"
  new_repo; echo x >> docs/a.md; commit_merge; TEST_PATH=$FAKE:$PATH
}
tool grep 'exit 2'; check "grep の失敗" full config-unreadable
tool grep 'case "$1" in -aqE) exit 2 ;; esac; exec "'"$(command -v grep)"'" "$@"'; check "否定の行の grep の失敗" full config-unreadable
tool find 'exit 1'; check "find の失敗" full diff-failed
tool readlink 'exit 1'; new_repo; ln -s docs/a.md alias.md; commit_base; echo x >> docs/a.md; commit_merge; TEST_PATH=$FAKE:$PATH
check "readlink の失敗" full worktree-mismatch
tool readlink 'printf "docs/a.md"'; new_repo; ln -s docs/a.md alias.md; commit_base; echo x >> docs/a.md; commit_merge; TEST_PATH=$FAKE:$PATH
check "readlink の出力の形が違う" full worktree-mismatch
for t in sort awk comm uniq; do tool "$t" 'exit 1'; check "$t の失敗" full diff-failed; done
for t in -12 -23; do tool comm 'case "$1" in '"$t"') exit 1 ;; esac; exec "'"$(command -v comm)"'" "$@"'; check "comm $t の失敗" full diff-failed; done
tool tr 'exit 1'; check "tr の失敗" full config-unreadable
tool tr 'case "$#:$2" in "2:\\n") exit 1 ;; esac; exec "'"$(command -v tr)"'" "$@"'; check "名前の一覧の tr の失敗" full diff-failed
tool tr 'case "$2" in "[:lower:]") exit 1 ;; esac; exec "'"$(command -v tr)"'" "$@"'; check "畳み込みの tr の失敗" full diff-failed
SED=$(command -v sed)
tool sed 'case "$#" in 4) exit 1 ;; esac; exec "'"$SED"'" "$@"'; check "畳み込みの sed の失敗" full diff-failed
tool grep 'case "$1" in -aEvxq) exit 2 ;; esac; exec "'"$(command -v grep)"'" "$@"'; check "UTF-8 の grep の失敗" full diff-failed
tool grep 'case "$1" in -aEvxq) exit 0 ;; esac; exec "'"$(command -v grep)"'" "$@"'; check "UTF-8 の grep が不正な名前を見つけた" full unsafe-path
tool sed 'case "$1" in -e) exec "'"$(command -v sed)"'" "$@" ;; esac; exit 1'; check "ignore の sed の失敗" full ignore-write-failed
tool mktemp 'exit 1'; check "mktemp の失敗" full no-temp-dir
tool mktemp 'case "$1" in -d) exec "'"$MKTEMP"'" "$@" ;; esac
exit 1'
check "ignore ファイルの mktemp の失敗" full ignore-write-failed
tool mktemp 'd=$("'"$MKTEMP"'" "$@") || exit 1
mkdir "$d/K" 2> /dev/null
printf "%s\n" "$d"'
check "一時ディレクトリに書けない" full no-temp-dir
# 一時ディレクトリの FS が名前を同一視するとき（K があるときだけケルビン記号の名前が見える）を模す。
# 実際に同一視する FS では、そのまま見える（リンクを置くと自分自身を指す）
fold_temp() {
  if same $'\xe2\x84\xaa'; then
    new_repo; echo x >> docs/a.md; commit_merge
    return
  fi
  tool mktemp 'd=$("'"$MKTEMP"'" "$@") || exit 1
case "$1" in -d) ln -s K "$d/'$'\xe2\x84\xaa''" ;; esac
printf "%s\n" "$d"'
}
fold_temp; check "名前を同一視する一時ディレクトリの ASCII の名前" changed files=1
fold_temp; new_repo; alias_file $'docs/\xe8\xaa\xac.md' '#bad'; commit_merge index
same $'\xe2\x84\xaa' || TEST_PATH=$FAKE:$PATH
check "名前を同一視する一時ディレクトリ" full ambiguous-name
TEST_PATH=$PATH
# 時間切れ（途中で止められた）なら出力は空のままで、Run step は全件になる
tool git 'case "$1" in diff) kill -KILL "$PPID" ;; esac
exec "'"$ROOT"'/bin/git" "$@"'
detect; expect "途中で止められた判定の出力" "$MODE:$IGNORE:$(cat "$OUT")" "::"
if [ "$RC" != 0 ]; then ok; else ng "途中で止められた判定が成功した"; fi
TEST_PATH=$PATH

# --- 実行コマンド（引数を記録する偽の markdownlint）
cat > "$ROOT/npm-stub/npm" << 'STUB'
#!/bin/sh
printf 'npm' >> "$LD_REC"; printf ' [%s]' "$@" >> "$LD_REC"; printf '\n' >> "$LD_REC"
[ -z "${LD_NPM_RC:-}" ] || exit "$LD_NPM_RC"
mkdir -p "$3/node_modules/.bin"
cat > "$3/node_modules/.bin/markdownlint" << 'BIN'
#!/bin/sh
printf 'markdownlint' >> "$LD_REC"; printf ' [%s]' "$@" >> "$LD_REC"
if [ "$1" = --stdin ]; then
  printf ' stdin=%s warnings=%s\n' "$(grep -c .)" "${NODE_NO_WARNINGS:-on}" >> "$LD_REC"
  echo stdin-out
  if [ "${2:-}" = -c ]; then
    echo config-err >&2
    [ "$3" != "${LD_BAD_CONFIG:-}" ] || exit "${LD_CONFIG_RC:-4}"
    exit 0
  fi
  [ -z "${LD_SAMPLE_ERR:-}" ] || printf '%s\n' "$LD_SAMPLE_ERR" >&2
  exit "${LD_SAMPLE_RC:-0}"
fi
# --help の使い方の表示（LD_STUB_HELP_RC で終了コード、LD_STUB_HELP があればその内容）
usage='Usage: markdownlint [options] [files|directories|globs...]'
if [ "$1" = --help ]; then
  printf ' warnings=%s\n' "${NODE_NO_WARNINGS:-on}" >> "$LD_REC"
  printf '%s\n' "${LD_STUB_HELP-$usage}"
  exit "${LD_STUB_HELP_RC:-0}"
fi
printf ' warnings=%s\n' "${NODE_NO_WARNINGS:-on}" >> "$LD_REC"
# stdout は LD_STUB_STDOUT（help なら使い方の表示、空なら何も出さない）か stdout-line
case "${LD_STUB_STDOUT-stdout-line}" in
  help) printf '%s\n' "$usage" ;;
  '') ;;
  *) printf '%s\n' "${LD_STUB_STDOUT-stdout-line}" ;;
esac
# --json --output <ファイル> のファイルに、LD_STUB_JSON（none ならファイルを作らない）か、既定の診断
# （終了コードが 0 なら空）を書く。LD_STUB_ERR があれば stderr に出す
json=
[ "$1 $2" != "--json --output" ] || json=$3
if [ -n "$json" ]; then
  if [ -n "${LD_STUB_JSON+x}" ]; then
    [ "$LD_STUB_JSON" = none ] || printf '%s' "$LD_STUB_JSON" > "$json"
  elif [ "${LD_STUB_RC:-1}" != 0 ]; then
    echo '[{"fileName":"a.md","lineNumber":1,"ruleNames":["MD000"],"ruleDescription":"x","severity":"error"}]' > "$json"
  else
    : > "$json"
  fi
fi
[ -z "${LD_STUB_ERR:-}" ] || printf '%s\n' "$LD_STUB_ERR" >&2
# LD_STUB_ERR_NUL があれば、NUL で終わる stderr を出す（環境変数には NUL を入れられないため）
[ -z "${LD_STUB_ERR_NUL:-}" ] || printf '%s\0' "$LD_STUB_ERR_NUL" >&2
exit "${LD_STUB_RC:-1}"
BIN
chmod +x "$3/node_modules/.bin/markdownlint"
STUB
cat > "$ROOT/npm-stub/reviewdog" << 'STUB'
#!/bin/sh
{ printf 'reviewdog'; printf ' [%s]' "$@"; printf ' skip-fetch=%s stdin=[' "$REVIEWDOG_SKIP_GIT_FETCH"; cat; printf ']\n'; } >> "$LD_REC"
# LD_RD_OUT・LD_RD_ERR は改行を足さずに stdout・stderr へ、LD_RD_ERR_NUL は NUL で終わる stderr、LD_RD_RC で終わる
[ -z "${LD_RD_OUT:-}" ] || printf '%s' "$LD_RD_OUT"
[ -z "${LD_RD_ERR:-}" ] || printf '%s' "$LD_RD_ERR" >&2
[ -z "${LD_RD_ERR_NUL:-}" ] || printf '%s\0' "$LD_RD_ERR_NUL" >&2
exit "${LD_RD_RC:-7}"
STUB
chmod +x "$ROOT/npm-stub/npm" "$ROOT/npm-stub/reviewdog"
command_of() { # mode ignore-file（KEEP_RT があれば、前の RUNNER_TEMP をそのまま使う）
  REC=$ROOT/rec RT=$ROOT/run-temp
  if [ -z "${KEEP_RT:-}" ]; then rm -rf "$RT" && mkdir -p "$RT" || exit 2; fi
  : > "$REC" || exit 2
  LOG=$(PATH=$ROOT/npm-stub:$PATH LD_REC=$REC RUNNER_TEMP=$RT MARKDOWNLINT_VERSION=1.2.3 MARKDOWNLINT_GLOBS=$'**/*.md\n docs/*.md ' \
    CHANGED_MODE=$1 CHANGED_IGNORE_FILE=$2 USE_REVIEWDOG=${3:-false} EVENT_NAME=${4:-pull_request} HEAD_REPO=${6:-o/r} \
    BASE_REPO=o/r REVIEWDOG_SKIP_GIT_FETCH=true RD_REPORTER=${5:-local} RD_FILTER_MODE=added RD_LEVEL=warning \
    RD_FAIL_LEVEL=${LD_FAIL_LEVEL:-none} LC_ALL=$SUT_LC step run 2>&1)
  RC=$?
}
# reviewdog の step だけを、直前の linter の step と同じ RUNNER_TEMP で（GitHub Actions なら skip されるときも）動かす。
# 前の step が失敗した・受け渡しのファイルが欠けた・変わったときに、reviewdog を呼ばずに失敗することを確かめる
report_only() { # run か yamllint
  REPORT_LOG=$(PATH=$ROOT/npm-stub:$PATH LD_REC=$REC RUNNER_TEMP=$RT RD_REPORTER=local RD_FILTER_MODE=added RD_LEVEL=warning \
    RD_FAIL_LEVEL=none REVIEWDOG_SKIP_GIT_FETCH=true LC_ALL=$SUT_LC step1 "$1-report" 2>&1)
  REPORT_RC=$?
}
report_fails() { # 名前 run か yamllint
  : > "$REC"
  report_only "$2"
  expect "$1: reviewdog の step" "$REPORT_RC:$(grep -c '^reviewdog' "$REC")" 1:0
  case "$REPORT_LOG" in *'::error::'*) ok ;; *) ng "$1: reviewdog の step のログ: $REPORT_LOG" ;; esac
}
# 直前の linter の step が report を渡して成功した RUNNER_TEMP で、受け渡しのファイル（report と rdjson の cksum の行）と
# rdjson が欠けた・変わったときに reviewdog の step が失敗することを確かめる
handoff_cases() { # run か yamllint・ファイルの接頭辞
  local s=$1 h=$RT/$2.handoff j=$RT/$2.rdjson bak=$ROOT/handoff-bak
  rm -rf "$bak" && mkdir -p "$bak" || exit 2
  case "$(cat "$h" 2> /dev/null)" in "report $(cksum < "$j")") ok ;; *) ng "$2: 受け渡しのファイル: $(cat "$h" 2> /dev/null)" ;; esac
  cp "$h" "$bak/h" && cp "$j" "$bak/j" || exit 2
  : > "$REC"; report_only "$s"; expect "$2: 受け渡しのまま" "$REPORT_RC:$(grep -c '^reviewdog' "$REC")" 7:1
  # reviewdog の出力（workflow command に見えるもの・改行で終わらないもの・NUL で終わるもの）は stop-commands の内側に
  # 出て、終わりの行は行頭にある。reviewdog の終了コード（0 も非 0 も）がそのまま step の終了コードになる
  for rd_rc in 0 1 3; do
    : > "$REC"; LD_RD_RC=$rd_rc LD_RD_OUT=$'::warning::rd-out\nrd-tail' LD_RD_ERR='::error::rd-err' report_only "$s"
    expect "$2: reviewdog の終了コード ${rd_rc}" "$REPORT_RC:$(grep -c '^reviewdog' "$REC")" "$rd_rc:1"
    if inside '::warning::rd-out' "$REPORT_LOG" && inside 'rd-tail' "$REPORT_LOG" && inside '::error::rd-err' "$REPORT_LOG"; then
      ok
    else
      ng "$2: reviewdog の出力が stop-commands の内側に無い: $REPORT_LOG"
    fi
  done
  : > "$REC"; LD_RD_ERR_NUL='rd-nul' report_only "$s"
  if inside 'rd-nul' "$REPORT_LOG"; then ok; else ng "$2: NUL で終わる reviewdog の出力: $REPORT_LOG"; fi
  : > "$REC"; LD_RD_RC=0 report_only "$s"
  case "$REPORT_LOG" in
    $'::stop-commands::'[0123456789abcdef]*$'\n::'[0123456789abcdef]*'::') ok ;;
    *) ng "$2: 出力の無い reviewdog のログ: $REPORT_LOG" ;;
  esac
  printf ' ' >> "$j"; report_fails "$2: rdjson に足した" "$s"
  head -c 5 "$bak/j" > "$j"; report_fails "$2: 途中で切れた rdjson" "$s"
  tr '[:lower:]' '[:upper:]' < "$bak/j" > "$j"; report_fails "$2: 大きさが同じで中身の違う rdjson" "$s"
  rm -f "$j"; report_fails "$2: rdjson が無い" "$s"
  ln -s "$bak/j" "$j"; report_fails "$2: rdjson がリンク" "$s"
  rm -f "$j"; cp "$bak/j" "$j" || exit 2
  rm -f "$h"; report_fails "$2: 受け渡しのファイルが無い" "$s"
  : > "$h"; report_fails "$2: 空の受け渡しのファイル" "$s"
  printf 'report\n' > "$h"; report_fails "$2: cksum の無い report" "$s"
  printf 'report %s' "$(cksum < "$j")" > "$h"; report_fails "$2: 改行で終わらない受け渡し" "$s"
  printf 'report %s\nx\n' "$(cksum < "$bak/j" | tr 0-9 1-90)" > "$h"; report_fails "$2: cksum の違う report" "$s"
  printf 'Skip\n' > "$h"; report_fails "$2: 想定外の値" "$s"
  rm -f "$h"; ln -s "$bak/h" "$h"; report_fails "$2: 受け渡しのファイルがリンク" "$s"
  # fork のフォールバック（報告しない）は reviewdog を呼ばずに成功する
  rm -f "$h"; printf 'skip\n' > "$h"; : > "$REC"; report_only "$s"
  expect "$2: skip" "$REPORT_RC:$(grep -c '^reviewdog' "$REC")" 0:0
  rm -f "$h"; cp "$bak/h" "$h" || exit 2
}
NPM_LINE="npm [install] [--prefix] [$ROOT/run-temp/markdownlint-cli] [--no-save] [--no-audit] [--no-fund] [markdownlint-cli@1.2.3]"
# 診断は JSON でファイルに書かせる
MD_OPTS="[--json] [--output] [$ROOT/run-temp/markdownlint.json]"
BEFORE="$NPM_LINE
markdownlint $MD_OPTS [**/*.md] [docs/*.md] warnings=1"
# 設定の確認の対象になるファイルを置いた場所で動かす（.yaml と .yml は無い）
mkdir "$ROOT/cmd" && cd "$ROOT/cmd" && : > .markdownlint.jsonc && : > .markdownlint.json && : > .markdownlintrc || exit 2
PROBE="$NPM_LINE
markdownlint [--stdin] stdin=SAMPLE warnings=1
markdownlint [--stdin] [-c] [.markdownlint.jsonc] stdin=0 warnings=on
markdownlint [--stdin] [-c] [.markdownlint.json] stdin=0 warnings=on"
# 検査の実行は Node の警告を止めて起動する（warnings=1）
GLOB_ARGS="[**/*.md] [docs/*.md] warnings=1"
rec() { sed -E 's/stdin=([1-9]|[1-9][0-9]+) /stdin=SAMPLE /' "$REC"; }
: > "$ROOT/ig"
# changed-only を指定しないと mode は空。full・想定外の値（以前の none を含む）・ignore が無いときも同じコマンドになる
for mode in '' full none unknown; do
  command_of "$mode" "$ROOT/ig"; expect "mode=[$mode] のコマンド" "$(cat "$REC")" "$BEFORE"; expect "mode=[$mode] の終了コード" "$RC" 1
  case "$LOG" in *stdout-line*'a.md:1 error MD000'*) ok ;; *) ng "mode=[$mode] の出力: $LOG" ;; esac
  case "$LOG" in *changed-only*) ng "mode=[$mode] のログ: $LOG" ;; *) ok ;; esac
  if [ -f "$ROOT/ig" ]; then ok; else ng "mode=[$mode] で ignore ファイルを消した"; fi
done
command_of changed "$ROOT/no-such"; expect "ignore が無ければ全件" "$(cat "$REC")" "$BEFORE"
command_of changed ""; expect "ignore が空なら全件" "$(cat "$REC")" "$BEFORE"
command_of changed "$ROOT/ig"; expect "changed のコマンド" "$(rec)" "$PROBE
markdownlint $MD_OPTS [--ignore-path=$ROOT/ig] $GLOB_ARGS"
expect "changed の終了コード" "$RC" 1
if [ ! -e "$ROOT/ig" ]; then ok; else ng "使い終わった ignore ファイルが残った"; fi
case "$LOG" in
  *stdin-out* | *config-err* | *全件を検査します*) ng "changed のログ: $LOG" ;;
  *'a.md:1 error MD000'*) ok ;;
  *) ng "changed の診断が出ない: $LOG" ;;
esac
: > "$ROOT/ig"; LD_STUB_RC=0 command_of changed "$ROOT/ig"; expect "changed で違反なし" "$RC" 0
if [ ! -e "$ROOT/ig" ]; then ok; else ng "違反なしで ignore ファイルが残った"; fi
# 消せなくても結果と出力は変わらない
: > "$ROOT/ig"; printf '#!/bin/sh\necho rm-failed >&2\nexit 1\n' > "$ROOT/npm-stub/rm"; chmod +x "$ROOT/npm-stub/rm"
for stub_rc in 0 1; do
  LD_STUB_RC=$stub_rc command_of changed "$ROOT/ig"; expect "ignore ファイルを消せない" "$RC" "$stub_rc"
  case "$LOG" in *rm-failed*) ng "rm の失敗がログに出た" ;; *) ok ;; esac
done
rm -f "$ROOT/npm-stub/rm"
# 設定の確認: 見本の違反だけなら差分、それ以外の失敗は全件のコマンド（終了コードと出力も全件のもの）
probe() { # 名前 差分か全件か（環境変数は呼び出し側）
  : > "$ROOT/ig"; command_of changed "$ROOT/ig"
  if [ "$2" = changed ]; then
    expect "$1" "$(rec)" "$PROBE
markdownlint $MD_OPTS [--ignore-path=$ROOT/ig] $GLOB_ARGS"
    case "$LOG" in *全件を検査します*) ng "$1 のログ" ;; *) ok ;; esac
  else
    expect "$1" "$(rec)" "$PROBE
markdownlint $MD_OPTS $GLOB_ARGS"
    case "$LOG" in *全件を検査します*stdout-line*'a.md:1 error MD000'*) ok ;; *) ng "$1 のログ: $LOG" ;; esac
  fi
  expect "$1 の終了コード" "$RC" 1
  if [ ! -e "$ROOT/ig" ]; then ok; else ng "$1: ignore ファイルが残った"; fi
}
LD_SAMPLE_RC=1 LD_SAMPLE_ERR='stdin:1 error MD000' probe "見本の違反" changed
LD_SAMPLE_RC=1 LD_SAMPLE_ERR=$'stdin:1 error MD000\nstdin:2:3 error MD001' probe "見本の違反が複数" changed
LD_SAMPLE_RC=0 LD_SAMPLE_ERR='warning' probe "成功時の警告" changed
LD_SAMPLE_RC=1 LD_SAMPLE_ERR=$'stdin:1 error MD000\nTypeError: x' probe "見本の違反と異常終了" full
LD_SAMPLE_RC=1 LD_SAMPLE_ERR='SyntaxError: x' probe "起動の失敗（Node の版など）" full
LD_SAMPLE_RC=1 LD_SAMPLE_ERR='' probe "出力の無い失敗" full
LD_SAMPLE_RC=1 LD_SAMPLE_ERR='x stdin:1' probe "行頭でない stdin:" full
LD_SAMPLE_RC=1 LD_SAMPLE_ERR=$'stdin:1 error MD000\nx stdin:2 error MD001' probe "行頭でない診断の形" full
LD_SAMPLE_RC=1 LD_SAMPLE_ERR='stdin:' probe "stdin: だけの行" full
LD_SAMPLE_RC=1 LD_SAMPLE_ERR='stdin:1 x' probe "診断の形でない stdin: の行" full
LD_SAMPLE_RC=1 LD_SAMPLE_ERR=$'stdin:1 error MD000\n\nstdin:2 error MD001' probe "空の行を含む出力" full
# 診断かを確かめる grep が失敗したら（2 以上）、すべて診断（1）とは扱わない
printf '#!/bin/sh\ncase "$1" in -aqvE) exit "$LD_GREP_RC" ;; esac\nexec "%s" "$@"\n' "$(command -v grep)" > "$ROOT/npm-stub/grep"
chmod +x "$ROOT/npm-stub/grep"
for grep_rc in 2 3 127; do LD_GREP_RC=$grep_rc LD_SAMPLE_RC=1 LD_SAMPLE_ERR='stdin:1 error MD000' probe "診断の確認の grep の終了コード $grep_rc" full; done
LD_GREP_RC=1 LD_SAMPLE_RC=1 LD_SAMPLE_ERR='x' probe "診断の確認の grep がすべて診断と答える" changed
LD_GREP_RC=0 LD_SAMPLE_RC=1 LD_SAMPLE_ERR='stdin:1 error MD000' probe "診断の確認の grep が診断でない行を見つける" full
rm -f "$ROOT/npm-stub/grep"
for sample_rc in 2 4 127; do LD_SAMPLE_RC=$sample_rc LD_SAMPLE_ERR='stdin:1 error MD000' probe "見本の終了コード $sample_rc" full; done
for config in .markdownlint.jsonc .markdownlint.json; do
  for config_rc in 1 4; do LD_BAD_CONFIG=$config LD_CONFIG_RC=$config_rc probe "設定 $config の終了コード $config_rc" full; done
done
for config in .markdownlint.yaml .markdownlint.yml; do
  : > "$config"; : > "$ROOT/ig"; command_of changed "$ROOT/ig"
  expect "設定 $config を確かめる" "$(grep -c -F "[-c] [$config]" "$REC")" 1
  rm -f "$config"
done
# 導入の失敗は、どの mode でも同じに失敗する
for mode in '' full changed; do
  : > "$ROOT/ig"; LD_NPM_RC=5 command_of "$mode" "$ROOT/ig"; expect "導入の失敗（mode=[$mode]）" "$RC:$(cat "$REC")" "5:$NPM_LINE"
done
# 入力の検証と reviewdog は、差分（0 件を含む）でも全件で違反が無いときと同じになる
: > "$ROOT/ig"; command_of changed "$ROOT/ig" true push; expect "差分でも reviewdog のイベント検証" "$RC:$(cat "$REC")" "1:"
command_of changed "$ROOT/ig" true pull_request bad; expect "差分でも reporter の検証" "$RC:$(cat "$REC")" "1:"
marker_free() { sed -E 's/[0-9a-f]{32}/MARK/; /^stdout-line$/d' <<< "$LOG"; }
for reporter in local github-pr-review github-pr-check github-check; do
  LD_STUB_RC=0 command_of full "" true pull_request "$reporter"; WANT_RD=$(grep '^reviewdog' "$REC") WANT_RC=$RC WANT_LOG=$(marker_free)
  : > "$ROOT/ig"; LD_STUB_RC=0 command_of changed "$ROOT/ig" true pull_request "$reporter"
  expect "差分の reviewdog（${reporter}）" "$(grep '^reviewdog' "$REC")" "$WANT_RD"
  expect "差分の reviewdog の終了コード（${reporter}）" "$RC:$WANT_RC" 7:7
  expect "差分のログ（${reporter}）" "$(marker_free)" "$WANT_LOG"
  case "$WANT_RD" in *"[-reporter=$reporter]"*'stdin=[{"diagnostics":[]}]') ok ;; *) ng "全件で違反なしの reviewdog: $WANT_RD" ;; esac
done
LD_STUB_RC=0 command_of full "" true pull_request local f/r; WANT_LOG=$(marker_free); expect "fork の全件" "$RC:$(grep -c '^reviewdog' "$REC")" 0:0
: > "$ROOT/ig"; LD_STUB_RC=0 command_of changed "$ROOT/ig" true pull_request local f/r; expect "fork の差分" "$RC:$(grep -c '^reviewdog' "$REC")" 0:0
expect "fork の差分のログ" "$(marker_free)" "$WANT_LOG"

# --- linter の実行の失敗（終了コードの意味・stderr・診断の JSON）。reviewdog: false・true・fork のフォールバック
# （fail-level: none）のどれでも失敗する（reviewdog は解析できない行を報告しないので、渡すと緑になる）
mkdir -p "$ROOT/yl-stub" "$ROOT/yl-fake/yamllint" || exit 2
cp "$ROOT/npm-stub/reviewdog" "$ROOT/yl-stub/reviewdog" || exit 2
# python は、pip の導入を記録だけして成功し、それ以外は実物の python3 で、偽の yamllint パッケージを import させる
REAL_PY=$(command -v python3 || true)
cat > "$ROOT/yl-stub/python" << STUB
#!/bin/sh
if [ "\$1" = -m ]; then
  { printf 'python'; printf ' [%s]' "\$@"; printf '\n'; } >> "\$LD_REC"
  exit 0
fi
PYTHONPATH=$ROOT/yl-fake exec "$REAL_PY" "\$@"
STUB
# 偽の yamllint.cli。LD_YL_PROBLEMS（[パス, 行, 桁, 重大度, メッセージ] の JSON の配列）を Format.parsable で
# 1 件 1 行に出し、LD_YL_OUT（そのまま stdout へ）・LD_YL_ERR（stderr へ）を出して LD_YL_RC で終わる。
# LD_YL_NO_FORMAT があれば Format を持たない版を模す
: > "$ROOT/yl-fake/yamllint/__init__.py"
cat > "$ROOT/yl-fake/yamllint/cli.py" << 'PY'
import json
import os
import sys


class Format:
    @staticmethod
    def parsable(problem, filename):
        return 'unpatched'


if os.environ.get('LD_YL_NO_FORMAT'):
    del Format


class Problem:
    def __init__(self, line, column, level, message):
        self.line, self.column, self.level, self.message = line, column, level, message


def run(argv=None):
    with open(os.environ['LD_REC'], 'a') as f:
        f.write('yamllint' + ''.join(' [%s]' % a for a in argv) + ' warnings=%s path0=%s\n'
                % (os.environ.get('PYTHONWARNINGS', 'on'), sys.path[0] if sys.path else ''))
    for path, line, column, level, message in json.loads(os.environ.get('LD_YL_PROBLEMS') or '[]'):
        print(Format.parsable(Problem(line, column, level, message), path))
    sys.stdout.write(os.environ.get('LD_YL_OUT', ''))
    sys.stderr.write(os.environ.get('LD_YL_ERR', ''))
    if os.environ.get('LD_YL_ERR_NUL'):  # NUL で終わる stderr（環境変数には NUL を入れられないため）
        sys.stderr.write(os.environ['LD_YL_ERR_NUL'] + '\0')
    sys.exit(int(os.environ.get('LD_YL_RC', '0')))
PY
chmod +x "$ROOT/yl-stub/python"
yl_of() { # reviewdog head-repo（KEEP_RT は command_of と同じ）
  REC=$ROOT/rec RT=$ROOT/run-temp
  if [ -z "${KEEP_RT:-}" ]; then rm -rf "$RT" && mkdir -p "$RT" || exit 2; fi
  : > "$REC" || exit 2
  LOG=$(PATH=${YL_PATH:-$ROOT/yl-stub}:$PATH LD_REC=$REC RUNNER_TEMP=$RT YAMLLINT_VERSION=1.2.3 YAMLLINT_TARGETS=${YL_TARGETS:-$'.\n docs '} \
    YAMLLINT_CONFIG=${YL_CONFIG:-} USE_REVIEWDOG=$1 EVENT_NAME=pull_request HEAD_REPO=$2 BASE_REPO=o/r REVIEWDOG_SKIP_GIT_FETCH=true \
    RD_REPORTER=local RD_FILTER_MODE=added RD_LEVEL=warning RD_FAIL_LEVEL=${LD_FAIL_LEVEL:-none} LC_ALL=$SUT_LC step yamllint 2>&1)
  RC=$?
}
# 名前 終了コード 期待 [失敗のときの終了コード | 成功のとき reviewdog に渡る rdjson に含まれるもの]
# markdownlint は LD_STUB_JSON・LD_STUB_ERR、yamllint は LD_YL_PROBLEMS・LD_YL_OUT・LD_YL_ERR を呼び出し側で渡す
guard() { # linter 名前 終了コード fail か pass 失敗の終了コード か rdjson の断片
  local linter=$1 rc=$3 want=$4 rd use head label script=run
  if [ "$linter" = yamllint ] && [ -z "$REAL_PY" ]; then skip=$((skip + 1)); return 0; fi
  [ "$linter" = markdownlint ] || script=yamllint
  for rd in false true fork; do
    use=$rd head=o/r
    [ "$rd" != fork ] || use=true head=f/r
    if [ "$linter" = markdownlint ]; then
      LD_STUB_RC=$rc command_of full "" "$use" pull_request local "$head"
    else
      LD_YL_RC=$rc yl_of "$use" "$head"
    fi
    label="$linter: $2（reviewdog=${rd}）"
    if [ "$want" = fail ]; then
      expect "$label の終了コード" "$RC" "$5"
      case "$LOG" in *"::error::$linter の実行に失敗しました"*) ok ;; *) ng "$label: 失敗と判定しない: $LOG" ;; esac
      expect "$label: reviewdog を呼ばない" "$(grep -c '^reviewdog' "$REC")" 0
      # 前の step が失敗したら、reviewdog の step を動かしても成功しない（rdjson を書いた後の失敗を含む）
      [ "$rd" = false ] || report_fails "$label の後" "$script"
    else
      case "$LOG" in *"の実行に失敗しました"*) ng "$label: 失敗と判定した: $LOG" ;; *) ok ;; esac
      case "$rd" in
        false) expect "$label の終了コード" "$RC" "$rc" ;;
        true)
          expect "$label の終了コード" "$RC" 7
          case "$(grep '^reviewdog' "$REC")" in
            *'[-f=rdjson]'*"stdin=[{\"diagnostics\":"*"$5"*) ok ;;
            *) ng "$label: reviewdog に診断が渡らない（期待 $5）: $(cat "$REC")" ;;
          esac
          ;;
        fork) expect "$label の終了コード" "$RC:$(grep -c '^reviewdog' "$REC")" 0:0 ;;
      esac
    fi
  done
}
# 実物の出力を短くしたもの（値の誤りの設定で落ちたときのスタックトレース）。`helpers.cjs:369:7` は以前の判定を通った
TRACE=$'SyntaxError: Invalid regular expression: /(/i: Unterminated group\n    at new RegExp (<anonymous>)\n    at frontMatterHasTitle (/opt/n/node_modules/markdownlint/helpers/helpers.cjs:369:7)'
# 0.47.0 以降の形（severity あり）と、それより前の形（severity 無し）
MD_ERR='{"fileName":"a.md","lineNumber":1,"ruleNames":["MD018","no-missing-space-atx"],"ruleDescription":"No space after hash on atx style heading","ruleInformation":"https://x.invalid/md018","errorDetail":null,"errorContext":"#bad","errorRange":[1,3],"fixInfo":null,"severity":"error"}'
MD_WARN='{"fileName":"a.md","lineNumber":1,"ruleNames":["MD041","first-line-heading","first-line-h1"],"ruleDescription":"First line in a file should be a top-level heading","ruleInformation":null,"errorDetail":null,"errorContext":null,"errorRange":null,"fixInfo":null,"severity":"warning"}'
MD_OLD='{"fileName":"a.md","lineNumber":2,"ruleNames":["MD018","no-missing-space-atx"],"ruleDescription":"No space after hash on atx style heading","errorDetail":null,"errorContext":"#bad","errorRange":[1,3],"fixInfo":null}'
# 名前に改行を含むもの・UTF-16 として不正な名前（対になっていないサロゲート）
MD_NL='{"fileName":"d/new\nline.md","lineNumber":2,"ruleNames":["MD018","no-missing-space-atx"],"ruleDescription":"No space after hash on atx style heading","errorDetail":null,"errorContext":"#bad","errorRange":[1,3],"fixInfo":null}'
MD_U16='{"fileName":"\udcff\u8aac.md","lineNumber":1,"ruleNames":["MD018"],"ruleDescription":"x"}'
MD_DIAG="[$MD_ERR,$MD_WARN]"
# 終了コード 1 以外の非 0 は、出力によらず失敗（終了コードはそのまま）
LD_STUB_JSON=none LD_STUB_ERR=$TRACE guard markdownlint "スタックトレースで終了コード 4" 4 fail 4
LD_STUB_JSON=$MD_DIAG guard markdownlint "診断の JSON で終了コード 4" 4 fail 4
LD_STUB_JSON=none guard markdownlint "出力なしで終了コード 4" 4 fail 4
for rc in 2 3 127; do LD_STUB_JSON=$MD_DIAG guard markdownlint "診断の JSON で終了コード $rc" "$rc" fail "$rc"; done
# stderr に何かあれば失敗（診断の JSON が正しくても）
LD_STUB_JSON=$MD_DIAG LD_STUB_ERR=$TRACE guard markdownlint "終了コード 1 で診断と stderr のスタックトレース" 1 fail 1
LD_STUB_JSON=none LD_STUB_ERR=$TRACE guard markdownlint "終了コード 1 でスタックトレースだけ" 1 fail 1
LD_STUB_JSON=$MD_DIAG LD_STUB_ERR="Cannot read or parse config file 'x.yaml': Unable to parse" \
  guard markdownlint "終了コード 1 で設定を読めない旨と診断" 1 fail 1
LD_STUB_JSON='' LD_STUB_ERR="Cannot read or parse config file 'x.yaml': Unable to parse" \
  guard markdownlint "終了コード 0 で設定を読めない旨（0.28.1 など）" 0 fail 1
LD_STUB_JSON=none LD_STUB_ERR="error: unknown option '--json'" guard markdownlint "--json の無い版" 1 fail 1
# 診断の JSON の形
LD_STUB_JSON=none guard markdownlint "終了コード 1 でファイルなし" 1 fail 1
LD_STUB_JSON='' guard markdownlint "終了コード 1 で空のファイル" 1 fail 1
LD_STUB_JSON='[]' guard markdownlint "終了コード 1 で空の配列" 1 fail 1
LD_STUB_JSON="[$MD_ERR" guard markdownlint "終了コード 1 で途中で切れた JSON" 1 fail 1
# 変換器の理由（node の例外の出力も含みうる）は ::stop-commands:: の内側にだけ出る
inside() { # ログ（$2。既定は $LOG）の中で、stop-commands の内側に $1 を含む行があり、外側には無く、終わりの行が行頭にある
  awk -v want="$1" '
    /^::stop-commands::/ { m = substr($0, 18); on = 1; next }
    on && $0 == "::" m "::" { on = 0; closed++; next }
    index($0, want) { if (on) i++; else o++ }
    END { exit !(closed == 1 && i > 0 && o == 0) }' <<< "${2-$LOG}"
}
LD_STUB_JSON="[$MD_ERR" LD_STUB_RC=1 command_of full "" false
if inside '診断の JSON を読めない理由: 診断のファイルが JSON ではありません'; then ok; else ng "変換器の理由の位置: $LOG"; fi
case "$LOG" in *'理由は上のログにあります'*) ok ;; *) ng "変換器の失敗の案内: $LOG" ;; esac
# NUL で終わる stderr の後でも、終わりの行は行頭にある
LD_STUB_ERR_NUL='tail-of-nul' LD_STUB_RC=1 command_of full "" false
if inside 'tail-of-nul'; then ok; else ng "NUL で終わる markdownlint の出力: $LOG"; fi
LD_STUB_JSON="$TRACE" guard markdownlint "終了コード 1 で JSON でないファイル" 1 fail 1
LD_STUB_JSON="$MD_ERR" guard markdownlint "終了コード 1 で配列でない JSON" 1 fail 1
for bad in '"fileName":"a.md",' '"fileName":"",' '"lineNumber":1,' '"lineNumber":0,' '"lineNumber":"1",' \
  '"ruleNames":["MD018","no-missing-space-atx"],' '"ruleNames":[],' '"ruleNames":[1],' '"ruleDescription":"No space after hash on atx style heading",' \
  '"errorContext":"#bad",' '"errorRange":[1,3],' '"severity":"error"'; do
  case "$bad" in
    '"fileName":"a.md",') new='' ;;
    '"fileName":"",') new='"fileName":"",' bad='"fileName":"a.md",' ;;
    '"lineNumber":1,') new='' ;;
    '"lineNumber":0,') new='"lineNumber":0,' bad='"lineNumber":1,' ;;
    '"lineNumber":"1",') new='"lineNumber":"1",' bad='"lineNumber":1,' ;;
    '"ruleNames":[],') new='"ruleNames":[],' bad='"ruleNames":["MD018","no-missing-space-atx"],' ;;
    '"ruleNames":[1],') new='"ruleNames":[1],' bad='"ruleNames":["MD018","no-missing-space-atx"],' ;;
    '"ruleDescription":'*) new='' ;;
    '"errorContext":"#bad",') new='"errorContext":1,' ;;
    '"errorRange":[1,3],') new='"errorRange":[1],' ;;
    *) new='"severity":"info"' ;;
  esac
  element=${MD_ERR/"$bad"/"$new"}
  [ "$element" != "$MD_ERR" ] || { ng "形の違う要素を作れない: $bad"; continue; }
  LD_STUB_JSON="[$element]" guard markdownlint "終了コード 1 で形の違う要素（${bad} → ${new}）" 1 fail 1
done
LD_STUB_JSON="[$MD_ERR,null]" guard markdownlint "終了コード 1 で null の要素" 1 fail 1
# 終了コード 0 は warning だけ（重大度の無い旧版の診断は error）
LD_STUB_JSON="[$MD_ERR]" guard markdownlint "終了コード 0 で error" 0 fail 1
LD_STUB_JSON="[$MD_OLD]" guard markdownlint "終了コード 0 で重大度の無い診断" 0 fail 1
# 違反: 0.47.0 以降・旧版（severity 無し）・0.46.0（warning だけでも 1）、名前に改行・UTF-16 として不正な文字
LD_STUB_JSON=$MD_DIAG guard markdownlint "終了コード 1 の診断" 1 pass \
  '{"message":"error MD018/no-missing-space-atx No space after hash on atx style heading [Context: \"#bad\"]","location":{"path":"a.md","range":{"start":{"line":1,"column":1}}}'
LD_STUB_JSON=$MD_DIAG guard markdownlint "warning の診断は桁なし" 1 pass \
  '"message":"warning MD041/first-line-heading/first-line-h1 First line in a file should be a top-level heading","location":{"path":"a.md","range":{"start":{"line":1}}}'
LD_STUB_JSON="[$MD_OLD]" guard markdownlint "重大度の無い旧版の診断" 1 pass \
  '"message":"MD018/no-missing-space-atx No space after hash on atx style heading [Context: \"#bad\"]","location":{"path":"a.md","range":{"start":{"line":2,"column":1}}}'
LD_STUB_JSON="[$MD_WARN]" guard markdownlint "終了コード 1 で warning だけ（0.46.0）" 1 pass '"path":"a.md"'
LD_STUB_JSON="[$MD_NL]" guard markdownlint "名前に改行を含む診断" 1 pass '"path":"d/new\nline.md"'
LD_STUB_JSON="[$MD_U16]" guard markdownlint "UTF-16 として不正な名前" 1 pass \
  '"path":"'$'\xef\xbf\xbd\xe8\xaa\xac''.md"'
LD_STUB_JSON='' guard markdownlint "終了コード 0 で空のファイル" 0 pass '[]'
# 終了コード 0 でファイルが無いのは、検査するファイルが 0 件の分岐（0.49.1 までは --help と同じ使い方を stdout に、
# 0.50.0 からは `No matching files found` を stderr に出す）と確かめられたときだけ成功
LD_STUB_JSON=none LD_STUB_STDOUT=help guard markdownlint "終了コード 0 でファイルなし（使い方の表示）" 0 pass '[]'
LD_STUB_JSON=none LD_STUB_STDOUT='' LD_STUB_ERR='No matching files found' \
  guard markdownlint "終了コード 0 でファイルなし（No matching files found）" 0 pass '[]'
LD_STUB_JSON=none guard markdownlint "終了コード 0 でファイルなし（使い方でない stdout）" 0 fail 1
LD_STUB_JSON=none LD_STUB_STDOUT='' guard markdownlint "終了コード 0 でファイルなし（出力なし）" 0 fail 1
LD_STUB_JSON=none LD_STUB_STDOUT=help LD_STUB_HELP='Usage: other' guard markdownlint "終了コード 0 で --help と違う使い方" 0 fail 1
LD_STUB_JSON=none LD_STUB_STDOUT=help LD_STUB_HELP_RC=1 guard markdownlint "終了コード 0 で --help が失敗" 0 fail 1
LD_STUB_JSON=none LD_STUB_STDOUT=help LD_STUB_HELP='' guard markdownlint "終了コード 0 で --help が空" 0 fail 1
LD_STUB_JSON=none LD_STUB_STDOUT=help LD_STUB_ERR='No matching files found' \
  guard markdownlint "終了コード 0 で使い方と No matching files found" 0 fail 1
LD_STUB_JSON=none LD_STUB_STDOUT=x LD_STUB_ERR='No matching files found' guard markdownlint "終了コード 0 で stdout と No matching" 0 fail 1
LD_STUB_JSON=none LD_STUB_STDOUT='' LD_STUB_ERR='No matching files found.' guard markdownlint "終了コード 0 で違う stderr" 0 fail 1
LD_STUB_JSON='' LD_STUB_STDOUT='' LD_STUB_ERR='No matching files found' guard markdownlint "ファイルがあって No matching" 0 fail 1
LD_STUB_JSON=none LD_STUB_STDOUT=help guard markdownlint "終了コード 1 でファイルなしと使い方" 1 fail 1
# - で始まる値（オプション）は、検査するファイルを 0 件にしうる（0 件の成功と見分けられない）ので glob に指定できない
# （markdownlint を動かさない）。- で始まるファイル名は ./ を付ければ渡せる
for glob in --help -h -dh --help=x --ignore-path=x.h -c -i '-x.md' - 'docs/-h.md' './-h.md'; do
  REC=$ROOT/rec RT=$ROOT/run-temp
  rm -rf "$RT" && mkdir -p "$RT" && : > "$REC" || exit 2
  LOG=$(PATH=$ROOT/npm-stub:$PATH LD_REC=$REC RUNNER_TEMP=$RT MARKDOWNLINT_VERSION=1.2.3 MARKDOWNLINT_GLOBS=$'*.md\n'"$glob" \
    CHANGED_MODE='' CHANGED_IGNORE_FILE='' USE_REVIEWDOG=false EVENT_NAME=pull_request HEAD_REPO=o/r BASE_REPO=o/r \
    RD_REPORTER=local RD_FILTER_MODE=added RD_LEVEL=warning RD_FAIL_LEVEL=none LC_ALL=$SUT_LC step run 2>&1)
  rc=$?
  case "$glob" in
    docs/* | ./*) expect "glob の ${glob}（オプションではない）" "$rc:$(grep -c '^markdownlint \[--json' "$REC")" 1:1 ;;
    *)
      expect "glob の ${glob}" "$rc:$(grep -c '^markdownlint' "$REC")" 1:0
      case "$LOG" in *'- で始まる値（オプション）は指定できません'*) ok ;; *) ng "glob の ${glob} のログ: $LOG" ;; esac
      ;;
  esac
done
LD_STUB_JSON="[$MD_WARN]" guard markdownlint "終了コード 0 で warning" 0 pass '"path":"a.md"'
# 名前に改行を含む診断は、ログでも 1 件 1 行（JSON の文字列）になる
LD_STUB_JSON="[$MD_NL]" LD_STUB_RC=1 command_of full "" false
case "$LOG" in *'"d/new\nline.md":2:1 MD018/no-missing-space-atx'*) ok ;; *) ng "改行を含む名前のログ: $LOG" ;; esac
# 前の診断のファイルが残っていたら、markdownlint を動かさずに失敗する
REC=$ROOT/rec RT=$ROOT/run-temp
rm -rf "$RT" && mkdir -p "$RT" && : > "$REC" && echo '[]' > "$RT/markdownlint.json" || exit 2
LOG=$(PATH=$ROOT/npm-stub:$PATH LD_REC=$REC RUNNER_TEMP=$RT MARKDOWNLINT_VERSION=1.2.3 MARKDOWNLINT_GLOBS='*.md' CHANGED_MODE='' \
  CHANGED_IGNORE_FILE='' USE_REVIEWDOG=false EVENT_NAME=pull_request HEAD_REPO=o/r BASE_REPO=o/r RD_REPORTER=local \
  RD_FILTER_MODE=added RD_LEVEL=warning RD_FAIL_LEVEL=none LC_ALL=$SUT_LC step run 2>&1)
expect "残った診断のファイル" "$?:$(grep -c '^markdownlint \[--json' "$REC")" 1:0
case "$LOG" in *'::error::markdownlint の診断のファイルが既にあります'*) ok ;; *) ng "残った診断のファイルのログ: $LOG" ;; esac
# fork のフォールバックは fail-level を適用する（旧版・改行の名前の違反でも、none なら成功・any なら失敗）
for json in "[$MD_OLD]" "[$MD_NL]"; do
  LD_STUB_JSON=$json LD_STUB_RC=1 LD_FAIL_LEVEL=any command_of full "" true pull_request local f/r
  expect "fork の fail-level: any（${json}）" "$RC:$(grep -c '^reviewdog' "$REC")" 1:0
  # 失敗するフォールバックは「報告しない」（skip）を渡さない
  report_fails "fork の fail-level: any（${json}）の後" run
done

# --- reviewdog の step への受け渡し（トークンは reviewdog の step だけにあるので、診断は RUNNER_TEMP のファイルで渡す）
# rdjson を書いた後で linter の step が失敗した（stderr に出力がある）ときも、受け渡しのファイルは書かない
LD_STUB_JSON=$MD_DIAG LD_STUB_ERR=$TRACE LD_STUB_RC=1 command_of full "" true
expect "rdjson を書いた後の失敗（前提）" "$RC:$([ -s "$RT/markdownlint.rdjson" ] && echo rdjson):$([ -e "$RT/markdownlint.handoff" ] && echo handoff)" \
  "1:rdjson:"
report_fails "markdownlint: rdjson を書いた後の失敗" run
# 成功した step の受け渡しが欠けた・変わったとき
LD_RD_RC=0 LD_STUB_JSON=$MD_DIAG LD_STUB_RC=1 command_of full "" true; expect "markdownlint: reviewdog が成功したジョブ" "$RC" 0
LD_STUB_JSON=$MD_DIAG LD_STUB_RC=1 command_of full "" true; expect "markdownlint: 受け渡しの前提" "$RC" 7
handoff_cases run markdownlint
LD_STUB_JSON='' LD_STUB_RC=0 command_of full "" true; expect "markdownlint: 違反なしの受け渡しの前提" "$RC" 7
handoff_cases run markdownlint
# fork のフォールバックで成功したときは skip を渡す。reviewdog: false では何も渡さない（reviewdog の step は動かない）
LD_STUB_JSON=$MD_DIAG LD_STUB_RC=1 command_of full "" true pull_request local f/r
expect "markdownlint: fork の受け渡し" "$RC:$(cat "$RT/markdownlint.handoff" 2> /dev/null)" 0:skip
LD_STUB_JSON='' LD_STUB_RC=0 command_of full "" false
expect "markdownlint: reviewdog: false の受け渡し" "$RC:$([ -e "$RT/markdownlint.handoff" ] && echo handoff)" 0:
# 前に成功した受け渡しが残っていても、linter の step が失敗すれば reviewdog の step は成功しない（step の始めに消す）。
# 前の診断のファイルが残っていて動かさずに失敗するとき・rdjson を書いた後で失敗するとき
LD_STUB_JSON=$MD_DIAG LD_STUB_RC=1 command_of full "" true
KEEP_RT=1 LD_STUB_JSON=$MD_DIAG LD_STUB_RC=1 command_of full "" true
expect "markdownlint: 残った受け渡しで失敗（前提）" "$RC:$(grep -c '^markdownlint \[--json' "$REC")" 1:0
report_fails "markdownlint: 残った受け渡しと動かさずに失敗" run
LD_STUB_JSON=$MD_DIAG LD_STUB_RC=1 command_of full "" true
mv "$RT/markdownlint.json" "$ROOT/stale.json" || exit 2
KEEP_RT=1 LD_STUB_JSON=$MD_DIAG LD_STUB_ERR=$TRACE LD_STUB_RC=1 command_of full "" true
expect "markdownlint: 残った受け渡しと rdjson を書いた後の失敗（前提）" "$RC:$(grep -c '^markdownlint \[--json' "$REC")" 1:1
report_fails "markdownlint: 残った受け渡しと rdjson を書いた後の失敗" run
# 残った受け渡しを消せないときは、markdownlint を動かさずに失敗する
LD_STUB_JSON=$MD_DIAG LD_STUB_RC=1 command_of full "" true
printf '#!/bin/sh\nexit 1\n' > "$ROOT/npm-stub/rm"; chmod +x "$ROOT/npm-stub/rm"
KEEP_RT=1 LD_STUB_JSON=$MD_DIAG LD_STUB_RC=1 command_of full "" true
rm -f "$ROOT/npm-stub/rm"
expect "markdownlint: 受け渡しを消せない" "$RC:$(grep -c '^markdownlint' "$REC")" 1:0
case "$LOG" in *'::error::reviewdog に渡すファイルを消せません'*) ok ;; *) ng "受け渡しを消せないときのログ: $LOG" ;; esac

# yamllint（--strict を渡さないので 0 か 1。それ以外は失敗で、失敗の終了コードは 1）
YL_DIAG='[["./a.yaml", 1, 1, "warning", "missing document start \"---\" (document-start)"], ["./a.yaml", 2, 1, "error", "duplication of key \"a\" in mapping (key-duplicates)"]]'
YL_TRACE=$'Traceback (most recent call last):\n  File "/opt/p/bin/yamllint", line 8, in <module>\nre.error: missing ), unterminated subpattern at position 0\n'
if [ -n "$REAL_PY" ]; then
  yl_of false o/r
  expect "yamllint のコマンド" "$(cat "$REC")" "python [-m] [pip] [install] [--quiet] [yamllint==1.2.3]
yamllint [-f] [parsable] [.] [docs] warnings=ignore path0=$ROOT/yl-fake"
else
  skip=$((skip + 1))
fi
for rc in 2 255 127; do LD_YL_PROBLEMS=$YL_DIAG guard yamllint "診断の JSON で終了コード $rc" "$rc" fail 1; done
LD_YL_ERR=$'invalid config: while parsing a flow mapping\n' guard yamllint "設定の誤りで終了コード 255" 255 fail 1
LD_YL_NO_FORMAT=1 LD_YL_PROBLEMS=$YL_DIAG guard yamllint "Format.parsable の無い版" 1 fail 1
LD_YL_PROBLEMS=$YL_DIAG LD_YL_ERR=$YL_TRACE guard yamllint "終了コード 1 で診断と Python の例外" 1 fail 1
LD_YL_ERR=$YL_TRACE guard yamllint "終了コード 1 で Python の例外だけ" 1 fail 1
LD_YL_PROBLEMS='[["./a.yaml", 1, 1, "warning", "x"]]' LD_YL_ERR=$'x\n' guard yamllint "終了コード 0 で stderr" 0 fail 1
guard yamllint "終了コード 1 で出力なし" 1 fail 1
LD_YL_PROBLEMS='[["./a.yaml", 1, 1, "warning", "x"]]' guard yamllint "終了コード 1 で warning だけ" 1 fail 1
LD_YL_PROBLEMS='[["./a.yaml", 1, 1, "error", "x"]]' guard yamllint "終了コード 0 で error" 0 fail 1
# 差し替えの効かない出力（parsable のテキストの行）・形の違う JSON
LD_YL_OUT=$'./a.yaml:1:1: [error] x (y)\n' guard yamllint "終了コード 1 でテキストの診断" 1 fail 1
LD_YL_PROBLEMS=$YL_DIAG LD_YL_OUT=$'\n' guard yamllint "終了コード 1 で空の行" 1 fail 1
LD_YL_OUT='{"path": "a", "line": 1, "column": 1, "level": "error", "message": "x"}' guard yamllint "終了コード 1 で最後の行が途中で切れた" 1 fail 1
if [ -n "$REAL_PY" ]; then
  LD_YL_OUT=$'not json\n' LD_YL_RC=1 yl_of false o/r
  if inside '診断の JSON を読めない理由: 診断の 1 行目が JSON ではありません'; then ok; else ng "yamllint の変換器の理由の位置: $LOG"; fi
  case "$LOG" in *'理由は上のログにあります'*) ok ;; *) ng "yamllint の変換器の失敗の案内: $LOG" ;; esac
  # 改行で終わらない stdout・stderr の後でも、終わりの行は行頭にある
  LD_YL_OUT='tail-of-stdout' LD_YL_ERR='tail-of-stderr' LD_YL_RC=1 yl_of false o/r
  if inside 'tail-of-stdout' && inside 'tail-of-stderr'; then ok; else ng "改行で終わらない yamllint の出力: $LOG"; fi
  # NUL で終わる出力の後でも、終わりの行は行頭にある
  LD_YL_ERR_NUL='tail-of-nul' LD_YL_RC=1 yl_of false o/r
  if inside 'tail-of-nul'; then ok; else ng "NUL で終わる yamllint の出力: $LOG"; fi
else
  skip=$((skip + 1))
fi
for bad in '"path": "", "line": 1, "column": 1, "level": "error", "message": "x"' \
  '"line": 1, "column": 1, "level": "error", "message": "x"' \
  '"path": "a", "line": -1, "column": 1, "level": "error", "message": "x"' \
  '"path": "a", "line": true, "column": 1, "level": "error", "message": "x"' \
  '"path": "a", "line": 1, "column": -1, "level": "error", "message": "x"' \
  '"path": "a", "line": 1, "column": 1.5, "level": "error", "message": "x"' \
  '"path": "a", "line": 1, "column": 1, "level": "info", "message": "x"' \
  '"path": "a", "line": 1, "column": 1, "level": "error", "message": 1' \
  '"path": "a", "line": 1, "column": 1, "level": "error"'; do
  LD_YL_OUT="{$bad}"$'\n' guard yamllint "終了コード 1 で形の違う行（${bad}）" 1 fail 1
done
LD_YL_OUT=$'["a"]\n' guard yamllint "終了コード 1でオブジェクトでない行" 1 fail 1
LD_YL_OUT=$'{"path": "\xe8\xaa\xac", "line": 1, "column": 1, "level": "error", "message": "x"}\n' guard yamllint "終了コード 1 で ASCII でない行" 1 fail 1
# 違反: 名前やメッセージに改行・UTF-8 でない名前（surrogateescape）を含んでも 1 件 1 行で渡る
LD_YL_PROBLEMS=$YL_DIAG guard yamllint "終了コード 1 の診断" 1 pass \
  '{"message": "[error] duplication of key \"a\" in mapping (key-duplicates)", "original_output": "./a.yaml:2:1: [error] duplication of key \"a\" in mapping (key-duplicates)", "location": {"path": "./a.yaml", "range": {"start": {"line": 2, "column": 1}}}}'
LD_YL_PROBLEMS='[["./d/new\nline.yaml", 2, 1, "error", "duplication of key \"x\ny\" in mapping (key-duplicates)"]]' \
  guard yamllint "名前とメッセージに改行を含む診断" 1 pass \
  '"message": "[error] duplication of key \"x\ny\" in mapping (key-duplicates)", "original_output": "\"./d/new\\nline.yaml\":2:1: \"[error] duplication of key \\\"x\\ny\\\" in mapping (key-duplicates)\"", "location": {"path": "./d/new\nline.yaml"'
LD_YL_PROBLEMS='[["./\udcff\u8aac.yaml", 1, 1, "error", "x"]]' guard yamllint "UTF-8 でない名前" 1 pass '"path": "./\ufffd\ufffd\ufffd\u8aac.yaml"'
LD_YL_PROBLEMS='[["./a.yaml", 1, 1, "warning", "x"]]' guard yamllint "終了コード 0 で warning" 0 pass '"path": "./a.yaml"'
# document-end は改行で終わらない 1 行のファイルで行 0 を出す（以前の %l と同じくそのまま渡す）
LD_YL_PROBLEMS='[["./a.yaml", 0, 1, "error", "missing document end \"...\" (document-end)"]]' guard yamllint "行 0 の診断" 1 pass \
  '"range": {"start": {"line": 0, "column": 1}}'
guard yamllint "終了コード 0 で出力なし" 0 pass '[]'
if [ -n "$REAL_PY" ]; then
  LD_YL_PROBLEMS='[["./d/new\nline.yaml", 2, 1, "error", "x"]]' LD_FAIL_LEVEL=any LD_YL_RC=1 yl_of true f/r
  expect "yamllint の fork の fail-level: any" "$RC:$(grep -c '^reviewdog' "$REC")" 1:0
  report_fails "yamllint の fork の fail-level: any の後" yamllint
  # reviewdog の step への受け渡し（markdownlint と同じ）
  LD_YL_PROBLEMS=$YL_DIAG LD_YL_ERR=$YL_TRACE LD_YL_RC=1 yl_of true o/r
  expect "yamllint: rdjson を書いた後の失敗（前提）" "$RC:$([ -s "$RT/yamllint.rdjson" ] && echo rdjson):$([ -e "$RT/yamllint.handoff" ] && echo handoff)" \
    "1:rdjson:"
  report_fails "yamllint: rdjson を書いた後の失敗" yamllint
  LD_RD_RC=0 LD_YL_PROBLEMS=$YL_DIAG LD_YL_RC=1 yl_of true o/r; expect "yamllint: reviewdog が成功したジョブ" "$RC" 0
  LD_YL_PROBLEMS=$YL_DIAG LD_YL_RC=1 yl_of true o/r; expect "yamllint: 受け渡しの前提" "$RC" 7
  handoff_cases yamllint yamllint
  LD_YL_RC=0 yl_of true o/r; expect "yamllint: 違反なしの受け渡しの前提" "$RC" 7
  handoff_cases yamllint yamllint
  LD_YL_PROBLEMS=$YL_DIAG LD_YL_RC=1 yl_of true f/r
  expect "yamllint: fork の受け渡し" "$RC:$(cat "$RT/yamllint.handoff" 2> /dev/null)" 0:skip
  LD_YL_RC=0 yl_of false o/r
  expect "yamllint: reviewdog: false の受け渡し" "$RC:$([ -e "$RT/yamllint.handoff" ] && echo handoff)" 0:
  # 前に成功した受け渡しが残っていても、linter の step が失敗すれば reviewdog の step は成功しない
  for case_rc in 4 1; do
    LD_YL_PROBLEMS=$YL_DIAG LD_YL_RC=1 yl_of true o/r
    KEEP_RT=1 LD_YL_PROBLEMS=$YL_DIAG LD_YL_ERR=$YL_TRACE LD_YL_RC=$case_rc yl_of true o/r
    expect "yamllint: 残った受け渡しで失敗（前提。終了コード ${case_rc}）" "$RC" 1
    report_fails "yamllint: 残った受け渡しと失敗（終了コード ${case_rc}）" yamllint
  done
  LD_YL_PROBLEMS='[["./d/new\nline.yaml", 2, 1, "error", "x"]]' LD_YL_RC=1 yl_of false o/r
  case "$LOG" in *'"./d/new\nline.yaml":2:1: [error] x'*) ok ;; *) ng "改行を含む名前の yamllint のログ: $LOG" ;; esac
else
  skip=$((skip + 1))
fi

# 実物の markdownlint で、実行の失敗が reviewdog: false・true・fork のどれでも失敗になり、違反は渡る
real_guard() { # 名前 fail か pass 終了コード [reviewdog に渡る rdjson に含まれるもの]
  local rd use head tmp label
  if [ -z "$PREFIX" ]; then skip=$((skip + 1)); return 0; fi
  for rd in false true fork; do
    use=$rd head=o/r
    [ "$rd" != fork ] || use=true head=f/r
    tmp=$ROOT/real.$n.$rd REC=$ROOT/rec label="実物の markdownlint: $1（reviewdog=${rd}）"
    rm -rf "$tmp" && mkdir -p "$tmp" && : > "$REC" || exit 2
    LOG=$(PATH=$ROOT/npm-real:$ROOT/npm-stub:$PATH LD_REC=$REC RUNNER_TEMP=$tmp MARKDOWNLINT_VERSION=0 MARKDOWNLINT_GLOBS=$GLOBS \
      CHANGED_MODE='' CHANGED_IGNORE_FILE='' USE_REVIEWDOG=$use EVENT_NAME=pull_request HEAD_REPO=$head BASE_REPO=o/r \
      REVIEWDOG_SKIP_GIT_FETCH=true RD_REPORTER=local RD_FILTER_MODE=added RD_LEVEL=warning RD_FAIL_LEVEL=none LC_ALL=$SUT_LC \
      step run 2>&1)
    RC=$?
    if [ "$2" = fail ]; then
      expect "$label の終了コード" "$RC" "$3"
      case "$LOG" in *'::error::markdownlint の実行に失敗しました'*) ok ;; *) ng "$label: 失敗と判定しない: $LOG" ;; esac
      expect "$label: reviewdog を呼ばない" "$(grep -c '^reviewdog' "$REC")" 0
      # 以前の判定（診断の形に見える行が 1 つでもあれば違反）なら通ってしまう出力であること（前提の確認）
      if grep -qE ':[0-9]+[: ]' "$tmp/markdownlint.err" \
        || { [ -f "$tmp/markdownlint.json" ] && grep -q '"lineNumber"' "$tmp/markdownlint.json"; }; then
        ok
      else
        ng "$label: 以前の判定でも失敗する出力"
      fi
    else
      case "$LOG" in *'の実行に失敗しました'*) ng "$label: 失敗と判定した: $LOG" ;; *) ok ;; esac
      case "$rd" in
        false) expect "$label の終了コード" "$RC" "$3" ;;
        true)
          expect "$label の終了コード" "$RC" 7
          case "$(grep '^reviewdog' "$REC")" in
            *"stdin=[{\"diagnostics\":"*"${4:-}"*) ok ;;
            *) ng "$label: reviewdog に診断が渡らない（期待 ${4:-}）: $(cat "$REC")" ;;
          esac
          ;;
        fork) expect "$label の終了コード" "$RC" 0 ;;
      esac
    fi
  done
}
new_repo; echo '{"MD025":{"front_matter_title":"("}}' > .markdownlint.json; printf -- '---\ntitle: x\n---\n\n# t\n' > docs/fm.md
real_guard "値の誤りの設定のスタックトレース（終了コード 4）" fail 4
case "$(cat "$ROOT/real.$n.false/markdownlint.err" 2> /dev/null)" in
  *SyntaxError*) ok ;;
  *) [ -z "$PREFIX" ] || ng "値の誤りの設定でスタックトレースが出ない" ;;
esac
# --config の読めない設定（0.49.1 は 4 を 1 で上書きする）は、glob にオプションを渡せなくなったので作れない
# （- で始まる glob の拒否は上で確かめる）。stderr に出力がある失敗は、偽の markdownlint で確かめる
new_repo; echo '{"MD041": "warning"}' > .markdownlint.json
real_guard "error と warning の違反" pass 1 '"path":"docs/a.md"'
new_repo; printf 'x\n#bad\n' > $'docs/new\nline.md'
real_guard "名前に改行を含むファイルの違反" pass 1 '"path":"docs/new\nline.md"'
# 検査するファイルが 0 件（Markdown の無いリポジトリ）は、全件のモードでも成功する
new_repo; GLOBS='no-such-dir/**/*.md'
real_guard "検査するファイルが 0 件" pass 0 '[]'
case "$LOG" in *'一致するファイルが 0 件です'*) ok ;; *) [ -z "$PREFIX" ] || ng "0 件のログ: $LOG" ;; esac

# 実物の yamllint（第 4 引数の python に導入したもの）で、差し替えと判定を確かめる
real_yl() { # 名前 fail か pass 終了コード（実物では使わない） 失敗の終了コード か rdjson に含まれるもの
  if [ -z "$YL_PYTHON" ]; then skip=$((skip + 1)); return 0; fi
  YL_PATH=$ROOT/yl-real guard yamllint "実物: $1" "$3" "$2" "${4:-}"
}
if [ -n "$YL_PYTHON" ]; then
  mkdir -p "$ROOT/yl-real" || exit 2
  cp "$ROOT/npm-stub/reviewdog" "$ROOT/yl-real/reviewdog" || exit 2
  printf '#!/bin/sh\n[ "$1" != -m ] || exit 0\nexec "%s" "$@"\n' "$YL_PYTHON" > "$ROOT/yl-real/python"
  chmod +x "$ROOT/yl-real/python"
fi
YL_ROOT=$ROOT/yl-repo
mkdir -p "$YL_ROOT/d" && cd "$YL_ROOT" || exit 2
printf 'a: 1\na: 2\n' > $'d/new\nline.yaml'
printf '"x\\ny": 1\n"x\\ny": 2\n' > keys.yaml
printf -- '---\nok: 1\n' > ok.yaml
# 検査するリポジトリのファイルを import しない（-c の実行はカレントディレクトリを import の先頭に足す）
printf 'raise SystemExit(99)\n' > json.py && cp json.py yamllint.py || exit 2
YL_TARGETS=. real_yl "名前とキーに改行を含む違反" pass 1 '"path": "./d/new\nline.yaml"'
YL_TARGETS=. real_yl "キーに改行を含む違反" pass 1 '"message": "[error] duplication of key \"x\ny\" in mapping (key-duplicates)"'
YL_TARGETS=ok.yaml real_yl "違反なし" pass 0 '[]'
printf 'a: 1' > one.yaml && printf 'extends: default\nrules: {document-end: {present: true}}\n' > document-end.cfg || exit 2
YL_TARGETS=one.yaml YL_CONFIG=document-end.cfg real_yl "行 0 の違反（document-end）" pass 1 '"range": {"start": {"line": 0, "column": 1}}'
printf 'rules: {line-length: {max: x}}\n' > bad.cfg
YL_TARGETS=. YL_CONFIG=bad.cfg real_yl "設定の誤り（終了コード 255）" fail 255 1
YL_TARGETS=no-such.yaml real_yl "無いファイル（終了コード 255）" fail 255 1
cd "$ROOT" || exit 2

printf 'bash=%s pass=%s fail=%s skip=%s markdownlint=%s yamllint=%s\n' "$("$SUT_BASH" -c 'echo $BASH_VERSION')" "$pass" "$fail" \
  "$skip" "$VERSION" "$YL_VERSION"
[ "$fail" = 0 ]
