#!/usr/bin/env bash
# check-manifests.py の再利用 workflow の呼び出しの検査（循環・段数・種類数）を、一時ディレクトリに作った
# checkout で検査する。使い方: test.sh <check-manifests.py> [本物と同じく通るべき checkout]
#
# 検証ツールは validate-repo.sh と同じく、版と checksum を固定して取得する（python3.12 とネットワークが要る）。
# 第 2 引数を渡すと、その checkout（本リポジトリの main など）が通り、呼び出しを数えることも確かめる。
# フィクスチャはリポジトリに置かない（置くと、その action.yml や workflow を本物の検証が拾う）。
# 一覧の照合は here-string で渡す（pipefail の下で grep -q が先に終わると、書き手の SIGPIPE で結果が揺れる）
set -uo pipefail
# パスの解決は validate-repo.sh と同じく CDPATH に左右されない形にし、失敗したら準備の段階で止める
SUT=$(CDPATH='' cd -- "$(dirname -- "$1")" && pwd) || exit 2
SUT=$SUT/$(basename -- "$1")
HERE=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd) || exit 2
SCRIPTS=$(CDPATH='' cd -- "$HERE/.." && pwd) || exit 2
REAL=${2:-}
[ -z "$REAL" ] || REAL=$(CDPATH='' cd -- "$REAL" && pwd) || exit 2
TEMP_BASE=$(CDPATH='' cd -- "${RUNNER_TEMP:-${TMPDIR:-/tmp}}" && pwd) || exit 2
ROOT0=$(mktemp -d "${TEMP_BASE%/}/cm-test.XXXXXX") || exit 2
trap 'rm -rf "$ROOT0"' EXIT
ROOT=$(CDPATH='' cd -- "$ROOT0" && pwd -P) || exit 2
# 写しを置く一時ディレクトリが git の中だと検証器が失敗にするので、外の ROOT に向ける
mkdir -p "$ROOT/tmp" || exit 2
export TMPDIR=$ROOT/tmp
unset GITHUB_ACTIONS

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
    printf 'FAIL %s: rc=%s\n%s\n' "$1" "$RC" "$LOG"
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
new_repo; uses=()
for i in $(seq 1 25); do reusable "l$i.yml" ./$W/shared.yml ./$W/m"$i".yml; reusable "m$i.yml" ./$W/shared.yml; uses+=("./$W/l$i.yml"); done
reusable shared.yml; toplevel h.yml "${uses[@]}"
expect_error "入れ子の先も 1 種ずつ数える" "error: $W/h.yml: 呼び出す再利用 workflow が 51 種になる（上限 50 種）"

# --- 本物の checkout
if [ -n "$REAL" ]; then
  run_sut "$REAL"
  ok=1
  [ "$RC" = 0 ] || ok=0
  grep -Eqx 'workflow の呼び出し: [1-9][0-9]* 本 / 最大 [0-9]+ 段' <<< "$LOG" || ok=0
  report "本物の checkout" "$ok"
fi

printf 'pass=%s fail=%s\n' "$pass" "$fail"
[ "$fail" = 0 ]
