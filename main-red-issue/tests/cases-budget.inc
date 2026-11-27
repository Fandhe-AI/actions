# shellcheck shell=bash disable=SC2016,SC2034,SC2154 # test.sh から読み込み、変数と関数を test.sh と共有する
# 1 回の起動の REST API の呼び出しの予算（API_BUDGET）。最悪の組み合わせでも予算以内で、超えるなら書き込む前に失敗する
eq "予算は 300" "$(grep -c '^API_BUDGET=300$' "$SUT")" 1
managed_issues() { # 番号の始め 件数
  edit "def own(n): {number: n, state: \"open\", title: \"t\", body: \"<!-- main-red-issue:123 -->\\n$K_F\\nx\", $BOT, labels: [{name: \"main-red:123\"}]};
    . + [range($1; $1 + $2) | own(.)]"
}
others_labeled() { # 番号の始め 件数 [作成者]。同じラベルの付いた、管理対象でない Issue（既定は同じ bot が作った目印の無いもので、
  # ラベルの一覧のページを増やす。人が作ったものは一覧に入らない）
  local user='{login: "github-actions[bot]", type: "Bot"}'
  [ "${3:-}" != human ] || user='{login: "someone", type: "User"}'
  edit ". + [range($1; $1 + $2) | {number: ., state: \"open\", title: \"t\", body: \"x\", repository_url: \"https://api.github.com/repos/o/r\",
    user: $user, labels: [{name: \"main-red:123\"}]}]"
}
# 人が同じラベルを多数の Issue に付けても、一覧（作成者が bot のものだけ）のページは増えない
new completed success; managed_issues 1 3; others_labeled 1000 6000 human
check "人が付けたラベルは一覧のページを増やさない" 0 closed; eq "一覧は観測ごとに 1 ページ" "$(op_count issues-page)" "$(op_count run-list)"
within() { # 名前
  eq "$1: 予算以内（$(rest_calls) 回）" "$([ "$(rest_calls)" -le 300 ] && echo yes)" yes
}
# README の例の回数
new queued ""; T_ID=1000 T_NUM=4; issue 1
check "未完了で何も書き込んでいない" 0 pending; eq "REST" "$(rest_calls)" 5
new completed failure; labeled; issue 1
check "Issue が 1 件の赤" 0 already-open; eq "REST" "$(rest_calls)" 7
new completed success; managed_issues 1 20
check "緑で 20 件（ラベルの一覧 1 ページ）" 0 closed; eq "REST" "$(rest_calls)" 246
new completed success; managed_issues 1 21
check "緑で 21 件なら、19 件を close した後に予算に届き書き込む前に失敗" 1 ""; eq "close" "$(op_count issue-close)" 19; within "緑で 21 件"
eq "理由を出す" "$(printf '%s\n' "$LOG" | grep -c '予算（300 回）が、次の書き込みとその確認に足りない')" 1
new completed failure; labeled; managed_issues 1 21
check "赤で 21 件（重複 20 件）なら、17 件を close した後に予算に届き書き込む前に失敗" 1 ""; eq "close" "$(op_count issue-close)" 17
within "赤で 21 件"; eq "理由を出す" "$(printf '%s\n' "$LOG" | grep -c '予算（300 回）が、次の書き込みとその確認に足りない')" 1
# 緑で 20 件を close する（書き込みの上限ちょうど）。ラベルの一覧は 2 ページ
new completed success; managed_issues 1 20; others_labeled 1000 150
check "緑で 20 件と、ラベルの一覧 2 ページなら、10 件で予算に届き書き込む前に失敗" 1 ""; eq "close" "$(op_count issue-close)" 10
within "2 ページ"; eq "理由を出す" "$(printf '%s\n' "$LOG" | grep -c '予算（300 回）が、次の書き込みとその確認に足りない')" 1
new completed success; managed_issues 1 20; others_labeled 1000 250
check "ラベルの一覧が 3 ページなら、20 件は予算に届いて書き込む前に失敗" 1 ""; within "3 ページ"
eq "最後の書き込みの後に観測している" "$(grep -E '^(issue-close|run-list|run-get|issues-page|issue-get)$' "$STUB/ops" | tail -n 1 | grep -cv issue-close)" 1
# さらに待ち 3 回（読み取りの失敗）と、close の反映の遅れ（ラベルの一覧 1 ページ）
new completed success; managed_issues 1 20
printf 'pass\npass\npass\ngh: x (HTTP 502)\ngh: x (HTTP 502)\n' > "$STUB/fail/run-list"; echo 'gh: x (HTTP 502)' > "$STUB/fail/issues-page"
hook issue-close 20 sh 'jq "[.[] | select(.number == 20)][0]" issues.json > get-20.json'; hook run-list 44 hide get-20.json
check "20 件・待ち 3 回・反映の遅れ" 0 closed; within "20 件と待ち"
# 赤で、応答を失った起票を作成者の一覧から探す（毎回 12 ページ）。見つからないまま失敗しても予算以内
new completed failure; labeled; others_labeled 1000 150; echo lost > "$STUB/fail/issue-create"; hook issue-create 1 sh 'echo "[]" > creator.json'
hook lookup 1 sh "jq '. + [range(5000; 6100) | {number: ., state: \"closed\", title: \"t\", body: \"x\", repository_url: \"https://api.github.com/repos/o/r\", labels: [], user: {login: \"github-actions[bot]\", type: \"Bot\"}, created_at: (now | todate)}]' issues.json > x; cat x > issues.json; rm -f creator.json"
check "作成者の一覧を毎回 12 ページ読んで失敗" 1 ""; one_create; within "作成者の一覧"
# 予算が足りなければ、書き込む前に失敗する（予算を 60 にした版で、20 件を close させる）
mkdir -p "$ROOT/budget" || exit 2
sed 's/^API_BUDGET=300$/API_BUDGET=60/' "$SUT" > "$ROOT/budget/main-red-issue.sh" || exit 2
FULL=$SUT SUT=$ROOT/budget/main-red-issue.sh
new completed success; managed_issues 1 20
check "予算が足りなければ失敗" 1 ""
eq "予算以内（$(rest_calls) 回）" "$([ "$(rest_calls)" -le 60 ] && echo yes)" yes
eq "最後の書き込みの後に観測している" "$(grep -E '^(issue-close|run-list|run-get|issues-page|issue-get)$' "$STUB/ops" | tail -n 1 | grep -cv issue-close)" 1
eq "理由を出す" "$(printf '%s\n' "$LOG" | grep -c '予算（60 回）が、次の書き込みとその確認に足りない')" 1
new completed success; managed_issues 1 3; others_labeled 1000 6000
check "読み取りでも予算を超えない（ラベルの一覧が 61 ページ）" 1 ""; no_write; eq "予算以内（$(rest_calls) 回）" "$([ "$(rest_calls)" -le 60 ] && echo yes)" yes
eq "理由を出す" "$(printf '%s\n' "$LOG" | grep -c '予算（60 回）に達した$')" 1
SUT=$FULL

# 一覧から読むのは、単体取得の要らない Issue の種別だけ。残す Issue は一覧が古くても単体取得で確かめる
new completed failure; labeled; issue 1; issue 2; jq 'map(.body |= sub("main-red-kind:failure"; "main-red-kind:unverified"))' "$STUB/issues.json" > "$STUB/list.json"
check "一覧が古い残す Issue の種別は単体取得で確かめる" 0 already-open; eq "書き込み" "$(writes)" "issue-close"; eq "更新しない" "$(op_count issue-update)" 0
# close を確かめた番号は、一覧に無いままなら取得しない（一覧に戻ったら、また取得する）
new completed success; managed_issues 1 3
check "close を確かめた番号は取得し直さない" 0 closed; eq "単体取得（観測ごとの残す Issue・直前の確認・close したもの）" "$(op_count issue-get)" 9
new completed failure; labeled; issue 1; issue 2; cat "$STUB/issues.json" > "$STUB/list.json"; edit 'map(if .number == 2 then .state = "closed" else . end)'
check "一覧では open でも close 済みの重複は、直前の確認の後は単体取得で見る" 0 already-open; no_write
# 状態行が 2xx でも gh が失敗したら（応答を読めないなど）、成功とはみなさない（成否不明として扱い、観測で確かめる）
new completed success; issue 1; echo '@200 gh: x' > "$STUB/fail/issue-close"
check "状態行が 200 でも gh が失敗した close" 0 closed; eq "2 回" "$(op_count issue-close)" 2
# 更新の後、一覧が古い種別を返しても、単体取得で確かめる
new completed failure; labeled; issue 1 "$unv"; hook issue-update 1 sh 'cat issues.json > list.json'
check "更新の後に一覧が古い" 0 updated; eq "1 回" "$(op_count issue-update)" 1; eq "待たない" "$(cat "$STUB/sleeps" 2> /dev/null)" ""

# --- 予算の境界: 書き込みの種類ごとに、書き込みの直前のログ（使った回数 U と確保する回数 m）の m が README の式どおりで、
# 予算 U + m ちょうどなら書き込み、その後は反映が遅れて待ちを使い切っても予算で止まらず（確かめる観測を最後まで行う）、
# U + m - 1 なら書き込む前に失敗する
# 式（直前の観測の一覧 P ページ、単体取得しうる番号〔見た・起票した番号のうち DONE でないもの〕F 件、残りの待ち R = 3）:
# 一覧を p ページ読む回数 L(p)（1 ページなら 1、複数ページなら全ページを読み直して 2p）とし、見積もった後に 1 ページ増える分を数えて K = 3 + 1 + L(P + 1) + 2、
# O = 3 + 1 + L(P + 1) + F + 1（起票は L(P + 2) と F + 1）、N = 2 + R = 5。書き込み 1 件は K + 1 + N × O、起票は O に
# 作成者の一覧 12 を足し、後始末の K' + 1 + N × O（K' は一覧を L(P + 2) で数えた K）を足す
mkdir -p "$ROOT/boundary" || exit 2
FULL=$SUT
lc() { if [ "$1" -le 1 ]; then echo 1; else echo $((2 * $1)); fi; } # 一覧を p ページ読む回数（複数ページなら全ページを読み直す）
need_of() { # P F 起票か(0/1) [N（既定 5）]。どの一覧も見積もった後に 1 ページ増える分を数える
  local k=$((3 + 1 + $(lc $(($1 + 1))) + 2)) o=$((3 + 1 + $(lc $(($1 + 1 + $3))) + $2 + $3 + 1)) l=0 n=${4:-5}
  local k2=$((3 + 1 + $(lc $(($1 + 2))) + 2))
  [ "$3" = 0 ] || l=12
  if [ "$3" = 1 ]; then echo $((k + 1 + n * (o + l) + k2 + 1 + n * o)); else echo $((k + 1 + n * (o + l))); fi
}
fillers() { # 件数 番号の始め。作成者の一覧の先頭に並ぶ、同じ bot の閉じた Issue（作成者の一覧のページを増やす）
  echo "jq '. + [range($2; $2 + $1) | {number: ., state: \"closed\", title: \"t\", body: \"x\", repository_url: \"https://api.github.com/repos/o/r\", labels: [], user: {login: \"github-actions[bot]\", type: \"Bot\"}, created_at: (now + 3600 | todate)}]' issues.json > x; cat x > issues.json"
}
setup_label() { new completed failure; }
setup_create() { new completed failure; labeled; }
setup_create_lost() { # 応答を失った起票が、作成者の一覧の 12 回目（1 ページ 89 件の 12 ページ目。980〜1,068 件目）の 1,001 件目にある
  new completed failure; labeled; echo lost > "$STUB/fail/issue-create"; hook lookup 1 sh "$(fillers 1000 5000)"
}
setup_update() { new completed failure; labeled; issue 1 "$unv"; }
setup_close() { new completed success; issue 1; }
setup_dup() { new completed failure; labeled; issue 1; issue 2; }
setup_orphan() { new completed failure; labeled; : > "$STUB/drop-label"; }
setup_lost_orphan() { setup_create_lost; : > "$STUB/drop-label"; }
# 書いた後、反映されないまま待ちを使い切る
lag_label() { setup_label; hook label-create 1 sh 'printf "@404 gh: Not Found (HTTP 404)\n%.0s" 1 2 3 4 5 6 7 8 > fail/label-get'; }
lag_create() { setup_create; hook issue-create 1 sh 'echo "[]" > list.json; echo "[]" > creator.json'; printf '@404 gh: Not Found (HTTP 404)\n%.0s' 1 2 3 4 5 6 > "$STUB/fail/issue-get"; }
lag_create_lost() { # 応答を失った起票が見つからないまま、観測のたびに作成者の一覧を 12 ページ読む
  new completed failure; labeled; echo lost > "$STUB/fail/issue-create"; hook issue-create 1 sh "echo '[]' > list.json; $(fillers 1100 5000)"
}
lag_update() { setup_update; hook issue-update 1 sh 'jq ".[0]" issues.json > get-1.json'; }
lag_close() { setup_close; hook issue-close 1 sh 'cat issues.json > list.json; jq ".[0]" issues.json > get-1.json'; }
lag_dup() { setup_dup; hook issue-close 1 sh 'cat issues.json > list.json; jq ".[1]" issues.json > get-2.json'; }
at_budget() { # 予算 セットアップ
  sed "s/^API_BUDGET=300$/API_BUDGET=$1/" "$FULL" > "$ROOT/boundary/main-red-issue.sh" || exit 2
  SUT=$ROOT/boundary/main-red-issue.sh; $2; run_sut; SUT=$FULL
}
reserve_line() { # 何回目の書き込みか。「U m」を出す
  printf '%s\n' "$LOG" | grep '^main-red-issue: 予算 [0-9]* 回のうち' | sed -n "$1p" |
    sed 's/.*のうち \([0-9]*\) 回を使い、この書き込みに \([0-9]*\) 回を確保.*/\1 \2/'
}
boundary() { # 名前 セットアップ 反映の遅れのセットアップ 期待する書き込み 期待する確保量 [ちょうどのときの作成者の一覧の回数]
  local u m b
  CASE="予算の境界: $1"
  SUT=$FULL; $2; run_sut
  read -r u m <<< "$(reserve_line 1)"
  if [ -z "$u" ] || [ -z "$m" ]; then ng "確保量を読めない"; return; fi
  eq "確保量が式どおり" "$m" "$5"
  b=$((u + m))
  at_budget "$b" "$2"
  eq "予算 $b（ちょうど）で書き込む" "$(writes | cut -d' ' -f1)" "$4"
  eq "予算 $b で、書いた後の観測が予算で止まらない" "$(printf '%s\n' "$LOG" | grep -c "予算（$b 回）に達した")" 0
  eq "予算 $b で、書いた後に観測している" "$(awk '/^(issue-create|issue-close|issue-update|label-create)$/ { w = 1 } w && /^issues-page$/ { print "yes"; exit }' "$STUB/ops")" yes
  eq "予算 $b で、許されない書き込みが無い" "$(cat "$STUB/violations" 2> /dev/null)" ""
  [ -z "${6:-}" ] || eq "予算 $b で、作成者の一覧を読み切る" "$(grep -c '^lookup$' "$STUB/ops")" "$6"
  at_budget "$b" "$3"
  eq "予算 $b で反映が遅れても、書き込みは 1 回" "$(writes)" "$4"
  eq "予算 $b で反映が遅れても、待ちを使い切るまで予算で止まらない" "$(printf '%s\n' "$LOG" | grep -c "予算（$b 回）に達した")" 0
  eq "予算 $b で反映が遅れたら、確かめられずに失敗する" "$RC/$(printf '%s\n' "$LOG" | grep -c '確かめられなかった')" 1/1
  eq "予算 $b で反映が遅れたら、待ちを使い切る" "$(tr '\n' ' ' < "$STUB/sleeps" 2> /dev/null)" "5 10 20 "
  at_budget $((b - 1)) "$2"
  eq "予算 $((b - 1))（1 足りない）では書き込まない" "$(writes)" ""
  eq "予算 $((b - 1)) で、理由を出す" "$(printf '%s\n' "$LOG" | grep -c "予算（$((b - 1)) 回）が、次の書き込みとその確認に足りない")" 1
}
boundary "ラベルの作成" setup_label lag_label "label-create" "$(need_of 1 0 0)"
boundary "起票" setup_create lag_create "issue-create" "$(need_of 1 0 1)"
boundary "応答を失った起票（作成者の一覧 12 ページ）" setup_create_lost lag_create_lost "issue-create" "$(need_of 1 0 1)" 12
boundary "更新" setup_update lag_update "issue-update" "$(need_of 1 1 0)"
boundary "緑の close" setup_close lag_close "issue-close" "$(need_of 1 1 0)"
boundary "重複の close" setup_dup lag_dup "issue-close" "$(need_of 1 2 0)"
# 起票の確保量には、応答が失われたときの作成者の一覧と、ラベルが付かなかったときの close とその確認が入っている
# （起票の確保量ちょうどで、作成者の一覧を 12 ページ読み、後始末の close を確かめるまで行う）
cleanup_at_reserve() { # 名前 セットアップ 期待する作成者の一覧の回数 後始末の close のときの N
  local u m b
  CASE="予算の境界: $1"
  SUT=$FULL; $2; run_sut
  read -r u m <<< "$(reserve_line 1)"
  eq "確保量が式どおり" "$m" "$(need_of 1 0 1)"
  b=$((u + m))
  # 後始末の close の確保量は、起票した番号（ラベルが無いので SEEN には無い）も単体取得しうる番号に数える
  local u2 m2
  read -r u2 m2 <<< "$(reserve_line 2)"
  eq "後始末の close の確保量が式どおり（起票した番号を数える）" "$m2" "$(need_of 1 1 0 "$4")"
  at_budget "$b" "$2"
  eq "起票の確保量ちょうど（$b）で、ラベルの付かなかった起票を close する" "$(writes)" "issue-create issue-close"
  eq "作成者の一覧" "$(grep -c '^lookup$' "$STUB/ops")" "$3"
  eq "残さない" "$(open_numbers)" ""
  eq "close を確かめてから終わる" "$(printf '%s\n' "$LOG" | grep -c '起票した Issue にラベルが付かなかった$')" 1
  eq "予算で止まらない" "$(printf '%s\n' "$LOG" | grep -c "予算（$b 回）に達した")" 0
}
cleanup_at_reserve "起票の後始末" setup_orphan 0 5
cleanup_at_reserve "応答を失った起票の後始末（作成者の一覧 12 ページ。応答を失った後に待ちを 1 回使う）" setup_lost_orphan 12 4
# 起票を断られた後は、ほかの書き込みもしない（断られた間に他の起動の Issue が未確認の種別で現れても更新しない。断られた
# 起票は成否が不明なものと同じで、見つかるまで書き込みも終了もしない）。作成者の一覧の分を確保する書き込みは起票だけ
refused_then_update() {
  new completed failure; labeled; echo 'gh: x (HTTP 403)' > "$STUB/fail/issue-create"
  hook issue-create 1 sh "jq '. + [{number: 7, state: \"open\", title: \"t\", body: \"<!-- main-red-issue:123 -->\n$K_U\nx\", repository_url: \"https://api.github.com/repos/o/r\", labels: [{name: \"main-red:123\"}], user: {login: \"github-actions[bot]\", type: \"Bot\"}, created_at: \"2000-01-01T00:00:00Z\"}]' issues.json > x; cat x > issues.json"
}
CASE="予算の境界: 起票を断られた後は更新しない"
SUT=$FULL; refused_then_update; run_sut
eq "書き込みは起票だけで、確かめられずに失敗する" "$RC/$(writes)" "1/issue-create"
eq "確保の見積もりは起票の 1 回だけ" "$(printf '%s\n' "$LOG" | grep -c '^main-red-issue: 予算 [0-9]* 回のうち')" 1

# 書いた後に人が多数の Issue を close すると、次の観測は一覧から消えた番号をすべて単体取得する。確保量はこの起動で見た
# 番号（DONE でないもの）をすべて数えるので、確保量ちょうどの予算で止まらず、1 足りなければ書き込まない
human_closes_rest() { # 緑で 40 件。最初の close の直前に、人が残りの 39 件を close する
  new completed success; managed_issues 1 40
  hook issue-close 1 sh 'jq "map(if .number != 1 then .state = \"closed\" else . end)" issues.json > x; cat x > issues.json'
}
CASE="予算の境界: 書いた後に人が多数を close"
SUT=$FULL; human_closes_rest; run_sut
read -r u m <<< "$(reserve_line 1)"
eq "確保量が式どおり（見た 40 件を数える）" "$m" "$(need_of 1 40 0)"
b=$((u + m))
at_budget "$b" human_closes_rest
eq "予算 $b（ちょうど）で書き込み、消えた番号を取り直して終わる" "$RC/$(writes)/$(open_numbers)" "0/issue-close/"
eq "予算 $b で止まらない" "$(printf '%s\n' "$LOG" | grep -c "予算（$b 回）に達した")" 0
eq "消えた番号を単体取得した" "$([ "$(op_count issue-get)" -ge 40 ] && echo yes)" yes
at_budget $((b - 1)) human_closes_rest
eq "予算 $((b - 1)) では書き込まない" "$(writes)" ""

# 見積もった後に一覧が 1 ページ増えても（待つ間の並行した起票）、確保量は実際の呼び出し回数を下回らない。赤で重複の
# close（直前の確認は残す Issue と対象の 2 件を取得）を、目印の無い同じ bot の Issue 97 件と合わせた 99 件（1 ページ）で
# 見積もった後、直前の確認の前に 2 件増えて 2 ページになり、書いた後は新しい run が現れ（タグを 1 回読む）、close が
# 反映されないまま待ちを使い切る。確保量ちょうどの予算で、書いた後の観測が予算で止まらない
grow_after_reserve() {
  new completed failure; labeled; issue 1; issue 2
  edit ". + [range(1000; 1097) | {number: ., state: \"open\", title: \"t\", body: \"x\", repository_url: \"https://api.github.com/repos/o/r\",
    user: {login: \"github-actions[bot]\", type: \"Bot\"}, labels: [{name: \"main-red:123\"}]}]"
  hook run-list 2 edit '. + [range(2000; 2002) | {number: ., state: "open", title: "t", body: "x", repository_url: "https://api.github.com/repos/o/r", user: {login: "github-actions[bot]", type: "Bot"}, labels: [{name: "main-red:123"}]}]'
  hook issue-close 1 sh 'cat issues.json > list.json; jq "[.[] | select(.number == 2)][0]" issues.json > get-2.json'
  hook issue-close 1 run completed failure
}
CASE="予算の境界: 見積もった後に一覧が 1 ページ増える"
SUT=$FULL; grow_after_reserve; run_sut
read -r u m <<< "$(reserve_line 1)"
eq "確保量が式どおり" "$m" "$(need_of 1 2 0)"
b=$((u + m))
at_budget "$b" grow_after_reserve
eq "予算 $b（ちょうど）で書き込む" "$(writes)" "issue-close"
eq "予算 $b で、増えた一覧の 2 ページ目を直前の確認と観測 5 回で 2 回ずつ読む（読み直しを含む）" "$(list_pages | tr ' ' '\n' | grep -cx 2)" 12
eq "予算 $b で、書いた後の観測が予算で止まらない" "$(printf '%s\n' "$LOG" | grep -c "予算（$b 回）に達した")" 0
eq "予算 $b で、待ちを使い切って確かめられずに失敗する" "$RC/$(printf '%s\n' "$LOG" | grep -c '確かめられなかった')/$(tr '\n' ' ' < "$STUB/sleeps")" "1/1/5 10 20 "
eq "書いた後の呼び出しが確保量以内" "$([ "$(($(rest_calls) - u))" -le "$m" ] && echo yes)" yes
at_budget $((b - 1)) grow_after_reserve
eq "予算 $((b - 1)) では書き込まない" "$(writes)" ""

# 捨てた一覧は、この起動の状態（見た番号・DONE）を変えない。close の後の確かめる観測で、まだ見ていない管理対象の
# Issue 60 件（2000〜2059）が一時的に開き直されて 1 ページ目に並び、2 ページ目を読む前にまとめて閉じられる（読み直しで
# 捨てる）。捨てた一覧で見た番号を次の観測で単体取得しないので、確保量ちょうどの予算で止まらない
reopen_burst() {
  new completed success; issue 1; fill_page 99
  edit ". + [range(2000; 2060) | {number: ., state: \"closed\", title: \"t\", body: \"<!-- main-red-issue:123 -->\n$K_F\nx\", $BOT, labels: [{name: \"main-red:123\"}]}]"
  hook issue-close 1 edit 'map(if .number >= 2000 then .state = "open" else . end)'
  hook issues-page 10 edit 'map(if .number >= 2000 then .state = "closed" else . end)'
}
CASE="捨てた一覧の副作用"
SUT=$FULL; reopen_burst; run_sut
eq "close して終わる" "$RC/$(writes)/$(sed -n 's/^result=//p' "$STUB/out")" "0/issue-close/closed"
eq "捨てた一覧は観測し直す" "$(printf '%s\n' "$LOG" | grep -c '一覧が読んでいる間に変わった')" 1
eq "捨てた一覧で見た番号を単体取得しない" "$(grep -cE 'issues/20[0-5][0-9]( |$)' "$STUB/calls")" 0
read -r u m <<< "$(reserve_line 1)"
b=$((u + m))
at_budget "$b" reopen_burst
eq "確保量ちょうど（$b）で止まらない" "$RC/$(printf '%s\n' "$LOG" | grep -c "予算（$b 回）に達した")" 0/0

# 本文に起動の目印（人が書き写したものを含む）がある行を捨てた一覧で見ても、単体取得の対象にはしない（ラベルを見た事実は、
# ラベルが付かなかった起票と判定しない根拠にだけ使う）。60 件の本文にこの起動の目印を足した版
reopen_burst_marked() {
  new completed success; issue 1; fill_page 99
  edit ". + [range(2000; 2060) | {number: ., state: \"closed\", title: \"t\", body: \"<!-- main-red-issue:123 -->\n$K_F\n<!-- main-red-by:9001-1 -->\nx\", $BOT, labels: [{name: \"main-red:123\"}]}]"
  hook issue-close 1 edit 'map(if .number >= 2000 then .state = "open" else . end)'
  hook issues-page 10 edit 'map(if .number >= 2000 then .state = "closed" else . end)'
}
CASE="捨てた一覧の副作用（起動の目印のある行）"
SUT=$FULL; reopen_burst_marked; run_sut
eq "close して終わる" "$RC/$(writes)/$(sed -n 's/^result=//p' "$STUB/out")" "0/issue-close/closed"
eq "捨てた一覧で見た番号を単体取得しない" "$(grep -cE 'issues/20[0-5][0-9]( |$)' "$STUB/calls")" 0
