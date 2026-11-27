# shellcheck shell=bash disable=SC2034,SC2154 # test.sh から読み込み、変数と関数を test.sh と共有する
# 反映の遅れと、観測の途中で見えるもの。遅れている間も余計に起票せず、ループは必ず終わる
one_create() { eq "起票は 1 回だけ" "$(op_count issue-create)" 1; }

# --- 起票
new completed failure; labeled; echo '[]' > "$STUB/list.json"; echo issue-create > "$STUB/allow"
check "起票が一覧に現れないまま" 0 opened; one_create; eq "待たない" "$(cat "$STUB/sleeps" 2> /dev/null)" ""
new completed failure; labeled; printf 'gh: Not Found (HTTP 404)\n%.0s' 1 2 > "$STUB/fail/issue-get"
check "起票が単体取得に 2 回現れない" 0 opened; one_create
new completed failure; labeled; printf 'gh: Not Found (HTTP 404)\n%.0s' 1 2 3 4 5 > "$STUB/fail/issue-get"
check "起票が単体取得に現れないまま" 1 ""; one_create
new completed failure; labeled; echo lost > "$STUB/fail/issue-create"; hook issue-create 1 sh 'echo "[]" > creator.json; echo "[]" > list.json'; hook lookup 3 hide creator.json
check "応答を失った起票が、作成者の一覧に遅れて現れる（ラベルの一覧には現れない）" 0 opened; one_create
eq "探索ごとに、まだ無い・見つけたをログに出す" "$(printf '%s\n' "$LOG" | grep -cE 'この起動の起票(がまだ無い|を見つけた)$')/$(printf '%s\n' "$LOG" | grep -c 'この起動の起票を見つけた$')" "$(op_count lookup)/1"
new completed failure; labeled; echo lost > "$STUB/fail/issue-create"; hook issue-create 1 sh 'echo "[]" > creator.json; echo "[]" > list.json'
check "応答を失った起票が、どの一覧にも現れないまま" 1 ""; one_create
new completed failure; labeled; echo lost > "$STUB/fail/issue-create"; : > "$STUB/drop-label"
check "応答を失った起票にラベルも付いていない" 1 ""; eq "理由を出す" "$(printf '%s\n' "$LOG" | grep -c '^::error::main-red-issue: 起票した Issue にラベルが付かなかった$')" 1; one_create; eq "残さない" "$(open_numbers)" ""; eq "理由" "$(last .state_reason)" not_planned
new completed failure; labeled; echo lost > "$STUB/fail/issue-create"; : > "$STUB/drop-label"; hook issue-create 1 sh 'echo "[]" > creator.json'; hook lookup 2 hide creator.json
check "応答を失ったラベルなしの起票が、遅れて現れる" 1 ""; one_create; eq "残さない" "$(open_numbers)" ""
new completed failure; labeled; echo lost > "$STUB/fail/issue-create"; hook lookup 1 edit 'map(if .number == 1 then .state = "closed" else . end)'
check "応答を失った起票が、見つける前に close された" 1 ""; one_create
new completed failure; labeled; hook run-list 3 edit 'map(.state = "closed")'
check "起票の直後に人が close しても、起票し直さない" 1 ""; one_create
new completed failure; labeled; issue 1; echo '[]' > "$STUB/list.json"; echo issue-create > "$STUB/allow"; hook issues-page 3 hide list.json
check "他の起動の Issue が一覧に遅れて現れたら、重複を close" 0 already-open; one_create; eq "最小だけ残す" "$(open_numbers)" 1
# 行われなかった起票に成否の分からない応答を受けたら、他の起動の Issue で目標を満たしても、自分の起票が作成者の一覧で
# 見つからない間は終わらずに失敗する（後から現れうるので。README の「応答を受け取れなかった起票」）
new completed failure; labeled; echo '@502 gh: x' > "$STUB/fail/issue-create"; hook issue-create 1 other 7 failure
check "起票が 502 のまま見つからなければ、他の起動の Issue があっても失敗" 1 ""; one_create; eq "残す" "$(open_numbers)" 7
# 応答を失ったラベルなしの起票が、作成者の一覧の遅れで最後まで見つからなければ、緑になっても失敗する（自分の起票を後始末
# できていないため）。見つからなかった探索ごとに、そのことをログに出す
new completed failure; labeled; : > "$STUB/drop-label"; echo lost > "$STUB/fail/issue-create"
hook issue-create 1 sh 'cat issues.json > creator.json'; hook run-list 3 run completed success
check "応答を失ったラベルなしの起票が、作成者の一覧の遅れで見つからないまま" 1 ""; one_create
eq "見つからなかった探索ごとにログを出す" "$(printf '%s\n' "$LOG" | grep -c 'この起動の起票がまだ無い$')" "$(op_count lookup)"
new completed failure; labeled; echo 'gh: x (HTTP 408)' > "$STUB/fail/issue-create"
check "起票が 408（成否が分からない）" 1 ""; one_create
# 応答の状態は状態行からだけ取る。本文・標準エラー・ヘッダに書かれた別の状態（偽の HTTP 403・201 など）では分類が変わらない
# （@NNN は本当の状態。gh-stub はヘッダにも偽の「HTTP/2.0 403」を混ぜる）
for line in '@502 gh: Forbidden (HTTP 403)' '@502 gh: Bad Gateway (HTTP 502)\nHTTP 403' '@503 HTTP/2.0 403 Forbidden' '@500 HTTP 201 Created' \
  '@408 gh: x (HTTP 403)' '@201 gh: x (HTTP 403)' 'gh: HTTP 403' 'error: HTTP 403 (connection reset)'; do
  new completed failure; labeled; printf '%s\n' "$line" > "$STUB/fail/issue-create"
  check "起票の成否が分からない応答: $line" 1 ""; one_create
