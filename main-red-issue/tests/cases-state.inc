# shellcheck shell=bash disable=SC2034,SC2154 # test.sh から読み込み、変数と関数を test.sh と共有する
# 起動中に覚えた状態を、どの分岐でも同じように見ること（応答を受け取った書き込み・見たラベル・断られた書き込み・上限）と、境界値

# --- ラベルを一度でも見た起票は、後で外されても close しない（どこで見たかによらない）
untouched() { # 残る open な Issue
  one_create; eq "触らない" "$(open_numbers) $(op_count issue-close)" "$1 0"
  # ラベルの付かなかった起票とはみなさない（失敗するなら、待ってから「目標の状態にできなかった」で）
  eq "ラベルなしとみなさない" "$(printf '%s\n' "$LOG" | grep -c 'ラベルが付かなかった$')" 0
}
new completed failure; labeled; hook run-list 3 edit 'map(.labels = [])'
check "起票の応答でラベルを見た後に外される" 1 ""; untouched 1
new completed failure; labeled; echo lost > "$STUB/fail/issue-create"; hook issues-page 3 edit 'map(.labels = [])'
check "作成者の一覧でラベルを見た後に外される" 1 ""; untouched 1
new completed failure; labeled; echo lost > "$STUB/fail/issue-create"
hook lookup 1 sh 'jq "map(.labels = [])" issues.json > creator.json'; hook issue-get 1 edit 'map(.labels = [])'
check "ラベルの一覧でラベルを見た後に外される" 1 ""; untouched 1
new completed failure; labeled; echo lost > "$STUB/fail/issue-create"; hook issue-create 1 other 40 failure
hook lookup 1 sh 'jq "map(.labels = [])" issues.json > creator.json; jq "map(select(.number == 40))" issues.json > list.json'
hook run-list 4 edit 'map(if .number == 41 then .labels = [] else . end)'
check "単体取得でラベルを見た後に外される" 0 already-open; untouched "40 41"
new completed failure; labeled; : > "$STUB/drop-label"; hook run-list 4 edit 'map(.labels = [{name: "main-red:123"}])'; hook run-list 5 edit 'map(.labels = [])'
check "付いていなかったラベルを人が付けて外す" 1 ""; untouched 1
for seen in none lost; do
  new completed failure; labeled; : > "$STUB/drop-label"; [ "$seen" = none ] || echo lost > "$STUB/fail/issue-create"
  check "ラベルを一度も見ていなければ close する（${seen}）" 1 ""; one_create; eq "close" "$(open_numbers) $(op_count issue-close)" " 1"
done

new completed failure; labeled; : > "$STUB/drop-label"; : > "$STUB/ignore-filter"
check "一覧の絞り込みが効かなくても、ラベルを見たことにしない" 1 ""; one_create; eq "close" "$(open_numbers) $(op_count issue-close)" " 1"
new completed failure; labeled; echo lost > "$STUB/fail/issue-create"; hook lookup 1 sh 'jq "map(.number = \"1x\")" issues.json > creator.json; echo "[]" > list.json'
check "作成者の一覧の番号を読めない" 1 ""; one_create; eq "理由を出す" "$(printf '%s\n' "$LOG" | grep -c '作成者の一覧の番号を読めない')" 4

