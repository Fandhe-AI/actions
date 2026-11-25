#!/usr/bin/env bash
# main-red-issue.sh を、gh を差し替えて検査する。使い方: test.sh <検査対象の bash> <main-red-issue.sh>
# jq が要る（gh の --jq に渡す式を実物の jq で評価する）。
# shellcheck disable=SC2016 # 展開させない文字列（jq の式・Markdown・差し替え用の script）が多い
set -uo pipefail
SUT_BASH=$1
SUT=$(cd "$(dirname -- "$2")" && pwd)/$(basename -- "$2")
HERE=$(cd "$(dirname -- "$0")" && pwd)
command -v jq > /dev/null || { echo "jq が要る" >&2; exit 2; }
ROOT=$(mktemp -d "${TMPDIR:-/tmp}/mri-test.XXXXXX") || exit 2
trap 'rm -rf "$ROOT"' EXIT
ROOT=$(cd "$ROOT" && pwd -P) || exit 2
n=0 pass=0 fail=0 EXTRA=()
# 実行環境の gh・シェルの設定が検査に効かないようにする
for name in $(compgen -e); do
  case "$name" in PATH | HOME | TMPDIR) ;; *) unset "$name" 2> /dev/null ;; esac
done
export LC_ALL=C
BASH_BIN=$(command -v bash) || exit 2
BOT='"user":{"login":"github-actions[bot]","type":"Bot"}'

