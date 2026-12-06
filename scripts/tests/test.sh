#!/usr/bin/env bash
# check-manifests.py の再利用 workflow の呼び出しの検査（循環・段数・種類数）を、一時ディレクトリに作った
# checkout で検査する。使い方: test.sh <check-manifests.py> [本物と同じく通るべき checkout]
#
# 検証ツールは validate-repo.sh と同じく、版と checksum を固定して取得する（python3.12 とネットワークが要る）。
# 第 2 引数を渡すと、その checkout（本リポジトリの main など）が通り、呼び出しを数えることも確かめる。
# フィクスチャはリポジトリに置かない（置くと、その action.yml や workflow を本物の検証が拾う）。
# 一覧の照合は here-string で渡す（pipefail の下で grep -q が先に終わると、書き手の SIGPIPE で結果が揺れる）
set -uo pipefail
echo "#443 の確認用にわざと失敗させる（使い捨て・マージしない）"; exit 1
# 診断は PR 由来のファイル名や YAML を含むので、Actions では workflow command として解釈させない。
# 検証器（check-manifests.py）と同じく、stderr も stdout へまとめて到着順をずらさず、出力の全体を
# ランダムなトークンの stop-commands の内側に置き、外側には固定の文言だけを出す。検査対象の検証器は
# GITHUB_ACTIONS を外して起動し、その出力（LOG）は say だけが出す
exec 2>&1
IN_ACTIONS=0
[ "${GITHUB_ACTIONS:-}" = true ] && IN_ACTIONS=1
unset GITHUB_ACTIONS
TOKEN='' ROOT0=''
finish() {
  local rc=$?
  [ -z "$ROOT0" ] || rm -rf "$ROOT0"
  [ -z "$TOKEN" ] || printf '::%s::\n' "$TOKEN"
  if [ "$rc" != 0 ]; then
    if [ "$IN_ACTIONS" = 1 ]; then
      echo "::error::検証器のテストが失敗した。詳細はこの step のログを確認する"
    else
      echo "検証器のテストが失敗した"
    fi
  fi
  exit "$rc"
}
trap finish EXIT
if [ "$IN_ACTIONS" = 1 ]; then
  # 開始の行を出した後にだけ TOKEN を決める（finish が閉じる行は、出した開始の行と必ず対になる）
  token=$(python3.12 -I -c 'import secrets; print(secrets.token_hex(16))') || exit 2
  [[ "$token" =~ ^[0-9a-f]{32}$ ]] || exit 2
  printf '::stop-commands::%s\n' "$token"
  TOKEN=$token
fi
say() { printf '%s\n' "$@"; }
# パスの解決は validate-repo.sh と同じく CDPATH に左右されない形にし、失敗したら準備の段階で止める
SUT=$(CDPATH='' cd -- "$(dirname -- "$1")" && pwd) || exit 2
SUT=$SUT/$(basename -- "$1")
HERE=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd) || exit 2
SCRIPTS=$(CDPATH='' cd -- "$HERE/.." && pwd) || exit 2
REAL=${2:-}
[ -z "$REAL" ] || REAL=$(CDPATH='' cd -- "$REAL" && pwd) || exit 2
TEMP_BASE=$(CDPATH='' cd -- "${RUNNER_TEMP:-${TMPDIR:-/tmp}}" && pwd) || exit 2
ROOT0=$(mktemp -d "${TEMP_BASE%/}/cm-test.XXXXXX") || exit 2
ROOT=$(CDPATH='' cd -- "$ROOT0" && pwd -P) || exit 2
# 写しを置く一時ディレクトリが git の中だと検証器が失敗にするので、外の ROOT に向ける
mkdir -p "$ROOT/tmp" || exit 2
export TMPDIR=$ROOT/tmp

# 準備の失敗は検査の失敗と区別できないので、その場でテスト全体を止める
ACTIONLINT=$(bash "$SCRIPTS/ensure-actionlint.sh" "$ROOT") || exit 2
python3.12 -I -m venv "$ROOT/venv" || exit 2
"$ROOT/venv/bin/python" -I -m pip install --quiet --disable-pip-version-check \
  --require-hashes --only-binary :all: -r "$SCRIPTS/requirements-validate.txt" || exit 2

n=0 pass=0 fail=0
LATEST=Fandhe-AI/actions/.github/workflows