# --- 応答を受け取った close は、観測で open に見えても、どの分岐でも再送も終了もしない
stuck() { eq "再送しない" "$(op_count issue-close)" 1; eq "待つ" "$(tr '\n' ' ' < "$STUB/sleeps")" "5 10 20 "; }
# 応答の後の状態を、close の前の内容のまま見せる（反映の遅れ）
freeze() { hook issue-close 1 sh "jq '[.[] | select(.number == $1)][0]' issues.json > get-$1.json"; }
new completed failure; labeled; : > "$STUB/drop-label"; freeze 1
check "ラベルなし起票の close が反映されない" 1 ""; stuck
new completed failure; labeled; : > "$STUB/drop-label"; freeze 1; hook run-list 6 hide get-1.json
check "ラベルなし起票の close が遅れて反映される" 1 ""; eq "1 回" "$(op_count issue-close)" 1
eq "理由を出す" "$(printf '%s\n' "$LOG" | grep -c 'ラベルが付かなかった$')" 1
new completed failure; labeled; : > "$STUB/drop-label"; hook run-list 5 edit 'map(.state = "open")'
check "close したラベルなし起票を人が開き直す" 1 ""; stuck
new completed failure; labeled; : > "$STUB/drop-label"; freeze 1; hook run-list 5 run completed success
check "ラベルなし起票の close が反映されないまま緑になる" 1 ""; stuck
new completed failure; labeled; : > "$STUB/drop-label"; freeze 1; hook run-list 5 run queued
check "ラベルなし起票の close が反映されないまま未完了になる" 1 ""; stuck
new completed success; issue 1; freeze 1
check "緑の close が反映されない" 1 ""; stuck
new completed success; issue 1; freeze 1; hook run-list 3 run completed failure; echo issue-create > "$STUB/allow"
check "close した Issue が open に見えたまま赤になっても、起票済みとみなさない" 1 ""; stuck; eq "起票" "$(op_count issue-create)" 0
new completed success; issue 1; freeze 1; hook run-list 3 run completed failure; hook run-list 4 hide get-1.json
check "close が反映されたら、赤なら起票し直す" 0 opened; eq "open" "$(open_numbers)" 2
new completed failure; labeled; issue 1; issue 2; freeze 2
check "重複の close が反映されない" 1 ""; stuck
new completed failure; labeled; issue 1; issue 2; freeze 2; hook run-list 3 run completed success; echo issue-close > "$STUB/allow"
check "重複の close が反映されないまま緑になっても、close を再送しない" 1 ""; stuck
new completed failure; labeled; issue 1; issue 2; hook run-list 3 edit 'map(if .number == 2 then .state = "open" else . end)'
check "close した重複を人が開き直す" 1 ""; stuck

# --- 応答を受け取った更新・ラベル作成・起票も同じ
new completed failure; labeled; issue 1 "$unv"; hook run-list 3 edit 'map(.body |= sub("<!-- main-red-kind:failure -->\n"; ""))'
check "更新した後に人が種別の目印を外す" 1 ""; eq "再送しない" "$(op_count issue-update)" 1
new completed failure; labeled; issue 1 "$unv"; hook issue-update 1 sh 'jq ".[0]" issues.json > get-1.json'; hook run-list 3 run completed cancelled
check "更新が反映されないまま未検証になる" 1 ""; eq "再送しない" "$(op_count issue-update)" 1
new completed failure; printf 'pass\npass\n' > "$STUB/fail/label-get"; yes 'gh: Not Found (HTTP 404)' | head -n 10 >> "$STUB/fail/label-get"
check "作ったラベルが現れないまま、作り直さない" 1 ""; eq "1 回" "$(op_count label-create)" 1; eq "待つ" "$(tr '\n' ' ' < "$STUB/sleeps")" "5 10 20 "

# --- 断られた書き込みは、種類によらず後回しにして順に試す
new completed failure; labeled; : > "$STUB/drop-label"; hook issue-create 1 other 40 failure; hook issue-create 1 other 60 failure; echo 'gh: x (HTTP 403)' > "$STUB/fail/issue-close"
check "ラベルなし起票の close を断られたら、重複の close を先に行う" 0 already-open; eq "open" "$(open_numbers)" 40; eq "3 回" "$(op_count issue-close)" 3
new completed failure; labeled; issue 1 "$unv"; echo 'gh: x (HTTP 403)' > "$STUB/fail/issue-update"; issue 2
check "更新を断られても、重複の close を先に行わない" 0 updated; eq "並び" "$(writes)" "issue-update issue-update issue-close"

# --- 種別 × run の結果（Issue が 1 件のとき）
kind_case() { # 種別 run の結果 期待する result 期待する書き込み
  local body='<!-- main-red-issue:123 -->'
  case $1 in
    failure) body="$body\\n$K_F" ;;
    unverified) body="$body\\n$K_U" ;;
    both) body="$body\\n$K_U\\n$K_F" ;;
  esac
  new completed "$2"; labeled; issue 1 "| .body = \"$body\""
  check "種別 $1 × $2" 0 "$3"; eq "書き込み" "$(writes)" "${4:-}"
}
for c in cancelled timed_out neutral; do for k in failure unverified both none; do kind_case "$k" "$c" already-open; done; done
for k in failure both; do kind_case "$k" failure already-open; done
for k in unverified none; do kind_case "$k" failure updated issue-update; done
for k in failure unverified both none; do kind_case "$k" success closed issue-close; done

