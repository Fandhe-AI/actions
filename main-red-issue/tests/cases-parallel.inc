# shellcheck shell=bash disable=SC2016,SC2034,SC2154 # test.sh から読み込み、変数と関数を test.sh と共有する
# 並行して動く通知（concurrency を付けない運用）。run が完了するたびに、その run を起動元にした通知を 1 つ起動し、
# 複数の通知の gh の呼び出しを 1 回ずつ任意の順で進める（状態は共有。どの起動の呼び出しを進めるかは RANDOM で決める）。
# 確かめること: 許されない書き込みが無い（その起動が最後に読んだ状態で判定する。確認と書き込みの間の競合は README の
# 残る競合）・応答を受け取った書き込みを再送しない・最後に終わった通知が正常終了なら、そのときの状態が目標を満たす・
# どの通知も 0 か 1 で終わる・必ず終わる・どの通知の REST の回数も予算（300）以内。一覧の遅れが無い試行では、さらに、
# 失敗した通知が最後の観測で目標の状態を見ていない（読み取りの失敗を受けた通知と、行われなかった起票に成否の分からない
# 応答〔5xx など〕を受けた通知と、自分の起票を作成者の一覧で見つけられなかったのが遅れの最中だけだった通知は除く。後の 2 つは、
# 作成者の一覧で自分の起票が見つからない間は起票し直さずに失敗する〔README〕）。応答の喪失・拒否・読めない応答と、
# 一覧の遅れを混ぜる（4xx を返したのに書き込まれていた、というサーバーの不具合は混ぜない。単発のテストで扱う）。
# PAR_TRIALS（既定 12）と PAR_SEED（既定 1）で回数と乱数を変えられる

par_setup() { # 通知の数の上限
  local i
  mkdir -p "$STUB/sched" || exit 2
  for ((i = 1; i <= $1; i++)); do
    mkdir -p "$STUB/bin.$i" || exit 2
    printf '#!/bin/bash -p\nSTUB="%s"\nINST=%s\n. "%s"\n' "$STUB" "$i" "$HERE/gh-stub" > "$STUB/bin.$i/gh" || exit 2
    printf '#!/bin/bash -p\necho "$1" >> "%s/sleeps.%s"\n' "$STUB" "$i" > "$STUB/bin.$i/sleep" || exit 2
    chmod +x "$STUB/bin.$i/gh" "$STUB/bin.$i/sleep" || exit 2
    echo "$((9000 + i))-1" > "$STUB/by.$i"
    : > "$STUB/answered.$i"
  done
  PAR_STARTED="" PAR_ORDER=""
}

par_start() { # 起動元の run の ID 番号 試行
  local i=$((PAR_COUNT + 1))
  PAR_COUNT=$i
  PAR_STARTED="$PAR_STARTED $i"
  echo "$1 $2 $3" > "$STUB/sched/trigger.$i"
  (
    env PATH="$STUB/bin.$i:$PATH" GITHUB_OUTPUT="$STUB/sched/out.$i" RUNNER_TEMP="$STUB/tmp" SERVER_URL="$SERVER" GH_REPO="$REPO" \
      REPOSITORY_ID="$RID" GH_TOKEN="$TOKEN" EVENT_NAME=workflow_run EVENT_ACTION=completed https_proxy=http://proxy.invalid \
      WORKFLOW_ID="$WID" WORKFLOW_NAME="$WNAME" BRANCH="$BR" TRIGGER_WORKFLOW_ID="$WID" TRIGGER_RUN_ID="$1" TRIGGER_RUN_NUMBER="$2" \
      TRIGGER_RUN_ATTEMPT="$3" TRIGGER_EVENT=push TRIGGER_HEAD_BRANCH="$BR" TRIGGER_HEAD_REPO_ID="$RID" \
      NOTIFY_RUN_ID="$((9000 + i))" NOTIFY_RUN_ATTEMPT=1 "$SUT_BASH" -p "$SUT" > "$STUB/sched/log.$i" 2>&1
    echo "$?" > "$STUB/sched/exit.$i"
  ) &
}

par_latest() { # 最新の run の「ID 番号 試行 状態」
  jq -r '"\(.id) \(.run_number) \(.run_attempt) \(.status)"' "$STUB/run-$(jq -r '.[0].databaseId' "$STUB/runs.json").json"
}

