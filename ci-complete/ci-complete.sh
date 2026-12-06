#!/usr/bin/env bash
# 集約ジョブの判定。入力は環境変数 NEEDS_JSON（toJSON(needs)）と ALLOW_SKIPPED（改行区切りのジョブ ID）。
# 合格は exit 0、不合格・入力不正・前提欠如は exit 1。ログにはジョブ ID と result の語彙だけを出す。
set -euo pipefail
export LC_ALL=C

fail() {
  echo "::error::集約判定が不合格（詳細は直前の行）"
  exit 1
}

if ! command -v jq >/dev/null 2>&1; then
  echo "jq が見つからない"
  fail
fi

needs_json="${NEEDS_JSON-}"
allow="${ALLOW_SKIPPED-}"
if [[ -z "${needs_json//[[:space:]]/}" ]]; then
  echo "needs-json が空"
  fail
fi

prog='
def idre: "^[A-Za-z_][A-Za-z0-9_-]*$";
def vocab: if . == "success" or . == "failure" or . == "cancelled" or . == "skipped" then . else "unknown" end;
def allowed: ($allow | split("\n") | map(gsub("^[[:space:]]+|[[:space:]]+$"; "")) | map(select(length > 0)) | unique);
def bad($m): ($m, "VERDICT:fail");
if (type != "object") then bad("needs が object でない")
elif (length == 0) then bad("needs が 0 件")
elif ([keys[] | select(test(idre) | not)] | length) > 0 then bad("不正なジョブ ID のキーがある")
elif ([allowed[] | select(test(idre) | not)] | length) > 0 then bad("allow-skipped に不正なジョブ ID がある")
else
  . as $n
  | allowed as $a
  | ([$a[] | select(. as $k | $n | has($k) | not)]) as $missing
  | ([$n | to_entries[]
      | (.value | if type == "object" and (.result | type) == "string" then .result else null end) as $r
      | {id: .key, r: ($r | vocab), ok: ($r == "success" or ($r == "skipped" and (.key as $k | $a | index($k) != null)))}]) as $rows
  | ($rows[] | "\(.id)=\(.r) \(if .ok then "OK" else "NG" end)"),
    ($missing[] | "allow-skipped に needs に無いジョブ ID: \(.)"),
    (if ($missing | length) == 0 and ($rows | all(.ok)) then "VERDICT:pass" else "VERDICT:fail" end)
end
'

rc=0
out=$(printf '%s' "$needs_json" | jq -r --arg allow "$allow" "$prog" 2>/dev/null) || rc=$?
if [[ "$rc" -ne 0 ]]; then
  echo "needs-json が不正（JSON として解釈できない）"
  fail
fi

# 判定トークンは出力全体で数える。VERDICT:fail が 1 件でもあれば不合格、
# VERDICT:pass がちょうど 1 件で fail が 0 件のときだけ合格（JSON が複数連結されても失敗を落とさない）
n_pass=0
n_fail=0
while IFS= read -r line; do
  case "$line" in
    "VERDICT:pass") n_pass=$((n_pass + 1)) ;;
    "VERDICT:fail") n_fail=$((n_fail + 1)) ;;
    *) printf '%s\n' "$line" ;;
  esac
done <<<"$out"
if [[ "$n_fail" -eq 0 && "$n_pass" -eq 1 ]]; then
  echo "集約判定: 合格"
  exit 0
fi
if [[ "$n_fail" -eq 0 ]]; then
  echo "判定トークンが 1 件でない"
fi
fail