# --- 待ちの回数（0〜3 回は続け、4 回目は失敗）
expected=("" "5 " "5 10 " "5 10 20 ")
for k in 0 1 2 3; do
  new completed success; issue 1; { [ "$k" = 0 ] || yes 'gh: x (HTTP 502)' | head -n "$k"; } > "$STUB/fail/run-list"; : > "$STUB/sleeps"
  check "待ち $k 回" 0 closed; eq "待ち" "$(tr '\n' ' ' < "$STUB/sleeps")" "${expected[$k]}"
done
new completed success; issue 1; yes 'gh: x (HTTP 502)' | head -n 4 > "$STUB/fail/run-list"
check "待ち 4 回目は失敗" 1 ""; no_write

# --- 書き込みの上限（送った回数。上限に達した後も観測し、目標を満たせば正常に終わる）
eq "上限は 20" "$(grep -c '^MAX_WRITES=20$' "$SUT")" 1
FULL=$SUT
mkdir -p "$ROOT/small" || exit 2
sed 's/^MAX_WRITES=20$/MAX_WRITES=3/' "$SUT" > "$ROOT/small/main-red-issue.sh" || exit 2
limit_case() { # 上限 run の結果 件数 終了コード result 残る open の件数 書き込みの数
  new completed "$2"; labeled
  local i
  for ((i = 1; i <= $3; i++)); do issue "$i"; done # macOS の seq 1 0 は 1 と 0 を出す
  check "上限 $1 件: $2 で $3 件" "$4" "$5"
  eq "open" "$(count '.state == "open"')" "$6"; eq "書き込み" "$(writes | wc -w | tr -d ' ')" "$7"
  if [ "$4" = 1 ]; then eq "理由を出す" "$(printf '%s\n' "$LOG" | grep -c "上限（$1 回）に達した$")" 1; fi
}
SUT=$ROOT/small/main-red-issue.sh
limit_case 3 success 0 0 nothing-to-close 0 0
limit_case 3 success 1 0 closed 0 1
limit_case 3 success 2 0 closed 0 2
limit_case 3 success 3 0 closed 0 3
limit_case 3 success 4 1 "" 1 3
limit_case 3 failure 1 0 already-open 1 0
limit_case 3 failure 2 0 already-open 1 1
limit_case 3 failure 4 0 already-open 1 3
limit_case 3 failure 5 1 "" 2 3
# 起票は、ラベルが付かなかったときの close の分を上限に残す（上限 3 なら、3 回目の書き込みでは起票しない）。先に書き込みを
# 使うのは、断られたラベルの作成（断られた間に、ほかの通知がラベルを作る）
new completed failure; echo 'gh: x (HTTP 403)' > "$STUB/fail/label-create"; hook label-create 1 label
check "上限の 2 つ手前までなら起票する" 0 opened; eq "書き込み" "$(writes)" "label-create issue-create"
new completed failure; printf 'gh: x (HTTP 403)\n%.0s' 1 2 > "$STUB/fail/label-create"; hook label-create 2 label
check "上限の 1 つ手前では起票しない" 1 ""; eq "書き込み" "$(writes)" "label-create label-create"
eq "理由を出す" "$(printf '%s\n' "$LOG" | grep -c '起票とその後始末の分が残っていない$')" 1
new completed failure; : > "$STUB/drop-label"; echo 'gh: x (HTTP 403)' > "$STUB/fail/label-create"; hook label-create 1 label
check "上限の 2 つ手前の起票にラベルが付かなくても、上限の中で close できる" 1 ""; eq "書き込み" "$(writes)" "label-create issue-create issue-close"
eq "残さない" "$(open_numbers)" ""
new completed success; issue 1; printf 'gh: x (HTTP 403)\n%.0s' 1 2 3 4 > "$STUB/fail/issue-close"
check "断られた書き込みも上限に数える" 1 ""; eq "3 回" "$(op_count issue-close)" 3; eq "理由を出す" "$(printf '%s\n' "$LOG" | grep -c '上限（3 回）に達した$')" 1
new completed success; issue 1; issue 2; printf 'gh: x (HTTP 502)\npass\ngh: x (HTTP 502)\npass\n' > "$STUB/fail/issue-close"
check "応答の無い書き込みも上限に数える" 1 ""; eq "3 回" "$(op_count issue-close)" 3; eq "理由を出す" "$(printf '%s\n' "$LOG" | grep -c '上限（3 回）に達した$')" 1
new completed success; issue 1; issue 2; issue 3; hook issue-close 3 sh 'jq ".[2]" issues.json > get-3.json'; hook run-list 9 hide get-3.json
check "上限に達した後も、反映を待って正常に終わる" 0 closed
new completed success; issue 1; issue 2; issue 3; hook issue-close 3 run queued
check "上限に達した後に未完了になる" 0 pending
SUT=$FULL
# 実際の上限での件数。観測の回数が件数の 2 乗で増え、macOS では時間がかかるので Linux だけで流す。書き込みの上限だけを
# 見るため、API の呼び出しの予算を広げた版で流す（予算との組み合わせは cases-budget.inc）
sed 's/^API_BUDGET=300$/API_BUDGET=100000/' "$SUT" > "$ROOT/small/wide.sh" || exit 2
SUT=$ROOT/small/wide.sh
if [ "$(uname -s)" != Darwin ]; then
  limit_case 20 success 19 0 closed 0 19
  limit_case 20 success 20 0 closed 0 20
  limit_case 20 success 21 1 "" 1 20
  limit_case 20 failure 21 0 already-open 1 20
  limit_case 20 failure 22 1 "" 2 20