# 最新の run を完了させ、その run を起動元にした通知を起動する
par_complete() {
  local id number attempt status
  read -r id number attempt status <<< "$(par_latest)"
  [ "$status" != completed ] || return 1
  jq --arg c "$(pick_one success failure failure cancelled timed_out)" '.status = "completed" | .conclusion = $c' "$STUB/run-$id.json" > "$STUB/x" &&
    cat "$STUB/x" > "$STUB/run-$id.json" || exit 2
  par_start "$id" "$number" "$attempt"
}

par_new_run() { # 1: 新しい push / 0: 同じ run の再実行。どちらも未完了の run になる
  local id number attempt status
  read -r id number attempt status <<< "$(par_latest)"
  if [ "$1" = 1 ]; then
    jq --argjson i "$((id + 1))" '.id = $i | .run_number += 1 | .run_attempt = 1 | .status = "queued" | .conclusion = null' \
      "$STUB/run-$id.json" > "$STUB/run-$((id + 1)).json" || exit 2
    echo "[{\"databaseId\": $((id + 1)), \"workflowName\": \"CI\"}]" > "$STUB/runs.json"
  else
    jq '.run_attempt += 1 | .status = "queued" | .conclusion = null' "$STUB/run-$id.json" > "$STUB/x" && cat "$STUB/x" > "$STUB/run-$id.json" || exit 2
  fi
}

# 書き込みの直前に新しい run が完了し、その通知が起動する（hook から呼ぶ。カレントディレクトリは $STUB）
cat > "$ROOT/par-next.sh" << 'NEXT' || exit 2
l=$(jq -r '.[0].databaseId' runs.json)
n=$((l + 1))
echo "[{\"databaseId\": $n, \"workflowName\": \"CI\"}]" > runs.json
jq --arg c "$1" '.id += 1 | .run_number += 1 | .run_attempt = 1 | .status = "completed" | .conclusion = $c' "run-$l.json" > "run-$n.json"
jq -r '"\(.id) \(.run_number) \(.run_attempt)"' "run-$n.json" > sched/spawn
NEXT

pick_one() { local a=("$@"); echo "${a[$((RANDOM % ${#a[@]}))]}"; }

# 途中で起きる出来事: 新しい push・再実行（未完了の run ができる）か、未完了の run の完了（通知が増える）
par_event() {
  local status
  [ "$PAR_EVENTS" -gt 0 ] && [ $((RANDOM % 6)) = 0 ] && [ "$PAR_COUNT" -lt "$PAR_MAX" ] || return 0
  PAR_EVENTS=$((PAR_EVENTS - 1))
  status=$(par_latest)
  case "${status##* }" in
    completed) par_new_run "$((RANDOM % 2))" ;;
    *) par_complete ;;
  esac
}

