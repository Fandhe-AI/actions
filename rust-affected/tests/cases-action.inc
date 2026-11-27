# shellcheck shell=bash disable=SC2016,SC2034,SC2154 # 変数と関数を test.sh と共有する。$ を含む文字列はそのまま渡す
# action.yml の本体（action.sh）を検査する。affected.sh の出力の検証と mode は、偽の affected.sh（STUB）で、全体実行に
# 倒す条件は、実際の affected.sh と偽の cargo（cases-json.inc の json_repo）で、mode=on の cargo-scope が空になることを見る。
# README と action.yml と affected.sh の語彙・入力の対応も照合する

ACTION=${SUT%/*}/action.sh
ACTION_YML=${SUT%/*}/action.yml
README=${SUT%/*}/README.md
for f in "$ACTION" "$ACTION_YML" "$README"; do
  [ -f "$f" ] || { echo "無い: $f" >&2; exit 2; }
done
AMODE=on

# action.sh を実行する。$GITHUB_OUTPUT には先に 1 行を置き、追記であること（上書きしないこと）も確かめる
run_action() { # action.sh のパス
  GHO_FILE=$ROOT/gho
  printf 'pre=1\n' > "$GHO_FILE" || exit 2
  ERR=$ROOT/err
  ensure_hist
  AOUT=$(PATH=$TEST_PATH GITHUB_OUTPUT=$GHO_FILE MODE=$AMODE CODE_FILES=$LIST MANIFEST_PATH=$MANIFEST MAX_PERCENT=$PERCENT \
    FEATURE_ARGS=$FEAT RUNNER_TEMP=$RT "$SUT_BASH" "$1" 2> "$ERR")
  ARC=$?
  GHO=$(cat "$GHO_FILE" && printf x)
}

# 終了コード 0・$GITHUB_OUTPUT は 5 行だけ・ログは 1 行・エラー出力なし・一時ファイルが残らない
act() { # 名前 cargo-scope observed-scope reason affected-count member-count [action.sh]
  local want
  run_action "${7:-$ACTION}"
  want="pre=1"$'\n'"cargo-scope=$2"$'\n'"observed-scope=$3"$'\n'"reason=$4"$'\n'"affected-count=$5"$'\n'"member-count=$6"$'\n'x
  if [ "$ARC" = 0 ] && [ "$GHO" = "$want" ] && [ ! -s "$ERR" ] && [ -z "$(ls -A "$RT" 2> /dev/null)" ] &&
    [ "$AOUT" = "rust-affected: reason=$4 cargo-scope=[$2] observed-scope=[$3] affected-count=$5 member-count=$6" ]; then
    ok
  else
    ng "action: $1: rc=$ARC out=[$GHO] log=[$AOUT] err=$(cat "$ERR")"
  fi
}
# mode=on で全体実行（cargo-scope も observed-scope も空）
act_full() { # 名前 理由 [affected-count member-count]
  act "$1" "" "" "$2" "${3:-}" "${4:-}"
}

# --- 偽の affected.sh（action.sh の写しと同じディレクトリに置く。本番に差し替えの入口を作らない）
STUB=$ROOT/stub
mkdir -p "$STUB" && cp "$ACTION" "$STUB/action.sh" || exit 2
printf '%s\n' 'echo ran >> "$RA_STUB_MARK"' '[ -z "${RA_STUB_ERR:-}" ] || printf "%s\n" "$RA_STUB_ERR" >&2' \
  'cat "$RA_STUB_OUT"' 'exit "$RA_STUB_RC"' > "$STUB/affected.sh" || exit 2
export RA_STUB_OUT=$ROOT/stub-out RA_STUB_MARK=$ROOT/stub-ran RA_STUB_RC=0 RA_STUB_ERR=""
# 偽の affected.sh の出力は printf の書式で渡す（コマンド置換が削る末尾の改行と NUL も書ける）
# shellcheck disable=SC2059 # 書式として解釈させる
stub() { # 名前 終了コード 偽の affected.sh の出力の書式 期待（cargo-scope observed-scope reason affected-count member-count）
  printf "$3" > "$RA_STUB_OUT" || exit 2
  RA_STUB_RC=$2
  act "stub: $1" "$4" "$5" "$6" "$7" "$8" "$STUB/action.sh"
}
stub_bad() { # 名前 終了コード 偽の affected.sh の出力
  stub "$1" "$2" "$3" "" "" affected-failed "" ""
}
new_repo
LIST=$ROOT/stub-list HIST=manual EXP="" PRH=""
# 4 行の出力の書式（改行は \\n のまま返す）
L4() { printf 'scope=%s\\nreason=%s\\naffected-count=%s\\nmember-count=%s\\n' "$@"; }

# 正しい出力は mode に従ってそのまま出す
stub "scoped" 0 "$(L4 '-p a -p b' scoped 2 3)" '-p a -p b' '-p a -p b' scoped 2 3
stub "件数つきの全体実行" 0 "$(L4 '' max-percent 3 3)" '' '' max-percent 3 3
stub "件数なしの全体実行" 0 "$(L4 '' no-code-files '' '')" '' '' no-code-files '' ''
AMODE=observe
stub "observe の scoped" 0 "$(L4 '-p a -p b' scoped 2 3)" '' '-p a -p b' scoped 2 3
stub "observe の全体実行" 0 "$(L4 '' max-percent 3 3)" '' '' max-percent 3 3
AMODE=on
# 語彙の一覧（affected.sh の先頭）の理由はすべて通す
REASONS=$(sed -n '/^#   reason=/,/^#   affected-count=/p' "$SUT" | sed -n 's/^#     //p' | tr ' ' '\n' | sed '/^$/d')
[ "$(printf '%s\n' "$REASONS" | wc -l | tr -d ' ')" = 31 ] || { echo "affected.sh の理由の一覧を読めない: $REASONS" >&2; exit 2; }
for r in $REASONS; do
  stub "理由 $r" 0 "$(L4 '' "$r" '' '')" '' '' "$r" '' ''
done

# 終了コードと形の誤りは全体実行（affected-failed）
stub_bad "0 以外（出力あり）" 1 "$(L4 '-p a' scoped 1 2)"
stub_bad "0 以外（出力なし）" 1 ""
stub_bad "0 以外（全体実行の出力）" 3 "$(L4 '' max-percent 2 2)"
stub_bad "出力なし" 0 ""
stub_bad "3 行" 0 $'scope=-p a\nreason=scoped\naffected-count=1\n'
stub_bad "5 行" 0 "$(L4 '-p a' scoped 1 2)"'x=y\n'
stub_bad "前に行" 0 x=y\\n"$(L4 '-p a' scoped 1 2)"
stub_bad "空行を足す" 0 "$(L4 '-p a' scoped 1 2)"'\n'
stub_bad "末尾に改行が無い" 0 $'scope=-p a\nreason=scoped\naffected-count=1\nmember-count=2'
stub_bad "CRLF" 0 $'scope=-p a\r\nreason=scoped\r\naffected-count=1\r\nmember-count=2\r\n'
stub_bad "並びが違う" 0 $'reason=scoped\nscope=-p a\naffected-count=1\nmember-count=2\n'
stub_bad "キーの重複" 0 $'scope=-p a\nscope=-p a\naffected-count=1\nmember-count=2\n'
stub_bad "キーの綴り" 0 $'Scope=-p a\nreason=scoped\naffected-count=1\nmember-count=2\n'
stub_bad "キーの前に空白" 0 $' scope=-p a\nreason=scoped\naffected-count=1\nmember-count=2\n'
stub_bad "NUL" 0 "$(L4 '-p a' scoped 1 2)"'\000'
stub_bad "途中の NUL" 0 "$(L4 '-p a\000' scoped 1 2)"
for r in foo Scoped 'scoped ' ' scoped' 'max-percent x' '' 'scoped;x' 'not_pull_request' invalid-mode affected-failed '-' 'x\nreason=scoped'; do
  stub_bad "知らない理由 [$r]" 0 "$(L4 '' "$r" '' '')"
done
stub_bad "scoped で scope が空" 0 "$(L4 '' scoped 1 2)"
stub_bad "全体実行で scope がある" 0 "$(L4 '-p a' max-percent 1 2)"
stub_bad "全体実行で scope がある（件数なし）" 0 "$(L4 '-p a' not-pull-request '' '')"
for s in '-p a;id' '-p $(id)' '-p `id`' '-p a -p' '-p  a' ' -p a' '-p a ' '-p -a' '-pa' 'a' '-p a|b' '-p a=b' '-p a/b' '-p あ' '--workspace' \
  $'-p a\r' $'-p a\t' '-p a -p b,c'; do
  stub_bad "使えない scope: $(printf %q "$s")" 0 "$(L4 "$s" scoped 1 2)"
done
stub_bad "scope の改行" 0 $'scope=-p a\n-p b\nreason=scoped\naffected-count=1\nmember-count=2\n'
stub_bad "crate の数と affected-count が違う" 0 "$(L4 '-p a -p b' scoped 1 3)"
stub_bad "crate の数と affected-count が違う（多い）" 0 "$(L4 '-p a' scoped 2 3)"
stub_bad "affected-count が member-count を超える" 0 "$(L4 '-p a -p b' scoped 2 1)"
# crate 名は昇順（LC_ALL=C のバイト順で狭義単調増加）。重複と順序の乱れは全体実行。件数は crate の数と合わせる
stub_bad "crate の重複" 0 "$(L4 '-p a -p a' scoped 2 3)"
stub_bad "離れた crate の重複" 0 "$(L4 '-p a -p b -p a' scoped 3 4)"
stub_bad "逆順" 0 "$(L4 '-p b -p a' scoped 2 3)"
stub_bad "途中の逆順" 0 "$(L4 '-p a -p c -p b' scoped 3 4)"
stub_bad "小文字を大文字より前に置く" 0 "$(L4 '-p a -p B' scoped 2 3)"
stub_bad "_ を - より前に置く" 0 "$(L4 '-p a_b -p a-b' scoped 2 3)"
stub_bad "長い名前を前に置く" 0 "$(L4 '-p a-b -p a' scoped 2 3)"
stub_bad "数字を大文字より後に置く" 0 "$(L4 '-p B -p 1' scoped 2 3)"
stub "バイト順の昇順" 0 "$(L4 '-p 1 -p B -p _x -p a -p a-b -p a_b' scoped 6 7)" \
  '-p 1 -p B -p _x -p a -p a-b -p a_b' '-p 1 -p B -p _x -p a -p a-b -p a_b' scoped 6 7
stub "大文字は小文字より前" 0 "$(L4 '-p B -p a' scoped 2 3)" '-p B -p a' '-p B -p a' scoped 2 3
stub_bad "件数が片方だけ（affected）" 0 "$(L4 '' max-percent 2 '')"
stub_bad "件数が片方だけ（member）" 0 "$(L4 '' max-percent '' 2)"
stub_bad "scoped で件数が無い" 0 "$(L4 '-p a' scoped '' '')"
for c in 0 01 -1 +1 1.0 ' 1' '1 ' x 1e3 0x1 9999999999; do
  stub_bad "使えない件数 [$c]" 0 "$(L4 '-p a' scoped "$c" 2)"
  stub_bad "使えない member-count [$c]" 0 "$(L4 '' max-percent 1 "$c")"
done
# affected.sh のエラー出力は出さない（workflow command になりうる）
RA_STUB_ERR='::error::x'; stub "エラー出力を捨てる" 0 "$(L4 '-p a' scoped 1 2)" '-p a' '-p a' scoped 1 2; RA_STUB_ERR=""
RA_STUB_ERR='::error::x'; stub_bad "エラー出力を捨てる（失敗）" 1 ""; RA_STUB_ERR=""

# mode は完全一致だけ。それ以外は affected.sh を起動せずに全体実行（invalid-mode）
# shellcheck disable=SC2059
printf "$(L4 '-p a' scoped 1 2)" > "$RA_STUB_OUT"; RA_STUB_RC=0
for m in '' On ON 'on ' ' on' $'on\n' 'observe,' Observe 'observe ' true false off yes 1 '*' 'on;observe'; do
  rm -f "$RA_STUB_MARK"; AMODE=$m
  act "mode [$(printf %q "$m")]" "" "" invalid-mode "" "" "$STUB/action.sh"
  if [ -e "$RA_STUB_MARK" ]; then ng "mode [$m]: affected.sh を起動した"; else ok; fi
done
# 呼び出し元の BASHOPTS で nocasematch が有効でも、mode の綴りを区別する（cases-json.inc の nocase-bash を使う。
# BASHOPTS を読むのは bash 4.1 以降で、3.2 では対照と同じ検査になる）
SAVE_BASH=$SUT_BASH; SUT_BASH=$ROOT/nocase-bash; AMODE=On
act "mode [On]（BASHOPTS=nocasematch）" "" "" invalid-mode "" "" "$STUB/action.sh"
SUT_BASH=$SAVE_BASH
AMODE=on
rm -f "$RA_STUB_MARK"
LOG=$(GITHUB_OUTPUT=$ROOT/gho-unset env -u MODE "$SUT_BASH" "$STUB/action.sh" 2>&1); RC=$?
if [ "$RC" = 0 ] && [ "$(cat "$ROOT/gho-unset")" = "$(printf 'cargo-scope=\nobserved-scope=\nreason=invalid-mode\naffected-count=\nmember-count=')" ] &&
  [ ! -e "$RA_STUB_MARK" ]; then ok; else ng "mode が未設定: rc=$RC $LOG"; fi
# $GITHUB_OUTPUT に書けなければ失敗
if LOG=$(GITHUB_OUTPUT=$ROOT/no/such MODE=on "$SUT_BASH" "$STUB/action.sh" 2>&1); then ng "GITHUB_OUTPUT に書けないのに成功した: $LOG"; else ok; fi
if LOG=$(env -u GITHUB_OUTPUT MODE=on "$SUT_BASH" "$STUB/action.sh" 2>&1); then ng "GITHUB_OUTPUT 無しで成功した: $LOG"; else ok; fi
if [ -e /dev/full ]; then
  if LOG=$(GITHUB_OUTPUT=/dev/full MODE=on "$SUT_BASH" "$STUB/action.sh" 2>&1); then ng "GITHUB_OUTPUT が満杯なのに成功した: $LOG"; else ok; fi
else
  skip 1 "/dev/full が無い" "GITHUB_OUTPUT が満杯のときの失敗"
fi
HIST=auto

# --- 全体実行に倒す条件（実際の affected.sh。mode=on で cargo-scope が空）
json_repo a:a: z:z:
changed a/x; act "対照（on）" '-p a' '-p a' scoped 1 2
AMODE=observe; act "対照（observe）" '' '-p a' scoped 1 2; AMODE=on
EVENT=push; act_full "PR 以外のイベント" not-pull-request; EVENT=pull_request
LIST=""; act_full "changed-paths が全体実行（code-files が空）" no-code-files
for p in Cargo.lock rust-toolchain rust-toolchain.toml .cargo/config.toml .github/workflows/ci.yml; do
  changed a/x "$p"; act_full "ルートの $p" build-config-changed
done
for p in Cargo.toml a/Cargo.toml; do
  changed a/x "$p"; act_full "$p" manifest-changed
done
for line in '[patch.crates-io]' '[replace]'; do
  json_repo a:a: z:z:
  printf '%s\n' "$line" >> Cargo.toml && git add -A > /dev/null 2>&1 || exit 2
  changed a/x; act_full "ルートの Cargo.toml の $line" dependency-override
done
# a が workspace の外（exclude したパッケージ）を path 依存で使う。外のファイルはどの member にも属さない
json_repo a:a: y:y: z:z:
mkdir -p ext/src && : > ext/Cargo.toml && : > ext/src/lib.rs || exit 2
edit_json '.packages[0].dependencies += [{name: "ext", source: null, req: "*", kind: null, rename: null, optional: false, target: null, path: ($root + "/ext")}]'
changed z/x; act "外の path 依存の対照" '-p a -p z' '-p a -p z' scoped 2 3
PERCENT=100; changed ext/src/lib.rs; act_full "workspace の外の path 依存先の変更" unmapped-path
changed docs/x.txt; act_full "どの member にも属さないパス" unmapped-path
# 別の workspace（sibling-roots は未実装）。その中の変更はどの member にも属さない
mkdir -p fuzz/src && printf '[workspace]\n' > fuzz/Cargo.toml && : > fuzz/src/main.rs || exit 2
changed fuzz/src/main.rs; act_full "別の workspace の中の変更" unmapped-path
changed fuzz/Cargo.toml; act_full "別の workspace の Cargo.toml" manifest-changed
changed fuzz/Cargo.lock; act_full "別の workspace の Cargo.lock" build-config-changed
json_repo a:a: z:z:
PERCENT=50; changed a/x; act_full "max-percent" max-percent 1 2; PERCENT=100
FEAT='--features x'; act_full "feature-args" feature-args; FEAT=""
FEAT='--all-features'; act "feature-args（--all-features）" '-p a' '-p a' scoped 1 2; FEAT=""
MANIFEST=none/Cargo.toml; act_full "manifest-path の誤り" invalid-manifest-path; MANIFEST=Cargo.toml
mkdir -p "$ROOT/failcargo" && printf '#!/bin/sh\nexit 101\n' > "$ROOT/failcargo/cargo" && chmod +x "$ROOT/failcargo/cargo" || exit 2
TEST_PATH=$ROOT/failcargo:$REAL_PATH; act_full "cargo の失敗" metadata-failed; TEST_PATH=$FAKE:$REAL_PATH
rm -f "$RA_TEST_JSON.ran"; AMODE=bogus; act "mode の誤り" "" "" invalid-mode "" ""; AMODE=on
if [ -e "$RA_TEST_JSON.ran" ]; then ng "mode の誤りで cargo を起動した"; else ok; fi
# 実際の判定が出す並び（cases-json の「名前の順序はバイト順」）を、action.sh の昇順の検査がそのまま通す
json_repo B:B: a:a:n\>B _x:_x:n\>B 1:1:n\>B 'a-b:a-b:n>B' 'a_b:a_b:n>B' z:z:
changed B/src/lib.rs
act "実際の判定の並び（バイト順）" '-p 1 -p B -p _x -p a -p a-b -p a_b' '-p 1 -p B -p _x -p a -p a-b -p a_b' scoped 6 7

# --- changed-paths の code-files をそのまま受け取る（テストマージコミットの HEAD^1..HEAD）
json_repo a:a: 'b:b:n>a' z:z:
mkdir -p docs && echo x > docs/x.md || exit 2
{ git add -A && git commit -qm base && git checkout -q -b pr; } || exit 2
BASE=$(git rev-parse HEAD) || exit 2
echo y >> docs/x.md && echo y >> a/src/lib.rs || exit 2
{ git add -A && git commit -qm change; } || exit 2
PR=$(git rev-parse HEAD) || exit 2
{ git checkout -q --detach "$BASE" && git merge -q --no-ff --no-edit "$PR"; } || exit 2
mkdir -p "$ROOT/cpa-rt" && : > "$ROOT/cpa-out" || exit 2
GITHUB_OUTPUT=$ROOT/cpa-out RUNNER_TEMP=$ROOT/cpa-rt SKIP_GLOBS='docs/**' ALWAYS_RUN_GLOBS='' EVENT_NAME=pull_request \
  EXPECTED_SHA=$(git rev-parse HEAD) PR_HEAD_SHA=$PR "$SUT_BASH" "$HERE/../../changed-paths/changed-paths.sh" > /dev/null 2>&1
LIST=$(sed -n 's/^code-files=//p' "$ROOT/cpa-out")
HIST=manual EXP=$(git rev-parse HEAD) PRH=$PR
act "changed-paths と組み合わせる" '-p a -p b' '-p a -p b' scoped 2 3
EVENT=push; act_full "changed-paths と組み合わせる（PR 以外）" not-pull-request; EVENT=pull_request
HIST=auto

# --- 語彙と入力の照合
# action.sh の許可リスト = affected.sh の一覧 + scoped
ACT_REASONS=$(sed -n "/^readonly AFFECTED_REASONS='/,/'\$/p" "$ACTION" | sed "s/^readonly AFFECTED_REASONS='//; s/'\$//" | tr ' ' '\n' | sed '/^$/d' | sort)
WANT_REASONS=$({ printf '%s\n' "$REASONS"; echo scoped; } | sort)
if [ "$ACT_REASONS" = "$WANT_REASONS" ]; then ok; else ng "action.sh の理由の一覧が affected.sh と違う: $(diff <(echo "$ACT_REASONS") <(echo "$WANT_REASONS") | tr '\n' ' ')"; fi
# README の理由の一覧 = affected.sh の一覧 + scoped + action.sh の理由（invalid-mode・affected-failed）
# 表の見出し（| `reason` | 意味 |）は除く
DOC_REASONS=$(sed -n '/^### reason の一覧/,/^#/p' "$README" | sed -n 's/^| `\([a-z-]*\)` |.*/\1/p' | grep -vx reason | sort)
WANT_DOC=$({ printf '%s\n' "$WANT_REASONS"; echo invalid-mode; echo affected-failed; } | sort)
if [ "$DOC_REASONS" = "$WANT_DOC" ]; then ok; else ng "README の理由の一覧が違う: $(diff <(echo "$DOC_REASONS") <(echo "$WANT_DOC") | tr '\n' ' ')"; fi
# action.yml の run に式を書かない（script injection の防止）。env で渡す
RUN_BODY=$(awk '/^      run: \|$/ { on = 1; next } on && /^        / { print; next } on { exit }' "$ACTION_YML")
if [ -n "$RUN_BODY" ] && ! grep -qF '${{' <<< "$RUN_BODY" && [ "$RUN_BODY" = '        set -euo pipefail
        bash "${GITHUB_ACTION_PATH}/action.sh"' ]; then ok; else ng "action.yml の run: [$RUN_BODY]"; fi
# action.sh と affected.sh が読む入力は、action.yml の env がすべて渡す（名前と値の対応まで見る）
ENV_BODY=$(awk '/^      env:$/ { on = 1; next } on && /^        [A-Z_]+: / { print; next } on { exit }' "$ACTION_YML")
WANT_ENV='        MODE: ${{ inputs.mode }}
        CODE_FILES: ${{ inputs.code-files }}
        MANIFEST_PATH: ${{ inputs.manifest-path }}
        MAX_PERCENT: ${{ inputs.max-percent }}
        FEATURE_ARGS: ${{ inputs.feature-args }}
        EVENT_NAME: ${{ github.event_name }}
        EXPECTED_SHA: ${{ github.sha }}
        PR_HEAD_SHA: ${{ github.event.pull_request.head.sha }}'
if [ "$ENV_BODY" = "$WANT_ENV" ]; then ok; else ng "action.yml の env: [$ENV_BODY]"; fi
for name in MODE CODE_FILES MANIFEST_PATH MAX_PERCENT FEATURE_ARGS EVENT_NAME EXPECTED_SHA PR_HEAD_SHA; do
  if grep -q "\${${name}[:}-]" "$ACTION" "$SUT"; then ok; else ng "どの script も読まない env: $name"; fi
done
# inputs はすべて env で使い、README の Inputs の表にある
INPUTS=$(awk '/^inputs:$/ { on = 1; next } on && /^  [a-z-]+:$/ { sub(/:$/, ""); sub(/^  /, ""); print; next } on && /^[^ ]/ { exit }' "$ACTION_YML")
[ "$(printf '%s\n' "$INPUTS" | wc -l | tr -d ' ')" = 5 ] || { echo "action.yml の inputs を読めない: $INPUTS" >&2; exit 2; }
for name in $INPUTS; do
  if grep -qF "\${{ inputs.$name }}" <<< "$ENV_BODY" && grep -q "^| \`$name\` |" "$README"; then ok; else ng "input $name が env か README に無い"; fi
done
OUTPUTS=$(awk '/^outputs:$/ { on = 1; next } on && /^  [a-z-]+:$/ { sub(/:$/, ""); sub(/^  /, ""); print; next } on && /^[^ ]/ { exit }' "$ACTION_YML")
if [ "$(printf '%s\n' "$OUTPUTS" | tr '\n' ' ')" = "cargo-scope observed-scope reason affected-count member-count " ]; then ok; else ng "action.yml の outputs: $OUTPUTS"; fi
for name in $OUTPUTS; do
  if grep -qF "value: \${{ steps.affected.outputs.$name }}" "$ACTION_YML" && grep -q "^| \`$name\` |" "$README"; then ok; else ng "output $name"; fi
done
INC_END=cases-action
