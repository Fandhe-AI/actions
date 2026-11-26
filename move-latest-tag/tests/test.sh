#!/usr/bin/env bash
# move-latest-tag.sh を、gh と sleep を差し替えて検査する。
# 使い方: test.sh <検査対象の bash> <move-latest-tag.sh>
# shellcheck disable=SC2016 # 展開させない差し替え用の script
set -uo pipefail
SUT_BASH=$1
SUT=$(cd "$(dirname -- "$2")" && pwd)/$(basename -- "$2")
ROOT=$(mktemp -d "${TMPDIR:-/tmp}/mlt-test.XXXXXX") || exit 2
trap 'rm -rf "$ROOT"' EXIT
n=0 pass=0 fail=0
TIP=$(printf 'a%.0s' $(seq 40)) OLD=$(printf 'b%.0s' $(seq 40)) OTHER=$(printf 'c%.0s' $(seq 40))

# new <存在判定の HTTP status> <タグの GET の応答を 1 行ずつ>
# GET の応答: 40 桁の値 / FAILTIP（失敗しつつ先端の SHA を stdout に出す）/ ERR（gh の失敗）/ EMPTY（成功だが空）/ HTML（16 進でない本文）。尽きたら最後の行を繰り返す。
# compare の応答は cmp <sha> <status> で決める（未設定の sha は gh の失敗）。
new() {
  n=$((n + 1))
  S=$ROOT/s$n
  mkdir -p "$S/bin" "$S/cmp"
  echo "$1" > "$S/code"
  shift
  printf '%s\n' "$@" > "$S/seq"
  : > "$S/ops"
  : > "$S/sleeps"
  : > "$S/gets"
  : > "$S/compares"
  cat > "$S/bin/gh" << 'GH'
#!/bin/bash
S=${STUB:?}
args=" $* "
case $args in
  *" --method "*) echo "$args" >> "$S/ops"; echo "$TIP" ;;
  *"git/ref/heads/"*) echo "$TIP"; [ ! -f "$S/headfail" ] || exit 1 ;;
  *" -i "*) echo "HTTP/2.0 $(cat "$S/code") x"; [ "$(cat "$S/code")" = 200 ] || exit 1 ;;
  *"/compare/"*)
    echo x >> "$S/compares"
    base=${args#*compare/}; base=${base%%...*}
    [ -f "$S/cmp/$base" ] || { echo '{"message":"Not Found"}'; exit 1; }
    case $(cat "$S/cmp/$base") in
      FAIL:*) cat "$S/cmp/$base" | sed 's/^FAIL://'; exit 1 ;; # 失敗しつつ stdout に値を出す
      *) cat "$S/cmp/$base" ;;
    esac ;;
  *"git/ref/tags/latest"*)
    echo x >> "$S/gets"
    k=$(wc -l < "$S/gets"); k=$((k))
    line=$(sed -n "${k}p" "$S/seq"); [ -n "$line" ] || line=$(tail -n 1 "$S/seq")
    case $line in
      FAILTIP) echo "$TIP"; exit 1 ;; # 失敗しつつ stdout に先端の SHA を出す
      ERR) echo '{"message":"Not Found","status":"404"}'; exit 1 ;;
      EMPTY) ;;
      HTML) echo '<html>502</html>' ;;
      *) echo "$line" ;;
    esac ;;
esac
GH
  printf '#!/bin/bash\necho "$1" >> "%s/sleeps"\n' "$S" > "$S/bin/sleep"
  chmod +x "$S/bin/gh" "$S/bin/sleep"
}
cmp_is() { echo "$2" > "$S/cmp/$1"; }
run() { # 環境変数を足して実行。出力は $S/out、終了コードは $rc
  env -i PATH="$S/bin:$PATH" HOME="$HOME" STUB="$S" TIP="$TIP" REPO=o/r BRANCH=main "$@" \
    "$SUT_BASH" "$SUT" > "$S/out" 2>&1
  rc=$?
}
check() { # 名前 条件の終了コード
  if [ "$2" -eq 0 ]; then pass=$((pass + 1)); echo "ok   $1"; else
    fail=$((fail + 1)); echo "FAIL $1"; sed 's/^/     | /' "$S/out"; echo "     rc=$rc sleeps=$(wc -l < "$S/sleeps") gets=$(wc -l < "$S/gets")"
  fi
}
lines() { wc -l < "$1" | tr -d ' '; }
ok_rc() { [ "$rc" -eq 0 ]; }
ng_rc() { [ "$rc" -eq 1 ]; }

# --- 受け入れ条件（200: 読み直しの値が先端の祖先か）---
new 200 "$OLD" "$TIP"
cmp_is "$OLD" ahead
run READBACK_INTERVAL=6
ok_rc && [ "$(lines "$S/sleeps")" = 1 ] && [ "$(head -n1 "$S/sleeps")" = 6 ] && grep -q "latest -> $TIP" "$S/out"
check "1 回目は古い祖先で 2 回目で一致 -> 成功（1 回待つ・間隔は 6 秒）" $?

