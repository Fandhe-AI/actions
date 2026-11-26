# shellcheck shell=bash disable=SC2016,SC2034,SC2154 # test.sh から読み込み、変数と関数を test.sh と共有する
# 応答を受け取れなかった起票を、起票した通知が見つけるための手がかり（本文の起票元の目印と、作成者の一覧）

# --- 更新は起票元の目印を残す（別の通知が先に失敗へ更新しても、起票した通知が見つけられる）
bymark() { last .body | grep -o 'main-red-by:[^ ]*' | tr '\n' ' '; }
new completed failure; labeled
issue 1 "| .body = \"<!-- main-red-issue:123 -->\\n$K_U\\n<!-- main-red-by:777-1 -->\\n<!-- main-red-by:778-2 -->\\n<!-- main-red-by:x-1 -->\\n<!-- main-red-by:1-1-1 -->\\nx\""
check "更新は起票元の目印を残す" 0 updated
eq "目印" "$(bymark)" "main-red-by:777-1 main-red-by:778-2 "
eq "本文" "$(last .body | sed -n 1,5p)" '<!-- main-red-issue:123 -->
<!-- main-red-kind:failure -->
<!-- main-red-by:777-1 -->
<!-- main-red-by:778-2 -->
`main` の最新の実行が**失敗**しました。'
new completed failure; labeled; issue 1 "| .body = \"<!-- main-red-issue:123 -->\\n$K_U\\n<!-- main-red-by:777-1 -->\""
hook issue-get 2 edit 'map(.body |= sub("<!-- main-red-by:777-1 -->"; "<!-- main-red-by:777-1 -->\n<!-- main-red-by:999-1 -->"))'
check "更新の直前に先頭のメタデータの目印が増えたら、判定し直して両方を残す" 0 updated; eq "目印" "$(bymark)" "main-red-by:777-1 main-red-by:999-1 "
eq "1 回" "$(op_count issue-update)" 1

# 起票した通知の応答が失われ、見つける前に別の通知が失敗に更新する組み合わせは、並行のテスト（cases-parallel.inc）で確かめる

# --- 作成者の一覧はページを追う
bot_issues() { # 番号の始め 件数 作成時刻
  edit ". + [range($1; $1 + $2) | {number: ., state: \"closed\", title: \"t\", body: \"x\", repository_url: \"https://api.github.com/repos/o/r\",
    labels: [], user: {login: \"github-actions[bot]\", type: \"Bot\"}, created_at: \"$3\"}]"
}
pages() { grep -F 'state=all' "$STUB/calls" | grep -oE -- '-F page=[0-9]+' | sed 's/^-F //' | tr '\n' ' '; }
# 起票の後に、同じ bot の別の workflow が 150 件作った（この起動の起票は 2 ページ目）
new completed failure; labeled; echo lost > "$STUB/fail/issue-create"; hook issue-create 1 sh 'echo "[]" > list.json'
hook lookup 1 sh "jq '. + [range(100; 250) | {number: ., state: \"closed\", title: \"t\", body: \"x\", repository_url: \"https://api.github.com/repos/o/r\", labels: [], user: {login: \"github-actions[bot]\", type: \"Bot\"}, created_at: (now | todate)}]' issues.json > x; cat x > issues.json"
check "2 ページ目の起票を見つける" 0 opened; one_create; eq "ページ" "$(pages)" "page=1 page=2 "
# 古い Issue に届いたら、それ以上読まない
new completed failure; labeled; bot_issues 100 300 2020-01-02T00:00:00Z; echo lost > "$STUB/fail/issue-create"; hook issue-create 1 sh 'echo "[]" > list.json; jq "." issues.json > creator.json'
hook lookup 3 hide creator.json
check "通知の前に作られた Issue に届いたら読み終える" 0 opened; one_create; eq "ページ" "$(pages)" "page=1 page=1 page=1 "
# 通知の開始の 10 分前より前（ここでは 1 時間前）に作られた Issue に届いたら読み終える
new completed failure; labeled; edit '. + [range(100; 400) | {number: ., state: "closed", title: "t", body: "x", repository_url: "https://api.github.com/repos/o/r",
  labels: [], user: {login: "github-actions[bot]", type: "Bot"}, created_at: (now - 3600 | todate)}]'
