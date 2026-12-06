#!/usr/bin/env bash
# ci-complete.sh の回帰テスト。使い方: test.sh <bash> <ci-complete.sh>
set -uo pipefail
sut_bash="${1:?bash}"
script="${2:?script}"
fails=0

if [[ ! -f "$script" ]]; then
  echo "SUT が無い: $script"
  exit 2
fi

run() {
  local name="$1" want="$2" needs="$3" allow="${4-}" rc=0
  NEEDS_JSON="$needs" ALLOW_SKIPPED="$allow" "$sut_bash" "$script" >/dev/null 2>&1 || rc=$?
  if [[ "$rc" -ne "$want" ]]; then
    echo "FAIL: $name (rc=$rc want=$want)"
    fails=$((fails + 1))
  else
    echo "ok: $name"
  fi
}

run "success のみ" 0 '{"a":{"result":"success"}}'
run "許可した skipped" 0 '{"a":{"result":"success"},"b":{"result":"skipped"}}' 'b'
run "許可なし skipped" 1 '{"a":{"result":"skipped"}}'
run "failure" 1 '{"a":{"result":"failure"}}'
run "needs に無い allow" 1 '{"a":{"result":"success"}}' 'zzz'
run "result 欠落" 1 '{"a":{}}'
run "0 件" 1 '{}'
run "非 object" 1 '[]'
run "不正 JSON" 1 '{'
run "空" 1 ''
run "JSON 連結（失敗 → 合格）" 1 '{"a":{"result":"failure"}} {"b":{"result":"success"}}'
run "JSON 連結（合格 → 合格）" 1 '{"a":{"result":"success"}} {"b":{"result":"success"}}'
run "JSON 連結（合格 → 失敗）" 1 '{"a":{"result":"success"}} {"b":{"result":"failure"}}'
run "cancelled" 1 '{"a":{"result":"cancelled"}}'
run "cancelled は allow しても不合格" 1 '{"a":{"result":"cancelled"}}' 'a'
run "未知の値" 1 '{"a":{"result":"weird"}}'
run "未知の値は allow しても不合格" 1 '{"a":{"result":"weird"}}' 'a'
run "allow-skipped の CRLF" 0 '{"a":{"result":"success"},"b":{"result":"skipped"}}' $'b\r\n'
run "allow-skipped の前後空白と空行" 0 '{"a":{"result":"success"},"b":{"result":"skipped"}}' $'\n  b  \n\n'
run "複数 ID の許可" 0 '{"a":{"result":"skipped"},"b":{"result":"skipped"},"c":{"result":"success"}}' $'a\nb'
run "複数 ID の許可（一部だけ）" 1 '{"a":{"result":"skipped"},"b":{"result":"skipped"}}' 'a'
run "不正なジョブ ID のキー（改行入り）" 1 '{"a\nb":{"result":"success"}}'
run "不正なジョブ ID のキー（空白）" 1 '{"a b":{"result":"success"}}'
run "allow-skipped の不正な ID" 1 '{"a":{"result":"success"}}' 'a b'

run "複数ジョブの全 success" 0 '{"a":{"result":"success"},"b":{"result":"success"}}'
run "success と failure の混在" 1 '{"a":{"result":"success"},"b":{"result":"failure"}}'
run "許可 ID のジョブが success" 0 '{"a":{"result":"success"}}' 'a'
run "許可した skipped と needs に無い allow の混在" 1 '{"a":{"result":"success"},"b":{"result":"skipped"}}' $'b\nzzz'
run "0 件で allow 指定" 1 '{}' 'a'
run "result が null" 1 '{"a":{"result":null}}'
run "result が数値" 1 '{"a":{"result":1}}'
run "値が object でない" 1 '{"a":"success"}'
run "needs-json が空白だけ" 1 $'  \n '

# 出力を捕捉して、含むべき文字列と含んではならない文字列（入力値の漏れ）を検査する
run_out() {
  local name="$1" want="$2" needs="$3" allow="$4" must="$5" mustnot="$6" rc=0 out
  out=$(NEEDS_JSON="$needs" ALLOW_SKIPPED="$allow" "$sut_bash" "$script" 2>&1) || rc=$?
  if [[ "$rc" -ne "$want" ]]; then
    echo "FAIL: $name (rc=$rc want=$want)"
    fails=$((fails + 1))
  elif [[ -n "$must" && "$out" != *"$must"* ]]; then
    echo "FAIL: $name (出力に期待の文字列が無い)"
    fails=$((fails + 1))
  elif [[ -n "$mustnot" && "$out" == *"$mustnot"* ]]; then
    echo "FAIL: $name (出力に含んではならない文字列がある)"
    fails=$((fails + 1))
  else
    echo "ok: $name"
  fi
}

run_out "合格のログ" 0 '{"a":{"result":"success"}}' '' '集約判定: 合格' ''
run_out "未知の値は語彙に丸めて出す" 1 '{"a":{"result":"weird"}}' '' 'a=unknown NG' 'weird'
run_out "outputs の中身をログに出さない" 0 '{"a":{"result":"success","outputs":{"x":"::error::LEAK"}}}' '' '集約判定: 合格' 'LEAK'

# jq が無いときは fail-closed（PATH を空にして絶対パスの bash で起動する）
rc=0
PATH=/nonexistent NEEDS_JSON='{"a":{"result":"success"}}' ALLOW_SKIPPED='' "$sut_bash" "$script" >/dev/null 2>&1 || rc=$?
if [[ "$rc" -ne 1 ]]; then
  echo "FAIL: jq が無いとき不合格 (rc=$rc want=1)"
  fails=$((fails + 1))
else
  echo "ok: jq が無いとき不合格"
fi

exit $((fails > 0))
