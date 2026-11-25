# shellcheck shell=bash disable=SC2016,SC2034,SC2154 # test.sh から読み込み、変数と関数を test.sh と共有する
# 1 回の起動の REST API の呼び出しの予算（API_BUDGET）。最悪の組み合わせでも予算以内で、超えるなら書き込む前に失敗する
eq "予算は 300" "$(grep -c '^API_BUDGET=300$' "$SUT")" 1
managed_issues() { # 番号の始め 件数
  edit "def own(n): {number: n, state: \"open\", title: \"t\", body: \"<!-- main-red-issue:123 -->\\n$K_F\\nx\", $BOT, labels: [{name: \"main-red:123\"}]};
    . + [range($1; $1 + $2) | own(.)]"
}
others_labeled() { # 番号の始め 件数。同じラベルの付いた、管理対象でない Issue（ラベルの一覧のページを増やす）
  edit ". + [range($1; $1 + $2) | {number: ., state: \"open\", title: \"t\", body: \"x\", repository_url: \"https://api.github.com/repos/o/r\",
    user: {login: \"someone\", type: \"User\"}, labels: [{name: \"main-red:123\"}]}]"
}
within() { # 名前
  eq "$1: 予算以内（$(rest_calls) 回）" "$([ "$(rest_calls)" -le 300 ] && echo yes)" yes
}
# README の例の回数
new queued ""; T_ID=1000 T_NUM=4; issue 1
check "未完了で何も書き込んでいない" 0 pending; eq "REST" "$(rest_calls)" 3
new completed failure; labeled; issue 1
check "Issue が 1 件の赤" 0 already-open; eq "REST" "$(rest_calls)" 5
new completed success; managed_issues 1 20
check "緑で 20 件（ラベルの一覧 1 ページ）" 0 closed; eq "REST" "$(rest_calls)" 244
# 緑で 20 件を close する（書き込みの上限ちょうど）。ラベルの一覧は 2 ページ
new completed success; managed_issues 1 20; others_labeled 1000 150
check "緑で 20 件と、ラベルの一覧 2 ページ" 0 closed; eq "close" "$(op_count issue-close)" 20; within "20 件"; eq "REST" "$(rest_calls)" 285
new completed success; managed_issues 1 20; others_labeled 1000 250
check "ラベルの一覧が 3 ページなら、20 件は予算に届いて書き込む前に失敗" 1 ""; within "3 ページ"
eq "最後の書き込みの後に観測している" "$(grep -E '^(issue-close|run-list|run-get|issues-page|issue-get)$' "$STUB/ops" | tail -n 1 | grep -cv issue-close)" 1
# さらに待ち 3 回（読み取りの失敗）と、close の反映の遅れ
new completed success; managed_issues 1 20; others_labeled 1000 150
printf 'pass\npass\npass\ngh: x (HTTP 502)\ngh: x (HTTP 502)\n' > "$STUB/fail/run-list"; echo 'gh: x (HTTP 502)' > "$STUB/fail/issues-page"
hook issue-close 20 sh 'jq "[.[] | select(.number == 20)][0]" issues.json > get-20.json'; hook run-list 44 hide get-20.json
check "20 件・待ち 3 回・反映の遅れ" 0 closed; within "20 件と待ち"
# 赤で、応答を失った起票を作成者の一覧から探す（毎回 10 ページ）。見つからないまま失敗しても予算以内
new completed failure; labeled; others_labeled 1000 150; echo lost > "$STUB/fail/issue-create"; hook issue-create 1 sh 'echo "[]" > creator.json'
hook lookup 1 sh "jq '. + [range(5000; 6100) | {number: ., state: \"closed\", title: \"t\", body: \"x\", repository_url: \"https://api.github.com/repos/o/r\", labels: [], user: {login: \"github-actions[bot]\", type: \"Bot\"}, created_at: (now | todate)}]' issues.json > x; cat x > issues.json; rm -f creator.json"
check "作成者の一覧を毎回 10 ページ読んで失敗" 1 ""; one_create; within "作成者の一覧"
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
