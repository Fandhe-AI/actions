# shellcheck shell=bash disable=SC2016,SC2034,SC2154 # test.sh から読み込み、変数と関数を test.sh と共有する
# 目印は、本文の先頭のメタデータ（README の「管理対象」）だけから読む（#275）。同じ bot の別の workflow が作った Issue に、
# 目印が引用・コード例・途中の行として入り、同じラベルが付いていても、どの読み取りの経路（ラベルの一覧・単体取得・作成者の
# 一覧）でも管理対象にしない。起動の目印（run の ID と試行）・種別の目印・起票元の目印も、先頭のメタデータの中だけを読む
M='<!-- main-red-issue:123 -->' BY='<!-- main-red-by:9001-1 -->' FENCE='```'

# --- 管理の目印が先頭のメタデータに無い本文（jq の文字列の中身。\n は改行）。どれも、ほかの行は管理対象のものと同じ
shapes=(
  "2 行目:x\\n$M\\n$K_F\\n$BY\\nx"
  "空行の後:\\n$M\\n$K_F\\n$BY\\nx"
  "末尾の行:x\\n$K_F\\n$BY\\n$M"
  "引用:> $M\\n> $K_F\\n> $BY\\nx"
  "引用（空白なし）:>$M\\n$K_F\\n$BY\\nx"
  "コードブロック:$FENCE\\n$M\\n$K_F\\n$BY\\n$FENCE"
  "インデントのコード:    $M\\n$K_F\\n$BY\\nx"
  "前に文字:x$M\\n$K_F\\n$BY\\nx"
  "後に文字:$M x\\n$K_F\\n$BY\\nx"
  "前に空白: $M\\n$K_F\\n$BY\\nx"
  "2 回続く:$M$M\\n$K_F\\n$BY\\nx"
  "別の workflow の ID:<!-- main-red-issue:1234 -->\\n$K_F\\n$BY\\nx"
  "ID の前方一致:<!-- main-red-issue:12 -->\\n$K_F\\n$BY\\nx"
)
for s in "${shapes[@]}"; do
  name=${s%%:*} body=${s#*:}
  set_body="| .body = \"$body\""
  # ラベルの一覧: 緑なら触らず、単体取得もしない。赤なら、管理対象が無いものとして起票する
  new completed success; issue 1 "$set_body"
  check "ラベルの一覧（緑）: $name の目印は管理対象にしない" 0 nothing-to-close; no_write; eq "単体取得しない" "$(op_count issue-get)" 0
  new completed failure; labeled; issue 1 "$set_body"
  check "ラベルの一覧（赤）: $name の目印は管理対象にしない" 0 opened; eq "書き込み" "$(writes)" issue-create
  eq "1 は変えない" "$(jq -r '.[0] | "\(.number) \(.state) \(.title)"' "$STUB/issues.json")" "1 open t"
  # 単体取得: 一覧（反映の遅れ）では先頭に目印があり、単体取得の本文では無い
  new completed success; issue 1 "$set_body"; jq "map(.body = \"$M\\n$K_F\\nx\")" "$STUB/issues.json" > "$STUB/list.json" || exit 2
  check "単体取得: $name の目印は管理対象にしない" 0 nothing-to-close; no_write
  new completed failure; labeled; issue 1 "$set_body"; jq "map(.body = \"$M\\n$K_U\\nx\")" "$STUB/issues.json" > "$STUB/list.json" || exit 2
  check "単体取得（赤）: $name の目印は管理対象にしない" 0 opened; eq "書き込み" "$(writes)" issue-create
  # 作成者の一覧: 起票を断られた後に探すとき、この起動の目印があっても、自分の起票とみなさない（close しない。断られた起票は
  # 起票し直さないので、見つからないまま失敗する）
  new completed failure; labeled; issue 1 "| .labels = [] $set_body"; echo 'gh: x (HTTP 403)' > "$STUB/fail/issue-create"
  check "作成者の一覧: $name の目印を自分の起票とみなさない" 1 ""; one_create; eq "見つけない" "$(printf '%s\n' "$LOG" | grep -c 'この起動の起票を見つけた$')" 0
  eq "触らない" "$(open_numbers)" "1"
done

# --- 起動の目印（run の ID と試行）が先頭のメタデータに無いか、似た形のもの。管理の目印と種別の目印は先頭にある
by_shapes=(
  "末尾の行:$M\\n$K_F\\nx\\n$BY"
  "空行の後:$M\\n$K_F\\n\\n$BY"
  "引用:$M\\n$K_F\\nx\\n> $BY"
  "コードブロック:$M\\n$K_F\\nx\\n$FENCE\\n$BY\\n$FENCE"
  "前に文字:$M\\n$K_F\\nx$BY"
  "後に文字:$M\\n$K_F\\n$BY x"
  "同じ行に 2 つ:$M\\n$K_F\\n$BY$BY"
  "試行が別:$M\\n$K_F\\n<!-- main-red-by:9001-11 -->"
  "run の ID が別:$M\\n$K_F\\n<!-- main-red-by:19001-1 -->"
  "run の ID の前方一致:$M\\n$K_F\\n<!-- main-red-by:900-1 -->"
)
for s in "${by_shapes[@]}"; do
  name=${s%%:*} body=${s#*:}
  # 作成者の一覧: 自分の起票とみなさない
  new completed failure; labeled; issue 1 "| .labels = [] | .body = \"$body\""; echo 'gh: x (HTTP 403)' > "$STUB/fail/issue-create"
  check "作成者の一覧: 起動の目印が$name なら自分の起票とみなさない" 1 ""; one_create; eq "見つけない" "$(printf '%s\n' "$LOG" | grep -c 'この起動の起票を見つけた$')" 0
  eq "触らない" "$(open_numbers)" "1"
done
# 単体取得: この起動の起票（ラベルが付かなかったもの）の本文で、起動の目印が先頭のメタデータから外れたら、ラベルの
# 付かなかった起票とみなさない（close しない）。本文の起動の目印の行を、それぞれの形に置き換える
fetch_edits=(
  "末尾の行:sub(\"$BY\\n\"; \"\") + \"\\n$BY\""
  "空行の後:sub(\"$BY\"; \"\\n$BY\")"
  "引用:sub(\"$BY\\n\"; \"\") + \"\\n> $BY\""
  "コードブロック:sub(\"$BY\\n\"; \"\") + \"\\n$FENCE\\n$BY\\n$FENCE\""
  "前に文字:sub(\"$BY\"; \"x$BY\")"
  "後に文字:sub(\"$BY\"; \"$BY x\")"
  "試行が別:sub(\"$BY\"; \"<!-- main-red-by:9001-11 -->\")"
  "run の ID が別:sub(\"$BY\"; \"<!-- main-red-by:19001-1 -->\")"
)
for s in "${fetch_edits[@]}"; do
  name=${s%%:*} e=${s#*:}
  new completed failure; labeled; : > "$STUB/drop-label"; hook run-list 3 edit "map(.body |= ($e))"
  check "単体取得: ラベルの付かなかった起票の起動の目印が$name なら close しない" 1 ""; eq "起票は 1 回" "$(op_count issue-create)" 1
  eq "close" "$(op_count issue-close)" 0
done
# 対照: 起動の目印が先頭のメタデータにあれば、ラベルの付かなかった起票として close する（上の検査が空振りしないことの確認）
new completed failure; labeled; : > "$STUB/drop-label"; hook run-list 3 edit 'map(.body |= gsub("\n"; "\r\n"))'
check "対照: 改行が \\r\\n でも、先頭のメタデータに起動の目印があれば close する" 1 ""; eq "書き込み" "$(writes)" "issue-create issue-close"

# ラベルの一覧（page_sightings）: 起票の応答を失い番号が分からない間は、ラベルの一覧（捨てた一覧を含む）でラベルが付いていた
# 行の番号を、管理対象かどうか・本文の目印によらず持ち、後で作成者の一覧（厳密な規則 meta）で起票の番号が分かったときに、
# その番号があればラベルを見たものとする（#275 の PR #304 の指摘）。cases-lag.inc の lost_seen_then_unlabeled を元に、
# 確かめる観測（run の一覧 3）のラベルの一覧に 1100 が本文をその形にして現れ（その一覧は捨てる）、待った後の観測（4）の前に
# 人がラベルを外して本文を戻し、作成者の一覧で 1100 を見つける。どの形でも close しない（緑・赤）
sight_edits=(
  "先頭のメタデータのまま:."
  "起動の目印が途中の行:sub(\"$BY\\n\"; \"\") + \"\\n$BY\""
  "起動の目印が引用:sub(\"$BY\\n\"; \"\") + \"\\n> $BY\""
  "起動の目印がコードブロック:sub(\"$BY\\n\"; \"\") + \"\\n$FENCE\\n$BY\\n$FENCE\""
  "起動の目印が無い:sub(\"$BY\\n\"; \"\")"
  "管理の目印が無い（管理対象でない行）:sub(\"$M\\n\"; \"\")"
)
for s in "${sight_edits[@]}"; do
  name=${s%%:*} e=${s#*:}
  for c in failure success; do
    if [ "$c" = failure ]; then lost_seen_then_unlabeled; else lost_seen_then_unlabeled success; fi
    hook run-list 3 edit "map(if .number == 1100 then .orig = .body | .body |= ($e) else . end)"
    hook run-list 4 edit 'map(if .number == 1100 then .body = .orig | del(.orig) else . end)'
    if [ "$c" = failure ]; then rc=1 result=""; else rc=0 result=nothing-to-close; fi
    check "番号が分からない間にラベルの一覧で見た起票（${c}）: $name" "$rc" "$result"
    eq "後で番号が分かってもラベルを見たものとし、close しない" "$(writes)/$(jq -r '.[] | select(.number == 1100) | .state' "$STUB/issues.json")" "issue-create/open"
    eq "一覧を捨てた" "$(changed_msg)" 1
    eq "作成者の一覧で見つけた" "$(printf '%s\n' "$LOG" | grep -c 'この起動の起票を見つけた$')" 1
  done
done
# 対照: 番号が分からない間に見たのがほかの番号だけなら、後で番号が分かった起票にラベルが無ければ close する（持った番号は
# close を止める方向にしか働かず、ほかの番号を守るために起票の close を止めない）
for c in failure success; do
  new completed "$c"; labeled; fill_page; : > "$STUB/drop-label"; echo lost > "$STUB/fail/issue-create"
  [ "$c" = failure ] || { list_run 1001; run_json 1001 5 1 completed failure; hook run-list 3 run completed success; }
  if [ "$c" = failure ]; then rc=1 result=""; else rc=0 result=nothing-to-close; fi
  check "対照: 番号が分からない間に、ほかの番号だけを見た（${c}）" "$rc" "$result"
  eq "ラベルの付かなかった起票は close する" "$(writes)/$(jq -r '.[] | select(.number == 1100) | .state' "$STUB/issues.json")" "issue-create issue-close/closed"
done

# --- 種別の目印は先頭のメタデータの中だけを読む（失敗の目印が引用や途中の行にあっても、失敗とみなさない）
for s in "途中の行:$M\\n$K_U\\nx\\n$K_F" "引用:$M\\n$K_U\\n> $K_F" "コードブロック:$M\\n$K_U\\nx\\n$FENCE\\n$K_F\\n$FENCE" \
  "空行の後:$M\\n$K_U\\n\\n$K_F" "後に文字:$M\\n$K_U\\n$K_F x" "種別なしで途中の行:$M\\nx\\n$K_F"; do
  new completed failure; labeled; issue 1 "| .body = \"${s#*:}\""
  check "種別: 失敗の目印が${s%%:*}なら、失敗に置き換える" 0 updated; eq "題名" "$(last .title)" "main の CI が失敗: CI"
done
# 先頭のメタデータの中なら、起票元の目印の後でも読む。改行が \r\n でも読む
new completed failure; labeled; issue 1 "| .body = \"$M\\n<!-- main-red-by:777-1 -->\\n$K_F\\nx\""
check "種別: 先頭のメタデータの中なら、起票元の目印の後の失敗の目印も読む" 0 already-open; no_write
new completed failure; labeled; issue 1 "| .body = \"$M\\r\\n$K_F\\r\\nx\\r\\n追記\""
check "種別: 改行が \\r\\n でも、失敗の目印を読む" 0 already-open; no_write

# --- 起票元の目印も先頭のメタデータの中だけを読む（更新で残すのはその中のものだけ。\r は残さない）
new completed failure; labeled
issue 1 "| .body = \"$M\\n$K_U\\n<!-- main-red-by:777-1 -->\\nx\\n<!-- main-red-by:991-1 -->\\n> <!-- main-red-by:992-1 -->\\n$FENCE\\n<!-- main-red-by:993-1 -->\\n$FENCE\""
check "起票元の目印: 先頭のメタデータの外のものは残さない" 0 updated; eq "目印" "$(bymark)" "main-red-by:777-1 "
new completed failure; labeled; issue 1 "| .body = \"$M\\n$K_U\\n<!-- main-red-by:777-1 --> x\\n<!-- main-red-by:778-1 -->\\nx\""
check "起票元の目印: 前後に文字のある行で先頭のメタデータは終わる" 0 updated; eq "目印" "$(bymark)" ""
new completed failure; labeled; issue 1 "| .body = \"$M\\r\\n$K_U\\r\\n<!-- main-red-by:777-1 -->\\r\\nx\\r\\n追記\""
check "起票元の目印: 改行が \\r\\n でも読み、\\r は残さない" 0 updated; eq "目印" "$(bymark)" "main-red-by:777-1 "
eq "\\r を残さない" "$(last .body | tr -cd '\r' | wc -c | tr -d ' ')" 0

# --- 人が本文の末尾に書き足しても（改行が \r\n になっても）、どの経路でも管理対象のまま
crlf='| .body = "'"$M"'\r\n'"$K_F"'\r\nx\r\n\r\n> '"$M"'\r\n追記"'
new completed success; issue 1 "$crlf"
check "末尾の追記（\\r\\n）: ラベルの一覧と単体取得で管理対象" 0 closed; eq "open" "$(open_numbers)" ""
new completed success; issue 1 "$crlf"; jq "map(.body = \"$M\\n$K_F\\nx\")" "$STUB/issues.json" > "$STUB/list.json" || exit 2
check "末尾の追記（\\r\\n）: 単体取得だけが追記後の本文でも管理対象" 0 closed
new completed failure; labeled; echo lost > "$STUB/fail/issue-create"; hook lookup 1 edit 'map(.body |= (gsub("\n"; "\r\n") + "\r\n追記"))'
check "末尾の追記（\\r\\n）: 作成者の一覧で、応答を失った起票を見つける" 0 opened; eq "起票は 1 回" "$(op_count issue-create)" 1
eq "見つけた" "$(printf '%s\n' "$LOG" | grep -c 'この起動の起票を見つけた$')" 1

# --- 目印の照合の規則は 1 か所（jq の meta）にあり、どの経路もそれを使う
CASE="目印の照合は 1 か所"; LOG=""; RC=-
eq "本文を読むのは meta だけ" "$(grep -c '\.body' "$SUT")" 1
eq "管理の目印と起動の目印を照合するのは meta と by_this_run だけ" "$(grep -cE 'env\.(RUN_)?MARKER' "$SUT")" 2
eq "部分一致で探さない" "$(grep -cE '(^|[^A-Za-z_])(contains|scan|match|test)\(|index\(env\.(RUN_)?MARKER' "$SUT")" 0
eq "経路ごとに meta から作った条件を使う" "$(grep -cE 'select\(\.state == \\"open\\" and mine and labeled\)|\(mine \| not\)|elif by_this_run|select\(mine and by_this_run\)' "$SUT")" 4
# 番号が分からない間にラベルの一覧で見た番号は、宣言・記録（page_sightings）・合流（created_is）の 3 か所だけで使い、
# 単体取得の対象（SEEN）・予算の見積もり（reserve）・管理対象の判定には入れない
eq "番号が分からない間に見た番号を使うのは記録と合流だけ" "$(grep -n 'LISTED_UNKNOWN' "$SUT" | grep -vE '^[0-9]+: *#' | grep -c .)" 4
eq "合流は saw_mine_label を通す" "$(grep -c 'has "${LISTED_UNKNOWN}" "$1"; then saw_mine_label "$1"' "$SUT")" 1
eq "番号が分かるのは created_is だけ" "$(grep -cE 'CREATED=' "$SUT")" 2
