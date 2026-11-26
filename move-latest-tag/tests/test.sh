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
# compare は成否にも失敗の診断にも使わない。メソッドによらず記録し、想定外の呼び出し（未知の宛先・メソッド）も
# unexpected へ記録して失敗させる。check が全ケースで compares と unexpected が 0 件であることを確かめる。
new() {
  n=$((n + 1))
  S=$ROOT/s$n
  mkdir -p "$S/bin"
  echo "$1" > "$S/code"
  shift
  printf '%s\n' "$@" > "$S/seq"
  : > "$S/ops"
  : > "$S/sleeps"
  : > "$S/gets"
  : > "$S/compares"
  : > "$S/unexpected"
  cat > "$S/bin/gh" << 'GH'
#!/bin/bash
# 引数を先に解釈してから、メソッド・宛先の組で振り分ける（--method の有無で分岐を取り違えない）。
# 想定した呼び出し以外（未知の宛先・メソッド）は unexpected へ記録して失敗する。
S=${STUB:?}
method= path= rec= include= bad=
setm() { [ -z "$method" ] || bad="$bad メソッドの重複指定"; method=$1; }
# 値付きオプションは、値を読む前に値の有無を確かめる（無い・別のオプションが続くなら想定外）
hasval() { [ "$1" -ge 2 ] && case $3 in -* | '') return 1 ;; *) return 0 ;; esac; }
[ "${1:-}" = api ] || bad="$bad 先頭が api でない"
[ $# -eq 0 ] || shift
while [ $# -gt 0 ]; do
  case $1 in
    --method | -X)
      hasval $# "$1" "${2:-}" || { bad="$bad ${1}の値なし"; break; }
      setm "$2"; shift ;;
    --method=*) setm "${1#--method=}" ;;
    -f | -F)
      hasval $# "$1" "${2:-}" || { bad="$bad ${1}の値なし"; break; }
      rec="$rec $1:$2"; shift ;; # フラグも記録する（-F は型付き、-f は文字列）
    -i) include=1 ;;
    --jq)
      hasval $# "$1" "${2:-}" || { bad="$bad --jqの値なし"; break; }
      shift ;; # script が使う。値は読み飛ばす
    -*) bad="$bad 未知のオプション$1" ;; # 許可した一覧にない `-` で始まる引数は想定外
    repos/*) [ -z "$path" ] || bad="$bad 宛先が複数"; path=$1 ;;
    *) bad="$bad 未知の位置引数$1" ;;
  esac
  shift
done
[ -n "$path" ] || bad="$bad 宛先なし"
if [ -n "$bad" ]; then echo "${method:-?} ${path:-?}$bad" >> "$S/unexpected"; echo '{"message":"unexpected call"}'; exit 1; fi
[ -n "$method" ] || { [ -n "$rec" ] && method=POST || method=GET; } # gh は -f/-F があると POST
case "$method $path" in
  "GET repos/o/r/compare/"* | "POST repos/o/r/compare/"* | "PATCH repos/o/r/compare/"*)
    echo x >> "$S/compares" # compare は成否にも診断にも使わない。メソッドによらず記録する
    echo "$method $path" >> "$S/unexpected"; exit 1 ;;
  "GET repos/o/r/git/ref/heads/main") echo "$TIP"; [ ! -f "$S/headfail" ] || exit 1 ;;
  "GET repos/o/r/git/ref/tags/latest")
    if [ -n "$include" ]; then
      echo "HTTP/2.0 $(cat "$S/code") x"; [ "$(cat "$S/code")" = 200 ] || exit 1
    else
      echo x >> "$S/gets"
      k=$(wc -l < "$S/gets"); k=$((k))
      line=$(sed -n "${k}p" "$S/seq"); [ -n "$line" ] || line=$(tail -n 1 "$S/seq")
      case $line in
        FAILTIP) echo "$TIP"; exit 1 ;; # 失敗しつつ stdout に先端の SHA を出す
        ERR) echo '{"message":"Not Found","status":"404"}'; exit 1 ;;
        EMPTY) ;;
        HTML) echo '<html>502</html>' ;;
        *) echo "$line" ;;
      esac
    fi ;;
  "PATCH repos/o/r/git/refs/tags/latest" | "POST repos/o/r/git/refs")
    # 書き込みの宛先と内容を「METHOD 宛先 -f:key=value -F:key=value ...」の 1 行で記録する
    echo "$method $path$rec" >> "$S/ops"; echo "$TIP" ;;
  *) echo "$method $path" >> "$S/unexpected"; echo '{"message":"unexpected call"}'; exit 1 ;;
esac
GH
  printf '#!/bin/bash\necho "$1" >> "%s/sleeps"\n' "$S" > "$S/bin/sleep"
  chmod +x "$S/bin/gh" "$S/bin/sleep"
}
run() { # 環境変数を足して実行。出力は $S/out、終了コードは $rc
  env -i PATH="$S/bin:$PATH" HOME="$HOME" STUB="$S" TIP="$TIP" REPO=o/r BRANCH=main "$@" \
    "$SUT_BASH" "$SUT" > "$S/out" 2>&1
  rc=$?
}
check() { # 名前 条件の終了コード。どのケースでも compare・想定外の呼び出しが 0 件であることも確かめる
  local rcmp=0
  [ "$(wc -l < "$S/compares" | tr -d ' ')" = 0 ] || rcmp=1
  [ "$(wc -l < "$S/unexpected" | tr -d ' ')" = 0 ] || rcmp=1
  if [ "$2" -eq 0 ] && [ "$rcmp" -eq 0 ]; then pass=$((pass + 1)); echo "ok   $1"; else
    fail=$((fail + 1)); echo "FAIL $1"; sed 's/^/     | /' "$S/out"; echo "     rc=$rc sleeps=$(wc -l < "$S/sleeps") gets=$(wc -l < "$S/gets")"
  fi
}
lines() { wc -l < "$1" | tr -d ' '; }
ok_rc() { [ "$rc" -eq 0 ]; }
ng_rc() { [ "$rc" -eq 1 ]; }

# --- 受け入れ条件（古い値・別の値は区別せず、上限まで読み直す）---
new 200 "$OLD" "$TIP"
run READBACK_INTERVAL=6
ok_rc && [ "$(lines "$S/sleeps")" = 1 ] && [ "$(head -n1 "$S/sleeps")" = 6 ] && grep -q "latest -> $TIP" "$S/out" && [ "$(lines "$S/compares")" = 0 ]
check "1 回目は古く 2 回目で一致 -> 成功（1 回待つ・間隔は 6 秒・compare は使わない）" $?

new 200 "$OLD"
run READBACK_MAX_READS=4 READBACK_INTERVAL=0
ng_rc && [ "$(lines "$S/gets")" = 4 ] && [ "$(lines "$S/sleeps")" = 3 ] && grep -q '4 回' "$S/out" && grep -q "最後に読んだ値: ${OLD})" "$S/out" && grep -q "期待値 $TIP" "$S/out"
check "上限まで古い -> 上限（4 回）で失敗・待ちは 3 回・期待値と最後の値を出す" $?

new 200 "$OTHER" "$OTHER" "$TIP"
run READBACK_MAX_READS=4 READBACK_INTERVAL=0
ok_rc && [ "$(lines "$S/gets")" = 3 ] && [ "$(lines "$S/sleeps")" = 2 ]
check "先端と違う SHA が続いた後、上限より前に一致 -> 成功（履歴書き換え後の旧 SHA など。即失敗しない）" $?

# 上限の直後（5 回目）に先端 SHA を置く。上限で止まり、そこへ到達しないことを GET の回数で見る
new 200 "$OTHER" "$OTHER" "$OTHER" "$OTHER" "$TIP"
run READBACK_MAX_READS=4 READBACK_INTERVAL=0
ng_rc && [ "$(lines "$S/gets")" = 4 ] && [ "$(lines "$S/sleeps")" = 3 ] && ! grep -q "latest -> " "$S/out"
check "先端と違う SHA が上限まで続く -> 上限（4 回）で止まり失敗（5 回目の先端 SHA に到達しない）" $?

new 200 "$OTHER" "$OLD" "$OTHER" "$OLD" "$TIP"
run READBACK_MAX_READS=4 READBACK_INTERVAL=0
ng_rc && [ "$(lines "$S/gets")" = 4 ] && [ "$(lines "$S/sleeps")" = 3 ]
check "先端と違う 2 種類の SHA が交互 -> 上限で止まり失敗（5 回目の先端 SHA に到達しない）" $?

new 200 "$OTHER" "$OLD" "$OTHER" "$TIP"
run READBACK_MAX_READS=4 READBACK_INTERVAL=0
ok_rc && [ "$(lines "$S/gets")" = 4 ]
check "先端と違う 2 種類の SHA が交互の後、上限の回で一致 -> 成功" $?

# --- 失敗のメッセージは期待値と最後に読んだ値だけ（関係は出さない・compare は呼ばない）---
new 200 ERR
run READBACK_MAX_READS=3 READBACK_INTERVAL=0
ng_rc && grep -q "期待値 $TIP" "$S/out" && grep -q '最後に読んだ値: 読めず)' "$S/out" && ! grep -q '関係' "$S/out"
check "最後が読めなかった -> 期待値と「読めず」だけを出して失敗" $?

new 200 "$OLD" "$OTHER"
run READBACK_MAX_READS=3 READBACK_INTERVAL=0
ng_rc && grep -q "期待値 $TIP" "$S/out" && grep -q "最後に読んだ値: ${OTHER})" "$S/out" && ! grep -q '関係' "$S/out" && ! grep -q "latest -> " "$S/out"
check "最後に読んだ別の値を出して失敗（成功にならない）" $?

# --- 失敗した呼び出しの stdout は値として拾わない ---
new 200 FAILTIP "$TIP"
run READBACK_INTERVAL=0
ok_rc && [ "$(lines "$S/gets")" = 2 ] && [ "$(lines "$S/sleeps")" = 1 ]
check "タグの GET が失敗しつつ先端の SHA を出す -> 成功にせず再読み" $?

new 200 FAILTIP
run READBACK_MAX_READS=3 READBACK_INTERVAL=0
ng_rc && [ "$(lines "$S/gets")" = 3 ] && grep -q '読めず' "$S/out" && ! grep -q "latest -> " "$S/out"
check "タグの GET が失敗し続ける（先端の SHA を出す）-> 上限で失敗" $?

new 200 "$TIP"
: > "$S/headfail"
run
ng_rc && [ "$(lines "$S/ops")" = 0 ] && grep -q '解決できない' "$S/out"
check "ブランチ先端の解決が失敗しつつ SHA を出す -> 付け替えずに失敗" $?

# --- 既存の挙動 ---
new 200 "$TIP"
run READBACK_INTERVAL=0
ok_rc && [ "$(lines "$S/sleeps")" = 0 ] && [ "$(lines "$S/compares")" = 0 ] && [ "$(cat "$S/ops")" = "PATCH repos/o/r/git/refs/tags/latest -f:sha=$TIP -F:force=true" ]
check "1 回目で一致 -> 待たずに成功（PATCH の宛先・sha・force を固定。compare しない）" $?

new 404 "$TIP"
run READBACK_INTERVAL=0
ok_rc && [ "$(cat "$S/ops")" = "POST repos/o/r/git/refs -f:ref=refs/tags/latest -f:sha=$TIP" ]
check "タグ無し -> POST で作成して成功（POST の宛先・ref・sha を固定）" $?

new 404 ERR "$TIP"
run READBACK_INTERVAL=0
ok_rc && [ "$(lines "$S/sleeps")" = 1 ]
check "作成直後の GET が 404 -> 読めなかった回として再読みして成功" $?

new 404 "$OTHER" "$TIP"
run READBACK_INTERVAL=0
ok_rc && [ "$(lines "$S/gets")" = 2 ]
check "作成直後に別の値 -> 即失敗せず再読みして一致で成功" $?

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
run
ok_rc && [ "$(head -n1 "$S/sleeps")" = 3 ]
check "既定の間隔は 3 秒" $?

new 200 "$OLD"
run
ng_rc && [ "$(lines "$S/gets")" = 20 ] && [ "$(lines "$S/sleeps")" = 19 ]
check "既定の上限は 20 回（待ち 19 回 x 3 秒 = 57 秒）" $?

echo "pass=$pass fail=$fail"
[ "$fail" -eq 0 ]
