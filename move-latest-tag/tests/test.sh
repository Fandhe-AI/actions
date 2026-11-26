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

# new <存在判定の HTTP status> <GET の応答を 1 行ずつ>
# GET の応答: 40 桁の値 / ERR（gh の失敗）/ EMPTY（成功だが空）/ HTML（16 進でない本文）。
# 200 のときの先頭行は付け替え前の値の読み取り、以降が読み直し。尽きたら最後の行を繰り返す。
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
  cat > "$S/bin/gh" << 'GH'
#!/bin/bash
S=${STUB:?}
args=" $* "
case $args in
  *" --method "*) echo "$args" >> "$S/ops"; echo "$TIP" ;;
  *"git/ref/heads/"*) echo "$TIP" ;;
  *" -i "*) echo "HTTP/2.0 $(cat "$S/code") x"; [ "$(cat "$S/code")" = 200 ] || exit 1 ;;
  *"git/ref/tags/latest"*)
    echo x >> "$S/gets"
    k=$(wc -l < "$S/gets"); k=$((k))
    line=$(sed -n "${k}p" "$S/seq"); [ -n "$line" ] || line=$(tail -n 1 "$S/seq")
    case $line in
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

# --- 受け入れ条件の 3 通り（200: 付け替え前の値 -> 読み直し）---
new 200 "$OLD" "$OLD" "$TIP"
run READBACK_INTERVAL=7
ok_rc && [ "$(lines "$S/sleeps")" = 1 ] && [ "$(head -n1 "$S/sleeps")" = 7 ] && grep -q "latest -> $TIP" "$S/out"
check "1 回目は古く 2 回目で一致 -> 成功（1 回待つ・間隔は 7 秒）" $?

new 200 "$OLD" "$OLD"
run READBACK_MAX_READS=4 READBACK_INTERVAL=0
ng_rc && [ "$(lines "$S/gets")" = 5 ] && [ "$(lines "$S/sleeps")" = 3 ] && grep -q '4 回' "$S/out"
check "上限まで古い -> 上限（4 回）で失敗・待ちは 3 回" $?

new 200 "$OLD" "$OTHER"
run READBACK_INTERVAL=0
ng_rc && [ "$(lines "$S/gets")" = 2 ] && [ "$(lines "$S/sleeps")" = 0 ] && grep -q '別の何か' "$S/out"
check "付け替え前でも先端でもない値 -> 待たずに失敗" $?

# --- 既存の挙動 ---
new 200 "$OLD" "$TIP"
run READBACK_INTERVAL=0
ok_rc && [ "$(lines "$S/sleeps")" = 0 ] && grep -q 'method PATCH' "$S/ops"
check "1 回目で一致 -> 待たずに成功（PATCH）" $?

new 200 "$TIP" "$TIP"
run READBACK_INTERVAL=0
ok_rc && [ "$(lines "$S/sleeps")" = 0 ] && grep -q 'method PATCH' "$S/ops"
check "既に先端と一致 -> PATCH して成功" $?

new 404 "$TIP"
run READBACK_INTERVAL=0
ok_rc && grep -q 'method POST' "$S/ops" && ! grep -q PATCH "$S/ops"
check "タグ無し -> POST で作成して成功" $?

new 404 ERR "$TIP"
run READBACK_INTERVAL=0
ok_rc && [ "$(lines "$S/sleeps")" = 1 ]
check "作成直後の GET が 404 -> 読めなかった回として再読みして成功" $?

new 404 "$OTHER"
run READBACK_INTERVAL=0
ng_rc && [ "$(lines "$S/gets")" = 1 ]
check "作成直後に別の値 -> 待たずに失敗" $?

new 403 "$TIP"
run
ng_rc && [ "$(lines "$S/ops")" = 0 ] && grep -q 'HTTP 403' "$S/out"
check "存在判定が 403 -> 付け替えずに失敗" $?

# --- 値の検証 ---
for bad in ERR EMPTY HTML; do
  new 200 "$bad" "$TIP"
  run READBACK_INTERVAL=0
  ng_rc && [ "$(lines "$S/ops")" = 0 ] && grep -q '読めない' "$S/out"
  check "付け替え前の値が $bad -> PATCH 前に失敗" $?

  new 200 "$OLD" "$bad" "$TIP"
  run READBACK_INTERVAL=0
  ok_rc && [ "$(lines "$S/sleeps")" = 1 ]
  check "読み直しが $bad -> 別の値と取り違えず再読みして成功" $?

  new 200 "$OLD" "$bad"
  run READBACK_MAX_READS=3 READBACK_INTERVAL=0
  ng_rc && [ "$(lines "$S/gets")" = 4 ] && grep -q '読めず' "$S/out"
  check "読み直しがずっと $bad -> 上限で失敗" $?
done

new 200 "${TIP}0" "$TIP"
run READBACK_INTERVAL=0
ng_rc && [ "$(lines "$S/ops")" = 0 ]
check "付け替え前が 41 桁 -> PATCH 前に失敗" $?

new 200 "$OLD" "$OLD" "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
run READBACK_MAX_READS=3 READBACK_INTERVAL=0
ng_rc && [ "$(lines "$S/sleeps")" = 2 ] && grep -q '読めず' "$S/out"
check "大文字の 16 進は SHA と見なさない（読めなかった扱い。上限まで再読み）" $?

# --- 設定値 ---
new 200 "$OLD" "$TIP"
run READBACK_MAX_READS=0
[ "$rc" -eq 2 ] && [ "$(lines "$S/ops")" = 0 ]
check "READBACK_MAX_READS=0 -> 付け替え前に拒否" $?

new 200 "$OLD" "$TIP"
run READBACK_INTERVAL=-1
[ "$rc" -eq 2 ] && [ "$(lines "$S/ops")" = 0 ]
check "READBACK_INTERVAL が不正 -> 付け替え前に拒否" $?

new 200 "$OLD" "$OLD" "$TIP"
run
ok_rc && [ "$(head -n1 "$S/sleeps")" = 3 ]
check "既定の間隔は 3 秒" $?

new 200 "$OLD" "$OLD"
run
ng_rc && [ "$(lines "$S/gets")" = 21 ] && [ "$(lines "$S/sleeps")" = 19 ]
check "既定の上限は 20 回（待ち 19 回 x 3 秒 = 57 秒）" $?

echo "pass=$pass fail=$fail"
[ "$fail" -eq 0 ]