echo lost > "$STUB/fail/issue-create"; hook issue-create 1 sh 'echo "[]" > list.json; jq "." issues.json > creator.json'; hook lookup 2 hide creator.json
check "1 時間前の Issue に届いたら読み終える" 0 opened; one_create; eq "ページ" "$(pages)" "page=1 page=1 "
# 一覧の終わり（100 件未満のページ）に届いたら読み終える
# （通知の開始の 1 分前に、同じ bot の別の workflow が 150 件作っていた。開始の 10 分前より新しいので読み続ける）
new completed failure; labeled; edit '. + [range(100; 250) | {number: ., state: "closed", title: "t", body: "x", repository_url: "https://api.github.com/repos/o/r",
  labels: [], user: {login: "github-actions[bot]", type: "Bot"}, created_at: (now - 60 | todate)}]'; echo lost > "$STUB/fail/issue-create"
hook issue-create 1 sh 'echo "[]" > list.json; jq "." issues.json > creator.json'; hook lookup 3 hide creator.json
check "一覧の終わりに届いたら読み終える" 0 opened; one_create; eq "ページ（3 回目の呼び出しから遅れが解け、起票は 1 ページ目の先頭）" "$(pages)" "page=1 page=2 page=1 "
# 上限（10 ページ）まで読んでも通知の前に届かなければ、確かめられないので失敗する
new completed failure; labeled; echo lost > "$STUB/fail/issue-create"; hook issue-create 1 sh 'echo "[]" > list.json'
hook lookup 1 sh "jq '. + [range(100; 1201) | {number: ., state: \"closed\", title: \"t\", body: \"x\", repository_url: \"https://api.github.com/repos/o/r\", labels: [], user: {login: \"github-actions[bot]\", type: \"Bot\"}, created_at: (now | todate)}]' issues.json > x; cat x > issues.json"
check "10 ページで届かなければ失敗" 1 ""; one_create
eq "1 回の観測で 10 ページ（起票の後の 3 回と最後の観測）" "$(pages | tr ' ' '\n' | grep -c 'page=10$')" 4
eq "11 ページ目は読まない" "$(pages | tr ' ' '\n' | grep -c 'page=11$')" 0
eq "理由を出す" "$(printf '%s\n' "$LOG" | grep -c '10 ページ読んでも')" 4
new completed failure; labeled; echo lost > "$STUB/fail/issue-create"; hook lookup 1 sh 'jq "map(.created_at = \"yesterday\")" issues.json > creator.json'
check "作成時刻を読めない" 1 ""; one_create; eq "close しない" "$(op_count issue-close)" 0

# --- gh api の呼び出しの表: 一覧を読むものは、ページを指定して読み切るまで追うものだけ（--paginate は使わない。回数を数えるため）
CASE="gh api の呼び出し"; LOG=""; RC=-
eq "一覧の呼び出し" "$(grep -oE 'gh_try api -X GET( --paginate)? "repos/\$\{GH_REPO\}/issues"' "$SUT" | sort | tr '\n' ';')" \
  'gh_try api -X GET "repos/${GH_REPO}/issues";gh_try api -X GET "repos/${GH_REPO}/issues";gh_try api -X GET "repos/${GH_REPO}/issues";'
# ラベルの一覧（読み切りと読み直し）と作成者の一覧
eq "一覧はどれもページを指定する" "$(grep -A1 'gh_try api -X GET "repos/${GH_REPO}/issues"' "$SUT" | grep -c -- '-F "page=${page}"')" 3
eq "一覧はどれも作成者で絞る（人が付けたラベルや作った Issue でページが増えない）" "$(grep -A1 'gh_try api -X GET "repos/${GH_REPO}/issues"' "$SUT" | grep -c -- '-f "creator=github-actions\[bot\]"')" 3
eq "--paginate を使わない" "$(grep -c -- '--paginate' "$SUT")" 0
eq "run の一覧は最新の 1 件だけ" "$(grep -c -- '--limit 1 \\$' "$SUT")" 1