done
# 断られた応答（4xx。408 を除く）は後回しにしてやり直す（close。応答を受け取った close は再送しない）。起票は、断られても
# 成否が不明なものと同じに扱い、起票し直さない
for line in '@403 gh: upstream said (HTTP 502)' '@422 gh: Validation Failed (HTTP 502)\nHTTP 201' '@429 HTTP 201 Created' '@404 gh: x (HTTP 503)'; do
  new completed success; issue 1; printf '%s\n' "$line" > "$STUB/fail/issue-close"
  check "close を断られた応答なら、やり直す: $line" 0 closed; eq "2 回" "$(op_count issue-close)" 2
  new completed failure; labeled; printf '%s\n' "$line" > "$STUB/fail/issue-create"
  check "起票を断られた応答でも、起票し直さない: $line" 1 ""; one_create
done
# 本文の無い応答と空の本文でも、状態行で分類する（$(...) が出力の末尾の改行を削っても、状態は 1 行目から取る）
for line in '@403~ gh: Forbidden' '@403_ gh: Forbidden' '@422~ gh: x' '@429~ gh: x'; do
  new completed success; issue 1; printf '%s\n' "$line" > "$STUB/fail/issue-close"
  check "本文の無い・空の拒否の応答なら、close をやり直す: $line" 0 closed; eq "2 回" "$(op_count issue-close)" 2
  new completed failure; labeled; printf '%s\n' "$line" > "$STUB/fail/issue-create"
  check "本文の無い・空の拒否の応答でも、起票し直さない: $line" 1 ""; one_create
done
for line in '@502~ gh: x' '@408~ gh: x' '@500_ gh: x'; do
  new completed failure; labeled; printf '%s\n' "$line" > "$STUB/fail/issue-create"
  check "本文の無い・空の成否不明の応答: $line" 1 ""; one_create
done
new completed success; issue 1; echo '@403~ gh: x' > "$STUB/fail/issue-close"
check "本文の無い 403 の close は後でやり直す" 0 closed; eq "2 回" "$(op_count issue-close)" 2
# 204（本文の無い成功）の書き込みは応答を受け取ったものとし、再送せずに観測で確かめる（gh-stub は何も変えない）
new completed success; issue 1; echo '@204~ x' > "$STUB/fail/issue-close"
check "204 の close は再送せず、反映されなければ失敗" 1 ""; eq "1 回" "$(op_count issue-close)" 1
new completed failure; labeled; echo '@204~ x' > "$STUB/fail/issue-create"
check "204 の起票は番号が読めないので、作成者の一覧で探す" 1 ""; one_create; eq "作成者の一覧" "$([ "$(op_count lookup)" -ge 1 ] && echo yes)" yes
# 読み取り: 本文の無い 404 はラベルが無いもの、本文の無い 204 の単体取得は読めないもの
new completed failure; echo '@404~ gh: x' > "$STUB/fail/label-get"
check "本文の無い 404 のラベルは無いもの" 0 opened; eq "待たない" "$(cat "$STUB/sleeps" 2> /dev/null)" ""
new completed success; issue 1; echo '@204~ x' > "$STUB/fail/issue-get"
check "本文の無い 204 の単体取得は読めない（取り直す）" 0 closed; eq "待ち" "$(tr '\n' ' ' < "$STUB/sleeps")" "5 "
# 読み取りでも同じ: 偽の 404・410 で、ラベルが無い・Issue が削除済みとはみなさない
new completed failure; printf '@502 gh: Not Found (HTTP 404)\n%.0s' 1 2 3 4 5 > "$STUB/fail/label-get"
check "ラベルの取得の偽の 404" 1 ""; no_write
new completed failure; labeled; issue 1; printf '@502 gh: Gone (HTTP 410)\n%.0s' 1 2 3 4 5 > "$STUB/fail/issue-get"
check "単体取得の偽の 410" 1 ""; no_write
new completed failure; labeled; echo 'error connecting to api.github.com' > "$STUB/fail/issue-create"
check "起票で接続が切れた" 1 ""; one_create
new completed failure; labeled; echo 'gh: x (HTTP 502)' > "$STUB/fail/issue-create"; hook issue-create 1 sh 'yes "gh: x (HTTP 502)" | head -n 4 > fail/lookup'
check "起票の成否が不明で、作成者の一覧も取得できない" 1 ""; one_create
# 断られたように見えて起票されていたら、作成者の一覧で見つけて起票し直さない
new completed failure; labeled; echo lost403 > "$STUB/fail/issue-create"; echo '[]' > "$STUB/list.json"
check "断られたはずの起票がある" 0 opened; one_create
new completed failure; labeled; echo lost403 > "$STUB/fail/issue-create"; echo '[]' > "$STUB/list.json"; printf 'gh: x (HTTP 502)\n%.0s' 1 2 > "$STUB/fail/lookup"
check "断られた後、作成者の一覧を取得できるまで起票し直さない" 0 opened; one_create
# 断られた起票は、成否が不明な起票と同じに扱う（一覧に無いことは、起票されていない証拠にならない。README の「起票」）。
# 本当に断られた（起票されていない）ときも、同じ起動では起票し直さず、見つからないまま起票せずに失敗する
new completed failure; labeled; echo 'gh: x (HTTP 403)' > "$STUB/fail/issue-create"
check "断られた起票は、起票されていなくても起票し直さずに失敗" 1 ""; one_create; eq "書き込みは起票だけ" "$(writes)" issue-create
eq "観測ごとに作成者の一覧で探す（断られた後の観測・待った後の 2 回・待ちを使い切った後の観測）" "$(printf '%s\n' "$LOG" | grep -c 'この起動の起票がまだ無い$')" 4
eq "Issue を残さない" "$(open_numbers)" ""
# 断られたように見えて起票されていて、作成者の一覧とラベルの一覧の両方が遅れ、後の回の観測からしか起票を返さない
new completed failure; labeled; echo lost403 > "$STUB/fail/issue-create"; hook issue-create 1 sh 'cat issues.json > creator.json; cat issues.json > list.json'
hook lookup 3 hide creator.json; hook lookup 3 hide list.json
check "断られたように見えた起票が、どの一覧にも遅れて現れる" 0 opened; one_create
eq "見つかるまで探す" "$(printf '%s\n' "$LOG" | grep -cE 'この起動の起票(がまだ無い|を見つけた)$')" 3
# 作成者の一覧が 2 ページ以上で、遅れていた起票が 1 回目を読んだ後に先頭へ現れる（先頭に増えたのと区別できず、その観測では
# 見落とす）。ラベルの一覧も遅れているが、起票し直さずに次の観測で見つける
new completed failure; labeled; echo lost403 > "$STUB/fail/issue-create"
edit '. + [range(100; 250) | {number: ., state: "closed", title: "t", body: "x", repository_url: "https://api.github.com/repos/o/r",
  labels: [], user: {login: "github-actions[bot]", type: "Bot"}, created_at: (now - 60 | todate)}]'
