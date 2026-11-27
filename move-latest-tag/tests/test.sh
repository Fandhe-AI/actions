#!/usr/bin/env bash
# move-latest-tag.sh を、gh と sleep を差し替えて検査する。
# 使い方: test.sh <検査対象の bash> <move-latest-tag.sh>
#
# gh の stub は引数を解釈せず、呼び出しの引数をそのまま記録する（形式は fmt_call:
# 引数の個数 + NUL、続けて各引数 + NUL。改行を含む 1 引数と 2 引数を区別できる）。記録も期待も
# 同じ fmt_call を通す（片方だけ形式が違うことが起きない）。応答は「メソッドと宛先」の許可表だけで返し、表にない組は失敗させる。
# 各ケースは期待する呼び出しの並び（引数の完全一致）を expect で宣言し、check が記録と
# 1 か所で突き合わせる。並びにない呼び出し・順序や引数の違い（空の --method=、余分な引数、
# 値の欠落、PUT の compare など）は、すべてこの比較で失敗する。
# 前提: テスト自身の一時領域（ROOT）が丸ごと壊れる場合（容量不足などで ticks・失敗の印・期待値の
# 書き込みがすべて失敗する）は対象外。準備と stub の生成は、書き込み 1 回（1 コマンド）ごとの終了状態で止める。
# shellcheck disable=SC2016 # 展開させない差し替え用の script
set -uo pipefail
SUT_BASH=$1
SUT_DIR=$(cd "$(dirname -- "$2")" && pwd) || exit 2
SUT=$SUT_DIR/$(basename -- "$2") || exit 2
ROOT=$(mktemp -d "${TMPDIR:-/tmp}/mlt-test.XXXXXX") || exit 2
trap 'rm -rf "$ROOT"' EXIT
n=0 pass=0 fail=0 EXPECT_MAX=100
# テスト用の SHA は固定値（コマンドで生成しないので、生成の失敗を見落とす余地がない）
TIP=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa OLD=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb OTHER=cccccccccccccccccccccccccccccccccccccccc

# 呼び出し 1 件の記録形式。stub（$ROOT/fmt.sh として読み込む）と期待の生成が共有する唯一の関数。
# 引数の個数と各引数を NUL で終えるので、引数の境界は内容（改行・空文字を含む）に左右されない。
cat > "$ROOT/fmt.sh" << 'FMT' || exit 2
fmt_call() { printf '%s\0' "$#" "$@"; }
# count_lines <file>: 行数を COUNT へ入れる。wc の失敗・数字でない出力は失敗（return 1）にする。
# 計数・読み取りは必ずこの関数（または下の lines_is）を通す。コマンド置換の結果を [ ] の条件へ
# 直接使うと、wc / tr などの終了ステータスが失われる。
count_lines() {
  local c
  c=$(wc -l < "$1") || return 1
  [[ $c =~ ^[[:space:]]*[0-9]+$ ]] || return 1
  COUNT=$((c))
}
# stub（gh・sleep）の共通の記録の補助。どの stub も同じ経路で記録し、失敗を check へ届ける。
# fail_rec: 記録に失敗したら、応答せずに失敗し、印を 2 か所（S と MARK2）に残す。
# stub_tick: 呼び出しのたびに TICKS（記録とは別の場所・別の経路）へ 1 行足す。
# stub_append <file> <text>: 記録（追記）。失敗は fail_rec。stub の種類が増えても使う。
fail_rec() { : > "$S/rec_fail"; : > "$MARK2"; exit 1; }
stub_tick() { echo x >> "$TICKS" || fail_rec; }
stub_append() { printf '%s\n' "$2" >> "$1" || fail_rec; }
FMT
# shellcheck source=/dev/null
. "$ROOT/fmt.sh" || exit 2