new 200 "$OLD"
cmp_is "$OLD" ahead
run READBACK_MAX_READS=4 READBACK_INTERVAL=0
ng_rc && [ "$(lines "$S/gets")" = 4 ] && [ "$(lines "$S/sleeps")" = 3 ] && grep -q '4 回' "$S/out"
check "上限まで祖先 -> 上限（4 回）で失敗・待ちは 3 回" $?

for st in behind diverged; do
  new 200 "$OTHER"
  cmp_is "$OTHER" $st
  run READBACK_INTERVAL=0
  ng_rc && [ "$(lines "$S/gets")" = 3 ] && [ "$(lines "$S/sleeps")" = 2 ] && grep -q "$st" "$S/out"
  check "祖先でない値 ($st) が 3 回続く -> 3 回目で失敗（待ち 2 回 = 数秒）" $?
done

new 200 "$OTHER" "$OTHER" "$TIP"
cmp_is "$OTHER" diverged
run READBACK_INTERVAL=0
ok_rc && [ "$(lines "$S/gets")" = 3 ]
check "祖先でない値が 2 回 -> 3 回目で先端に一致 -> 成功（履歴書き換え後の旧 SHA）" $?

new 200 "$OTHER" "$OLD" "$OTHER" "$OLD" "$OTHER" "$OLD" "$TIP"
cmp_is "$OTHER" behind
cmp_is "$OLD" ahead
run READBACK_INTERVAL=0
ok_rc && [ "$(lines "$S/gets")" = 7 ]
check "祖先でない値と祖先の値が交互 -> 祖先で数え直すので失敗せず、一致で成功" $?

new 200 "$OTHER" "$OLD"
cmp_is "$OTHER" diverged
cmp_is "$OLD" ahead
run READBACK_MAX_READS=6 READBACK_INTERVAL=0
ng_rc && [ "$(lines "$S/gets")" = 6 ] && grep -q '6 回' "$S/out"
check "交互のまま上限 -> 上限で失敗" $?

new 200 "$OTHER" ERR "$OTHER" ERR "$OTHER"
cmp_is "$OTHER" diverged
run READBACK_INTERVAL=0
ng_rc && [ "$(lines "$S/gets")" = 5 ]
check "読めなかった回は祖先でない値の数を数え直さない -> 3 回目の祖先でない値で失敗" $?

new 200 "$OTHER" "$OLD" "$OTHER" "$OLD" "$OTHER"
cmp_is "$OTHER" diverged
run READBACK_INTERVAL=0
ng_rc && [ "$(lines "$S/gets")" = 5 ]
check "compare の失敗（読めなかった回）は祖先でない値の数を数え直さない" $?

# --- 失敗した呼び出しの stdout は値として拾わない ---
new 200 FAILTIP "$TIP"
run READBACK_INTERVAL=0
ok_rc && [ "$(lines "$S/gets")" = 2 ] && [ "$(lines "$S/sleeps")" = 1 ]
check "タグの GET が失敗しつつ先端の SHA を出す -> 成功にせず再読み" $?

new 200 FAILTIP
run READBACK_MAX_READS=3 READBACK_INTERVAL=0
ng_rc && [ "$(lines "$S/gets")" = 3 ] && grep -q '読めず' "$S/out"
check "タグの GET が失敗し続ける（先端の SHA を出す）-> 上限で失敗" $?

for st in behind diverged; do
  new 200 "$OLD" "$TIP"
  echo "FAIL:$st" > "$S/cmp/$OLD"
  run READBACK_INTERVAL=0
  ok_rc && [ "$(lines "$S/gets")" = 2 ] && [ "$(lines "$S/sleeps")" = 1 ]
  check "compare が失敗しつつ $st を出す -> 祖先でない値と取り違えず再読み" $?
done

new 200 "$TIP"
: > "$S/headfail"
run
ng_rc && [ "$(lines "$S/ops")" = 0 ] && grep -q '解決できない' "$S/out"
check "ブランチ先端の解決が失敗しつつ SHA を出す -> 付け替えずに失敗" $?

new 200 "$OLD" "$TIP"
cmp_is "$OLD" identical
run READBACK_INTERVAL=0
ok_rc && [ "$(lines "$S/sleeps")" = 1 ] && [ "$(lines "$S/gets")" = 2 ]
check "SHA と違うのに compare が identical -> 矛盾した応答として読めなかった扱い（成功にしない）" $?

new 200 "$OLD"
cmp_is "$OLD" identical
run READBACK_MAX_READS=3 READBACK_INTERVAL=0
ng_rc && [ "$(lines "$S/gets")" = 3 ] && grep -q '読めず' "$S/out"
check "identical の矛盾が続く -> 成功にならず上限で失敗" $?

new 200 "$OLD" "$OLD" "$TIP"
run READBACK_INTERVAL=0
ok_rc && [ "$(lines "$S/sleeps")" = 2 ]
check "compare が失敗 -> 読めなかった回として再読み（別の値で即失敗にしない）" $?

new 200 "$OLD"
cmp_is "$OLD" strange
run READBACK_MAX_READS=3 READBACK_INTERVAL=0
ng_rc && [ "$(lines "$S/gets")" = 3 ] && [ "$(lines "$S/sleeps")" = 2 ] && grep -q '読めず' "$S/out"
check "compare が想定外の値 -> 読めなかった回として上限で失敗" $?