hook issue-create 1 sh 'cat issues.json > creator.json; echo "[]" > list.json'; hook lookup 2 hide creator.json
check "遅れていた起票が、作成者の一覧の 1 回目の後に先頭へ現れる" 0 opened; one_create
eq "1 回目の観測は見落とし、次の観測の 1 回目で見つける" "$(grep -F 'state=all' "$STUB/calls" | grep -oE -- '-F page=[0-9]+' | tr '\n' ' ')" "-F page=1 -F page=2 -F page=1 "
new completed failure; labeled
check "断られていなければ、作成者の一覧を見ない" 0 opened; eq "作成者の一覧" "$(op_count lookup)" 0
new completed failure; labeled; : > "$STUB/drop-label"; hook run-list 3 edit 'map(.body |= sub("<!-- main-red-by:9001-1 -->"; "x"))'
check "ラベルの付かなかった起票でも、起動の目印が外されていれば触らない" 1 ""; one_create; eq "close" "$(op_count issue-close)" 0

new completed failure; labeled; echo garbled > "$STUB/fail/issue-create"
check "起票の応答が読めない" 0 opened; one_create

# --- 最後の確認が失敗したら、書き込まずにやり直す
for op in run-list run-get issue-get; do
  new completed success; issue 1; printf 'pass\npass\ngh: x (HTTP 502)\n' > "$STUB/fail/$op"
  check "close の最後の確認で $op が失敗" 0 closed; eq "待つ" "$(cat "$STUB/sleeps")" 5
done
for op in run-list run-get; do
  new completed failure; labeled; printf 'pass\npass\ngh: x (HTTP 502)\n' > "$STUB/fail/$op"
  check "起票の最後の確認で $op が失敗" 0 opened; eq "待つ" "$(cat "$STUB/sleeps")" 5; one_create
done

# --- 番号の照合
new completed success; issue 1; issue 10; issue 11; echo 'gh: x (HTTP 403)' > "$STUB/fail/issue-close"
check "1 と 10 と 11 を混同しない" 0 closed; eq "4 回" "$(op_count issue-close)" 4
new completed success; issue 1; issue 2; printf 'gh: x (HTTP 403)\ngh: x (HTTP 403)\ngh: x (HTTP 403)\npass\ngh: x (HTTP 403)\n' > "$STUB/fail/issue-close"
check "断られた Issue を順に試す" 1 ""; eq "open" "$(open_numbers)" 1

# --- 目印
new completed failure; labeled; issue 1 "| .body = \"<!-- main-red-issue:123 -->\\n$K_F\\n<!-- main-red-by:9001-1 -->\""; issue 2; hook run-list 2 edit 'map(if .number == 1 then .labels = [] else . end)'
check "起動の目印が書かれた他の Issue からラベルが外されても、close しない" 0 already-open; eq "触らない" "$(open_numbers)" "1 2"; no_write
for body in '<!-- main-red-by:9001-1 -->' '<!-- main-red-issue:123 -->' '<!-- main-red-issue:123 -->\n<!-- main-red-by:9001-11 -->' '<!-- main-red-issue:123 -->\n<!-- main-red-by:19001-1 -->' \
  '<!-- main-red-issue:1234 -->\n<!-- main-red-by:9001-1 -->'; do
  new completed failure; labeled; issue 1 "| .labels = [] | .body = \"$body\""; echo 'gh: x (HTTP 403)' > "$STUB/fail/issue-create"
  check "似た目印の Issue を自分の起票とみなさない: $body" 1 ""; one_create; eq "見つけない" "$(printf '%s\n' "$LOG" | grep -c 'この起動の起票を見つけた$')" 0; eq "触らない" "$(open_numbers)" "1"
done
new completed failure; labeled; issue 1 '| .labels = [] | .user = {login: "someone", type: "User"} | .body = "<!-- main-red-issue:123 -->\n<!-- main-red-by:9001-1 -->"'; echo 'gh: x (HTTP 403)' > "$STUB/fail/issue-create"
check "他人が目印を書いた Issue を自分の起票とみなさない" 1 ""; one_create; eq "見つけない" "$(printf '%s\n' "$LOG" | grep -c 'この起動の起票を見つけた$')" 0; eq "触らない" "$(open_numbers)" "1"
new completed failure; labeled; issue 1 '| .labels = [] | .pull_request = {} | .body = "<!-- main-red-issue:123 -->\n<!-- main-red-by:9001-1 -->"'; echo 'gh: x (HTTP 403)' > "$STUB/fail/issue-create"
check "目印を書いた PR を自分の起票とみなさない" 1 ""; one_create; eq "見つけない" "$(printf '%s\n' "$LOG" | grep -c 'この起動の起票を見つけた$')" 0; eq "触らない" "$(open_numbers)" "1"
new completed failure; labeled; issue 1 "$unv"
check "更新の本文に起動の目印を入れない" 0 updated; eq "目印" "$(last .body | grep -c main-red-by)" 0
new completed failure; labeled; issue 1 "$unv"; hook run-list 3 edit 'map(.labels = [])'
check "更新した Issue からラベルが外されても、自分の起票とみなさない" 0 opened; eq "触らない" "$(open_numbers)" "1 2"