new_repo() {
  n=$((n + 1))
  F=$ROOT/f$n
  mkdir -p "$F/.github/workflows" "$F/act/templates" || exit 2
  printf 'name: act\ndescription: act\nruns:\n  using: composite\n  steps:\n    - run: "true"\n      shell: bash\n' \
    > "$F/act/action.yml" || exit 2
}

# write <path> <trigger> [uses ...]: job ごとに 1 つ呼ぶ。呼ぶものが無ければ何もしない job を 1 つ置く
write() {
  local path=$1 on=$2 i=0 use
  shift 2
  {
    printf 'name: %s\non:\n  %s:\njobs:\n' "$(basename -- "$path")" "$on"
    if [ "$#" = 0 ]; then
      printf '  noop:\n    runs-on: ubuntu-24.04\n    steps:\n      - run: "true"\n        shell: bash\n'
    fi
    for use in "$@"; do
      i=$((i + 1))
      printf '  call%s:\n    uses: %s\n' "$i" "$use"
    done
  } > "$F/$path" || exit 2
}
reusable() { local name=$1; shift; write ".github/workflows/$name" workflow_call "$@"; }
toplevel() { local name=$1; shift; write ".github/workflows/$name" push "$@"; }
template() { local name=$1; shift; write "act/templates/$name" pull_request "$@"; }

run_sut() {
  LOG=$("$ROOT/venv/bin/python" -I "$SUT" --actionlint "$ACTIONLINT" "$1" 2>&1)
  RC=$?
}

report() { # name ok
  if [ "$2" = 1 ]; then
    pass=$((pass + 1))
  else
    fail=$((fail + 1))
    say "FAIL $1: rc=$RC" "$LOG"
  fi
}

# 失敗し、そのエラーの行があること（ほかの理由の失敗で通らないよう、行ごと完全一致で確かめる）
expect_error() { # name 期待するエラーの行...
  local name=$1 ok=1 line
  shift
  run_sut "$F"
  [ "$RC" = 1 ] || ok=0
  for line in "$@"; do
    grep -Fqx -- "$line" <<< "$LOG" || ok=0
  done
  report "$name" "$ok"
}

# 通り、呼び出しの要約が期待どおりであること（辺を作れずに素通りする形を通さない）
expect_pass() { # name 期待する要約の行
  local ok=1
  run_sut "$F"
  [ "$RC" = 0 ] || ok=0
  grep -Fqx -- "$2" <<< "$LOG" || ok=0
  grep -q '^error:' <<< "$LOG" && ok=0
  report "$1" "$ok"
}

W=.github/workflows
CYCLE="再利用 workflow の呼び出しが循環している"

# --- 循環
new_repo; reusable a.yml ./$W/b.yml; reusable b.yml ./$W/a.yml
expect_error "2 本の相互参照" "error: $W/a.yml: $CYCLE: $W/a.yml → $W/b.yml → $W/a.yml"
new_repo; reusable a.yml ./$W/a.yml
expect_error "自己参照（./）" "error: $W/a.yml: $CYCLE: $W/a.yml → $W/a.yml"
new_repo; reusable a.yml "$LATEST/a.yml@latest"
expect_error "自己参照（@latest）" "error: $W/a.yml: $CYCLE: $W/a.yml → $W/a.yml"
new_repo; reusable a.yml ./$W/b.yml; reusable b.yml "$LATEST/a.yml@latest"
expect_error "./ と @latest が混ざる循環" "error: $W/a.yml: $CYCLE: $W/a.yml → $W/b.yml → $W/a.yml"
# owner / repo の大文字小文字が違っても同じ workflow を指す
new_repo; reusable a.yml "fandhe-ai/ACTIONS/$W/b.yml@latest"; reusable b.yml ./$W/a.yml
expect_error "owner / repo の表記が違う @latest の循環" "error: $W/a.yml: $CYCLE: $W/a.yml → $W/b.yml → $W/a.yml"
new_repo; reusable a.yml ./$W/b.yml; reusable b.yml ./$W/c.yml; reusable c.yml ./$W/a.yml
expect_error "3 本の循環" "error: $W/a.yml: $CYCLE: $W/a.yml → $W/b.yml → $W/c.yml → $W/a.yml"
new_repo; reusable a.yml ./$W/b.yml; reusable b.yml ./$W/c.yml; reusable c.yml ./$W/d.yml; reusable d.yml ./$W/b.yml
toplevel t.yml ./$W/a.yml
expect_error "途中から始まる 3 本の循環" "error: $W/b.yml: $CYCLE: $W/b.yml → $W/c.yml → $W/d.yml → $W/b.yml"
# 循環の外の workflow と、テンプレートからも呼ばれている
new_repo; reusable a.yml ./$W/b.yml; reusable b.yml ./$W/a.yml ./$W/c.yml; reusable c.yml ./$W/d.yml
reusable d.yml ./$W/c.yml; template t.yml "$LATEST/a.yml@latest"
expect_error "循環が 2 つ" "error: $W/a.yml: $CYCLE: $W/a.yml → $W/b.yml → $W/a.yml" \
  "error: $W/c.yml: $CYCLE: $W/c.yml → $W/d.yml → $W/c.yml"