run_json() { # id number attempt status conclusion [追加の jq]
  local conclusion=null
  [ -z "$5" ] || conclusion="\"$5\""
  jq -n "{id: $1, run_number: $2, run_attempt: $3, status: \"$4\", conclusion: $conclusion, event: \"push\", head_branch: \"main\",
    workflow_id: 123, name: \"run-name の値\", display_title: \"secret commit message\",
    head_commit: {message: \"secret commit message\"}, repository: {id: 7}, head_repository: {id: 7}} ${6:-}" \
    > "$STUB/run-$1.json" || exit 2
}
list_run() { # id [workflowName の JSON]
  jq -n "[{databaseId: $1, workflowName: ${2:-\"CI\"}}]" > "$STUB/runs.json" || exit 2
}
new() { # status conclusion。最新の run は 1001（5 回目の run・試行 1）、起動元も同じ
  n=$((n + 1))
  STUB=$ROOT/s$n
  mkdir -p "$STUB/fail" "$STUB/hook" "$STUB/tmp" "$STUB/bin" || exit 2
  # 検査対象は環境変数を絞るので、包みの script で STUB を渡す
  printf '#!/bin/sh\nSTUB="%s" exec "%s" "%s" "$@"\n' "$STUB" "$BASH_BIN" "$HERE/gh-stub" > "$STUB/bin/gh" || exit 2
  printf '#!/bin/sh\necho "$1" >> "%s/sleeps"\n' "$STUB" > "$STUB/bin/sleep" || exit 2
  chmod +x "$STUB/bin/gh" "$STUB/bin/sleep" || exit 2
  echo '[]' > "$STUB/issues.json"
  : > "$STUB/labels"
  : > "$STUB/ops"
  : > "$STUB/calls"
  list_run 1001
  run_json 1001 5 1 "$1" "$2"
  WID=123 WNAME=CI T_WID=123 T_ID=1001 T_NUM=5 T_ATT=1 T_EVENT=push T_BRANCH=main T_REPO=7 REPO=o/r RID=7 BR=main SERVER=https://github.com E_NAME=workflow_run E_ACTION=completed TOKEN=dummy
  EXTRA=()
  SUT_PATH=$STUB/bin:$PATH
}
K_F='<!-- main-red-kind:failure -->' K_U='<!-- main-red-kind:unverified -->'
issue() { # 番号 [上書きする jq]。既定はこの action が「失敗」として作った open な Issue
  jq "def base: {number: $1, state: \"open\", title: \"t\", body: \"<!-- main-red-issue:123 -->\\n$K_F\\nx\", $BOT,
    labels: [{name: \"main-red:123\"}]}; . + [base ${2:-}]" "$STUB/issues.json" > "$STUB/i.tmp" || exit 2
  cat "$STUB/i.tmp" > "$STUB/issues.json"
}
run_sut() {
  : > "$STUB/ops"
  : > "$STUB/out"
  LOG=$(env PATH="$SUT_PATH" GITHUB_OUTPUT="${OUTFILE:-$STUB/out}" RUNNER_TEMP="$STUB/tmp" SERVER_URL="$SERVER" GH_REPO="$REPO" \
    REPOSITORY_ID="$RID" GH_TOKEN="$TOKEN" EVENT_NAME="$E_NAME" EVENT_ACTION="$E_ACTION" https_proxy=http://proxy.invalid \
    WORKFLOW_ID="$WID" WORKFLOW_NAME="$WNAME" BRANCH="$BR" TRIGGER_WORKFLOW_ID="$T_WID" TRIGGER_RUN_ID="$T_ID" TRIGGER_RUN_NUMBER="$T_NUM" \
    TRIGGER_RUN_ATTEMPT="$T_ATT" TRIGGER_EVENT="$T_EVENT" TRIGGER_HEAD_BRANCH="$T_BRANCH" TRIGGER_HEAD_REPO_ID="$T_REPO" \
    ${EXTRA[@]+"${EXTRA[@]}"} "$SUT_BASH" "$SUT" 2>&1)
  RC=$?
}
ng() {
  fail=$((fail + 1))
  printf 'FAIL [%s] %s\n  rc=%s out=%s\n%s\n' "$CASE" "$1" "$RC" "$(tr '\n' ' ' < "$STUB/out")" "$LOG"
}
ok() { pass=$((pass + 1)); }
eq() { if [ "$2" = "$3" ]; then ok; else ng "$1: got=[$2] want=[$3]"; fi; }
check() { # 名前 終了コード result（空なら出力なし）
  CASE=$1
  run_sut
  eq "終了コード" "$RC" "$2"
  eq "result" "$(cat "$STUB/out")" "${3:+result=$3}"
  eq "想定外の呼び出し" "$(cat "$STUB/unexpected" 2> /dev/null)" ""
  eq "一時ファイルの残り" "$(ls "$STUB/tmp")" ""
  # 書き込みの直前は必ず run の取得（一覧 → 単体）。例外はラベルの付かなかった起票の後始末だけ
  if [ ! -e "$STUB/drop-label" ]; then
    eq "書き込みの直前に run を確かめる" "$(awk '/^(issue-create|issue-close|issue-update|label-create)$/ && !(p == "run-get" && pp == "run-list") { print pp, p, $0 } { pp = p; p = $0 }' "$STUB/ops")" ""
  fi
  # ログの workflow command は固定の文だけ（1 行 1 件）で、外部由来の値を含まない
  eq "workflow command" "$(printf '%s\n' "$LOG" | grep -E '::|##\[' | grep -vE '^::(error|warning)::main-red-issue: [^:]*$')" ""
}
count() { jq "[.[] | select($1)] | length" "$STUB/issues.json"; }
open_numbers() { jq -r '[.[] | select(.state == "open") | .number] | join(" ")' "$STUB/issues.json"; }
op_count() { grep -cxF "$1" "$STUB/ops"; }
no_write() { eq "書き込みなし" "$(grep -cE '^(issue-create|issue-close|issue-update|label-create)$' "$STUB/ops")" 0; }
last() { jq -r "last | $1" "$STUB/issues.json"; }

# --- 仕様 1: 最新の run だけで判定し、未完了なら何もしない（一覧の引数は gh-stub が照合する）
for st in queued in_progress waiting requested pending; do
  new "$st" ""; T_ID=1000 T_NUM=4; issue 1
  check "未完了: $st" 0 pending; no_write
done
new completed success; T_ID=1000 T_NUM=4; issue 1
check "古い run が起動しても最新の success で close" 0 closed
eq "close" "$(open_numbers)" ""
new completed failure; T_ID=999 T_NUM=3
check "遅れて届いた古い完了でも最新の failure で起票" 0 opened
new in_progress ""; T_ATT=1; run_json 1001 5 2 in_progress ""
check "再実行中（試行が進んでいる）" 0 pending; no_write
new completed success; run_json 1001 5 2 completed success; T_ATT=1; issue 1
check "再実行で緑に戻る" 0 closed
new completed failure; run_json 1001 5 2 completed failure; T_ATT=2
check "再実行でも失敗" 0 opened

# --- 仕様 2: success は close する
new completed success
check "Issue が無い" 0 nothing-to-close; no_write
new completed success; issue 1; issue 2; issue 3 '| .state = "closed"'
check "複数の open をすべて close" 0 closed
eq "open" "$(open_numbers)" ""
eq "理由" "$(count '.state_reason == "completed"')" 2
new completed success; issue 1 '| .user = {login: "someone", type: "User"}'; issue 2 '| .pull_request = {url: "x"}'
issue 3 '| .body = "別の workflow が作った Issue"'; issue 4 '| .labels = [{name: "main-red:1234"}]'
issue 5 '| .user = {login: "other[bot]", type: "Bot"}'; issue 6 '| .body = null'; issue 7 '| .body = "<!-- main-red-issue:1234 -->"'
issue 8 '| .labels = []'; issue 9
check "この action が作った Issue だけを close" 0 closed
eq "他は open のまま" "$(open_numbers)" "1 2 3 4 5 6 7 8"
new completed success; : > "$STUB/ignore-filter"; issue 1 '| .labels = [{name: "bug"}]'; issue 2 '| .state = "closed" | .state_reason = "not_planned"'; issue 3
check "一覧の絞り込みが効かなくても対象外に触れない" 0 closed
eq "open" "$(open_numbers)" 1; eq "close は 1 回" "$(op_count issue-close)" 1
new completed success; issue 1 '| .user = {login: "someone", type: "User"}'
check "他人の Issue だけなら何もしない" 0 nothing-to-close; no_write
new completed success; issue 1 '| .labels = [{name: "bug"}, {name: "Main-Red:123"}] | .body = "追記\r\n<!-- main-red-issue:123 -->\r\nx"'
check "ラベルの大文字小文字と本文の追記" 0 closed
eq "close" "$(open_numbers)" ""
new completed success; issue 1 '| .user.type = "User"'
check "login が同じでも Bot でなければ対象外" 0 nothing-to-close; no_write
new completed success; issue null
check "番号を読めない Issue" 1 ""; no_write; eq "理由を出す" "$(printf '%s\n' "$LOG" | grep -c '番号を読めない')" 3
many() { # 番号 1 だけが自作で、一覧では 2 ページ目になる
  new completed success
  jq -n "[range(1; 103) | {number: ., state: \"open\", title: \"t\", body: \"<!-- main-red-issue:123 -->\", labels: [{name: \"main-red:123\"}],
    user: (if . == 1 then {login: \"github-actions[bot]\", type: \"Bot\"} else {login: \"someone\", type: \"User\"} end)}]" > "$STUB/issues.json" || exit 2
}
many
check "2 ページ目も close" 0 closed
eq "100 件ずつ 2 ページ" "$(op_count issues-page)" 2
eq "close" "$(count '.state == "closed"') $(jq -r '.[0].state' "$STUB/issues.json")" "1 closed"
many; printf 'pass\ngh: x (HTTP 502)\n%.0s' 1 2 3 > "$STUB/fail/issues-page"
check "2 ページ目の取得失敗では 1 件も close しない" 1 ""; no_write

# --- 仕様 3: success 以外は起票し、failure と未検証を区別する
new completed failure
check "failure" 0 opened
eq "題名" "$(last .title)" "main の CI が失敗: CI"
eq "conclusion" "$(last .body | grep -c '^- conclusion: `failure`$')" 1
eq "失敗と書く" "$(last .body | grep -c '\*\*失敗\*\*しました')" 1
eq "未検証と書かない" "$(last .body | grep -c '検証されないまま')" 0
for c in cancelled timed_out startup_failure action_required stale neutral skipped; do
  new completed "$c"
  check "未検証: $c" 0 opened
  eq "題名" "$(last .title)" "main の CI が検証されないまま終了: CI"
  eq "conclusion" "$(last .body | grep -c "^- conclusion: \`$c\`\$")" 1
  eq "未検証と書く" "$(last .body | grep -c '検証されないまま終わりました')" 1
  eq "失敗と書かない" "$(last .body | grep -c '\*\*失敗\*\*しました')" 0
done
for c in "" new_value Success '`@x` ::error::x'; do
  new completed "$c"; issue 1 '| .user = {login: "someone", type: "User"}'
  check "未知の conclusion は未検証として起票: $c" 0 opened
  eq "値を出さない" "$(last .body | grep -c '^- conclusion: `unknown`$')" 1
done

# --- 仕様 4: 重複はラベルで判定する
new completed failure
check "失敗 → 起票" 0 opened
eq "ラベル" "$(last '.labels[0].name')" "main-red:123"
eq "ラベルを作る" "$(cat "$STUB/labels")" "main-red:123"
check "もう一度失敗 → 起票しない" 0 already-open; no_write
list_run 1002; run_json 1002 6 1 completed timed_out; T_ID=1002 T_NUM=6
check "別の run が未検証で終わっても起票しない" 0 already-open; no_write
list_run 1003; run_json 1003 7 1 completed success; T_ID=1003 T_NUM=7
check "成功 → close" 0 closed
eq "open" "$(open_numbers)" ""
list_run 1004; run_json 1004 8 1 completed failure; T_ID=1004 T_NUM=8
check "close 済みの後の失敗は新しく起票" 0 opened
eq "件数" "$(count true)" 2
new completed failure; issue 1 '| .user = {login: "someone", type: "User"}'; issue 2 '| .pull_request = {url: "x"}'; issue 3 '| .state = "closed"'
check "他人の Issue・PR・close 済みは起票を止めない" 0 opened
eq "open" "$(open_numbers)" "1 2 4"
new completed failure; issue 1 '| .labels = [{name: "main-red:1230"}]'
check "別の workflow の Issue は起票を止めない" 0 opened
new completed failure; echo main-red:123 > "$STUB/labels"
check "ラベルが作成済み" 0 opened
eq "ラベルを作らない" "$(op_count label-create)" 0
new completed failure; echo 'echo main-red:123 >> labels' > "$STUB/hook/label-create.1"
check "ラベルが並行して作られる" 0 opened
eq "待たない" "$(cat "$STUB/sleeps" 2> /dev/null)" ""
new completed failure; printf 'gh: x (HTTP 403)\n%.0s' 1 2 3 4 5 6 > "$STUB/fail/label-get"; printf 'gh: x (HTTP 403)\n%.0s' 1 2 3 > "$STUB/fail/label-create"
check "ラベルを用意できない" 1 ""; eq "起票しない" "$(op_count issue-create)" 0
new completed failure; printf 'gh: x (HTTP 502)\n%.0s' 1 2 > "$STUB/fail/label-get"; echo 'gh: x (HTTP 502)' > "$STUB/fail/label-create"
check "ラベルの用意が 1 回失敗" 0 opened; eq "待つ" "$(cat "$STUB/sleeps")" 5
new completed failure; echo Main-Red:123 > "$STUB/labels"
check "既存のラベルの大文字小文字が違う" 0 opened
eq "open" "$(open_numbers)" 1; eq "既存の綴り" "$(last '.labels[0].name')" Main-Red:123
check "大文字小文字が違っても重複しない" 0 already-open; no_write
new completed failure; : > "$STUB/drop-label"; echo 'gh: x (HTTP 502)' > "$STUB/fail/issue-close"
check "起票した Issue にラベルが付かない（close の再試行を含む）" 1 ""
eq "理由" "$(last .state_reason)" not_planned
eq "残さない" "$(open_numbers)" ""; eq "1 回だけ" "$(op_count issue-create)" 1
new completed failure; { echo 'jq ". + [{number: 50, state: \"open\", body: \"<!-- main-red-issue:123 -->\", user: {login: \"github-actions[bot]\", type: \"Bot\"}, labels: [{name: \"main-red:123\"}]}]" issues.json > x; cat x > issues.json'; } > "$STUB/hook/issue-create.1"
check "並行して先に起票された" 0 already-open
eq "番号の小さい方だけ残す" "$(open_numbers)" 50
eq "close の理由" "$(last .state_reason)" not_planned
new completed failure; { echo 'jq ". + [{number: 50, state: \"open\", body: \"<!-- main-red-issue:123 -->\", user: {login: \"github-actions[bot]\", type: \"Bot\"}, labels: [{name: \"main-red:123\"}]}]" issues.json > x; cat x > issues.json'; } > "$STUB/hook/issues-page.3"
check "並行して後から起票された" 0 opened
eq "番号の小さい方だけ残す" "$(open_numbers)" 1
new completed failure; printf 'pass\npass\ngh: x (HTTP 502)\ngh: x (HTTP 502)\ngh: x (HTTP 502)\n' > "$STUB/fail/issues-page"
check "起票後の重複の確認に失敗しても起票は有効" 0 opened

# --- 仕様 5: 本文は workflow 名・URL・conclusion・固定の文だけ
new completed failure
check "本文" 0 opened
eq "本文の全体" "$(last .body)" '<!-- main-red-issue:123 -->
<!-- main-red-kind:failure -->
`main` の最新の実行が**失敗**しました。

- workflow: `CI`
- conclusion: `failure`
- 実行: https://github.com/o/r/actions/runs/1001

原因を直すか、一時的な失敗なら再実行してください。

この内容は通知したときのものです。`main` の最新の実行が成功すると、この Issue は自動で close されます。'
new completed failure; list_run 1001 '"CI"'; WNAME='secret commit message @all'
check "input の名前は使わない" 0 opened
eq "題名" "$(last .title)" "main の CI が失敗: CI"
eq "run や input の文字列を含まない" "$(grep -cE 'secret|run-name|@all' "$STUB/issues.json")" 0
eq "ログにも出さない" "$(printf '%s' "$LOG" | grep -cE 'secret|run-name|@all')" 0
eq "違いを知らせる" "$(printf '%s' "$LOG" | grep -q 'workflow-name が API の workflow 名と違う' && echo yes)" yes
new completed failure; WNAME=""
check "workflow-name は省略できる" 0 opened
eq "知らせない" "$(printf '%s' "$LOG" | grep -c 'workflow-name が')" 0
evil='"`x`\n::error::boom\r\n<script>@org/team #1 [a](https://e.example) $(id) \\u202e\\u200b ## | \\\\ \t**b**"'
evil=$(printf '%s' "$evil" | sed 's/\\\\u/\\u/g')
new completed failure; list_run 1001 "$evil"; WNAME=$(jq -nr "$evil")
check "危険な文字を含む名前" 0 opened
eq "正規化" "$(last .title)" "main の CI が失敗: x error boom script org/team 1 a (https //e.example) (id) b"
eq "本文の行数は変わらない" "$(last .body | grep -c '')" 11
eq "ログに出さない" "$(printf '%s' "$LOG" | grep -cE 'boom|script')" 0
eq "output に出さない" "$(cat "$STUB/out")" "result=opened"
new completed failure; list_run 1001 '"テスト・ビルド / Ünï_1.2 (x) -a+b"'
check "日本語などの文字は残す" 0 opened
eq "題名" "$(last .title)" "main の CI が失敗: テスト ビルド / Ünï_1.2 (x) -a+b"
for empty in '""' null '"@@@"' '"   "'; do
  new completed failure; list_run 1001 "$empty"
  check "名前が空: $empty" 0 opened
  eq "題名" "$(last .title)" "main の CI が失敗: 名前不明の workflow"
done
new completed failure; list_run 1001 "\"$(printf 'あ%.0s' $(seq 1 300))\""
check "長い名前" 0 opened
eq "長さ" "$(last '.title | length')" "$((80 + $(jq -n '"main の CI が失敗: " | length')))"

# --- 入力の検証
for bad in "" 0 0123 -1 +1 1.5 abc 12a 'ci.yml' '1 2' $'1\n2' $'123\n' '$(id)' '１２３' 1234567890123456; do
  new completed failure; WID=$bad
  check "不正な workflow-id: $bad" 1 ""; eq "gh を呼ばない" "$(cat "$STUB/calls")" ""
done
new completed failure; WID=123456789012345 T_WID=123456789012345; run_json 1001 5 1 completed failure '| .workflow_id = 123456789012345'
check "最長の workflow-id（ラベルは 50 文字以内）" 0 opened
for bad in "" o 'o/r/x' 'o/r?x' $'o/r\nx' '../r x'; do
  new completed failure; REPO=$bad
  check "不正な GH_REPO: $bad" 1 ""; eq "gh を呼ばない" "$(cat "$STUB/calls")" ""
done
for bad in "" $'https://github.com\n::error::' $'x\nhttps://github.com'; do
  new completed failure; SERVER=$bad
  check "不正な server_url: $bad" 1 ""; eq "gh を呼ばない" "$(cat "$STUB/calls")" ""
done
for bad in https://ghes.example https://x.ghe.com https://github.com/ https://GITHUB.com https://github.com:443 http://github.com https://github.com.evil.example; do
  new completed failure; SERVER=$bad
  check "github.com 以外: $bad" 1 ""; eq "gh を呼ばない" "$(cat "$STUB/calls")" ""
done
mkdir -p "$ROOT/nogh" || exit 2
for c in env grep tail mktemp mkdir rm sort; do ln -sf "$(command -v "$c")" "$ROOT/nogh/$c"; done
new completed failure; SUT_PATH=$ROOT/nogh
case $SUT_BASH in /*) ;; *) SUT_BASH=$(command -v "$SUT_BASH") ;; esac
check "gh が無い" 1 ""
eq "理由を出す" "$(printf '%s' "$LOG" | grep -c 'gh CLI が見つからない')" 1

# --- 最新の run が main への push だと確かめられなければ何も変更しない
for edit in '.head_repository = {id: 8}' '.head_repository = null' '.repository = null' '.repository = null | .head_repository = null' \
  '.event = "pull_request"' '.event = "workflow_dispatch"' '.head_branch = "dev"' '.head_branch = null' '.workflow_id = 124' '.id = 1002' \
  '.run_number = null' '.run_attempt = 0' '.status = "weird"' '.status = null'; do
  for c in success failure; do
    new completed "$c"; issue 1; run_json 1001 5 1 completed "$c" "| $edit"
    check "不一致（${c}）: $edit" 1 ""; no_write
  done
done
for st in '"weird"' null; do
  new completed success; issue 1; T_ID=1000 T_NUM=4; run_json 1001 5 1 completed success "| .status = $st"
  check "想定外の状態: $st" 1 ""; no_write
done
new completed success; issue 1; echo '[]' > "$STUB/runs.json"
check "一覧が空" 1 ""; no_write; eq "3 回試す" "$(op_count run-list)" 3
eq "理由を出す" "$(printf '%s\n' "$LOG" | grep -c 'push の run が見つからない')" 3
new completed success; issue 1; echo '[{"databaseId": null, "workflowName": "CI"}]' > "$STUB/runs.json"
check "ID が無い" 1 ""; no_write; eq "単体取得をしない" "$(op_count run-get)" 0
new completed success; issue 1; echo 'not json' > "$STUB/runs.json"
check "一覧が壊れている" 1 ""; no_write
new completed success; issue 1; : > "$STUB/run-1001.json"
check "run の応答が空" 1 ""; no_write

# --- 取得した値が起動元の完了より古い
new completed success; issue 1; T_ID=1002 T_NUM=6
check "一覧が古いまま" 1 ""; no_write
new completed success; issue 1; T_ID=1002 T_NUM=6; run_json 1002 6 1 completed failure
echo 'echo "[{\"databaseId\":1002,\"workflowName\":\"CI\"}]" > runs.json' > "$STUB/hook/run-list.2"
check "一覧が追いつけば最新で判定" 0 already-open
eq "待つ" "$(cat "$STUB/sleeps")" 5
new in_progress ""; issue 1
check "起動元と同じ試行なのに未完了のまま" 1 ""; no_write
new in_progress ""; echo 'jq ".status = \"completed\" | .conclusion = \"failure\"" run-1001.json > x; cat x > run-1001.json' > "$STUB/hook/run-get.2"
check "状態が追いつけば起票" 0 opened
new completed success; issue 1; T_ATT=2
check "試行が古いまま" 1 ""; no_write
for v in "" x 0 1.5 -1 1e3 $'1\n2' 1234567890123456; do
  for f in T_ID T_NUM T_ATT RID; do
    new completed success; issue 1; eval "$f=\$v"; [ "$f" != RID ] || T_REPO=$v
    check "番号を読めない: $f=$v" 1 ""; eq "gh を呼ばない" "$(cat "$STUB/calls")" ""
  done
done
for v in 0 null '"x"'; do
  new completed success; issue 1; T_ID=1000 T_NUM=4; run_json 1001 5 1 completed success "| .run_attempt = $v"
  check "試行を読めない: $v" 1 ""; no_write
done
trigger() { # 名前 変数 値。どれか 1 つでも確かめられなければ gh を呼ばずに失敗する
  for c in success failure; do
    new completed "$c"; issue 1; eval "$2=\$3"
    check "起動元: $1（${c}）" 1 ""; eq "gh を呼ばない" "$(cat "$STUB/calls")" ""
  done
}
for v in "" push workflow_dispatch schedule pull_request Workflow_run; do trigger "event_name=$v" E_NAME "$v"; done
for v in "" requested in_progress Completed; do trigger "action=$v" E_ACTION "$v"; done
for v in "" 124 0123; do trigger "workflow_id=$v" T_WID "$v"; done
for v in "" pull_request schedule workflow_dispatch; do trigger "event=$v" T_EVENT "$v"; done
for v in "" dev Main refs/heads/main; do trigger "head_branch=$v" T_BRANCH "$v"; done
for v in "" 8; do trigger "head_repository.id=$v" T_REPO "$v"; done
trigger "workflow-id の input が違う" WID 124
trigger "branch の input が違う" BR dev
trigger "repository_id が違う" RID 8
trigger "トークンが空" TOKEN ""
new completed success; issue 1; T_ID=1000
check "同じ番号なのに ID が違う" 1 ""; no_write
new completed success; issue 1; T_NUM=4
check "同じ ID なのに番号が違う" 1 ""; no_write

# --- 判定と書き込みの間に run が変わる
new completed success; issue 1
{ echo 'echo "[{\"databaseId\":1002,\"workflowName\":\"CI\"}]" > runs.json'; echo 'jq ".id = 1002 | .run_number = 6 | .status = \"in_progress\" | .conclusion = null" run-1001.json > run-1002.json'; } > "$STUB/hook/issues-page.1"
check "close の直前に新しい push" 0 pending; no_write
new completed success; issue 1
{ echo 'echo "[{\"databaseId\":1002,\"workflowName\":\"CI\"}]" > runs.json'; echo 'jq ".id = 1002 | .run_number = 6 | .conclusion = \"failure\"" run-1001.json > run-1002.json'; } > "$STUB/hook/issues-page.1"
check "close の直前に新しい run が失敗していれば close しない" 0 already-open; no_write
new completed failure
echo 'jq ".run_attempt = 2 | .conclusion = \"success\"" run-1001.json > x; cat x > run-1001.json' > "$STUB/hook/label-get.1"
check "起票の直前に再実行が成功していれば起票しない" 0 nothing-to-close; eq "起票" "$(op_count issue-create)" 0
new completed success; issue 1
for i in 2 4 6; do echo 'jq ".run_attempt += 1" run-1001.json > x; cat x > run-1001.json' > "$STUB/hook/run-get.$i"; done
check "変わり続けるなら失敗" 1 ""; no_write

# --- gh の失敗
for op in run-list run-get issues-page; do
  for c in success failure; do
    new completed "$c"; issue 1; printf 'gh: API rate limit exceeded (HTTP 403)\n%.0s' 1 2 3 > "$STUB/fail/$op"
    check "$op が失敗し続ける（${c}）" 1 ""; no_write
    eq "待ち時間" "$(tr '\n' ' ' < "$STUB/sleeps")" "5 10 "
    eq "ステータスだけ出す" "$(printf '%s\n' "$LOG" | grep -c 'HTTP 403）$')" 3
  done
  new completed success; issue 1; printf 'gh: x (HTTP 502)\nerror connecting to api.github.com\n' > "$STUB/fail/$op"
  check "$op が 2 回失敗して成功" 0 closed
done
new completed failure; printf '::error::evil (HTTP 500)\n##[error]evil\n' > "$STUB/fail/run-list"
check "gh の標準エラーをログに出さない" 0 opened
eq "evil" "$(printf '%s' "$LOG" | grep -c evil)" 0
new completed failure; echo 'gh: x (HTTP 502)' > "$STUB/fail/issue-create"
check "起票が 1 回失敗" 0 opened; eq "1 件" "$(open_numbers)" 1
new completed failure; echo lost > "$STUB/fail/issue-create"
check "起票の応答だけ失われた" 0 already-open; eq "1 件" "$(count true)" 1
new completed failure; printf 'gh: x (HTTP 410)\n%.0s' 1 2 3 > "$STUB/fail/issue-create"
check "起票が失敗し続ける（Issues が無効など）" 1 ""; eq "open" "$(open_numbers)" ""
new completed success; issue 1; issue 2; printf 'gh: x (HTTP 502)\n%.0s' 1 2 3 > "$STUB/fail/issue-close"
check "1 件 close できなくても残りは close し、失敗で終わる" 1 ""; eq "open" "$(open_numbers)" 1
new completed success; issue 1; echo 'gh: x (HTTP 502)' > "$STUB/fail/issue-close"
check "close の再試行" 0 closed; eq "open" "$(open_numbers)" ""
new completed success; issue 1; echo ignored > "$STUB/fail/issue-close"
check "close が反映されていなければ再試行" 0 closed; eq "open" "$(open_numbers)" ""; eq "2 回" "$(op_count issue-close)" 2
for bad in "$STUB/no/such" ""; do
  new completed failure; issue 1; : > "$STUB/out"; CASE="output に書けない"
  OUTFILE=$bad; [ -n "$bad" ] || EXTRA=(GITHUB_OUTPUT=)
  run_sut; unset OUTFILE
  if [ "$RC" != 0 ]; then ok; else ng "成功した"; fi
  [ -n "$bad" ] || eq "空なら gh を呼ばない" "$(cat "$STUB/calls")" ""
done

# --- branch
new completed failure; BR=release/1.x run_json 1001 5 1 completed failure '| .head_branch = "release/1.x"'; BR=release/1.x T_BRANCH=release/1.x
check "main 以外のブランチ" 0 opened
eq "題名" "$(last .title)" "release/1.x の CI が失敗: CI"
eq "本文" "$(last .body | grep -c '`release/1.x`')" 2
eq "main と書かない" "$(last .body | grep -v '^<!--' | grep -cw main)" 0
eq "一覧の引数" "$(grep -c '^run list .*--branch release/1.x --event push' "$STUB/calls")" 3
new completed cancelled; BR=dev T_BRANCH=dev; run_json 1001 5 1 completed cancelled '| .head_branch = "dev"'
check "main 以外の未検証" 0 opened
eq "題名" "$(last .title)" "dev の CI が検証されないまま終了: CI"
eq "本文" "$(last .body | grep -c '`dev`')" 3
new completed success; issue 1; BR=dev T_BRANCH=dev
check "最新の run のブランチが違う" 1 ""; no_write; eq "run を取得した" "$(op_count run-get)" 3
new completed success; issue 1; BR=dev T_BRANCH=dev T_ID=1002 T_NUM=6; run_json 1001 5 1 completed success '| .head_branch = "dev"'
check "同じブランチの起動元は鮮度の比較に使う" 1 ""; no_write
for good in main a 0 _x v1.0 a-b a+b feature/a_b "$(printf 'a%.0s' $(seq 1 100))"; do
  new completed failure; BR=$good T_BRANCH=$good; run_json 1001 5 1 completed failure "| .head_branch = \"$good\""
  check "使える branch: $good" 0 opened
done
for bad in "" -x --limit=9 .x /x a..b .. 'a b' $'a\nb' $'main\n' 'a`b' 'a@b' 'a:b' 'a#b' 'a*' '<a>' 'a"b' 'a\b' '$(id)' 'a,b' 'a~1' 'ブランチ' "$(printf 'a%.0s' $(seq 1 101))"; do
  new completed failure; BR=$bad T_BRANCH=$bad
  check "使えない branch: $bad" 1 ""; eq "gh を呼ばない" "$(cat "$STUB/calls")" ""
done

# --- 未検証の Issue が open のまま失敗したら 1 度だけ更新する
new completed timed_out
check "未検証で起票" 0 opened
eq "目印" "$(last .body | grep -cxF "$K_U")" 1
check "未検証のまま" 0 already-open; no_write
list_run 1002; run_json 1002 6 1 completed failure; T_ID=1002 T_NUM=6
check "その後に失敗" 0 updated
eq "1 件のまま" "$(count true)" 1; eq "更新だけ" "$(grep -E '^(issue|label)-(create|close|update)$' "$STUB/ops")" issue-update
eq "題名" "$(last .title)" "main の CI が失敗: CI"
eq "本文は新しく起票したときと同じ" "$(last .body)" '<!-- main-red-issue:123 -->
<!-- main-red-kind:failure -->
`main` の最新の実行が**失敗**しました。

- workflow: `CI`
- conclusion: `failure`
- 実行: https://github.com/o/r/actions/runs/1002

原因を直すか、一時的な失敗なら再実行してください。

この内容は通知したときのものです。`main` の最新の実行が成功すると、この Issue は自動で close されます。'
eq "ラベルは変えない" "$(last '.labels | map(.name) | join(",")')" main-red:123
list_run 1003; run_json 1003 7 1 completed failure; T_ID=1003 T_NUM=7
check "もう一度失敗しても更新しない" 0 already-open; no_write
list_run 1004; run_json 1004 8 1 completed cancelled; T_ID=1004 T_NUM=8
check "失敗から未検証へは戻さない" 0 already-open; no_write
eq "題名" "$(last .title)" "main の CI が失敗: CI"
list_run 1005; run_json 1005 9 1 completed success; T_ID=1005 T_NUM=9
check "更新した Issue も close する" 0 closed
eq "open" "$(open_numbers)" ""
unv="| .body = \"<!-- main-red-issue:123 -->\\n$K_U\\nx\""
new completed failure; issue 1 "$unv"; issue 2 "$unv | .user = {login: \"someone\", type: \"User\"}"
check "更新は自作の Issue だけ" 0 updated
eq "他人の Issue" "$(jq -r '.[] | select(.number == 2) | .title' "$STUB/issues.json")" t
new completed failure; issue 1 "$unv | .user = {login: \"someone\", type: \"User\"}"
check "他人の未検証の Issue は更新せず起票" 0 opened; eq "更新" "$(op_count issue-update)" 0
new completed failure; issue 1 '| .body = "<!-- main-red-issue:123 -->"'
check "種別の目印が無ければ更新しない" 0 already-open; no_write
new completed failure; issue 1 "| .body = \"<!-- main-red-issue:123 -->\\n$K_U\\n$K_F\""
check "両方の目印があれば失敗とみなす" 0 already-open; no_write
new completed failure; list_run 1001 '"`x` @a ::error::b"'; issue 1 "$unv"
check "更新でも名前を正規化する" 0 updated; eq "題名" "$(last .title)" "main の CI が失敗: x a error b"
new completed failure; issue 1 "$unv"; echo 'gh: x (HTTP 502)' > "$STUB/fail/issue-update"
check "更新の再試行" 0 updated; eq "2 回" "$(op_count issue-update)" 2
new completed failure; issue 1 "$unv"; echo lost > "$STUB/fail/issue-update"
check "更新の応答だけ失われた" 0 updated; eq "題名" "$(last .title)" "main の CI が失敗: CI"
new completed failure; issue 1 "$unv"; echo ignored > "$STUB/fail/issue-update"
check "更新が反映されていなければ再試行" 0 updated; eq "2 回" "$(op_count issue-update)" 2
new completed failure; issue 1 "$unv"; issue 2; printf 'gh: x (HTTP 403)\n%.0s' 1 2 3 > "$STUB/fail/issue-update"
check "更新できない" 1 ""; eq "理由を出す" "$(printf '%s\n' "$LOG" | grep -c '^::error::main-red-issue: Issue の内容を更新できなかった$')" 1; eq "重複も残す" "$(open_numbers)" "1 2"
new completed failure; issue 1 "$unv"
echo 'jq "map(.state = \"closed\")" issues.json > x; cat x > issues.json' > "$STUB/hook/issue-update.1"
check "更新の直前に close された Issue は開き直さず、新しく起票" 0 opened
eq "open" "$(open_numbers)" 2
NEWER='echo "[{\"databaseId\":1002,\"workflowName\":\"CI\"}]" > runs.json; jq ".id = 1002 | .run_number = 6 | .conclusion = \"CONC\"" run-1001.json > run-1002.json'
new completed failure; issue 1 "$unv"; echo "${NEWER/CONC/success}" > "$STUB/hook/issues-page.1"
check "更新の直前に新しい run が成功していれば更新せず close" 0 closed; eq "更新" "$(op_count issue-update)" 0
new completed failure; issue 1 "$unv"; echo 'gh: x (HTTP 502)' > "$STUB/fail/issue-update"; echo "${NEWER/CONC/success}" > "$STUB/hook/issue-update.1"
check "更新の再試行の前に新しい run が成功" 0 closed; eq "1 回" "$(op_count issue-update)" 1
eq "更新していない" "$(last .title)" t

# --- 重複はどの経路でも番号が最小のものだけを残す（番号は数値として比べる）
for c in failure cancelled; do
  new completed "$c"; issue 10; issue 9; issue 100
  check "起票済み（${c}）" 0 already-open
  eq "最小だけ残す" "$(open_numbers)" 9; eq "理由" "$(count '.state_reason == "not_planned"')" 2
  eq "起票しない" "$(op_count issue-create)" 0
done
new completed failure; issue 10; issue 9 "$unv"
check "更新と重複の整理" 0 updated
eq "最小だけ残す" "$(open_numbers)" 9; eq "題名" "$(last .title)" "main の CI が失敗: CI"
new completed failure; issue 9; issue 10 "$unv"
check "残す Issue が失敗なら更新しない" 0 already-open; eq "最小だけ残す" "$(open_numbers)" 9; eq "更新" "$(op_count issue-update)" 0
new completed failure; issue 9; issue 10; issue 11 '| .user = {login: "someone", type: "User"}'; issue 12 '| .pull_request = {url: "x"}'
check "他人の Issue と PR は整理しない" 0 already-open; eq "open" "$(open_numbers)" "9 11 12"
new completed failure; issue 9; issue 10; printf 'gh: x (HTTP 502)\n%.0s' 1 2 > "$STUB/fail/issue-close"
check "重複の close の再試行" 0 already-open; eq "open" "$(open_numbers)" 9
new completed failure; issue 9; issue 10; issue 11; printf 'gh: x (HTTP 502)\n%.0s' 1 2 3 > "$STUB/fail/issue-close"
check "重複を close できなくても通知は有効" 0 already-open; eq "残りは close" "$(open_numbers)" "9 10"
eq "警告" "$(printf '%s\n' "$LOG" | grep -c '^::warning::')" 1
new completed failure
printf '%s\n' 'jq ". + [{number: 50, state: \"open\", title: \"t\", body: \"<!-- main-red-issue:123 -->\n<!-- main-red-kind:unverified -->\", user: {login: \"github-actions[bot]\", type: \"Bot\"}, labels: [{name: \"main-red:123\"}]}]" issues.json > x; cat x > issues.json' > "$STUB/hook/issue-create.1"
check "並行して先に未検証で起票されていたら更新して揃える" 0 updated
eq "最小だけ残す" "$(open_numbers)" 50; eq "題名" "$(jq -r '.[0].title' "$STUB/issues.json")" "main の CI が失敗: CI"
new completed failure
echo 'jq ". + [{number: 50, state: \"open\", body: \"<!-- main-red-issue:123 -->\", user: {login: \"github-actions[bot]\", type: \"Bot\"}, labels: [{name: \"main-red:123\"}]}]" issues.json > x; cat x > issues.json' > "$STUB/hook/issue-create.1"
printf 'pass\npass\ngh: x (HTTP 502)\n' > "$STUB/fail/issues-page"
check "起票後の一覧の再試行" 0 already-open; eq "最小だけ残す" "$(open_numbers)" 50
new completed failure; { echo 'jq "map(.state = \"hidden\")" issues.json > x; cat x > issues.json'; } > "$STUB/hook/issues-page.3"
check "起票後の一覧に現れなくても起票は有効" 0 opened; eq "close しない" "$(op_count issue-close)" 0

# --- 再試行の前に run を取り直す
new completed failure; echo 'gh: x (HTTP 502)' > "$STUB/fail/issue-create"; echo "${NEWER/CONC/success}" > "$STUB/hook/issue-create.1"
check "起票の再試行の前に新しい run が成功" 0 nothing-to-close; eq "1 回" "$(op_count issue-create)" 1
new completed failure; echo lost > "$STUB/fail/issue-create"; echo "${NEWER/CONC/success}" > "$STUB/hook/issue-create.1"
check "起票の応答が失われ、新しい run が成功" 0 closed; eq "open" "$(open_numbers)" ""
new completed failure; echo 'gh: x (HTTP 502)' > "$STUB/fail/issue-create"; echo "${NEWER/CONC/cancelled}" > "$STUB/hook/issue-create.1"
check "起票の再試行の前に新しい run が未検証" 0 opened
eq "新しい run の内容" "$(last .body | grep -cE 'runs/1002$|`cancelled`')" 2; eq "題名" "$(last .title)" "main の CI が検証されないまま終了: CI"
new completed failure; echo 'gh: x (HTTP 502)' > "$STUB/fail/issue-create"; echo 'jq ".run_attempt = 2 | .status = \"in_progress\" | .conclusion = null" run-1001.json > x; cat x > run-1001.json' > "$STUB/hook/issue-create.1"
check "起票の再試行の前に再実行が始まる" 0 pending; eq "件数" "$(count true)" 0
new completed success; issue 1; issue 2; issue 3; printf 'pass\ngh: x (HTTP 502)\n' > "$STUB/fail/issue-close"; echo "${NEWER/CONC/failure}" > "$STUB/hook/issue-close.2"
check "close の再試行の前に新しい run が失敗していれば残りを成功として close しない" 0 already-open; eq "open" "$(open_numbers)" 2
eq "3 件目は重複として close" "$(jq -r '.[2].state_reason' "$STUB/issues.json")" not_planned
new completed success; issue 1; echo 'gh: x (HTTP 502)' > "$STUB/fail/issue-close"; printf 'gh: x (HTTP 502)\n%.0s' 1 2 3 > "$STUB/fail/run-list.later"
echo 'cat fail/run-list.later > fail/run-list' > "$STUB/hook/issue-close.1"
check "再試行の前に run を確かめられなければ失敗" 1 ""; eq "open" "$(open_numbers)" 1
new completed success; issue 1
echo 'jq ".conclusion = \"failure\"" run-1001.json > x; cat x > run-1001.json' > "$STUB/hook/issues-page.1"
check "同じ試行の conclusion が変わっても close しない" 0 already-open; no_write
new completed failure; echo "${NEWER/CONC/failure}" > "$STUB/hook/label-get.1"
check "同じ conclusion でも run が変われば判定し直す" 0 opened
eq "一覧も取り直す" "$(op_count issues-page)" 4; eq "新しい run" "$(last .body | grep -c 'runs/1002$')" 1

# --- 書き込みの直前（初回も）に run が変われば、その書き込みも残りも行わない。<n> 回目の run-list の前に変える
new completed failure; echo "${NEWER/CONC/success}" > "$STUB/hook/run-list.2"
check "ラベル作成の直前" 0 nothing-to-close; no_write
new completed failure; echo "${NEWER/CONC/success}" > "$STUB/hook/run-list.3"
check "起票の直前（一覧の後）" 0 nothing-to-close; eq "起票" "$(op_count issue-create)" 0
new completed failure; echo main-red:123 > "$STUB/labels"; echo "${NEWER/CONC/success}" > "$STUB/hook/issues-page.2"
check "起票の前の一覧の間" 0 nothing-to-close; no_write
new completed failure; issue 1 "$unv"; echo "${NEWER/CONC/cancelled}" > "$STUB/hook/run-list.2"
check "更新の直前" 0 already-open; no_write
new completed success; issue 1; issue 2; issue 3; echo "${NEWER/CONC/failure}" > "$STUB/hook/run-list.2"
check "1 件目の close の直前" 0 already-open; eq "理由" "$(count '.state_reason == "completed"')" 0; eq "open" "$(open_numbers)" 1
new completed success; issue 1; issue 2; issue 3; echo "${NEWER/CONC/failure}" > "$STUB/hook/run-list.3"
check "2 件目の close の直前" 0 already-open; eq "成功として close は 1 件" "$(count '.state_reason == "completed"')" 1; eq "open" "$(open_numbers)" 2
new completed success; issue 1; issue 2; { echo "${NEWER/CONC/null}"; echo 'jq ".status = \"queued\" | .conclusion = null" run-1002.json > x; cat x > run-1002.json'; } > "$STUB/hook/issue-close.1"
check "1 件目の close 中に新しい push" 0 pending; eq "open" "$(open_numbers)" 2
new completed failure; issue 8; issue 9; issue 10; echo "${NEWER/CONC/success}" > "$STUB/hook/run-list.3"
check "重複の 2 件目の close の直前" 0 closed; eq "open" "$(open_numbers)" ""
eq "重複としての close は 1 件" "$(count '.state_reason == "not_planned"')" 1
new completed failure; issue 9; issue 10; { echo "${NEWER/CONC/null}"; echo 'jq ".status = \"queued\" | .conclusion = null" run-1002.json > x; cat x > run-1002.json'; } > "$STUB/hook/run-list.2"
check "重複の close の直前に新しい push" 0 pending; no_write
new completed failure; issue 9; issue 10; printf 'pass\ngh: x (HTTP 502)\n%.0s' 1 2 3 4 5 6 > "$STUB/fail/run-list"; printf 'pass\n' > "$STUB/fail/run-list"; printf 'gh: x (HTTP 502)\n%.0s' 1 2 3 >> "$STUB/fail/run-list"
check "重複の close の直前に run を確かめられない" 1 ""; no_write
new completed failure
echo 'jq ". + [{number: 50, state: \"open\", body: \"<!-- main-red-issue:123 -->\", user: {login: \"github-actions[bot]\", type: \"Bot\"}, labels: [{name: \"main-red:123\"}]}]" issues.json > x; cat x > issues.json' > "$STUB/hook/issues-page.3"
echo "${NEWER/CONC/failure}" > "$STUB/hook/run-list.4"
check "起票の後、重複の close の直前に run が変わっても result は opened" 0 opened; eq "最小だけ残す" "$(open_numbers)" 1
new completed failure; echo "${NEWER/CONC/failure}" > "$STUB/hook/issue-create.1"; echo lost > "$STUB/fail/issue-create"
check "応答を失った起票は、他の実行の起票と区別できない" 0 already-open; eq "1 件" "$(count true)" 1

# 例外: ラベルの付かなかった起票の後始末は、run が変わっていても、確かめられなくても行う
new completed failure; : > "$STUB/drop-label"; echo "${NEWER/CONC/success}" > "$STUB/hook/issue-create.1"
check "後始末は run が変わっても行う" 1 ""; eq "open" "$(open_numbers)" ""
new completed failure; : > "$STUB/drop-label"; echo 'yes "gh: x (HTTP 502)" | head -n 6 > fail/run-list' > "$STUB/hook/issue-create.1"
check "後始末は run を確かめられなくても行う" 1 ""; eq "open" "$(open_numbers)" ""
eq "後始末の前に run を取得しない" "$(tail -n 2 "$STUB/ops" | tr '\n' ' ')" "issue-create issue-close "
new completed failure; : > "$STUB/drop-label"; printf 'gh: x (HTTP 502)\n%.0s' 1 2 3 > "$STUB/fail/issue-close"
check "後始末に失敗し続ける" 1 ""; eq "3 回" "$(op_count issue-close)" 3

# 書き込みの入口は gh_write だけ、gh の呼び出しは gh_try だけ
CASE="書き込みの入口"; LOG=""
eq "gh の呼び出し" "$(grep -nE '(^|[^a-z_.-])gh "' "$SUT" | grep -c .)" 1
eq "gh_try のメソッド" "$(grep -oE 'gh_try api -X [^ ]+' "$SUT" | sort | tr '\n' ';')" 'gh_try api -X "${method}";gh_try api -X GET;'
eq "メソッドを変えうる指定が無い" "$(grep -cE -- '--method|--input' "$SUT")" 0
eq "write-always は後始末だけ" "$(grep -cE 'write-always( \||$)' "$SUT")" 1

# --- 実行環境の影響を受けない（余分な環境変数が gh に渡らないことは gh-stub が毎回確かめる）
POLLUTED=(GH_HOST=evil.example GH_ENTERPRISE_TOKEN=x GITHUB_ENTERPRISE_TOKEN=x GITHUB_TOKEN=x GH_CONFIG_DIR=/nonexistent XDG_CONFIG_HOME=/x
  GH_FORCE_TTY=1 GH_DEBUG=api DEBUG=1 GH_PAGER=less PAGER=less CLICOLOR_FORCE=1 GH_PATH=/x GH_BROWSER=x GH_MDWIDTH=1 GITHUB_API_URL=https://evil.example
  GITHUB_SERVER_URL=https://evil.example GITHUB_REPOSITORY=evil/x GODEBUG=x GREP_OPTIONS=-v GREP_COLOR=x POSIX_ME_HARDER=1 SSLKEYLOGFILE=/x
  LABEL=main-red:999 MARKER=x OWN=99 KEEP=99 KEEP_KIND=unverified CREATED=99 OUT=x ERR=/x WORK=/x NAME=x RUN_ID=9 RUN_STATUS=completed
  RUN_CONCLUSION=success SNAPSHOT=x KIND=x TITLE=x BODY=x UPDATED=x rc=2 failed=1 mode=write-always result=x variable=x)
new completed failure; EXTRA=("${POLLUTED[@]}")
check "汚れた環境での起票" 0 opened; eq "ラベル" "$(last '.labels[0].name')" main-red:123
eq "本文" "$(last .body | head -n 1)" "<!-- main-red-issue:123 -->"
check "汚れた環境での 2 回目" 0 already-open; no_write
new completed success; issue 1; EXTRA=("${POLLUTED[@]}")
check "汚れた環境での close" 0 closed; eq "open" "$(open_numbers)" ""
new completed success; EXTRA=("${POLLUTED[@]}")
check "汚れた環境で Issue が無い" 0 nothing-to-close; no_write
new completed failure; issue 1 "$unv"; EXTRA=("${POLLUTED[@]}")
check "汚れた環境での更新" 0 updated
new completed FAILURE; EXTRA=(BASHOPTS=nocasematch SHELLOPTS=braceexpand)
check "大文字小文字を区別する" 0 opened; eq "unknown" "$(last .body | grep -c '`unknown`')" 1
new completed success; issue 1; EXTRA=(BASHOPTS=nocasematch)
BR=MAIN; check "ブランチの大文字小文字を区別する" 1 ""; eq "gh を呼ばない" "$(cat "$STUB/calls")" ""
new completed failure; CASE="export された関数"
EXTRA=("BASH_FUNC_gh%%=() { echo evil; }" "BASH_FUNC_gh()=() { echo evil; }" "gh=() { echo evil; }")
check "export された関数を使わない" 0 opened
new completed failure; mkdir -p "$STUB/cfg"; echo 'x' > "$STUB/cfg/hosts.yml"; EXTRA=(GH_CONFIG_DIR="$STUB/cfg")
check "runner の gh の設定を読まない・変えない" 0 opened; eq "設定" "$(ls "$STUB/cfg")$(cat "$STUB/cfg/hosts.yml")" hosts.ymlx
eq "トークンをログに出さない" "$(printf '%s' "$LOG" | grep -c dummy)" 0

# --- action.yml は値を env で渡し、run: に式を書かない
CASE="action.yml"; LOG=""; RC=-
eq "inputs" "$(sed -n '/^inputs:/,/^outputs:/p' "$HERE/../action.yml" | grep -v description)" 'inputs:
  workflow-id:
    required: true
  workflow-name:
    required: false
    default: '"''"'
  branch:
    required: false
    default: '"'main'"'

outputs:'
eq "outputs と runs" "$(sed -n '/^outputs:/,$p' "$HERE/../action.yml" | grep -v description)" 'outputs:
  result:
    value: ${{ steps.notify.outputs.result }}

runs:
  using: composite
  steps:
    - name: Sync main red issue
      id: notify
      shell: bash
      env:
        GH_TOKEN: ${{ github.token }}
        GH_REPO: ${{ github.repository }}
        REPOSITORY_ID: ${{ github.repository_id }}
        SERVER_URL: ${{ github.server_url }}
        EVENT_NAME: ${{ github.event_name }}
        EVENT_ACTION: ${{ github.event.action }}
        WORKFLOW_ID: ${{ inputs.workflow-id }}
        WORKFLOW_NAME: ${{ inputs.workflow-name }}
        BRANCH: ${{ inputs.branch }}
        TRIGGER_WORKFLOW_ID: ${{ github.event.workflow_run.workflow_id }}
        TRIGGER_RUN_ID: ${{ github.event.workflow_run.id }}
        TRIGGER_RUN_NUMBER: ${{ github.event.workflow_run.run_number }}
        TRIGGER_RUN_ATTEMPT: ${{ github.event.workflow_run.run_attempt }}
        TRIGGER_EVENT: ${{ github.event.workflow_run.event }}
        TRIGGER_HEAD_BRANCH: ${{ github.event.workflow_run.head_branch }}
        TRIGGER_HEAD_REPO_ID: ${{ github.event.workflow_run.head_repository.id }}
      run: |
        set -euo pipefail
        bash "${GITHUB_ACTION_PATH}/main-red-issue.sh"'
if [ -f "$HERE/../main-red-issue.sh" ]; then ok; else ng "script が無い"; fi
eq "result の語彙" "$(sed -n 's/.*finish \([a-z][a-z-]*\).*/\1/p; s/.*result=\([a-z][a-z-]*\).*/\1/p' "$SUT" | sort -u | tr '\n' ' ')" \
  "already-open closed nothing-to-close opened pending updated "
for r in already-open closed nothing-to-close opened pending updated; do
  eq "action.yml に書く: $r" "$(sed -n '/^outputs:/,/^runs:/p' "$HERE/../action.yml" | grep -cF "\`$r\`")" 1
  eq "README に書く: $r" "$(grep -E '^\| `result`' "$HERE/../README.md" | grep -cF "\`$r\`")" 1
done

printf 'bash=%s pass=%s fail=%s\n' "$("$SUT_BASH" -c 'echo $BASH_VERSION')" "$pass" "$fail"
[ "$fail" = 0 ]