# --- close
new completed success; issue 1; hook issue-close 1 sh 'cat issues.json > list.json'
check "close したものが一覧では open のまま" 0 closed; eq "1 回" "$(op_count issue-close)" 1; eq "待たない" "$(cat "$STUB/sleeps" 2> /dev/null)" ""
new completed success; issue 1; hook issue-close 1 sh 'cat issues.json > list.json; jq ".[0]" issues.json > get-1.json'; hook issue-get 4 hide get-1.json
check "close したものが単体取得でも遅れて close になる" 0 closed; eq "1 回" "$(op_count issue-close)" 1
new completed success; issue 1; hook issue-close 1 sh 'cat issues.json > list.json; jq ".[0]" issues.json > get-1.json'
check "close したものが open のまま" 1 ""; eq "待つ" "$(tr '\n' ' ' < "$STUB/sleeps")" "5 10 20 "; eq "1 回" "$(op_count issue-close)" 1
new completed failure; labeled; issue 1; issue 2; hook issue-close 1 sh 'cat issues.json > list.json; jq ".[1]" issues.json > get-2.json'; hook issue-get 6 hide get-2.json
check "重複の close が遅れて反映される" 0 already-open; eq "1 回" "$(op_count issue-close)" 1
new completed failure; labeled; issue 1 '| .state = "closed"'; jq 'map(.state = "open")' "$STUB/issues.json" > "$STUB/list.json"
check "一覧では open でも close 済みなら、起票する" 0 opened
new completed success; issue 1 '| .labels = []'; jq 'map(.labels = [{name: "main-red:123"}])' "$STUB/issues.json" > "$STUB/list.json"
check "一覧にあってもラベルが外れていれば触らない" 0 nothing-to-close; no_write
for e in '.body = "x"' '.user.login = "someone"' '.user.type = "User"' '.pull_request = {}' '.repository_url = "https://api.github.com/repos/o/r2"' '.number = 2'; do
  new completed success; issue 1; jq ".[0] | $e" "$STUB/issues.json" > "$STUB/get-1.json"
  : > "$STUB/allow"; CASE="単体取得で対象外"
  run_sut; eq "単体取得で対象外なら触らない: $e" "$RC $(cat "$STUB/out") $(writes)" "0 result=nothing-to-close "
done
new completed success; issue 1; jq '.[0] | .repository_url = "https://api.github.com/repos/O/R"' "$STUB/issues.json" > "$STUB/get-1.json"; hook issue-close 1 hide get-1.json
check "リポジトリ名の大文字小文字は区別しない" 0 closed
new completed success; issue 1; hook run-list 3 sh 'echo "[]" > list.json; jq "map(.state = \"open\")" issues.json > x; cat x > issues.json'
check "close した後に人が開き直したものは、もう一度 close しない" 1 ""; eq "1 回" "$(op_count issue-close)" 1

# --- 更新
new completed failure; labeled; issue 1 "$unv"; hook issue-update 1 sh 'jq ".[0]" issues.json > get-1.json'; hook issue-get 4 hide get-1.json
check "更新が遅れて反映される" 0 updated; eq "1 回" "$(op_count issue-update)" 1
new completed failure; labeled; issue 1 "$unv"; hook issue-update 1 sh 'jq ".[0]" issues.json > get-1.json'
check "更新が反映されないまま" 1 ""; eq "1 回" "$(op_count issue-update)" 1
new completed failure; labeled; issue 1; hook issue-get 1 sh 'echo " " > get-1.json'
check "単体取得の応答が空" 1 ""; no_write; eq "理由を出す" "$(printf '%s\n' "$LOG" | grep -c 'Issue の状態を読めない')" 5

# --- ラベル
new completed failure; printf 'pass\npass\npass\ngh: Not Found (HTTP 404)\n' > "$STUB/fail/label-get"
check "作ったラベルが遅れて現れる" 0 opened; one_create

# --- run の一覧が前に戻る
back() { hook "$1" "$2" sh 'echo "[{\"databaseId\": 1001, \"workflowName\": \"CI\"}]" > runs.json'; }
forward() { hook "$1" "$2" sh 'echo "[{\"databaseId\": 1002, \"workflowName\": \"CI\"}]" > runs.json'; }
new completed failure; labeled; T_ID=1000 T_NUM=4; hook run-list 2 run completed success; back run-list 3; forward run-list 4
check "新しい緑を見た後に古い赤へ戻っても、起票しない" 0 nothing-to-close; no_write
new completed failure; labeled; T_ID=1000 T_NUM=4; hook run-list 2 run completed success; back run-list 3; echo issue-create > "$STUB/allow"
check "古い赤へ戻ったまま" 1 ""; no_write
new completed success; T_ID=1000 T_NUM=4; issue 1; hook run-list 2 run completed failure; back run-list 3; echo issue-close > "$STUB/allow"
check "新しい赤を見た後に古い緑へ戻ったまま" 1 ""; no_write
new completed success; T_ID=1000 T_NUM=4; issue 1; hook run-get 2 rerun completed failure; hook run-get 3 sh 'jq ".run_attempt = 1 | .conclusion = \"success\"" run-1001.json > x; cat x > run-1001.json'
echo issue-close > "$STUB/allow"
check "新しい試行の赤を見た後に古い試行の緑へ戻ったまま" 1 ""; no_write
new completed success; T_ID=1000 T_NUM=4; issue 1; hook run-get 2 sh 'jq ".status = \"in_progress\" | .conclusion = null" run-1001.json > x; cat x > run-1001.json'
hook run-get 4 sh 'jq ".status = \"completed\" | .conclusion = \"success\"" run-1001.json > x; cat x > run-1001.json'
check "同じ試行が未完了に戻って見えても、未完了とみなさない" 0 closed
# 判定した run が別の run に変われば、conclusion が同じでも判定からやり直す（本文の URL は新しい run になる）
# （2 回目の run の取得は直前の確認。ラベルが無いときは、ラベルの作成と起票の直前の確認が 2 回目と 4 回目）
for at in 2 4; do
  new completed failure; hook run-list "$at" run completed failure
  check "同じ conclusion の新しい run（run-list ${at}）" 0 opened; eq "URL" "$(last .body | grep -c 'runs/1002$')" 1
done
new completed success; issue 1; hook run-get 2 sh 'jq ".conclusion = \"failure\"" run-1001.json > x; cat x > run-1001.json'
check "同じ試行の conclusion が変わる（直前の確認）" 0 already-open; no_write