# --- 循環しない形
# 同じ workflow を、複数の job・workflow・テンプレートから ./ と @latest で呼ぶ
new_repo; reusable c.yml; reusable a.yml ./$W/c.yml ./$W/c.yml; reusable b.yml "$LATEST/c.yml@latest"
toplevel t.yml ./$W/a.yml ./$W/b.yml; toplevel d.yml ./$W/c.yml "$LATEST/c.yml@latest"
template t.yml "$LATEST/a.yml@latest" "$LATEST/c.yml@latest"
expect_pass "ダイヤモンド形" "workflow の呼び出し: 7 本 / 最大 3 段"
new_repo; toplevel t.yml; reusable a.yml
expect_pass "呼び出しが無い" "workflow の呼び出し: 0 本 / 最大 2 段"

# --- 段数（最上位の呼び出し元を含めて 10 段まで）
# chain <最上位の種類> <呼ばれる workflow の数>: 先頭から w1 → w2 → … と 1 本の列に呼ぶ
chain() {
  local kind=$1 count=$2 i
  new_repo
  for i in $(seq 1 "$((count - 1))"); do reusable "w$i.yml" "./$W/w$((i + 1)).yml"; done
  reusable "w$count.yml"
  case "$kind" in
    toplevel) toplevel t.yml ./$W/w1.yml ;;
    template) template t.yml "$LATEST/w1.yml@latest" ;;
    none) ;;
  esac
}
chain toplevel 9
expect_pass "最上位 + 9 段は通る" "workflow の呼び出し: 9 本 / 最大 10 段"
chain toplevel 10
expect_error "最上位 + 10 段は失敗する" \
  "error: $W/t.yml: 再利用 workflow の呼び出しが 11 段になる（上限 10 段）: $W/t.yml → $(for i in $(seq 1 10); do printf '%s → ' "$W/w$i.yml"; done | sed 's/ → $//')"
chain template 9
expect_pass "テンプレート + 9 段は通る" "workflow の呼び出し: 9 本 / 最大 10 段"
chain template 10
expect_error "テンプレート + 10 段は失敗する" \
  "error: act/templates/t.yml: 再利用 workflow の呼び出しが 11 段になる（上限 10 段）: act/templates/t.yml → $(for i in $(seq 1 10); do printf '%s → ' "$W/w$i.yml"; done | sed 's/ → $//')"
# workflow_call を宣言する先頭は、利用側の呼び出し元を 1 段目として数える
chain none 9
expect_pass "利用側 + 9 段は通る" "workflow の呼び出し: 8 本 / 最大 10 段"
chain none 10
expect_error "利用側 + 10 段は失敗する" \
  "error: $W/w1.yml: 再利用 workflow の呼び出しが 11 段になる（上限 10 段）: （利用側） → $(for i in $(seq 1 10); do printf '%s → ' "$W/w$i.yml"; done | sed 's/ → $//')"

