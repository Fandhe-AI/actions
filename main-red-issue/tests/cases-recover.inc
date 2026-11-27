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
# 上限（12 ページ）まで読んでも通知の前に届かなければ、確かめられないので失敗する
new completed failure; labeled; echo lost > "$STUB/fail/issue-create"; hook issue-create 1 sh 'echo "[]" > list.json'
hook lookup 1 sh "jq '. + [range(100; 1201) | {number: ., state: \"closed\", title: \"t\", body: \"x\", repository_url: \"https://api.github.com/repos/o/r\", labels: [], user: {login: \"github-actions[bot]\", type: \"Bot\"}, created_at: (now | todate)}]' issues.json > x; cat x > issues.json"
check "12 ページで届かなければ失敗" 1 ""; one_create
eq "1 回の観測で 12 ページ（起票の後の 3 回と最後の観測）" "$(pages | tr ' ' '\n' | grep -c 'page=12$')" 4
eq "13 ページ目は読まない" "$(pages | tr ' ' '\n' | grep -c 'page=13$')" 0
eq "理由を出す" "$(printf '%s\n' "$LOG" | grep -c '12 ページ読んでも')" 4
eq "1 回の観測で、1 ページの件数を 100 から 1 件ずつ減らして読む（前の回と重ねる）" \
  "$(grep -F 'state=all' "$STUB/calls" | head -n 12 | grep -oE -- '-F per_page=[0-9]+ -F page=[0-9]+' | sed 's/-F per_page=//; s/ -F page=/@/' | tr '\n' ' ')" \
  "100@1 99@2 98@3 97@4 96@5 95@6 94@7 93@8 92@9 91@10 90@11 89@12 "
new completed failure; labeled; echo lost > "$STUB/fail/issue-create"; hook lookup 1 sh 'jq "map(.created_at = \"yesterday\")" issues.json > creator.json'
check "作成時刻を読めない" 1 ""; one_create; eq "close しない" "$(op_count issue-close)" 0

