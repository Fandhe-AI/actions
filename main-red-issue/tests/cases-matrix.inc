# shellcheck shell=bash disable=SC2034,SC2154 # test.sh から読み込み、変数と関数を test.sh と共有する
# 書き込み × 変化の時点 × 結果 × 直前の状態変化の表。1 行が 1 マスで、期待する終了コード・result・書き込みの並びを固定する。
# どのマスでも、書き込みの可否（gh-stub）・書き込みの間の観測・正常終了時の目標の状態は check が確かめる。
#
# 書き込み: label（ラベル作成）/ create（起票）/ update（更新）/ close（緑の close）/ dup（重複の close）/
#           orphan（ラベルの付かなかった起票の close）
# 時点:     before（判定の後、直前の観測の前に変わる → 書き込まない）/ late（直前の観測の後、最後の確認の前に変わる → 書き込まない）/
#           during（最後の確認の後、書き込みと同時に変わる → 次の周で直す）
# 結果:     ok / refused（HTTP 403。断られた）/ lost（行われたが応答が無い）/ gone（行われず応答も無い）
# （push と rerun は run と同じ経路なので、during の結果は ok と gone だけ）
# 状態変化: none / run（赤は新しい緑、緑は新しい赤）/ push（新しい run が未完了）/ rerun（同じ run の再実行）/
#           t-closed・t-unlabel・t-unmark・t-unkind・t-label（対象の Issue。unmark は目印、unkind は種別の目印だけを外す）/
#           k-closed・k-unlabel・k-unmark・k-unkind（残す Issue）/
#           l-created・l-deleted（ラベル）/ own（小さい番号の Issue が並行して起票される）
matrix_change() { # 操作 何回目か 書き込み 状態変化
  local target=1 green=success red=failure
  case $3 in dup) target=3 ;; update) target=2 ;; esac
  case $4 in
    none) ;;
    run) if [ "$3" = close ]; then hook "$1" "$2" run completed "$red"; else hook "$1" "$2" run completed "$green"; fi ;;
    push) hook "$1" "$2" run queued ;;
    rerun) if [ "$3" = close ]; then hook "$1" "$2" rerun completed "$red"; else hook "$1" "$2" rerun completed "$green"; fi ;;
    t-closed) hook "$1" "$2" edit "map(if .number == $target then .state = \"closed\" else . end)" ;;
    t-unlabel) hook "$1" "$2" edit "map(if .number == $target then .labels = [] else . end)" ;;
    t-unmark) hook "$1" "$2" edit "map(if .number == $target then .body = \"x\" else . end)" ;;
    t-unkind) hook "$1" "$2" edit "map(if .number == $target then .body |= sub(\"<!-- main-red-kind:[a-z]+ -->\"; \"\") else . end)" ;;
    t-label) hook "$1" "$2" edit "map(if .number == $target then .labels = [{name: \"main-red:123\"}] else . end)" ;;
    k-closed) hook "$1" "$2" edit 'map(if .number == 2 then .state = "closed" else . end)' ;;
    k-unlabel) hook "$1" "$2" edit 'map(if .number == 2 then .labels = [] else . end)' ;;
    k-unkind) hook "$1" "$2" edit 'map(if .number == 2 then .body |= sub("<!-- main-red-kind:[a-z]+ -->"; "") else . end)' ;;
    k-unmark) hook "$1" "$2" edit 'map(if .number == 2 then .body = "x" else . end)' ;;
    l-created) hook "$1" "$2" label ;;
    l-deleted) hook "$1" "$2" unlabel ;;
    own) hook "$1" "$2" other "$5" failure ;;
    *) echo "不明な状態変化: $4" >&2; exit 2 ;;
  esac
}
matrix_cell() { # 書き込み 時点 結果 状態変化 終了コード result 書き込みの並び（空白区切り）
  local op guard=2 nth=1 other=40
  case $1 in
    label) new completed failure; op=label-create ;;
    create) new completed failure; labeled; op=issue-create ;;
    update) new completed failure; labeled; issue 2 "$unv"; op=issue-update; other=1 ;;
    close) new completed success; labeled; issue 1; op=issue-close; other=2 ;;
    dup) new completed failure; labeled; issue 2; issue 3; op=issue-close; other=1 ;;
    orphan) new completed failure; labeled; : > "$STUB/drop-label"; op=issue-close; guard=5 ;;
  esac
  case $2 in
    before) matrix_change run-list "$guard" "$1" "$4" "$other" ;;
    late) matrix_change run-list "$((guard + 1))" "$1" "$4" "$other" ;;
    during) matrix_change "$op" "$nth" "$1" "$4" "$other" ;;
  esac
  case $3 in
    ok) ;;
    refused) echo 'gh: Forbidden (HTTP 403)' > "$STUB/fail/$op" ;;
    lost) echo lost > "$STUB/fail/$op" ;;
    gone) echo 'gh: Bad Gateway (HTTP 502)' > "$STUB/fail/$op" ;;
  esac
  check "表: $1 / $2 / $3 / $4" "$5" "${6#-}"
  eq "書き込みの並び" "$(writes)" "${7:-}"
}
while read -r write time outcome change rc result order; do
  matrix_cell "$write" "$time" "$outcome" "$change" "$rc" "$result" "$order"