fi
SUT=$FULL

# --- README の「残る競合」と「API の呼び出し」
next_run() { NRUN=$((NRUN + 1)); : > "$STUB/sleeps"; }
new completed failure; labeled; echo lost > "$STUB/fail/issue-create"; hook issue-create 1 sh 'echo "[]" > creator.json; echo "[]" > list.json'
check "応答を失った起票が、終わった後に現れる（1 回目）" 1 ""; state hide list.json; state hide creator.json; mv "$STUB/hook" "$STUB/hook.off"; next_run
check "ラベルがあれば次の起動が管理する" 0 already-open; no_write
new completed failure; labeled; : > "$STUB/drop-label"; echo lost > "$STUB/fail/issue-create"; hook issue-create 1 sh 'echo "[]" > creator.json'
check "応答を失ったラベルなし起票が、終わった後に現れる（1 回目）" 1 ""; state hide creator.json; state hide drop-label; mv "$STUB/hook" "$STUB/hook.off"; next_run
check "ラベルが無ければ次の起動は管理しない" 0 opened; eq "残る" "$(open_numbers)" "1 2"
new completed failure; labeled; echo lost > "$STUB/fail/issue-create"; hook lookup 1 edit 'map(.labels = [])'
check "応答を失った起票を見つける前に人がラベルを外すと close する" 1 ""; eq "close" "$(open_numbers) $(op_count issue-close)" " 1"
new completed failure; labeled; issue 1; echo '[]' > "$STUB/list.json"; echo issue-create > "$STUB/allow"
check "他の Issue が一覧に現れないまま終わる" 0 opened; state hide list.json; state hide allow; next_run
check "次の起動が重複を整理する" 0 already-open; eq "open" "$(open_numbers)" 1
new completed success; issue 1; echo lost > "$STUB/fail/issue-close"; hook issue-close 1 sh 'jq ".[0]" issues.json > get-1.json'; hook issue-get 5 hide get-1.json; echo issue-close > "$STUB/allow"
check "応答の無い close の反映が単体取得でも遅れる" 0 closed
new completed success; : > "$STUB/calls"
check "API の呼び出し（観測 1 回）" 0 nothing-to-close; eq "REST（run 3・ブランチ 1・タグ 1・一覧 1）" "$(rest_calls)" 6
new completed success; issue 1
# 観測（run 3・タグ 1・一覧 1・残す Issue 1）、直前の確認（run 3・一覧 1・Issue 1）、close 1、観測（run 3・一覧 1・close したもの 1）
# （ブランチは起動ごとに 1 回、タグは run ごとに 1 回）
check "API の呼び出し（close 1 件）" 0 closed; eq "REST" "$(rest_calls)" 18
new completed failure; labeled
# 観測（run 3・タグ 1・一覧 1・ラベル 1）、直前の確認（run 3・一覧 1・ラベル 1）、起票 1、観測（run 3・一覧 1・起票 1）
check "API の呼び出し（起票 1 件）" 0 opened; eq "REST" "$(rest_calls)" 18