# 期待する呼び出し 1 件分の引数（REPO=o/r・BRANCH=main 固定）。script の呼び出しの完全な argv
c_head() { fmt_call api repos/o/r/git/ref/heads/main --jq .object.sha; }
c_status() { fmt_call api -i repos/o/r/git/ref/tags/latest; }
c_get() { fmt_call api repos/o/r/git/ref/tags/latest --jq .object.sha; }
c_patch() { fmt_call api --method PATCH repos/o/r/git/refs/tags/latest -f "sha=$TIP" -F force=true --jq .object.sha; }
c_post() { fmt_call api --method POST repos/o/r/git/refs -f ref=refs/tags/latest -f "sha=$TIP" --jq .object.sha; }

# stub_script <ticks のファイル> <本体>: stub の先頭（共通）と本体を 1 回の printf で書く（一部だけ書けた stub を見逃さない。
# gh の heredoc の本体は、空の本体で書いた後に cat >> で足す）。パスは %q で引用し、fmt.sh を読めないときも印を残して失敗する
stub_script() {
  printf '#!/bin/bash\nS=${STUB:?}\nTICKS=%q\nMARK2=%q\n. "$S/fmt.sh" || { : > "$S/rec_fail"; : > "$MARK2"; exit 1; }\n%s\n' \
    "$1" "$ROOT/rec_fail.$n" "$2"
}