# --- 作成者の一覧が読んでいる間に縮む・増える。縮むのは Issue の削除・転送のときだけで、先頭には同じ bot の別の workflow の
# Issue が増えることが多い。起票は断られたように見えて行われ（lost403）、ラベルの一覧は遅れて起票を返さない（作成者の一覧で
# 見つけられなくても同じ起動では起票し直さず、待って探し、見つからなければ失敗する）。作成者の一覧の先頭には、起票より新しい
# 同じ bot の Issue（5000 から）が並ぶ
young() { # 番号の始め 件数 [起票からの秒数（既定 3600）]。作成者の一覧で起票より前（新しい側）に並ぶ、同じ bot の閉じた Issue
  echo ". + [range($1; $1 + $2) | {number: ., state: \"closed\", title: \"t\", body: \"x\", repository_url: \"https://api.github.com/repos/o/r\",
    labels: [], user: {login: \"github-actions[bot]\", type: \"Bot\"}, created_at: (now + ${3:-3600} | todate)}]"
}
drop() { echo "map(select(.number < $1 or .number > $2))"; } # 番号の範囲を消す（削除・転送）
lookup_setup() { # 起票より新しい Issue の件数（起票はその位置。0 から数える）
  new completed failure; labeled; echo lost403 > "$STUB/fail/issue-create"
  hook issue-create 1 sh "echo '[]' > list.json; jq '$(young 5000 "$1")' issues.json > x; cat x > issues.json"
}
on_page() { # ページ jq の式。作成者の一覧のそのページを初めて読む直前に 1 度だけ、Issue を変える（hook/lookup は毎回動く）
  printf 'if [ ! -e on-page.%s ] && tail -n 1 calls | grep -qF -- " -F page=%s --jq "; then : > on-page.%s; bash %q edit %q; fi\n' \
    "$1" "$1" "$1" "$ROOT/state.sh" "$2" >> "$STUB/hook/lookup"
}
shrunk() { printf '%s\n' "$LOG" | grep -c '作成者の一覧で、前の回の最後の Issue を次の回で確かめられなかった'; }
lookup_ok() { # ページの並び つながりを確かめられなかった回数 待ち
  one_create; eq "ページ" "$(pages)" "$1"; eq "つながりを確かめられなかった回数" "$(shrunk)" "$2"; eq "待ち" "$(tr '\n' ' ' < "$STUB/sleeps")" "$3"
  # つながりを確かめられなかった観測は、「まだ無い」で終えない（観測し直す）
  if [ "$2" != 0 ]; then
    eq "「まだ無い」で終えない" "$(printf '%s\n' "$LOG" | grep -c 'この起動の起票がまだ無い$')" 0
    eq "観測し直す" "$(printf '%s\n' "$LOG" | grep -c 'つながりを確かめられないまま、この起動の起票が見つからない')" "$2"
  fi
}
# 縮む: 起票（101 件目）が、1 回目の範囲（1〜100 件目）へ移る。2 回目は 1 回目の最後（100 件目）から読むので、2 件減ると
# 起票は 99 件目になり、1 回目の最後も 2 回目に無い。縮んだとして観測し直して見つける（縮みの検査が無いと、この観測を
# 「まだ無い」で終え、待ってから次の観測で見つける）
lookup_setup 100; on_page 2 "$(drop 5050 5051)"
check "作成者の一覧が縮み、起票が 1 回目の範囲へ移る" 0 opened; lookup_ok "page=1 page=2 page=1 " 1 "5 10 "
# 縮む: 2 回目と 3 回目の間に、重なり（2 件）を超えて 5 件減る（起票は 201 件目から 196 件目へ）
lookup_setup 200; on_page 3 "$(drop 5100 5104)"
check "作成者の一覧が縮み、起票が 2 回目の範囲へ移る" 0 opened; lookup_ok "page=1 page=2 page=3 page=1 page=2 " 1 "5 10 "
# 縮む: 重なりの中で減っただけなら（2 回目と 3 回目の間に 1 件）、前の回の最後は次の回にあり、起票も次の回にある
lookup_setup 200; on_page 3 "$(drop 5100 5100)"
check "作成者の一覧が重なりの中で縮む" 0 opened; lookup_ok "page=1 page=2 page=3 " 0 "5 "
# 増える: 先頭に 50 件増えても、前の回の最後は次の回の中で後ろへずれるだけ。読み直しも観測のやり直しもしない
lookup_setup 250; on_page 2 "$(young 6000 50 7200)"
check "作成者の一覧の先頭に増える" 0 opened; lookup_ok "page=1 page=2 page=3 page=4 " 0 "5 "
lookup_setup 300; on_page 3 "$(young 6000 3 7200)"
check "作成者の一覧の先頭に、2 回目と 3 回目の間に増える" 0 opened; lookup_ok "page=1 page=2 page=3 page=4 " 0 "5 "
# 縮みと増えが同時: 3 件減って 1 件増える（差し引き 2 件減り、起票は 1 回目の範囲へ移る）
lookup_setup 100; on_page 2 "$(drop 5050 5052) | $(young 6000 1 7200)"
check "作成者の一覧が縮みと増えで差し引き縮む" 0 opened; lookup_ok "page=1 page=2 page=1 " 1 "5 10 "
# 縮みと増えが同時: 1 回目の範囲で 2 件減って 2 件増える（差し引き 0）、2 件減って 5 件増える（差し引き 3 件増える）
lookup_setup 250; on_page 2 "$(drop 5240 5241) | $(young 6000 2 7200)"
check "作成者の一覧が縮みと増えで差し引き 0" 0 opened; lookup_ok "page=1 page=2 page=3 " 0 "5 "
lookup_setup 250; on_page 2 "$(drop 5240 5241) | $(young 6000 5 7200)"
check "作成者の一覧が縮みと増えで差し引き増える" 0 opened; lookup_ok "page=1 page=2 page=3 " 0 "5 "
# 境界の Issue（1 回目の最後。301 件のうち 100 件目）そのものが消えても、つながりを確かめられなかったことを記録したうえで、
# 後ろの回で起票（301 件目。消えた後は 300 件目で、4 回目の 292〜388 件目にある）を同じ観測で見つける
lookup_setup 300; on_page 2 "$(drop 5200 5200)"
check "境界の Issue が消えても、後ろの回の起票を同じ観測で見つける" 0 opened; one_create
eq "ページ" "$(pages)" "page=1 page=2 page=3 page=4 "; eq "つながりを確かめられなかった回数" "$(shrunk)" 1; eq "待ち" "$(tr '\n' ' ' < "$STUB/sleeps")" "5 "
# つながりを一度確かめられなければ、後ろの回でつながりを確かめられても、その観測を「まだ無い」で終えない。1 回目の観測では
# 起票の反映が遅れて一覧に無く（300 件の同じ bot の Issue だけ）、2 回目の前に境界の Issue（1 回目の最後。5200）が消える。
# 3 回目・4 回目の前の回の最後は次の回にあり、4 回目で一覧の終わりに届くが、観測し直し、2 回目の観測で起票を見つける
new completed failure; labeled; echo lost403 > "$STUB/fail/issue-create"
hook issue-create 1 sh "echo '[]' > list.json; jq '$(young 5000 300)' issues.json > x; cat x > issues.json; cp issues.json creator.json"
hook lookup 2 sh "for f in creator.json issues.json; do jq '$(drop 5200 5200)' \$f > x; cat x > \$f; done"
hook lookup 5 hide creator.json
check "つながりを確かめられなかった後に、後ろの回でつながりを確かめても「まだ無い」で終えない" 0 opened
lookup_ok "page=1 page=2 page=3 page=4 page=1 page=2 page=3 page=4 " 1 "5 10 "
# つながりを確かめられなくても読み続け、見つけた起票を使う（起票は 601 件目。2 回目の前に 1 回目の範囲で 2 件減る）
lookup_setup 600; on_page 2 "$(drop 5502 5503)"
check "つながりを確かめられなくても、後ろの回で起票を見つける" 0 opened; one_create
eq "ページ" "$(pages)" "page=1 page=2 page=3 page=4 page=5 page=6 page=7 "; eq "つながりを確かめられなかった回数" "$(shrunk)" 1
# 1 回の観測で読むのは先頭から 1,068 件まで（11 回目は 1 ページ 90 件の 11 ページ目で 901〜990 件目、12 回目は 1 ページ 89 件の
# 12 ページ目で 980〜1,068 件目）。#308 より前の 1,000 件の範囲（911〜1,000 件目）も届く
for k in 910:11 989:11 990:12 999:12 1067:12; do
  lookup_setup "${k%:*}"
  check "作成者の一覧の $((${k%:*} + 1)) 件目の起票を見つける" 0 opened; one_create; eq "${k#*:} 回目で見つける" "$(pages | tr ' ' '\n' | grep -c .)" "${k#*:}"
done
lookup_setup 1068
check "作成者の一覧の 1069 件目の起票には届かない" 1 ""; one_create; eq "理由を出す" "$(printf '%s\n' "$LOG" | grep -c '12 ページ読んでも')" 4

# --- gh api の呼び出しの表: 一覧を読むものは、ページを指定して読み切るまで追うものだけ（--paginate は使わない。回数を数えるため）
CASE="gh api の呼び出し"; LOG=""; RC=-
eq "一覧の呼び出し" "$(grep -oE 'gh_try api -X GET( --paginate)? "repos/\$\{GH_REPO\}/issues"' "$SUT" | sort | tr '\n' ';')" \
  'gh_try api -X GET "repos/${GH_REPO}/issues";gh_try api -X GET "repos/${GH_REPO}/issues";gh_try api -X GET "repos/${GH_REPO}/issues";'
# ラベルの一覧（読み切りと読み直し）と作成者の一覧
eq "一覧はどれもページを指定する" "$(grep -A1 'gh_try api -X GET "repos/${GH_REPO}/issues"' "$SUT" | grep -c -- '-F "page=${page}"')" 3
eq "一覧はどれも作成者で絞る（人が付けたラベルや作った Issue でページが増えない）" "$(grep -A1 'gh_try api -X GET "repos/${GH_REPO}/issues"' "$SUT" | grep -c -- '-f "creator=github-actions\[bot\]"')" 3
eq "--paginate を使わない" "$(grep -c -- '--paginate' "$SUT")" 0
eq "run の一覧は最新の 1 件だけ" "$(grep -c -- '--limit 1 \\$' "$SUT")" 1