# --- 既存の挙動 ---
new 200 "$TIP"
run READBACK_INTERVAL=0
ok_rc && [ "$(lines "$S/sleeps")" = 0 ] && [ "$(lines "$S/compares")" = 0 ] && grep -q 'method PATCH' "$S/ops"
check "1 回目で一致 -> 待たずに成功（PATCH・compare しない）" $?

new 404 "$TIP"
run READBACK_INTERVAL=0
ok_rc && grep -q 'method POST' "$S/ops" && ! grep -q PATCH "$S/ops"
check "タグ無し -> POST で作成して成功" $?

new 404 ERR "$TIP"
run READBACK_INTERVAL=0
ok_rc && [ "$(lines "$S/sleeps")" = 1 ]
check "作成直後の GET が 404 -> 読めなかった回として再読みして成功" $?

new 404 "$OTHER"
cmp_is "$OTHER" diverged
run READBACK_INTERVAL=0
ng_rc && [ "$(lines "$S/gets")" = 3 ]
check "作成直後に祖先でない値が 3 回続く -> 失敗" $?

new 403 "$TIP"
run
ng_rc && [ "$(lines "$S/ops")" = 0 ] && grep -q 'HTTP 403' "$S/out"
check "存在判定が 403 -> 付け替えずに失敗" $?

new '<b>x' "$TIP"
run
ng_rc && [ "$(lines "$S/ops")" = 0 ] && grep -q 'HTTP ?' "$S/out" && ! grep -q '<b>' "$S/out"
check "存在判定の status が数字でない -> 値を出さずに失敗" $?

# --- 値の検証 ---
for bad in ERR EMPTY HTML; do
  new 200 "$bad" "$TIP"
  run READBACK_INTERVAL=0
  ok_rc && [ "$(lines "$S/sleeps")" = 1 ] && [ "$(lines "$S/compares")" = 0 ]
  check "読み直しが $bad -> 別の値と取り違えず（compare せず）再読みして成功" $?

  new 200 "$bad"
  run READBACK_MAX_READS=3 READBACK_INTERVAL=0
  ng_rc && [ "$(lines "$S/gets")" = 3 ] && grep -q '読めず' "$S/out" && ! grep -q 'html\|Not Found' "$S/out"
  check "読み直しがずっと $bad -> 上限で失敗（応答本文を ::error:: に出さない）" $?
done

new 200 "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
run READBACK_MAX_READS=3 READBACK_INTERVAL=0
ng_rc && [ "$(lines "$S/sleeps")" = 2 ] && [ "$(lines "$S/compares")" = 0 ] && grep -q '読めず' "$S/out"
check "大文字の 16 進は SHA と見なさない（compare せず読めなかった扱い）" $?

# --- 設定値（範囲外は付け替え前に exit 2）---
for bad in 0 08 -1 1x 007 101 1000 99999999999999999999 9223372036854775808; do
  new 200 "$TIP"
  run READBACK_MAX_READS="$bad"
  [ "$rc" -eq 2 ] && [ "$(lines "$S/ops")" = 0 ]
  check "READBACK_MAX_READS='$bad' -> 付け替え前に拒否" $?
done
for bad in 08 00 -1 1x 03 31 100 99999999999999999999 9223372036854775808; do
  new 200 "$TIP"
  run READBACK_INTERVAL="$bad"
  [ "$rc" -eq 2 ] && [ "$(lines "$S/ops")" = 0 ]
  check "READBACK_INTERVAL='$bad' -> 付け替え前に拒否" $?
done
for pair in "100 0" "1 30" "5 30" "13 10" "100 1"; do
  read -r p1 p2 <<< "$pair"
  new 200 "$TIP"
  run READBACK_MAX_READS="$p1" READBACK_INTERVAL="$p2"
  ok_rc
  check "境界の内側 MAX=$p1 INTERVAL=$p2 は通る" $?
done
for pair in "101 0" "1 31" "6 30" "14 10" "100 30"; do
  read -r p1 p2 <<< "$pair"
  new 200 "$TIP"
  run READBACK_MAX_READS="$p1" READBACK_INTERVAL="$p2"
  [ "$rc" -eq 2 ] && [ "$(lines "$S/ops")" = 0 ]
  check "範囲外または待ちの合計が 120 秒超 MAX=$p1 INTERVAL=$p2 -> 拒否" $?
done
new 200 "$OLD" "$TIP"
cmp_is "$OLD" ahead
run
ok_rc && [ "$(head -n1 "$S/sleeps")" = 3 ]
check "既定の間隔は 3 秒" $?

new 200 "$OLD"
cmp_is "$OLD" ahead
run
ng_rc && [ "$(lines "$S/gets")" = 20 ] && [ "$(lines "$S/sleeps")" = 19 ]
check "既定の上限は 20 回（待ち 19 回 x 3 秒 = 57 秒）" $?

echo "pass=$pass fail=$fail"
[ "$fail" -eq 0 ]