# new <存在判定の HTTP status> <タグの GET の応答を 1 行ずつ>
# GET の応答: 40 桁の値 / FAILTIP（失敗しつつ先端の SHA を stdout に出す）/ ERR（gh の失敗）/ EMPTY（成功だが空）/ HTML（16 進でない本文）。尽きたら最後の行を繰り返す。
new() {
  n=$((n + 1))
  S=$ROOT/s$n
  # 準備が 1 つでも失敗したら、検査が緩んだまま続けずにテスト全体を止める
  mkdir -p "$S/bin" || exit 2
  echo "$1" > "$S/code" || exit 2
  shift
  printf '%s\n' "$@" > "$S/seq" || exit 2
  : > "$S/sleeps" && : > "$S/gets" && : > "$S/calls" || exit 2
  # stub（gh・sleep）が呼ばれるたびに 1 行足す。記録（calls・sleeps）とは別の場所・別の経路
  : > "$ROOT/ticks.$n" && : > "$ROOT/sticks.$n" || exit 2
  exp_n=
  cp "$ROOT/fmt.sh" "$S/fmt.sh" || exit 2
  # 記録の経路の失敗を check へ届けるための道具（ROOT のパス）を、stub の先頭の代入で渡す
  stub_script "$ROOT/ticks.$n" '' > "$S/bin/gh" || exit 2
  cat >> "$S/bin/gh" << 'GH' || exit 2
# check は、印・呼び出し回数（ticks）・記録（calls）を突き合わせるので、検査対象の終了コードや
# 応答の使い方に頼らない
stub_tick
fmt_call "$@" >> "$S/calls" || fail_rec
# 応答のためだけに、メソッド（--method の次の引数。無ければ GET）と最初の宛先を拾う。
# 正しさはここでは見ない（引数の完全一致は check が記録で見る）
method=GET dest= incl= prev=
for a in "$@"; do
  [ "$prev" != --method ] || method=$a
  case $a in
    repos/*) [ -n "$dest" ] || dest=$a ;;
    -i) incl=1 ;;
  esac
  prev=$a
done
case "$method $dest" in
  "GET repos/o/r/git/ref/heads/main") echo "$TIP"; [ ! -f "$S/headfail" ] || exit 1 ;;
  "GET repos/o/r/git/ref/tags/latest")
    if [ -n "$incl" ]; then
      code=$(cat "$S/code") || fail_rec
      echo "HTTP/2.0 $code x"; [ "$code" = 200 ] || exit 1
    else
      echo x >> "$S/gets" || fail_rec
      count_lines "$S/gets" || fail_rec
      k=$COUNT
      line=$(sed -n "${k}p" "$S/seq") || fail_rec
      [ -n "$line" ] || line=$(tail -n 1 "$S/seq") || fail_rec
      case $line in
        FAILTIP) echo "$TIP"; exit 1 ;; # 失敗しつつ stdout に先端の SHA を出す
        ERR) echo '{"message":"Not Found","status":"404"}'; exit 1 ;;
        EMPTY) ;;
        HTML) echo '<html>502</html>' ;;
        *) echo "$line" ;;
      esac
    fi ;;
  "PATCH repos/o/r/git/refs/tags/latest" | "POST repos/o/r/git/refs") echo "$TIP" ;;
  *) echo '{"message":"not in the allow table"}'; exit 1 ;;
esac
GH
  stub_script "$ROOT/sticks.$n" 'stub_tick; stub_append "$S/sleeps" "$1"' > "$S/bin/sleep" || exit 2
  chmod +x "$S/bin/gh" "$S/bin/sleep" || exit 2
}
# expect <呼び出し名[:回数]>...: 期待する呼び出しの並び。呼び出しが無いときは引数なし。
# 呼び出し名は head・status・get・patch・post のどれか、回数は 1〜EXPECT_MAX の整数（省略は 1）。
# EXPECT_MAX は本体の READBACK_MAX_READS の上限（100）と同じ値。本体が 100 回を受理すること
# は下の get:100 のケース、101 回を拒否することは設定値の「範囲外 MAX=101 INTERVAL=0」のケースで確かめる。
# 不正な宣言（誤記・0・負・数値でない回数）や期待値の生成の失敗は、declared を作らず
# expect_error に理由を残す（check がそのケースを失敗させて理由を表示する）。
expect() {
  local t c k err='' total=0
  rm -f "$S/declared" "$S/expect_error"
  : > "$S/expected" || { echo "expected を作れない" >&2; exit 2; }
  for t in "$@"; do
    c=${t%%:*}
    k=1
    [ "$t" = "$c" ] || k=${t#*:}
    case $c in head | status | get | patch | post) ;; *) err="$err 呼び出し名が不正:$t"; continue ;; esac
    # 数値比較の前に桁数（3 桁まで）で検証する（整数の範囲を超える値で比較が壊れない）
    [[ $k =~ ^[1-9][0-9]{0,2}$ ]] && [ "$k" -le "$EXPECT_MAX" ] || { err="$err 回数が 1〜${EXPECT_MAX} の整数でない:$t"; continue; }
    while [ "$k" -gt 0 ]; do
      "c_$c" >> "$S/expected" || { err="$err 期待値の生成に失敗:$t"; break; }
      k=$((k - 1))
      total=$((total + 1))
    done
  done
  if [ -n "$err" ]; then echo "$err" > "$S/expect_error"; else exp_n=$total; : > "$S/declared"; fi
}
run() { # 環境変数を足して実行。出力は $S/out、終了コードは $rc
  env -i PATH="$S/bin:$PATH" HOME="$HOME" STUB="$S" TIP="$TIP" REPO=o/r BRANCH=main "$@" \
    "$SUT_BASH" "$SUT" > "$S/out" 2>&1
  rc=$?
}
# check <名前> <条件の終了コード>: 条件に加えて、記録した呼び出しが期待した並びと完全に一致すること、
# どの呼び出しの引数にも compare の宛先が無いことを、全ケースで確かめる
check() {
  local why='' st=''
  if [ -f "$S/expect_error" ]; then why="expect が不正:$(cat "$S/expect_error")"
  elif [ ! -f "$S/declared" ]; then why="expect が宣言されていない"; fi
  # stub の記録の失敗（印）と、呼び出し回数（ticks）と期待した回数の不一致は、検査対象の
  # 終了コードや応答の使い方によらず失敗にする
  [ -z "$why" ] && { [ -e "$S/rec_fail" ] || [ -e "$ROOT/rec_fail.$n" ]; } && why="stub の記録に失敗した"
  if [ -z "$why" ]; then
    if ! count_lines "$ROOT/ticks.$n"; then why="stub の呼び出し回数を数えられない"
    elif [ "$COUNT" -ne "$exp_n" ]; then why="stub の呼び出し回数が期待（${exp_n}）と違う"; fi
  fi
  if [ -z "$why" ]; then
    # sleep の stub も同じ経路: 呼び出し回数（sticks）と記録（sleeps）の行数が一致すること
    if ! count_lines "$ROOT/sticks.$n"; then why="sleep の呼び出し回数を数えられない"
    else
      st=$COUNT
      if ! count_lines "$S/sleeps"; then why="sleeps を数えられない"
      elif [ "$COUNT" -ne "$st" ]; then why="sleep の呼び出し回数（${st}）と記録（${COUNT}）が違う"; fi
    fi
  fi
  [ -z "$why" ] && ! cmp -s "$S/expected" "$S/calls" && why="呼び出しが期待と違う"
  [ -z "$why" ] && grep -aq '/compare/' "$S/calls" && why="compare の宛先を呼んだ"
  if [ "$2" -eq 0 ] && [ -z "$why" ]; then pass=$((pass + 1)); echo "ok   $1"; else
    fail=$((fail + 1)); echo "FAIL $1 ${why:+($why)}"; sed 's/^/     | /' "$S/out"
    count_lines "$S/sleeps" || COUNT='?'
    echo "     rc=$rc sleeps=$COUNT"
    [ -z "$why" ] || diff <(od -An -c "$S/expected") <(od -An -c "$S/calls") | sed 's/^/     ~ /' | head -20
  fi
}
lines_is() { count_lines "$1" || return 1; [ "$COUNT" -eq "$2" ]; } # <file> <行数>
first_line_is() { local l; l=$(head -n1 "$1") || return 1; [ "$l" = "$2" ]; } # <file> <値>
ok_rc() { [ "$rc" -eq 0 ]; }
ng_rc() { [ "$rc" -eq 1 ]; }

# --- 受け入れ条件（古い値・別の値は区別せず、上限まで読み直す）---
new 200 "$OLD" "$TIP"
expect head status patch get:2
run READBACK_INTERVAL=6
ok_rc && lines_is "$S/sleeps" 1 && first_line_is "$S/sleeps" 6 && grep -q "latest -> $TIP" "$S/out"
check "1 回目は古く 2 回目で一致 -> 成功（1 回待つ・間隔は 6 秒）" $?

new 200 "$OLD"
expect head status patch get:4
run READBACK_MAX_READS=4 READBACK_INTERVAL=0
ng_rc && lines_is "$S/sleeps" 3 && grep -q '4 回' "$S/out" && grep -q "最後に読んだ値: ${OLD})" "$S/out" && grep -q "期待値 $TIP" "$S/out"
check "上限まで古い -> 上限（4 回）で失敗・待ちは 3 回・期待値と最後の値を出す" $?

new 200 "$OTHER" "$OTHER" "$TIP"
expect head status patch get:3
run READBACK_MAX_READS=4 READBACK_INTERVAL=0
ok_rc && lines_is "$S/sleeps" 2
check "先端と違う SHA が続いた後、上限より前に一致 -> 成功（履歴書き換え後の旧 SHA など。即失敗しない）" $?

# 上限の直後（5 回目）に先端 SHA を置く。上限で止まり、そこへ到達しないことを GET の回数（記録）で見る
new 200 "$OTHER" "$OTHER" "$OTHER" "$OTHER" "$TIP"
expect head status patch get:4
run READBACK_MAX_READS=4 READBACK_INTERVAL=0
ng_rc && lines_is "$S/sleeps" 3 && ! grep -q "latest -> " "$S/out"
check "先端と違う SHA が上限まで続く -> 上限（4 回）で止まり失敗（5 回目の先端 SHA に到達しない）" $?

new 200 "$OTHER" "$OLD" "$OTHER" "$OLD" "$TIP"
expect head status patch get:4
run READBACK_MAX_READS=4 READBACK_INTERVAL=0
ng_rc && lines_is "$S/sleeps" 3
check "先端と違う 2 種類の SHA が交互 -> 上限で止まり失敗（5 回目の先端 SHA に到達しない）" $?

new 200 "$OTHER" "$OLD" "$OTHER" "$TIP"
expect head status patch get:4
run READBACK_MAX_READS=4 READBACK_INTERVAL=0
ok_rc
check "先端と違う 2 種類の SHA が交互の後、上限の回で一致 -> 成功" $?

# --- 失敗のメッセージは期待値と最後に読んだ値だけ（関係は出さない・compare は呼ばない）---
new 200 ERR
expect head status patch get:3
run READBACK_MAX_READS=3 READBACK_INTERVAL=0
ng_rc && grep -q "期待値 $TIP" "$S/out" && grep -q '最後に読んだ値: 読めず)' "$S/out" && ! grep -q '関係' "$S/out"
check "最後が読めなかった -> 期待値と「読めず」だけを出して失敗" $?

new 200 "$OLD" "$OTHER"
expect head status patch get:3
run READBACK_MAX_READS=3 READBACK_INTERVAL=0
ng_rc && grep -q "期待値 $TIP" "$S/out" && grep -q "最後に読んだ値: ${OTHER})" "$S/out" && ! grep -q '関係' "$S/out" && ! grep -q "latest -> " "$S/out"
check "最後に読んだ別の値を出して失敗（成功にならない）" $?

# --- 失敗した呼び出しの stdout は値として拾わない ---
new 200 FAILTIP "$TIP"
expect head status patch get:2
run READBACK_INTERVAL=0
ok_rc && lines_is "$S/sleeps" 1
check "タグの GET が失敗しつつ先端の SHA を出す -> 成功にせず再読み" $?

new 200 FAILTIP
expect head status patch get:3
run READBACK_MAX_READS=3 READBACK_INTERVAL=0
ng_rc && grep -q '読めず' "$S/out" && ! grep -q "latest -> " "$S/out"
check "タグの GET が失敗し続ける（先端の SHA を出す）-> 上限で失敗" $?

new 200 "$TIP"
: > "$S/headfail"
expect head
run
ng_rc && grep -q '解決できない' "$S/out"
check "ブランチ先端の解決が失敗しつつ SHA を出す -> 付け替えずに失敗（存在判定にも進まない）" $?

# --- 既存の挙動（PATCH / POST の引数は c_patch / c_post の完全一致で固定）---
new 200 "$TIP"
expect head status patch get
run READBACK_INTERVAL=0
ok_rc && lines_is "$S/sleeps" 0
check "1 回目で一致 -> 待たずに成功（PATCH の引数の完全一致。compare しない）" $?

new 404 "$TIP"
expect head status post get
run READBACK_INTERVAL=0
ok_rc
check "タグ無し -> POST で作成して成功（POST の引数の完全一致）" $?

new 404 ERR "$TIP"
expect head status post get:2
run READBACK_INTERVAL=0
ok_rc && lines_is "$S/sleeps" 1
check "作成直後の GET が 404 -> 読めなかった回として再読みして成功" $?

new 404 "$OTHER" "$TIP"
expect head status post get:2
run READBACK_INTERVAL=0
ok_rc
check "作成直後に別の値 -> 即失敗せず再読みして一致で成功" $?

new 403 "$TIP"
expect head status
run
ng_rc && grep -q 'HTTP 403' "$S/out"
check "存在判定が 403 -> 付け替えずに失敗" $?

new '<b>x' "$TIP"
expect head status
run
ng_rc && grep -q 'HTTP ?' "$S/out" && ! grep -q '<b>' "$S/out"
check "存在判定の status が数字でない -> 値を出さずに失敗" $?

# --- 値の検証 ---
for bad in ERR EMPTY HTML; do
  new 200 "$bad" "$TIP"
  expect head status patch get:2
  run READBACK_INTERVAL=0
  ok_rc && lines_is "$S/sleeps" 1
  check "読み直しが $bad -> 別の値と取り違えず再読みして成功" $?

  new 200 "$bad"
  expect head status patch get:3
  run READBACK_MAX_READS=3 READBACK_INTERVAL=0
  ng_rc && grep -q '読めず' "$S/out" && ! grep -q 'html\|Not Found' "$S/out"
  check "読み直しがずっと $bad -> 上限で失敗（応答本文を ::error:: に出さない）" $?
done

new 200 "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
expect head status patch get:3
run READBACK_MAX_READS=3 READBACK_INTERVAL=0
ng_rc && lines_is "$S/sleeps" 2 && grep -q '読めず' "$S/out"
check "大文字の 16 進は SHA と見なさない（読めなかった扱い）" $?

# --- 設定値（範囲外は付け替え前に exit 2。gh を一度も呼ばない）---
for bad in 0 08 -1 1x 007 101 1000 99999999999999999999 9223372036854775808; do
  new 200 "$TIP"
  expect
  run READBACK_MAX_READS="$bad"
  [ "$rc" -eq 2 ]
  check "READBACK_MAX_READS='$bad' -> 付け替え前に拒否" $?
done
for bad in 08 00 -1 1x 03 31 100 99999999999999999999 9223372036854775808; do
  new 200 "$TIP"
  expect
  run READBACK_INTERVAL="$bad"
  [ "$rc" -eq 2 ]
  check "READBACK_INTERVAL='$bad' -> 付け替え前に拒否" $?
done
for pair in "100 0" "1 30" "5 30" "13 10" "100 1"; do
  read -r p1 p2 <<< "$pair"
  new 200 "$TIP"
  expect head status patch get
  run READBACK_MAX_READS="$p1" READBACK_INTERVAL="$p2"
  ok_rc
  check "境界の内側 MAX=$p1 INTERVAL=$p2 は通る" $?
done
for pair in "101 0" "1 31" "6 30" "14 10" "100 30"; do
  read -r p1 p2 <<< "$pair"
  new 200 "$TIP"
  expect
  run READBACK_MAX_READS="$p1" READBACK_INTERVAL="$p2"
  [ "$rc" -eq 2 ]
  check "範囲外または待ちの合計が 120 秒超 MAX=$p1 INTERVAL=$p2 -> 拒否" $?
done
new 200 "$OLD" "$TIP"
expect head status patch get:2
run
ok_rc && first_line_is "$S/sleeps" 3
check "既定の間隔は 3 秒" $?

new 200 "$OLD"
expect head status patch get:20
run
ng_rc && lines_is "$S/sleeps" 19 && grep -q '20 回' "$S/out" && grep -q "期待値 $TIP" "$S/out" && grep -q "最後に読んだ値: ${OLD})" "$S/out"
check "既定の上限は 20 回（待ち 19 回 x 3 秒 = 57 秒）" $?

# --- expect の回数の上限は本体の READBACK_MAX_READS の上限（100）と同じ値（本体の 101 回の拒否は設定値のケース）---
new 200 "$OLD"
expect head status patch get:100
run READBACK_MAX_READS=100 READBACK_INTERVAL=0
ng_rc && lines_is "$S/sleeps" 99 && grep -q '100 回' "$S/out" && grep -q "期待値 $TIP" "$S/out" && grep -q "最後に読んだ値: ${OLD})" "$S/out"
check "100 回まで読み直せる（expect の get:100 が受理される）" $?

new 200 "$TIP"
expect head status patch get:101
# expect が不正な宣言を拒否したこと自体の確認（check は不正な宣言をケースの失敗にするので使わない）
if [ ! -f "$S/declared" ] && [ -f "$S/expect_error" ]; then pass=$((pass + 1)); echo "ok   expect は get:101 を不正として宣言させない（上限 100 と同じ）"
else fail=$((fail + 1)); echo "FAIL expect が get:101 を受理した"; fi

echo "pass=$pass fail=$fail"
[ "$fail" -eq 0 ]