# --- 監視するブランチと同じ名前のタグ。タグへの push の run も event が push で、head_branch にタグの名前が入るので、
# 同じ名前のタグがあれば、run がブランチへの push か確かめられない。Issue を変えずに失敗する
tag_main() { echo main > "$STUB/tags"; }
new completed success; issue 1; tag_main
check "同じ名前のタグがあれば、緑でも close しない" 1 ""; no_write; eq "残す" "$(open_numbers)" 1
eq "理由を出す" "$(printf '%s\n' "$LOG" | grep -c '同じ名前のタグ（main）があり、最新の run がブランチへの push か確かめられない$')" 1
eq "取り直さない" "$(cat "$STUB/sleeps" 2> /dev/null)" ""
new completed failure; labeled; tag_main
check "同じ名前のタグがあれば、赤でも起票しない" 1 ""; no_write
new completed failure; labeled; issue 1 "$unv"; tag_main
check "同じ名前のタグがあれば、更新しない" 1 ""; no_write
new queued ""; T_ID=1000 T_NUM=4; issue 1; tag_main
check "同じ名前のタグがあれば、未完了でも pending にしない" 1 ""; no_write
new completed success; issue 1; printf 'main-old\nmainline\nMain\nv1\n' > "$STUB/tags"
check "名前が前方一致するだけのタグ・大文字の違うタグは別のもの" 0 closed; eq "タグは run ごとに 1 回" "$(op_count tag-get)" 1
# ref がディレクトリ（refs/tags/main/x などだけがある）: 実物は 404、配列を返したときは、どれも main/ の下なら無い
new completed success; issue 1; printf 'main/x\nmain/y/z\n' > "$STUB/tags"
check "その下のタグだけなら（404）、同じ名前のタグは無い" 0 closed
eq "404 が想定どおりと出す" "$(printf '%s\n' "$LOG" | grep -c '同じ名前のタグは無い（直前の HTTP 404 は想定どおりの応答）$')" 1
new completed success; issue 1; printf 'main/x\nmain/y/z\n' > "$STUB/tags"; : > "$STUB/tag-dir-array"
check "その下のタグだけの配列なら、同じ名前のタグは無い" 0 closed
new completed success; issue 1; printf 'main\n' > "$STUB/tags"; : > "$STUB/tag-dir-array"
check "完全一致があれば、配列の形でも有る" 1 ""; no_write
# 観測の途中で、新しい run と同じ名前のタグが現れたら、その run を確かめて失敗する
new completed success; issue 1; issue 2; hook issue-close 1 run completed success; hook run-list 3 sh 'echo main > tags'
check "途中で同じ名前のタグと新しい run が現れたら、それ以上書かない" 1 ""; eq "書き込み" "$(writes)" "issue-close"
eq "新しい run で確かめ直す" "$(op_count tag-get)" 2; eq "ブランチは起動ごとに 1 回" "$(op_count head-get)" 1
# 404 だけを「無い」とする。それ以外の状態（403 の権限不足・5xx・状態行の無い失敗）と読めない応答は、観測できなかった
# ものとして取り直し、確かめられなければ書かずに失敗する
new completed success; issue 1; echo 'gh: x (HTTP 502)' > "$STUB/fail/tag-get"
check "タグの取得の失敗を取り直す" 0 closed; eq "待ち" "$(tr '\n' ' ' < "$STUB/sleeps")" "5 "
new completed success; issue 1; echo garbled > "$STUB/fail/tag-get"
check "タグの取得を読めなければ取り直す" 0 closed; eq "待ち" "$(tr '\n' ' ' < "$STUB/sleeps")" "5 "
eq "理由を出す" "$(printf '%s\n' "$LOG" | grep -c '同じ名前のタグの有無を読めない$')" 1
for line in '@403 gh: Resource not accessible by integration (HTTP 403)' '@200 gh: x' 'gh: connection reset' '@404 gh: x (HTTP 403)'; do
  new completed success; issue 1; printf "$line"'\n%.0s' 1 2 3 4 5 > "$STUB/fail/tag-get"
  case $line in
    '@404 '*) check "本文によらず、状態行の 404 は無い: $line" 0 closed ;;
    *) check "タグの有無を確かめられなければ close しない: $line" 1 ""; no_write ;;
  esac