par_run() { # 進めた回数の上限
  local i alive waiting pick steps=0 a b c
  while :; do
    # 動いている通知が、すべて gh の呼び出しの前で止まるか終わるまで待つ
    while :; do
      alive=() waiting=()
      for i in $PAR_STARTED; do
        if [ -e "$STUB/sched/exit.$i" ]; then
          has "$PAR_ORDER" "$i" || PAR_ORDER="$PAR_ORDER $i"
          continue
        fi
        alive+=("$i")
        [ ! -e "$STUB/sched/req.$i" ] || waiting+=("$i")
      done
      [ "${#alive[@]}" != "${#waiting[@]}" ] || break
      /bin/sleep 0.005
    done
    if [ -e "$STUB/sched/spawn" ]; then
      read -r a b c < "$STUB/sched/spawn"
      mv "$STUB/sched/spawn" "$STUB/sched/spawned.$a"
      if [ "$PAR_COUNT" -lt "$PAR_MAX" ]; then par_start "$a" "$b" "$c"; fi
      continue
    fi
    if [ "${#alive[@]}" = 0 ]; then
      # 未完了の run が残っていれば完了させる（その通知が最後に動く）
      par_complete || break
      continue
    fi
    steps=$((steps + 1))
    [ "$steps" -le "$1" ] || return 1
    par_event
    pick=${waiting[$((RANDOM % ${#waiting[@]}))]}
    rm -f "$STUB/sched/done.$pick"
    : > "$STUB/sched/go.$pick"
    while [ ! -e "$STUB/sched/done.$pick" ]; do /bin/sleep 0.005; done
  done
}
has() { [[ "$1 " == *" $2 "* ]]; }

par_trial() { # 名前
  local last bad="" i rc
  CASE="並行: $1"
  par_setup "$PAR_MAX"
  PAR_COUNT=0 PAR_EVENTS=$PAR_EVENTS_INIT
  # 起動時に届いている通知: 最新の run の通知と、ときどき前の run の（遅れて届いた）通知
  par_start 1001 5 1
  [ $((RANDOM % 3)) = 0 ] || par_start 1000 4 1
  [ $((RANDOM % 3)) = 0 ] || par_start 999 3 1
  if ! par_run 400; then bad="終わらない"; fi
  wait
  LOG=$(for i in $PAR_STARTED; do echo "--- 通知 $i（起動元 $(cat "$STUB/sched/trigger.$i")）rc=$(cat "$STUB/sched/exit.$i" 2> /dev/null)"; cat "$STUB/sched/log.$i"; done)
  RC=0
  for i in $PAR_STARTED; do
    rc=$(cat "$STUB/sched/exit.$i" 2> /dev/null)
    case $rc in 0 | 1) ;; *) bad="$bad 通知 $i の終了コード=$rc" ;; esac
  done
  last=${PAR_ORDER##* }
  [ -z "$(cat "$STUB/violations" 2> /dev/null)" ] || bad="$bad 許されない書き込み=[$(tr '\n' ',' < "$STUB/violations")]"
  [ -z "$(cat "$STUB/unexpected" 2> /dev/null)" ] || bad="$bad 想定外=[$(head -n 1 "$STUB/unexpected")]"
  for i in $PAR_STARTED; do
    rc=$(($(grep -c "^$i " "$STUB/calls") + $(grep -c "^$i run list" "$STUB/calls")))
    [ "$rc" -le 300 ] || bad="$bad 通知 $i の REST が予算を超えた（$rc 回）"
  done
  # 作成者の一覧の遅れは、終わっていれば（creator.json を外した後なら）同じように確かめる
  if [ "$PAR_LAG" = 0 ] || { [ "$PAR_LAG" = 2 ] && [ ! -e "$STUB/creator.json" ]; }; then
    for i in $PAR_STARTED; do
      if [ "$(cat "$STUB/sched/exit.$i" 2> /dev/null)" = 1 ] && ! grep -qvE '^(issue-create|issue-close|issue-update|label-create)$' "$STUB/fails.$i" 2> /dev/null &&
        ! par_lag_excused "$STUB" "$i" && par_goal_seen "$i"; then
        bad="$bad 通知 $i が、最後の観測で目標の状態を見たのに失敗した"
      fi
    done
  fi
  # 一覧の遅れがあると、遅れて見えない重複などは README の残る競合として許す
  if [ "$PAR_LAG" = 0 ] && [ "$(cat "$STUB/sched/exit.$last" 2> /dev/null)" = 0 ] && ! converged; then
    bad="$bad 最後に終わった通知 $last が正常終了したのに目標の状態ではない: run=[$(run_truth)] managed=[$(managed)]"
  fi
  : > "$STUB/out"
  if [ -z "$bad" ]; then ok; else ng "$bad"; fi
  PAR_RESULTS="$PAR_RESULTS $(cat "$STUB/sched/exit.$last" 2> /dev/null)/$(sed -n 's/^result=//p' "$STUB/sched/out.$last" 2> /dev/null)"
}

# 作成者の一覧の遅れが原因の失敗か: 行ったのに成否の分からない応答を返した起票（応答の喪失・読めない応答。断られた起票は
# 含めない）があり、作成者の一覧でそれを一度も見つけず、探索のたびに「まだ無い」と出し（探索の回数とログの行数が同じ）、
# その探索がどれも遅れの最中だった。遅れが無いときに見つからなかった探索や、見つけた探索があれば除かない
par_lag_excused() { # STUB 通知
  local log=$1/sched/log.$2 seq=$1/lookup-seq.$2 missed lookups
  [ -e "$1/create-unanswered.$2" ] && [ -s "${seq}" ] || return 1
  ! grep -q 'この起動の起票を見つけた$' "${log}" 2> /dev/null || return 1
  ! grep -qvx lagged "${seq}" || return 1
  missed=$(grep -c 'この起動の起票がまだ無い$' "${log}" 2> /dev/null)
  lookups=$(grep -c . "${seq}")
  [ "${missed:-0}" = "${lookups}" ]
}
par_goal_seen() { # 通知。最後に読んだ run と Issue の一覧（snap）が目標を満たすか
  local run now
  [ -e "$STUB/snap.$1.run" ] && [ -e "$STUB/snap.$1.list" ] || return 1
  run=$(jq -r '"\(.status) \(.conclusion)"' "$STUB/snap.$1.run")
  now=$(jq -r --arg wid "$WID" '[.[] | select(.state == "open" and (has("pull_request") | not) and .user == {login: "github-actions[bot]", type: "Bot"}
    and ((.body // "") | contains("<!-- main-red-issue:" + $wid + " -->")) and any(.labels[]; .name | test("^main-red:" + $wid + "$"; "i")))
    | "\(.number):" + (if .body | contains("main-red-kind:failure") then "failure" elif .body | contains("main-red-kind:unverified") then "unverified" else "none" end)] | join(" ")' "$STUB/snap.$1.list")
  case "$run" in
    "completed success") [ -z "$now" ] ;;
    "completed failure") [[ "$now" =~ ^[0-9]+:failure$ ]] ;;
    "completed "*) [[ "$now" =~ ^[0-9]+:[a-z]+$ ]] ;;
    *) return 1 ;;
  esac
}

# par_lag_excused の境界（成否の分からない起票・探索ごとの遅れ・「まだ無い」と「見つけた」のログ）
excused_case() { # 名前 期待（yes / no） 成否の分からない起票（yes / no） 探索ごとの遅れ（lagged / live を空白区切り） まだ無い 見つけた
  local d=$ROOT/excused.$((++EXCUSED_N)) k
  mkdir -p "$d/sched" || exit 2
  : > "$d/sched/log.1"; : > "$d/lookup-seq.1"
  [ "$3" != yes ] || : > "$d/create-unanswered.1"
  for k in $4; do echo "$k" >> "$d/lookup-seq.1"; done
  for ((k = 0; k < $5; k++)); do echo "main-red-issue: 作成者の一覧に、この起動の起票がまだ無い" >> "$d/sched/log.1"; done
  for ((k = 0; k < $6; k++)); do echo "main-red-issue: 作成者の一覧で、この起動の起票を見つけた" >> "$d/sched/log.1"; done
  CASE="並行: 遅れが原因の失敗の判定（$1）" LOG="" RC=- STUB=$d
  eq "除く" "$(par_lag_excused "$d" 1 && echo yes || echo no)" "$2"
}
EXCUSED_N=0
excused_case "応答の分からない起票を、遅れの最中の探索 2 回で見つけない" yes yes "lagged lagged" 2 0
excused_case "応答の分からない起票を、遅れの最中の探索 1 回で見つけない" yes yes "lagged" 1 0
excused_case "断られた起票（成否は分かっている）" no no "lagged lagged" 2 0
excused_case "後の探索で見つけた" no yes "lagged live" 1 1
excused_case "遅れの無い探索で見つからない" no yes "lagged live" 2 0
excused_case "見つからないログが探索より少ない" no yes "lagged lagged" 1 0
excused_case "探索していない" no yes "" 0 0
RANDOM=${PAR_SEED:-1}
PAR_MAX=6 PAR_RESULTS=""
# 復旧の型: 最初の起票の応答を失い、作成者の一覧も遅れている間に、新しい run の完了で別の通知が動く（その通知の書き込みが、
# 起票した通知の復旧の手がかりを消さないか）
par_recovery() {
  new completed "$(pick_one cancelled timed_out failure)"; labeled
  [ $((RANDOM % 2)) = 0 ] || issue 2 '| .state = "closed"'
  pick_one lost lost garbled > "$STUB/fail/issue-create"
  hook issue-create 1 sh 'cat issues.json > creator.json'
  hook issue-create 1 sh "bash '$ROOT/par-next.sh' $(pick_one failure failure success cancelled)"
  hook lookup "$((RANDOM % 3 + 2))" hide creator.json
  PAR_LAG=2 PAR_EVENTS_INIT=0
  par_trial "${PAR_SEED:-1}/$trial（復旧）"
}

for ((trial = 1; trial <= ${PAR_TRIALS:-12}; trial++)); do
  if [ $((RANDOM % 3)) = 0 ]; then
    par_recovery
    continue
  fi
  PAR_EVENTS_INIT=3
  new completed "$(pick_one success failure cancelled timed_out)"
  run_json 1000 4 1 completed "$(pick_one success failure cancelled)"
  [ $((RANDOM % 2)) = 0 ] || labeled
  for k in 1 2 3; do
    case $((RANDOM % 5)) in
      0) issue "$k" ;;
      1) issue "$k" "$unv" ;;
      2) issue "$k" '| .state = "closed"' ;;
      3) issue "$k" '| .body = "<!-- main-red-issue:123 -->"' ;;
      4) ;;
    esac
  done
  [ $((RANDOM % 5)) != 0 ] || : > "$STUB/drop-label"
  # 3 回に 1 回、同じラベルの付いた同じ bot の目印の無い Issue を 98〜100 件足し、一覧を 2 ページにする（番号の大きい
  # 起票と目印の無いものが先に並び、管理対象の 1〜3 はページの境目をまたぐ。他の通知の close や起票で、ページの間に一覧が
  # 縮む・伸びる）
  if [ $((RANDOM % 3)) = 0 ]; then
    k=$((98 + RANDOM % 3))
    edit ". + [range(1000; 1000 + $k) | {number: ., state: \"open\", title: \"t\", body: \"x\", repository_url: \"https://api.github.com/repos/o/r\",
      user: {login: \"github-actions[bot]\", type: \"Bot\"}, labels: [{name: \"main-red:123\"}]}]"
  fi
  # 失敗を混ぜる（どの通知の呼び出しが受けるかは順番しだい）。書き込みは応答の喪失を多めにする
  for j in 1 2 3; do
    op=$(pick_one run-list run-get issues-page issue-get label-get lookup issue-create issue-create issue-close issue-close issue-update issue-update label-create)
    if [ $((RANDOM % 3)) != 0 ]; then
      { q=$((RANDOM % 3)); while [ "$q" -gt 0 ]; do echo pass; q=$((q - 1)); done
        case $op in
          issue-create) pick_one 'gh: x (HTTP 502)' 'gh: x (HTTP 403)' lost lost garbled ;;
          issue-* | label-create) pick_one 'gh: x (HTTP 502)' 'gh: x (HTTP 403)' lost lost ;;
          *) echo 'gh: x (HTTP 502)' ;;
        esac
      } >> "$STUB/fail/$op"
    fi
  done
  # 一覧の遅れ: 最初の起票の後しばらく、ラベルの一覧か作成者の一覧が起票の前のまま
  PAR_LAG=$((RANDOM % 3))
  case $PAR_LAG in
    1) hook issue-create 1 sh 'cat issues.json > list.json'; hook issues-page $((RANDOM % 8 + 4)) hide list.json ;;
    2) hook issue-create 1 sh 'cat issues.json > creator.json'; hook lookup $((RANDOM % 4 + 2)) hide creator.json ;;
  esac
  # 書き込みと同時に新しい run が完了し、その通知が並行して動く。半分は、その書き込みの応答も失う（応答を受け取れな
  # かった通知の復旧と、別の通知の書き込みが重なる）
  if [ $((RANDOM % 2)) = 0 ]; then
    op=$(pick_one issue-create issue-create issue-update issue-close)
    k=$((RANDOM % 2 + 1))
    hook "$op" "$k" sh "bash '$ROOT/par-next.sh' $(pick_one failure failure success cancelled)"
    if [ $((RANDOM % 2)) = 0 ]; then
      { [ "$k" = 1 ] || echo pass; echo lost; } > "$STUB/fail/$op"
    fi
  fi
  par_trial "${PAR_SEED:-1}/$trial"
done
eq "並行: 最後に終わった通知の結果の種類" "$(tr ' ' '\n' <<< "$PAR_RESULTS" | grep -c .)" "${PAR_TRIALS:-12}"