done << 'CELLS'
label during ok none 0 opened label-create issue-create
label during refused none 0 opened label-create label-create issue-create
label during lost none 0 opened label-create issue-create
label during gone none 0 opened label-create label-create issue-create
label before ok run 0 nothing-to-close
label late ok run 0 nothing-to-close
label during ok run 0 nothing-to-close label-create
label during refused run 0 nothing-to-close label-create
label during lost run 0 nothing-to-close label-create
label during gone run 0 nothing-to-close label-create
label before ok push 0 pending
label late ok push 0 pending
label during ok push 0 pending label-create
label during gone push 0 pending label-create
label before ok rerun 0 nothing-to-close
label late ok rerun 0 nothing-to-close
label during ok rerun 0 nothing-to-close label-create
label during gone rerun 0 nothing-to-close label-create
label before ok l-created 0 opened issue-create
label during ok l-created 0 opened label-create issue-create
label during refused l-created 0 opened label-create issue-create
label during lost l-created 0 opened label-create issue-create
label during gone l-created 0 opened label-create issue-create
label before ok own 0 already-open
label during ok own 0 already-open label-create
label during refused own 0 already-open label-create
label during lost own 0 already-open label-create
label during gone own 0 already-open label-create
create during ok none 0 opened issue-create
create during refused none 0 opened issue-create issue-create
create during lost none 0 opened issue-create
create during gone none 1 - issue-create
create before ok run 0 nothing-to-close
create late ok run 0 nothing-to-close
create during ok run 0 closed issue-create issue-close
create during refused run 0 nothing-to-close issue-create
create during lost run 0 closed issue-create issue-close
create during gone run 1 - issue-create
create before ok push 0 pending
create late ok push 0 pending
create during ok push 0 pending issue-create
create during gone push 1 - issue-create
create before ok rerun 0 nothing-to-close
create late ok rerun 0 nothing-to-close
create during ok rerun 0 closed issue-create issue-close
create during gone rerun 1 - issue-create
create before ok l-deleted 0 opened label-create issue-create
create during ok l-deleted 0 opened issue-create
create during refused l-deleted 0 opened issue-create label-create issue-create
create during lost l-deleted 0 opened issue-create
create during gone l-deleted 1 - issue-create
create before ok own 0 already-open
create during ok own 0 already-open issue-create issue-close
create during refused own 0 already-open issue-create
create during lost own 0 already-open issue-create issue-close
create during gone own 1 - issue-create
update during ok none 0 updated issue-update
update during refused none 0 updated issue-update issue-update
update during lost none 0 updated issue-update
update during gone none 0 updated issue-update issue-update
update before ok run 0 closed issue-close
update late ok run 0 closed issue-close
update during ok run 0 closed issue-update issue-close
update during refused run 0 closed issue-update issue-close
update during lost run 0 closed issue-update issue-close
update during gone run 0 closed issue-update issue-close
update before ok push 0 pending
update late ok push 0 pending
update during ok push 0 pending issue-update
update during gone push 0 pending issue-update
update before ok rerun 0 closed issue-close
update late ok rerun 0 closed issue-close
update during ok rerun 0 closed issue-update issue-close
update during gone rerun 0 closed issue-update issue-close
update before ok t-closed 0 opened issue-create
update late ok t-closed 0 opened issue-create
update during ok t-closed 0 opened issue-update issue-create
update during refused t-closed 0 opened issue-update issue-create
update during lost t-closed 0 opened issue-update issue-create
update during gone t-closed 0 opened issue-update issue-create
update before ok t-unlabel 0 opened issue-create
update late ok t-unlabel 0 opened issue-create
update during ok t-unlabel 0 opened issue-update issue-create
update during refused t-unlabel 0 opened issue-update issue-create
update during lost t-unlabel 0 opened issue-update issue-create
update during gone t-unlabel 0 opened issue-update issue-create
update before ok t-unmark 0 opened issue-create
update late ok t-unmark 0 opened issue-create
update during ok t-unmark 0 updated issue-update
update during refused t-unmark 0 opened issue-update issue-create
update during lost t-unmark 0 updated issue-update
update during gone t-unmark 0 opened issue-update issue-create
update before ok own 0 already-open issue-close
update during ok own 0 updated issue-update issue-close
update during refused own 0 already-open issue-update issue-close
update during lost own 0 updated issue-update issue-close
update during gone own 0 updated issue-update issue-close
close during ok none 0 closed issue-close
close during refused none 0 closed issue-close issue-close
close during lost none 0 closed issue-close
close during gone none 0 closed issue-close issue-close
close before ok run 0 already-open
close late ok run 0 already-open
close during ok run 0 opened issue-close issue-create
close during refused run 0 already-open issue-close
close during lost run 0 opened issue-close issue-create
close during gone run 0 already-open issue-close
close before ok push 0 pending
close late ok push 0 pending
close during ok push 0 pending issue-close
close during gone push 0 pending issue-close
close before ok rerun 0 already-open
close late ok rerun 0 already-open
close during ok rerun 0 opened issue-close issue-create
close during gone rerun 0 already-open issue-close
close before ok t-closed 0 nothing-to-close
close late ok t-closed 0 nothing-to-close
close during ok t-closed 0 closed issue-close
close during refused t-closed 0 nothing-to-close issue-close
close during lost t-closed 0 closed issue-close
close during gone t-closed 0 closed issue-close
close before ok t-unlabel 0 nothing-to-close
close late ok t-unlabel 0 nothing-to-close
close during ok t-unlabel 0 closed issue-close
close during refused t-unlabel 0 nothing-to-close issue-close
close during lost t-unlabel 0 closed issue-close
close during gone t-unlabel 0 closed issue-close
close before ok t-unmark 0 nothing-to-close
close late ok t-unmark 0 nothing-to-close
close during ok t-unmark 0 closed issue-close
close during refused t-unmark 0 nothing-to-close issue-close
close during lost t-unmark 0 closed issue-close
close during gone t-unmark 0 closed issue-close
close before ok own 0 closed issue-close issue-close
close during ok own 0 closed issue-close issue-close
close during refused own 0 closed issue-close issue-close issue-close
close during lost own 0 closed issue-close issue-close
close during gone own 0 closed issue-close issue-close issue-close
dup during ok none 0 already-open issue-close
dup during refused none 0 already-open issue-close issue-close
dup during lost none 0 already-open issue-close
dup during gone none 0 already-open issue-close issue-close
dup before ok run 0 closed issue-close issue-close
dup late ok run 0 closed issue-close issue-close
dup during ok run 0 closed issue-close issue-close
dup during refused run 0 closed issue-close issue-close issue-close
dup during lost run 0 closed issue-close issue-close
dup during gone run 0 closed issue-close issue-close issue-close
dup before ok push 0 pending
dup late ok push 0 pending
dup during ok push 0 pending issue-close
dup during gone push 0 pending issue-close
dup before ok rerun 0 closed issue-close issue-close
dup late ok rerun 0 closed issue-close issue-close
dup during ok rerun 0 closed issue-close issue-close
dup during gone rerun 0 closed issue-close issue-close issue-close
dup before ok t-closed 0 already-open
dup late ok t-closed 0 already-open
dup during ok t-closed 0 already-open issue-close
dup during refused t-closed 0 already-open issue-close
dup during lost t-closed 0 already-open issue-close
dup during gone t-closed 0 already-open issue-close
dup before ok t-unlabel 0 already-open
dup late ok t-unlabel 0 already-open
dup during ok t-unlabel 0 already-open issue-close
dup during refused t-unlabel 0 already-open issue-close
dup during lost t-unlabel 0 already-open issue-close
dup during gone t-unlabel 0 already-open issue-close
dup before ok t-unmark 0 already-open
dup late ok t-unmark 0 already-open
dup during ok t-unmark 0 already-open issue-close
dup during refused t-unmark 0 already-open issue-close
dup during lost t-unmark 0 already-open issue-close
dup during gone t-unmark 0 already-open issue-close
dup before ok k-closed 0 already-open
dup late ok k-closed 0 already-open
dup during ok k-closed 0 opened issue-close issue-create
dup during refused k-closed 0 already-open issue-close
dup during lost k-closed 0 opened issue-close issue-create
dup during gone k-closed 0 already-open issue-close
dup before ok k-unlabel 0 already-open
dup late ok k-unlabel 0 already-open
dup during ok k-unlabel 0 opened issue-close issue-create
dup during refused k-unlabel 0 already-open issue-close
dup during lost k-unlabel 0 opened issue-close issue-create
dup during gone k-unlabel 0 already-open issue-close
dup before ok k-unmark 0 already-open
dup late ok k-unmark 0 already-open
dup during ok k-unmark 0 opened issue-close issue-create
dup during refused k-unmark 0 already-open issue-close
dup during lost k-unmark 0 opened issue-close issue-create
dup during gone k-unmark 0 already-open issue-close
dup before ok own 0 already-open issue-close issue-close
dup during ok own 0 already-open issue-close issue-close
dup during refused own 0 already-open issue-close issue-close issue-close
dup during lost own 0 already-open issue-close issue-close
dup during gone own 0 already-open issue-close issue-close issue-close
orphan during ok none 1 - issue-create issue-close
orphan during refused none 1 - issue-create issue-close issue-close
orphan during lost none 1 - issue-create issue-close
orphan during gone none 1 - issue-create issue-close issue-close
orphan before ok run 0 nothing-to-close issue-create issue-close
orphan late ok run 0 nothing-to-close issue-create issue-close
orphan during ok run 0 nothing-to-close issue-create issue-close
orphan during refused run 0 nothing-to-close issue-create issue-close issue-close
orphan during lost run 0 nothing-to-close issue-create issue-close
orphan during gone run 0 nothing-to-close issue-create issue-close issue-close
orphan before ok push 0 pending issue-create issue-close
orphan late ok push 0 pending issue-create issue-close
orphan during ok push 0 pending issue-create issue-close
orphan during gone push 0 pending issue-create issue-close issue-close
orphan before ok rerun 0 nothing-to-close issue-create issue-close
orphan late ok rerun 0 nothing-to-close issue-create issue-close
orphan during ok rerun 0 nothing-to-close issue-create issue-close
orphan during gone rerun 0 nothing-to-close issue-create issue-close issue-close
orphan before ok t-closed 1 - issue-create
orphan late ok t-closed 1 - issue-create
orphan during ok t-closed 1 - issue-create issue-close
orphan during refused t-closed 1 - issue-create issue-close
orphan during lost t-closed 1 - issue-create issue-close
orphan during gone t-closed 1 - issue-create issue-close
orphan before ok t-unmark 1 - issue-create
orphan late ok t-unmark 1 - issue-create
orphan during ok t-unmark 1 - issue-create issue-close
orphan during refused t-unmark 1 - issue-create issue-close
orphan during lost t-unmark 1 - issue-create issue-close
orphan during gone t-unmark 1 - issue-create issue-close
orphan before ok t-label 0 opened issue-create
orphan late ok t-label 0 opened issue-create
orphan during ok t-label 1 - issue-create issue-close
orphan during refused t-label 0 opened issue-create issue-close
orphan during lost t-label 1 - issue-create issue-close
orphan during gone t-label 0 opened issue-create issue-close
orphan before ok own 0 already-open issue-create issue-close
orphan during ok own 0 already-open issue-create issue-close
orphan during refused own 0 already-open issue-create issue-close issue-close
orphan during lost own 0 already-open issue-create issue-close
orphan during gone own 0 already-open issue-create issue-close issue-close
update before ok t-unkind 0 updated issue-update
update late ok t-unkind 0 updated issue-update
update during ok t-unkind 0 updated issue-update
update during refused t-unkind 0 updated issue-update issue-update
update during lost t-unkind 0 updated issue-update
update during gone t-unkind 0 updated issue-update issue-update
close before ok t-unkind 0 closed issue-close
close late ok t-unkind 0 closed issue-close
close during ok t-unkind 0 closed issue-close
close during refused t-unkind 0 closed issue-close issue-close
close during lost t-unkind 0 closed issue-close
close during gone t-unkind 0 closed issue-close issue-close
dup before ok t-unkind 0 already-open issue-close
dup late ok t-unkind 0 already-open issue-close
dup during ok t-unkind 0 already-open issue-close
dup during refused t-unkind 0 already-open issue-close issue-close
dup during lost t-unkind 0 already-open issue-close
dup during gone t-unkind 0 already-open issue-close issue-close
dup before ok k-unkind 0 updated issue-update issue-close
dup late ok k-unkind 0 updated issue-update issue-close
dup during ok k-unkind 0 updated issue-close issue-update
dup during refused k-unkind 0 updated issue-close issue-update issue-close
dup during lost k-unkind 0 updated issue-close issue-update
dup during gone k-unkind 0 updated issue-close issue-update issue-close
CELLS