done
# 200 でも、完全一致の ref でも、その下だけの配列でもない応答は読めない（取り直し、確かめられなければ close しない）
for reply in '{"ref":"refs/tags/mainx"}' '{"ref":"refs/heads/main"}' '{}' '[]' '[{"ref":"refs/tags/mainx"}]' \
  '[{"ref":"refs/tags/main/x"},{"ref":"refs/heads/main/y"}]' '[{"ref":1}]' '"main"'; do
  new completed success; issue 1; printf '%s\n' "$reply" > "$STUB/tag-reply"
  check "読めないタグの応答: $reply" 1 ""; no_write
done
new completed success; issue 1; echo '[{"ref":"refs/tags/main/x"},{"ref":"refs/tags/main"}]' > "$STUB/tag-reply"
check "配列に完全一致があれば有る" 1 ""; no_write; eq "理由を出す" "$(printf '%s\n' "$LOG" | grep -c '同じ名前のタグ（main）があり')" 1
new completed success; issue 1; echo '{"ref":"refs/tags/main","object":{"sha":"x"}}' > "$STUB/tag-reply"
check "完全一致の 1 件なら有る" 1 ""; no_write
# タグの 404 を「無い」と認めるのは、監視するブランチの ref を読めた後だけ（権限が無いときも 404 が返りうるため）。
# ブランチの ref が 404・403・5xx・状態行なし・形違いなら、タグの 404 によらず観測できなかったものとして失敗する
for line in '@404 gh: Not Found (HTTP 404)' '@404~ gh: x' '@403 gh: x (HTTP 403)' '@502 gh: x' 'gh: connection reset' '@200 gh: x' garbled; do
  new completed success; issue 1; printf "$line"'\n%.0s' 1 2 3 4 5 > "$STUB/fail/head-get"
  check "ブランチの ref を読めなければ、タグの 404 を無いとしない: $line" 1 ""; no_write; eq "タグを読まない" "$(op_count tag-get)" 0
  eq "理由を出す" "$(printf '%s\n' "$LOG" | grep -c '監視するブランチの ref を読めない')" 5
done
for reply in '{"ref":"refs/heads/mainx"}' '{"ref":"refs/tags/main"}' '[{"ref":"refs/heads/main/x"}]' '[{"ref":"refs/heads/main"}]' '{}' '"main"'; do
  new completed success; issue 1; printf '%s\n' "$reply" > "$STUB/head-reply"
  check "ブランチの ref の形が違えば、タグの 404 を無いとしない: $reply" 1 ""; no_write
done
new completed success; issue 1; : > "$STUB/no-head"; tag_main
check "ブランチが無くても、同じ名前のタグがあるかは確かめない（ブランチを先に読む）" 1 ""; no_write; eq "タグを読まない" "$(op_count tag-get)" 0
new completed success; issue 1; echo '@502 gh: x' > "$STUB/fail/head-get"
check "ブランチの ref の失敗は取り直す" 0 closed; eq "待ち" "$(tr '\n' ' ' < "$STUB/sleeps")" "5 "; eq "読めた後は読まない" "$(op_count head-get)" 2
new completed success; issue 1; echo '@404~ gh: x' > "$STUB/fail/tag-get"
check "本文の無い 404 も無い" 0 closed; eq "待たない" "$(cat "$STUB/sleeps" 2> /dev/null)" ""