# --- ループの上限
new completed failure; labeled
for i in $(seq 1 40); do hook run-list "$i" rerun completed failure; done
check "run が変わり続ける" 1 ""; no_write
eq "待ち時間の合計は 35 秒" "$(tr '\n' ' ' < "$STUB/sleeps")" "5 10 20 "

# --- ページの間で一覧が変わる（#274）。一覧はページ番号で読むので、前のページの Issue が減ると後のページの Issue が読み
# 終えたページへ移る。複数ページなら最後より前のページを読み直して同じか確かめ、違えば先頭から観測し直す
# （1 ページ目は同じ bot の目印の無い 100 件 1000〜1099、管理対象の 1 は 2 ページ目の先頭）
fill_page() { # 件数（既定 100）。番号 1000 から
  edit ". + [range(1000; 1000 + ${1:-100}) | {number: ., state: \"open\", title: \"t\", body: \"x\", repository_url: \"https://api.github.com/repos/o/r\",
    user: {login: \"github-actions[bot]\", type: \"Bot\"}, labels: [{name: \"main-red:123\"}]}]"
}
shrink='map(if .number == 1050 then .state = "closed" else . end)'
grow='. + [{number: 2000, state: "open", title: "t", body: "x", repository_url: "https://api.github.com/repos/o/r", user: {login: "github-actions[bot]", type: "Bot"}, labels: [{name: "main-red:123"}]}]'
changed_msg() { printf '%s\n' "$LOG" | grep -cE '一覧が読んでいる間に変わった|一覧で同じ番号を 2 回読んだ'; }
list_pages() { # ラベルの一覧のリクエストのページ番号を、呼んだ順に並べる
  grep -F 'labels=main-red:123' "$STUB/calls" | grep -oE -- '-F page=[0-9]+' | sed 's/^-F page=//' | tr '\n' ' ' | sed 's/ $//'
}
for c in "縮む:$shrink" "伸びる:$grow" "入れ替わる:$shrink | $grow"; do
  name=${c%%:*} e=${c#*:}
  new completed success; issue 1; fill_page; hook issues-page 2 edit "$e"
  check "緑: 1 ページ目を読んだ後に一覧が${name}" 0 closed; eq "残さない" "$(open_numbers | tr ' ' '\n' | grep -cx 1)" 0
  eq "観測し直す" "$(tr '\n' ' ' < "$STUB/sleeps")" "5 "; eq "理由を出す" "$(changed_msg)" 1
  new completed failure; labeled; issue 1; fill_page; hook issues-page 2 edit "$e"
  check "赤: 1 ページ目を読んだ後に一覧が${name}（起票しない）" 0 already-open; no_write; eq "理由を出す" "$(changed_msg)" 1
done
# 読み直しの途中で変わっても、観測し直す
new completed success; issue 1; fill_page; hook issues-page 3 edit "$shrink"
check "読み直す前に一覧が縮む" 0 closed; eq "観測し直す" "$(tr '\n' ' ' < "$STUB/sleeps")" "5 "
# 縮んだ後、読み直す前に先頭へ 1 件増えると、管理対象は 2 ページ目へ戻り、1 ページ目の管理対象の行と件数は最初と同じ
# になる。全件の番号も比べるので気づく
new completed success; issue 1; fill_page; hook issues-page 2 edit "$shrink"; hook issues-page 3 edit "$grow"
check "縮んでから読み直す前に伸びる（件数と管理対象の行は同じ）" 0 closed; eq "残さない" "$(open_numbers | tr ' ' '\n' | grep -cx 1)" 0
eq "理由を出す" "$(changed_msg)" 1
# 管理対象の行だけが変わる（番号は同じ）ときも、応答が違うので観測し直す。1 ページ目の先頭に未確認の 1100、
# 2 ページ目に失敗の 1。読み直した後の観測で、1 を残して 1100 を重複として close する
new completed failure; labeled; issue 1; issue 1100 '| .body = "<!-- main-red-issue:123 -->\n'"$K_U"'\nx"'; fill_page 99
eq "番号が重ならない" "$(jq '[.[].number] | length == (unique | length)' "$STUB/issues.json")" true
hook issues-page 2 edit 'map(if .number == 1100 then .body = "<!-- main-red-issue:123 -->\n<!-- main-red-kind:failure -->\nx" else . end)'
check "読んでいる間に 1 ページ目の管理対象の種別が変わる" 0 already-open; eq "理由を出す" "$(changed_msg)" 1
eq "1100 を重複として close し、1 を残す" "$(writes)/$(jq -r '[.[] | select(.number == 1 or .number == 1100) | "\(.number)=\(.state)"] | join(" ")' "$STUB/issues.json")" \
  "issue-close/1=open 1100=closed"
# 3 ページ: 2 ページ目を読み直す前に 2 ページ目が縮む・3 ページ目を読む前に 1 ページ目が縮む
new completed success; issue 1; fill_page 200; hook issues-page 3 edit "$shrink"
check "3 ページ: 3 ページ目を読む前に縮む" 0 closed; eq "理由を出す" "$(changed_msg)" 1
new completed success; issue 1; fill_page 200; hook issues-page 5 edit 'map(if .number == 1150 then .state = "closed" else . end)'
check "3 ページ: 2 ページ目を読み直す前に縮む" 0 closed; eq "理由を出す" "$(changed_msg)" 1
# 1 観測目は 1・2・3 ページを読み、読み直しの 2 ページ目で違いに気づいて捨てる。2 観測目は 3 ページと読み直しの 3 ページ
eq "ラベルの一覧のページの順序" "$(list_pages | cut -d' ' -f1-11)" "1 2 3 1 2 1 2 3 1 2 3"
# 行き来する変化（#280）: 2 ページ目を読む前に変わり、読み直す前に元に戻る。1 ページ目の読み直しは最初と同じになる
# - 先頭に 1 件増えてから消える: 1 ページ目の末尾（管理対象 1000）が 2 ページ目にも出て、同じ番号を 2 回読む
# - 1 ページ目の 1 件が消えてから戻る: 2 ページ目の先頭（管理対象 1）が 1 ページ目へ移って読めず、戻った後は 2 ページ目にある
# どちらも、全ページを読み直すと 2 ページ目が最初と違うので捨てる。最初の読みに同じ番号が 2 回あれば、読み直す前に捨てる
flip_page() { # 1000 は未確認の管理対象で 1 ページ目の末尾、1 は失敗の管理対象で 2 ページ目
  new completed "$1"; labeled; issue 1; issue 1000 '| .body = "<!-- main-red-issue:123 -->\n'"$K_U"'\nx"'
  edit ". + [range(1001; 1100) | {number: ., state: \"open\", title: \"t\", body: \"x\", repository_url: \"https://api.github.com/repos/o/r\",
    user: {login: \"github-actions[bot]\", type: \"Bot\"}, labels: [{name: \"main-red:123\"}]}]"
}
dup_seen() { printf '%s\n' "$LOG" | grep -c '同じ番号を 2 回読んだ'; }
flip_page success; hook issues-page 2 edit "$grow"; hook issues-page 3 edit 'map(if .number == 2000 then .state = "closed" else . end)'
check "緑: 先頭に増えてから消える（同じ番号を 2 回読む）" 0 closed; eq "観測し直す" "$(dup_seen)" 1; eq "残さない" "$(open_numbers | tr ' ' '\n' | grep -cE '^(1|1000)$')" 0
flip_page failure; hook issues-page 2 edit "$grow"; hook issues-page 3 edit 'map(if .number == 2000 then .state = "closed" else . end)'
check "赤: 先頭に増えてから消える" 0 already-open; eq "観測し直す" "$(dup_seen)" 1
eq "1 を残して 1000 を重複として close" "$(writes)/$(jq -r '[.[] | select(.number == 1 or .number == 1000) | "\(.number)=\(.state)"] | join(" ")' "$STUB/issues.json")" \
  "issue-close/1=open 1000=closed"
flip_page success; hook issues-page 2 edit 'map(if .number == 1050 then .state = "closed" else . end)'; hook issues-page 3 edit 'map(if .number == 1050 then .state = "open" else . end)'
check "緑: 1 ページ目の 1 件が消えてから戻る（2 ページ目の先頭を読めない）" 0 closed; eq "観測し直す" "$(changed_msg)" 1
eq "残さない" "$(open_numbers | tr ' ' '\n' | grep -cE '^(1|1000)$')" 0
flip_page failure; hook issues-page 2 edit 'map(if .number == 1050 then .state = "closed" else . end)'; hook issues-page 3 edit 'map(if .number == 1050 then .state = "open" else . end)'
check "赤: 1 ページ目の 1 件が消えてから戻る" 0 already-open; eq "観測し直す" "$(changed_msg)" 1; eq "1000 を close" "$(writes)" issue-close
# 管理対象が 2 ページ目の 1 だけのとき、1 ページ目の 1 件が消えてから戻ると、読み直しが 1 ページ目だけなら nothing-to-close
# で終わって 1 を残す
new completed success; issue 1; fill_page; hook issues-page 2 edit "$shrink"; hook issues-page 3 edit 'map(if .number == 1050 then .state = "open" else . end)'
check "緑: 2 ページ目の唯一の管理対象を、消えてから戻る変化で見落とさない" 0 closed; eq "残さない" "$(open_numbers | tr ' ' '\n' | grep -cx 1)" 0
# 捨てた一覧でも、この起動の起票にラベルが付いているのを見た事実は残す（#282）。起票の応答ではラベルを確かめられず
# （起票した 1100 は応答ではラベルなし）、次の観測の 1 ページ目にラベル付きで現れ、2 ページ目の変動で一覧を捨てる。その後に
# 人がラベルを外しても、人が外したものとして扱い、close しない（緑・赤）
seen_then_unlabeled() { # [ラベルを外すときに、新しい run をこの結果にする]
  # 観測（run の一覧 1・ラベルの一覧 1〜4）、起票の直前の確認（2・5〜8）、起票、確かめる観測（3・9〜11。9 で 1100 が
  # ラベル付きで現れ、10 の前に 1 ページ目の 1050 が閉じて一覧を捨てる）、待った後の観測（4。その前にラベルを外す）
  new completed failure; labeled; fill_page; : > "$STUB/drop-label"
  hook run-list 3 edit 'map(if .number == 1100 then .labels = [{name: "main-red:123"}] else . end)'
  hook issues-page 10 edit 'map(if .number == 1050 then .state = "closed" else . end)'
  hook run-list 4 edit 'map(if .number == 1100 then .labels = [] else . end)'
  [ -z "${1:-}" ] || hook run-list 4 run completed "$1"
}
seen_then_unlabeled
check "赤: 捨てた一覧で見た起票のラベルを人が外したら、close しない" 1 ""; eq "書き込み" "$(writes)" "issue-create"
eq "1100 は open のまま" "$(jq -r '.[] | select(.number == 1100) | .state' "$STUB/issues.json")" open
eq "一覧を捨てた" "$(changed_msg)" 1
seen_then_unlabeled success
check "緑: 捨てた一覧で見た起票のラベルを人が外したら、close しない" 0 nothing-to-close; eq "書き込み" "$(writes)" "issue-create"
eq "1100 は open のまま" "$(jq -r '.[] | select(.number == 1100) | .state' "$STUB/issues.json")" open
# 起票の応答を失い、作成者の一覧が遅れて番号が分からない間（CREATED が空）は、ラベルの一覧でラベルが付いていた行の番号を
# （一覧を捨てても）持っておく。その後に人がラベルを外し、遅れが解けて作成者の一覧でラベルの無い起票が初めて見つかっても、
# その番号を持っていれば、ラベルを見たものとして close しない（緑・赤。PR #286 の指摘。本文の形を変えたものは
# cases-marker.inc。PR #304 の指摘）
lost_seen_then_unlabeled() { # [ラベルを外すときに、新しい run をこの結果にする]
  # 観測（run 1・ラベルの一覧 1〜4）、起票の直前の確認（2・5〜8）、起票（応答を失う。作成者の一覧はその前の写し）、
  # 確かめる観測（3。作成者の一覧は遅れて見つからない。ラベルの一覧 9 に 1100 がラベル付きで現れ、10 の前に 1050 が閉じて
  # 捨てる）、待った後の観測（4 の前にラベルを外し、作成者の一覧の遅れが解ける）
  new completed failure; labeled; fill_page; echo lost > "$STUB/fail/issue-create"
  hook issue-create 1 sh 'cat issues.json > creator.json'
  hook issues-page 10 edit 'map(if .number == 1050 then .state = "closed" else . end)'
  hook run-list 4 edit 'map(if .number == 1100 then .labels = [] else . end)'
  hook run-list 4 hide creator.json
  [ -z "${1:-}" ] || hook run-list 4 run completed "$1"
}
lost_seen_then_unlabeled
check "赤: 応答を失った起票のラベルを捨てた一覧で見た後に人が外したら、close しない" 1 ""; eq "書き込み" "$(writes)" "issue-create"
eq "1100 は open のまま" "$(jq -r '.[] | select(.number == 1100) | .state' "$STUB/issues.json")" open
eq "一覧を捨てた" "$(changed_msg)" 1
lost_seen_then_unlabeled success
check "緑: 応答を失った起票のラベルを捨てた一覧で見た後に人が外したら、close しない" 0 nothing-to-close; eq "書き込み" "$(writes)" "issue-create"
eq "1100 は open のまま" "$(jq -r '.[] | select(.number == 1100) | .state' "$STUB/issues.json")" open
# 起票の番号が CREATED で分かっていれば、ラベルを見たときに本文の起動の目印が（人の編集で）一時的に消えていても、
# ラベルを見た事実は残す。その後に人がラベルを外して目印を戻しても close しない（緑・赤。PR #286 の 2 回目の指摘）
seen_unmarked_then_unlabeled() { # [ラベルを外すときに、新しい run をこの結果にする]
  seen_then_unlabeled "${1:-}"
  hook run-list 3 edit 'map(if .number == 1100 then .orig = .body | .body |= sub("<!-- main-red-by:9001-1 -->\n"; "") else . end)'
  hook run-list 4 edit 'map(if .number == 1100 then .body = .orig | del(.orig) else . end)'
}
seen_unmarked_then_unlabeled
check "赤: 目印が一時的に消えた間に捨てた一覧で見た起票のラベルを人が外したら、close しない" 1 ""; eq "書き込み" "$(writes)" "issue-create"
eq "1100 は open のまま" "$(jq -r '.[] | select(.number == 1100) | .state' "$STUB/issues.json")" open
eq "一覧を捨てた" "$(changed_msg)" 1
seen_unmarked_then_unlabeled success
check "緑: 目印が一時的に消えた間に捨てた一覧で見た起票のラベルを人が外したら、close しない" 0 nothing-to-close; eq "書き込み" "$(writes)" "issue-create"
eq "1100 は open のまま" "$(jq -r '.[] | select(.number == 1100) | .state' "$STUB/issues.json")" open
# 起票の番号が分かっている起票のラベルを見た事実は、どの読み取りでも残す（#291）。起票の応答ではラベルを確かめられず
# （1100 は応答ではラベルなし）、その後に人がラベルを外して本文を戻しても close しない（緑・赤）
# - 読み直しのページで初めて見えたラベル: 確かめる観測の 1・2 ページ（9・10）には 1100 が無く、1 ページ目の読み直し（11）の
#   前にラベルが付く（読み直しが違うので一覧を捨てる）
# - 本文の管理マーカーが消えていたときのラベル: 確かめる観測（3）の前に、ラベルを付け、本文の管理マーカーを消す
#   （管理対象の行には出ないが、ラベルの一覧には出る）。2 ページ目（10）の前に 1050 が閉じて一覧を捨てる（捨てなければ、
#   その観測の単体取得で管理対象でないと分かり、以後は取得しない）
created_label_on_reread() { # [新しい run の結果]
  new completed failure; labeled; fill_page; : > "$STUB/drop-label"
  hook issues-page 11 edit 'map(if .number == 1100 then .labels = [{name: "main-red:123"}] else . end)'
  hook run-list 4 edit 'map(if .number == 1100 then .labels = [] else . end)'
  [ -z "${1:-}" ] || hook run-list 4 run completed "$1"
}
created_label_unmanaged() { # [新しい run の結果]
  new completed failure; labeled; fill_page; : > "$STUB/drop-label"
  hook run-list 3 edit 'map(if .number == 1100 then .labels = [{name: "main-red:123"}] | .orig = .body | .body |= sub("<!-- main-red-issue:123 -->\n"; "") else . end)'
  hook issues-page 10 edit 'map(if .number == 1050 then .state = "closed" else . end)'
  hook run-list 4 edit 'map(if .number == 1100 then .labels = [] | .body = .orig | del(.orig) else . end)'
  [ -z "${1:-}" ] || hook run-list 4 run completed "$1"
}
# - 初回のページだけで見えたラベル: 確かめる観測の 1 ページ目（9）に 1100 がラベル付きで現れ、2 ページ目（10）の取得に
#   失敗する（読み直しまで進まない）
created_label_first_page_only() { # [新しい run の結果]
  new completed failure; labeled; fill_page; : > "$STUB/drop-label"
  hook run-list 3 edit 'map(if .number == 1100 then .labels = [{name: "main-red:123"}] else . end)'
  { printf 'pass\n%.0s' 1 2 3 4 5 6 7 8 9; echo 'gh: x (HTTP 502)'; } > "$STUB/fail/issues-page"
  hook run-list 4 edit 'map(if .number == 1100 then .labels = [] else . end)'
  [ -z "${1:-}" ] || hook run-list 4 run completed "$1"
}
for c in "created_label_on_reread:読み直しのページで初めて見えた" "created_label_unmanaged:本文の管理マーカーが消えていたときに見えた" \
  "created_label_first_page_only:初回のページだけで見えた"; do
  f=${c%%:*} name=${c#*:}
  $f
  check "赤: ${name}起票のラベルを人が外したら、close しない" 1 ""; eq "書き込み" "$(writes)" "issue-create"
  eq "1100 は open のまま" "$(jq -r '.[] | select(.number == 1100) | .state' "$STUB/issues.json")" open
  $f success
  check "緑: ${name}起票のラベルを人が外したら、close しない" 0 nothing-to-close; eq "書き込み" "$(writes)" "issue-create"
  eq "1100 は open のまま" "$(jq -r '.[] | select(.number == 1100) | .state' "$STUB/issues.json")" open
done
# ラベルの付かなかった起票の close を決めた後でも、書き込み直前の確認で（本文の管理の印が一時的に消えた状態で）ラベルを
# 見たら、判定と同じ規則で評価し直して close しない。直前の確認の単体取得の前に人が印を戻してラベルを外しても同じ（PR #299）
# 観測（run の一覧 1、ページ 1〜4）、起票（ラベルなしの応答。確認は run の一覧 2、ページ 5〜8）、確かめる観測（3、ページ 9〜12。
# 1100 を単体取得 1 でラベルなしと見て close を決める）、直前の確認（4、ページ 13〜16、単体取得 2）
orphan_seen_at_final_check() { # [直前の確認の後の観測で、run をこの結果にする]
  new completed failure; labeled; fill_page; : > "$STUB/drop-label"
  hook issues-page 13 edit 'map(if .number == 1100 then .labels = [{name: "main-red:123"}] | .orig = .body | .body |= sub("<!-- main-red-issue:123 -->\n"; "") else . end)'
  hook issue-get 2 edit 'map(if .number == 1100 then .labels = [] | .body = .orig | del(.orig) else . end)'
  [ -z "${1:-}" ] || hook run-list 5 run completed "$1"
}
orphan_seen_at_final_check
check "赤: close を決めた後、直前の確認でラベルを見たら close しない" 1 ""; eq "書き込み" "$(writes)" "issue-create"
eq "1100 は open のまま" "$(jq -r '.[] | select(.number == 1100) | .state' "$STUB/issues.json")" open
eq "評価し直して中止する" "$(printf '%s\n' "$LOG" | grep -c '判定した後に状態が変わった')" 1
orphan_seen_at_final_check success
check "緑: close を決めた後、直前の確認でラベルを見たら close しない" 0 nothing-to-close; eq "書き込み" "$(writes)" "issue-create"
eq "1100 は open のまま" "$(jq -r '.[] | select(.number == 1100) | .state' "$STUB/issues.json")" open
# 直前の確認の単体取得だけが、本文の管理の印が消えた起票にラベルが付いた応答を返し、次の観測までに印が戻ってラベルが
# 外れても、単体取得で見たラベルを覚えていて close しない（直前の確認は種別の違いで中止する。PR #299）
orphan_seen_by_fetch() { # [次の観測で、run をこの結果にする]
  new completed failure; labeled; fill_page; : > "$STUB/drop-label"
  hook issue-get 2 edit 'map(if .number == 1100 then .labels = [{name: "main-red:123"}] | .orig = .body | .body |= sub("<!-- main-red-issue:123 -->\n"; "") else . end)'
  hook run-list 5 edit 'map(if .number == 1100 then .labels = [] | .body = .orig | del(.orig) else . end)'
  [ -z "${1:-}" ] || hook run-list 5 run completed "$1"
}
orphan_seen_by_fetch
check "赤: 直前の確認の単体取得で初めて見たラベルを人が外したら、close しない" 1 ""; eq "書き込み" "$(writes)" "issue-create"
eq "1100 は open のまま" "$(jq -r '.[] | select(.number == 1100) | .state' "$STUB/issues.json")" open
orphan_seen_by_fetch success
check "緑: 直前の確認の単体取得で初めて見たラベルを人が外したら、close しない" 0 nothing-to-close; eq "書き込み" "$(writes)" "issue-create"
eq "1100 は open のまま" "$(jq -r '.[] | select(.number == 1100) | .state' "$STUB/issues.json")" open
# ラベルの一覧の行の番号が読めなければ、この起動の起票のラベルとして記録せずに、その一覧を読めないものとする
new completed failure; labeled; issue 0 "| .body = \"<!-- main-red-issue:123 -->\\n$K_F\\n<!-- main-red-by:9001-1 -->\""
check "ラベルを見た行の番号が読めなければ記録しない" 1 ""; no_write
eq "記録の手前で読めないとする" "$(printf '%s\n' "$LOG" | grep -c 'ラベルを見た Issue の番号を読めない' | sed 's/^[1-9][0-9]*$/yes/')" yes
# 対照: ラベルを一度も見ていない起票（一覧にも現れない）は、ラベルが付かなかったものとして close する
new completed failure; labeled; fill_page; : > "$STUB/drop-label"
check "対照: ラベルを一度も見ていない起票は close する" 1 ""; eq "書き込み" "$(writes)" "issue-create issue-close"
# 変わり続けて確かめられなければ、書かずに失敗する
new completed success; issue 1; fill_page
for k in 2 5 8 11 14; do # 1 件 close して 1 件足す（2 ページのまま）
  hook issues-page "$k" edit "map(if .number == $((1000 + k)) then .state = \"closed\" else . end) | . + [first(.[] | select(.number == 1099)) | .number = $((3000 + k))]"
done
check "一覧が変わり続ければ失敗" 1 ""; no_write; eq "残す" "$(open_numbers | tr ' ' '\n' | grep -cx 1)" 1; eq "理由を出す" "$(changed_msg)" 5
# 1 ページで収まれば読み直さない（ちょうど 99 件と、100 件で 2 ページ目が空になるとき）
new completed success; issue 1; fill_page 98
check "1 ページなら読み直さない" 0 closed; eq "観測 2 回と直前の確認で 3 回" "$(op_count issues-page)" 3
new completed success; fill_page 100
check "100 件ちょうどなら 2 ページ目（空）を読み、2 ページとも読み直す" 0 nothing-to-close; eq "4 回" "$(op_count issues-page)" 4