# --- 種類数（最上位の呼び出し元を除いて 50 種まで）
# fan <最上位の種類> <呼ぶ workflow の数>
fan() {
  local kind=$1 count=$2 i uses=()
  new_repo
  for i in $(seq 1 "$count"); do reusable "l$i.yml"; uses+=("./$W/l$i.yml"); done
  case "$kind" in
    toplevel) toplevel h.yml "${uses[@]}" ;;
    reusable) reusable h.yml "${uses[@]}" ;;
  esac
}
fan toplevel 50
expect_pass "最上位から 50 種は通る" "workflow の呼び出し: 50 本 / 最大 2 段"
fan toplevel 51
expect_error "最上位から 51 種は失敗する" "error: $W/h.yml: 呼び出す再利用 workflow が 51 種になる（上限 50 種）"
# workflow_call を宣言するものは、自分も利用側から呼ばれる 1 種として数える
fan reusable 49
expect_pass "利用側から 1 + 49 種は通る" "workflow の呼び出し: 49 本 / 最大 3 段"
fan reusable 50
expect_error "利用側から 1 + 50 種は失敗する" "error: $W/h.yml: 呼び出す再利用 workflow が 51 種になる（上限 50 種）"
# 入れ子の先も数え、同じ workflow は 1 種と数える
# nest <経路の組の数> <共有先の下の数>: 最上位の h が l1〜lN を呼び、各 li は shared と mi を、mi は shared を
# 呼ぶ（shared へ 2N 本の経路があるダイヤモンド形）。shared は t1〜tK を呼ぶ。重複を除くと 2N + 1 + K 種になる
nest() {
  local pairs=$1 tails=$2 i uses=() below=()
  new_repo
  for i in $(seq 1 "$pairs"); do
    reusable "l$i.yml" ./$W/shared.yml "./$W/m$i.yml"; reusable "m$i.yml" ./$W/shared.yml; uses+=("./$W/l$i.yml")
  done
  # 0 件のとき何も作らないよう、seq は使わない（BSD の seq 1 0 は 1 と 0 を出す）
  for ((i = 1; i <= tails; i++)); do reusable "t$i.yml"; below+=("./$W/t$i.yml"); done
  # bash 3.2 の set -u は空の配列の展開を未定義とみなすので、空のときは何も展開しない
  reusable shared.yml ${below[@]+"${below[@]}"}; toplevel h.yml "${uses[@]}"
}
# 共有先とその下を経路ごとに重ねて数えると、ちょうど 50 種のこの形が上限を超える
nest 24 1
expect_pass "共有先を含めて 50 種は通る" "workflow の呼び出し: 97 本 / 最大 5 段"
nest 24 2
expect_error "共有先を含めて 51 種は失敗する" "error: $W/h.yml: 呼び出す再利用 workflow が 51 種になる（上限 50 種）"
nest 25 0
expect_error "入れ子の先も 1 種ずつ数える" "error: $W/h.yml: 呼び出す再利用 workflow が 51 種になる（上限 50 種）"

# --- 循環が出力の上限より多い
# h と l1〜l210 が互いを呼ぶ。診断は err() の上限の 200 件と、打ち切りの 1 行だけになる
new_repo; uses=()
for i in $(seq 1 210); do reusable "l$i.yml" ./$W/h.yml; uses+=("./$W/l$i.yml"); done
reusable h.yml "${uses[@]}"
run_sut "$F"
ok=1
[ "$RC" = 1 ] || ok=0
[ "$(grep -c "^error: .*: $CYCLE: " <<< "$LOG")" = 200 ] || ok=0
[ "$(grep -cx 'error: 以降の診断は省略する' <<< "$LOG")" = 1 ] || ok=0
report "循環の診断は上限で打ち切る" "$ok"
# 診断に使う経路は、打ち切りの件数を 1 件超える分だけ持ち、循環の数は全件を数える
# -B: 検証器の import で、検査する checkout に __pycache__ を書かない
LOG=$("$ROOT/venv/bin/python" -I -B - "$SUT" 2>&1 << 'PY'
import importlib.util
import sys

spec = importlib.util.spec_from_file_location("check_manifests", sys.argv[1])
cm = importlib.util.module_from_spec(spec)
spec.loader.exec_module(cm)
calls = {"h": {f"l{i}" for i in range(1000)}}
calls.update({f"l{i}": {"h"} for i in range(1000)})
found, cycles, order = cm.walk_calls(set(calls), calls)
print(found, len(cycles), cm.MAX_PRINTED_ERRORS + 1, len(order))
PY
)
RC=$?
[ "$RC" = 0 ] && [ "$LOG" = "1000 201 201 1001" ] && ok=1 || ok=0
report "循環の経路は上限の件数だけ持つ" "$ok"

# --- 本物の checkout
if [ -n "$REAL" ]; then
  run_sut "$REAL"
  ok=1
  [ "$RC" = 0 ] || ok=0
  grep -Eqx 'workflow の呼び出し: [1-9][0-9]* 本 / 最大 [0-9]+ 段' <<< "$LOG" || ok=0
  report "本物の checkout" "$ok"
fi

say "pass=$pass fail=$fail"
[ "$fail" = 0 ]
