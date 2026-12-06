#!/usr/bin/env bash
# ci-complete.sh の回帰テスト。使い方: test.sh <bash> <ci-complete.sh>
set -uo pipefail
sut_bash="${1:?bash}"
script="${2:?script}"
fails=0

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

exit $((fails > 0))
