# shellcheck shell=bash disable=SC2016,SC2034,SC2154 # test.sh から読み込み、変数と関数を test.sh と共有する
# 並行して動く通知（concurrency を付けない運用）。run が完了するたびに、その run を起動元にした通知を 1 つ起動し、
# 複数の通知の gh の呼び出しを 1 回ずつ任意の順で進める（状態は共有。どの起動の呼び出しを進めるかは RANDOM で決める）。
# 確かめること: 許されない書き込みが無い（その起動が最後に読んだ状態で判定する。確認と書き込みの間の競合は README の
# 残る競合）・応答を受け取った書き込みを再送しない・最後に終わった通知が正常終了なら、そのときの状態が目標を満たす・
# どの通知も 0 か 1 で終わる・必ず終わる。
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
  local i alive waiting pick steps=0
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
  PAR_COUNT=0 PAR_EVENTS=3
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
  if [ "$(cat "$STUB/sched/exit.$last" 2> /dev/null)" = 0 ] && ! converged; then
    bad="$bad 最後に終わった通知 $last が正常終了したのに目標の状態ではない: run=[$(run_truth)] managed=[$(managed)]"
  fi
  : > "$STUB/out"
  if [ -z "$bad" ]; then ok; else ng "$bad"; fi
  PAR_RESULTS="$PAR_RESULTS $(cat "$STUB/sched/exit.$last" 2> /dev/null)/$(sed -n 's/^result=//p' "$STUB/sched/out.$last" 2> /dev/null)"
}

RANDOM=${PAR_SEED:-1}
PAR_MAX=6 PAR_RESULTS=""
for ((trial = 1; trial <= ${PAR_TRIALS:-12}; trial++)); do
  new completed "$(pick_one success failure failure cancelled)"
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
  # 失敗を混ぜる（どの通知の呼び出しが受けるかは順番しだい）
  for j in 1 2; do
    op=$(pick_one run-list run-get issues-page issue-get label-get lookup issue-create issue-close issue-update label-create)
    if [ $((RANDOM % 2)) = 0 ]; then
      { for q in $(seq 1 $((RANDOM % 4 + 1))); do echo pass; done
        case $op in issue-create) pick_one 'gh: x (HTTP 502)' 'gh: x (HTTP 403)' lost garbled ;; issue-* | label-create) pick_one 'gh: x (HTTP 502)' 'gh: x (HTTP 403)' lost ;; *) echo 'gh: x (HTTP 502)' ;; esac
      } >> "$STUB/fail/$op"
    fi
  done
  par_trial "${PAR_SEED:-1}/$trial"
done
eq "並行: 最後に終わった通知の結果の種類" "$(tr ' ' '\n' <<< "$PAR_RESULTS" | grep -c .)" "${PAR_TRIALS:-12}"
