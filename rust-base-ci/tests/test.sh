#!/usr/bin/env bash
# rust-base-ci.yml の skip-globs / always-run-globs / affected-mode を、workflow から取り出した step の定義と run で検査する。
# 使い方: test.sh <検査対象の bash> <rust-base-ci.yml> [<比べる変更前の rust-base-ci.yml>]
#
# 式（if・with の ${{ }}）は手元で評価できないので、構造で確かめる:
#   - 新しい step の if は、既定の input（skip-globs: ''・affected-mode: off）で必ず偽になる形だけ
#   - 既存の step の if に足した項は、既定で必ず真になる形（`steps.paths.outputs.run != 'false'` など。skip された
#     step の output は空）だけ
#   - 3 つ目の引数を渡すと、新しい step を除き、足した項と checkout の fetch-depth を外した残りが、変更前の
#     workflow の step と 1 字も違わないこと（run・with・env・uses を含む。コメント行と空行は比べない）。集約ジョブは
#     コメントを含めて変更前と完全に同じこと。deny ジョブはこの比較の対象外（skip の判定が無いことは常に検査する）
# 新しい step の run（affected-mode の検証・範囲を絞った cargo test・通知）は、取り出して偽の cargo で実行する。
# deny の cargo-deny の導入の run は、偽の rustup と cargo で実行する。
# 実際に step が skip されてジョブが success になることは、GitHub の上で動かして確かめる（このテストの対象外）。
# shellcheck disable=SC2016 # 展開させない文字列（偽コマンドの本文とテストの入力）を単一引用符で書く
set -uo pipefail
SUT_BASH=$1
WORKFLOW=$(cd "$(dirname -- "$2")" && pwd)/$(basename -- "$2")
BASELINE=${3:-}
if [ -n "$BASELINE" ]; then
  BASELINE=$(cd "$(dirname -- "$BASELINE")" && pwd)/$(basename -- "$BASELINE")
fi
ROOT=$(mktemp -d "${TMPDIR:-/tmp}/rust-base-ci-test.XXXXXX") || exit 2
trap 'rm -rf "$ROOT"' EXIT
ROOT=$(cd "$ROOT" && pwd -P) || exit 2
mkdir -p "$ROOT/bin" "$ROOT/steps" || exit 2

pass=0 fail=0 skip=0
ok() { pass=$((pass + 1)); }
ng() {
  fail=$((fail + 1))
  printf 'FAIL %s\n' "$*"
}
expect() { # 名前 実際 期待
  if [ "$2" = "$3" ]; then ok; else ng "$1: got=[$2] want=[$3]"; fi
}

# skip-globs が効くジョブ。deny は依存の監査なので skip しない（changed-paths の規約）
JOBS='fmt clippy test'
GATE=" && steps.paths.outputs.run != 'false'"
SCOPE_EQ=" && steps.affected.outputs.cargo-scope == ''"
DEPTH="          fetch-depth: \${{ inputs.skip-globs != '' && github.event_name == 'pull_request' && 2 || 1 }}"
SEP=$'\036'

# job の定義を、job の先頭（job 単位のキー）と step ごとの塊に分けて SEP で区切って出す。
# コメントだけの行と空行は除く（run の中のコメントも除くが、比べる両方から同じに除く）
blocks() { # ファイル job
  awk -v job="  $2:" -v sep="$SEP" '
    $0 == job { injob = 1; printf "%s", sep; next }
    injob && /^  [^ ]/ { exit }
    !injob { next }
    /^      - / { printf "%s", sep }
    /^[ ]*#/ || /^[ ]*$/ { next }
    { print }
  ' "$1"
}

# 名前の step の塊（最初の一致）
block_of() { # ファイル job 名前
  blocks "$1" "$2" | awk -v RS="$SEP" -v want="      - name: $3" 'index($0, want "\n") == 1 { printf "%s", $0; exit }'
}

# 名前の step の run の本文（字下げを外す。コメント行も残す）
run_of() { # job 名前
  awk -v job="  $1:" -v want="      - name: $2" '
    $0 == job { injob = 1; next }
    injob && /^  [^ ]/ { exit }
    !injob { next }
    /^      - / { if (instep) exit; instep = ($0 == want); next }
    !instep { next }
    inrun && /^          / { print substr($0, 11); next }
    inrun && /^$/ { print; next }
    { inrun = ($0 == "        run: |") }
  ' "$WORKFLOW"
}

# step の 1 つのキーの値（8 字下げの `key: value` の value）
field_of() { # 塊 キー
  printf '%s\n' "$1" | awk -v key="        $2: " 'index($0, key) == 1 { print substr($0, length(key) + 1); exit }'
}

# ---- input ----
input_default() { # 名前
  awk -v want="      $1:" '
    $0 == want { on = 1; next }
    on && /^      [^ ]/ { exit }
    on && /^        default: / { print substr($0, 18); exit }
  ' "$WORKFLOW"
}
expect "skip-globs の既定" "$(input_default skip-globs)" "''"
expect "always-run-globs の既定" "$(input_default always-run-globs)" "''"
expect "affected-mode の既定" "$(input_default affected-mode)" "'off'"
# rust-affected 側で意味を保留している入力は足さない（README の「差分実行」節）
expect "affected-extra-edges を足さない" "$(grep -c -e 'affected-extra-edges' -e 'affected-sibling-roots' "$WORKFLOW")" 0
# reusable workflow に concurrency を足さない（呼び出し元の group と一致して自分を止める）
expect "concurrency を書かない" "$(grep -v '^[ ]*#' "$WORKFLOW" | grep -c 'concurrency:')" 0

# ---- 参照 ----
while IFS= read -r line; do
  case "$line" in
    *"uses: Fandhe-AI/actions/"*@latest) ok ;;
    *"uses: Fandhe-AI/"*) ng "Fandhe-AI/actions は @latest で参照する: $line" ;;
    *"uses: "*@[0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]*" # v"*)
      sha=${line#*@}; sha=${sha%% *}
      if [[ "$sha" =~ ^[0-9a-f]{40}$ ]]; then ok; else ng "第三者の action は SHA で固定する: $line"; fi
      ;;
    *) ng "参照の形: $line" ;;
  esac
done < <(grep -E '^ +(- )?uses: ' "$WORKFLOW")
expect "allow-network-install を付けない" "$(grep -v '^[ ]*#' "$WORKFLOW" | grep -c 'allow-network-install')" 0

# ---- deny ジョブは skip の判定を持たない ----
deny_all=$(blocks "$WORKFLOW" deny)
expect "deny に skip の判定を入れない" \
  "$(printf '%s' "$deny_all" | grep -c -e 'steps.paths' -e 'changed-paths' -e 'skip-globs' -e 'always-run-globs' -e 'fetch-depth')" 0
expect "deny の checkout の with は persist-credentials だけ" \
  "$(printf '%s' "$deny_all" | awk -v RS="$SEP" 'NR == 3' | grep '^          ')" "          persist-credentials: false"

# ---- skip-globs が効く 3 つのジョブの構造 ----
for job in $JOBS; do
  all=$(blocks "$WORKFLOW" "$job")
  header=$(printf '%s' "$all" | awk -v RS="$SEP" 'NR == 2 { printf "%s", $0; exit }')
  case "$header" in
    *$'\n    if:'* | *$'\n    needs:'*) ng "$job: ジョブ単位の if / needs を付けない" ;;
    *) ok ;;
  esac
  # 1 番目は checkout、2 番目は changed-paths
  first=$(printf '%s' "$all" | awk -v RS="$SEP" 'NR == 3 { printf "%s", $0; exit }')
  second=$(printf '%s' "$all" | awk -v RS="$SEP" 'NR == 4 { printf "%s", $0; exit }')
  case "$first" in
    "      - name: Checkout"$'\n'*) ok ;;
    *) ng "$job: 最初の step が Checkout でない" ;;
  esac
  expect "$job: checkout の persist-credentials" "$(printf '%s\n' "$first" | grep -c '^          persist-credentials: false$')" 1
  expect "$job: checkout の fetch-depth" "$(printf '%s\n' "$first" | grep -c -F -x -e "$DEPTH")" 1
  expect "$job: checkout の with はほかに無い" "$(printf '%s\n' "$first" | grep -c '^          ')" 2
  expect "$job: changed-paths は checkout の直後" "$second" "      - name: 変更が skip-globs のパスだけかを判定
        id: paths
        if: inputs.skip-globs != ''
        uses: Fandhe-AI/actions/changed-paths@latest
        with:
          skip-globs: \${{ inputs.skip-globs }}
          always-run-globs: \${{ inputs.always-run-globs }}"
  # 通知の step は run=false のときだけ（既定では output が空で偽）
  notice=$(block_of "$WORKFLOW" "$job" "skip の通知")
  expect "$job: 通知の if" "$(field_of "$notice" if)" "steps.paths.outputs.run == 'false'"
  expect "$job: run == 'false' を使うのは通知だけ" "$(printf '%s' "$all" | grep -c "steps.paths.outputs.run == 'false'")" 1
  expect "$job: run == 'true' で判定しない" "$(printf '%s' "$all" | grep -c "steps.paths.outputs.run == 'true'")" 0

  # 判定より後の step は、判定の項を持つか、それを持つ step の出力だけで動く
  while IFS= read -r -d "$SEP" b; do
    [ -n "$b" ] || continue
    name=$(printf '%s\n' "$b" | awk 'NR == 1 { sub(/^      - name: /, ""); print }')
    cond=$(field_of "$b" if)
    case "$name" in
      Checkout | "変更が skip-globs のパスだけかを判定" | "skip の通知" | "Cargo.toml の有無を判定" | \
        "Cargo.toml と deny.toml の有無を判定" | "deny-checks の検証" | "affected-mode の検証")
        continue
        ;;
    esac
    case "$name" in
      "      "* | "    "*) continue ;; # job の先頭
    esac
    case "$cond" in
      *"$GATE" | *"$GATE$SCOPE_EQ" | *"$GATE && steps.affected.outputs.cargo-scope != ''") ok ;;
      "steps.cache-save-decision.outputs.save == 'true'") ok ;;
      *) ng "$job: 判定の項が無い step: $name (if: $cond)" ;;
    esac
    # Cargo.toml の有無の判定は残す（Cargo.toml を持たない呼び出し元がある）
    case "$cond" in
      "steps.cache-save-decision.outputs.save == 'true'") ;;
      *"has_cargo == 'true'"* | *"has_deny == 'true'"*) ok ;;
      *) ng "$job: Cargo.toml の有無の条件が無い step: $name" ;;
    esac
    # 判定の項は 1 回だけ、最後に（足した項以外を変えない）。bash 3.2 は $( ) の中の case のパターンの ) を
    # 閉じ括弧と取り違えるので、期待値は $( ) の外で決める
    want=1
    case "$cond" in steps.cache-save-decision*) want=0 ;; esac
    expect "$job: 判定の項は 1 つ: $name" "$(printf '%s\n' "$cond" | grep -o "steps.paths.outputs.run" | grep -c .)" "$want"
  done < <(printf '%s%s' "$all" "$SEP")
done

# ---- test ジョブ ----
order=$(blocks "$WORKFLOW" test | awk -v RS="$SEP" '{ n = split($0, l, "\n"); sub(/^      - name: /, "", l[1]); print l[1] }')
pos() { printf '%s\n' "$order" | grep -n -F -x -e "$1" | head -n 1 | cut -d: -f1; }
p_detect=$(pos "Cargo.toml の有無を判定")
p_mode=$(pos "affected-mode の検証")
p_setup=$(pos "Setup Rust toolchain")
p_affected=$(pos "変更した crate とその逆依存を判定")
p_restore=$(pos "Restore cargo cache")
p_full=$(pos "cargo test --workspace --all-features")
p_scoped=$(pos "cargo test（変更した crate とその逆依存）")
for v in "$p_detect" "$p_mode" "$p_setup" "$p_affected" "$p_restore" "$p_full" "$p_scoped"; do
  [ -n "$v" ] || { ng "test: step が見つからない（並び: $order）"; break; }
done
if [ -n "$p_detect" ] && [ -n "$p_mode" ] && [ -n "$p_setup" ] && [ -n "$p_affected" ] && [ -n "$p_restore" ] \
  && [ -n "$p_full" ] && [ -n "$p_scoped" ]; then
  # rust-affected は toolchain の後、cache の restore と cargo test（PR のコードの実行）より前
  if [ "$p_detect" -lt "$p_mode" ] && [ "$p_mode" -lt "$p_affected" ] && [ "$p_setup" -lt "$p_affected" ] \
    && [ "$p_affected" -lt "$p_restore" ] && [ "$p_restore" -lt "$p_full" ] && [ "$p_full" -lt "$p_scoped" ]; then
    ok
  else
    ng "test: step の並び: $order"
  fi
fi
mode_b=$(block_of "$WORKFLOW" test "affected-mode の検証")
expect "affected-mode の検証の if（既定では動かない）" "$(field_of "$mode_b" if)" "inputs.affected-mode != 'off'"
expect "affected-mode の検証の id" "$(field_of "$mode_b" id)" "affected-mode"
aff_b=$(block_of "$WORKFLOW" test "変更した crate とその逆依存を判定")
expect "rust-affected の if" "$(field_of "$aff_b" if)" \
  "(steps.affected-mode.outputs.mode == 'observe' || steps.affected-mode.outputs.mode == 'on') && steps.detect.outputs.has_cargo == 'true'$GATE"
expect "rust-affected の step" "$aff_b" "      - name: 変更した crate とその逆依存を判定
        id: affected
        if: $(field_of "$aff_b" if)
        uses: Fandhe-AI/actions/rust-affected@latest
        with:
          code-files: \${{ steps.paths.outputs.code-files }}
          mode: \${{ steps.affected-mode.outputs.mode }}
          manifest-path: Cargo.toml
          feature-args: --all-features"
full_b=$(block_of "$WORKFLOW" test "cargo test --workspace --all-features")
expect "全体実行の if" "$(field_of "$full_b" if)" \
  "steps.detect.outputs.has_cargo == 'true'$GATE && steps.affected.outputs.cargo-scope == ''"
expect "全体実行の run" "$(run_of test "cargo test --workspace --all-features")" "set -euo pipefail
cargo test --workspace --all-features"
scoped_b=$(block_of "$WORKFLOW" test "cargo test（変更した crate とその逆依存）")
expect "範囲を絞った cargo test の if" "$(field_of "$scoped_b" if)" \
  "steps.detect.outputs.has_cargo == 'true'$GATE && steps.affected.outputs.cargo-scope != ''"
expect "範囲を絞った cargo test の env" "$(printf '%s\n' "$scoped_b" | grep '^          [A-Z_]*: ')" \
  "          AFFECTED_MODE: \${{ steps.affected-mode.outputs.mode }}
          CARGO_SCOPE: \${{ steps.affected.outputs.cargo-scope }}"
for job in fmt clippy deny; do
  expect "$job に affected-mode を使わない" "$(blocks "$WORKFLOW" "$job" | grep -c -e 'affected' -e 'cargo-scope')" 0
done

# ---- 集約ジョブの runner（macOS・Windows の指定は Linux にし、他は runner-label のまま） ----
expect "rust-base-ci-complete の runs-on" \
  "$(awk '$0 == "  rust-base-ci-complete:" { on = 1; next } on && /^    runs-on: / { print; exit }' "$WORKFLOW")" \
  "    runs-on: \${{ (startsWith(inputs.runner-label, 'macos-') || startsWith(inputs.runner-label, 'windows-')) && 'ubuntu-latest' || inputs.runner-label }}"

# ---- 変更前との比較（既定の input での実行内容が同じ） ----
if [ -n "$BASELINE" ]; then
  # 集約ジョブは、コメントと空行を含めて変更前と完全に同じ
  job=rust-base-ci-complete
  # job の直前のコメント（`  # ---` の見出し）から、次の job の見出しの前まで
  section() {
    awk -v job="  $2:" '
      !on && /^  #/ { head = head $0 "\n"; next }
      !on && $0 == job { on = 1; printf "%s", head; print; next }
      !on { head = ""; next }
      /^  #/ || /^  [^ ]/ { exit }
      { print }
    ' "$1"
  }
  if [ "$(section "$BASELINE" "$job")" = "$(section "$WORKFLOW" "$job")" ] && [ -n "$(section "$WORKFLOW" "$job")" ]; then
    ok
  else
    ng "$job: 変更前と完全に同じでない"
    diff <(section "$BASELINE" "$job") <(section "$WORKFLOW" "$job") | head -n 40
  fi
  for job in $JOBS rust-base-ci-complete; do
    blocks "$BASELINE" "$job" > "$ROOT/base.$job" || exit 2
    # 新しい step を除き、足した項と fetch-depth を外す
    blocks "$WORKFLOW" "$job" | awk -v RS="$SEP" -v ORS="" -v sep="$SEP" -v depth="$DEPTH" -v gate="$GATE" -v scope_eq="$SCOPE_EQ" '
      function strip(line, suffix,   n) {
        n = length(suffix)
        if (length(line) > n && substr(line, length(line) - n + 1) == suffix) return substr(line, 1, length(line) - n)
        return line
      }
      NR == 1 { next }
      {
        if (index($0, "        id: paths\n") || index($0, "        id: affected-mode\n") || index($0, "        id: affected\n") \
          || index($0, "      - name: skip の通知\n") == 1 || index($0, "      - name: cargo test（変更した crate とその逆依存）\n") == 1) next
        n = split($0, l, "\n"); out = ""
        for (i = 1; i <= n; i++) {
          if (i == n && l[i] == "") break
          if (l[i] == depth) continue
          if (index(l[i], "        if: ") == 1) {
            l[i] = strip(l[i], scope_eq)
            l[i] = strip(l[i], gate)
          }
          out = out l[i] "\n"
        }
        printf "%s%s", sep, out
      }
    ' > "$ROOT/new.$job" || exit 2
    if cmp -s "$ROOT/base.$job" "$ROOT/new.$job"; then
      ok
    else
      ng "$job: 既定の input で変更前と違う step がある"
      diff "$ROOT/base.$job" "$ROOT/new.$job" | tr "$SEP" '@' | head -n 40
    fi
  done
  # 変更前と同じ数の step が残る（新しい step の除き過ぎ・入れ忘れが無い）
  for job in $JOBS; do
    expect "$job: 既存の step の数" "$(tr -cd "$SEP" < "$ROOT/new.$job" | wc -c | tr -d ' ')" \
      "$(tr -cd "$SEP" < "$ROOT/base.$job" | wc -c | tr -d ' ')"
  done
else
  skip=$((skip + 1))
fi

# ---- run の実行 ----
{
  printf '#!/bin/sh\n'
  printf 'for a in "$@"; do printf "[%%s]" "$a"; done >> "$RBC_REC"\n'
  printf 'printf "\\n" >> "$RBC_REC"\n'
} > "$ROOT/bin/cargo" || exit 2
chmod +x "$ROOT/bin/cargo" || exit 2
SYS_PATH=/usr/bin:/bin
OUT=$ROOT/out REC=$ROOT/rec LOG=$ROOT/log

# step の run を取り出した env で実行する。RC・出力（$GITHUB_OUTPUT）・cargo の呼び出し・ログを残す
run_step() { # ファイル 環境変数の代入...
  local file=$1
  shift
  : > "$OUT"; : > "$REC"
  env -i PATH="$ROOT/bin:$SYS_PATH" HOME="$ROOT" GITHUB_OUTPUT="$OUT" RBC_REC="$REC" "$@" "$SUT_BASH" "$file" > "$LOG" 2>&1
  RC=$?
}

run_of test "affected-mode の検証" > "$ROOT/steps/mode.sh"
run_of test "cargo test（変更した crate とその逆依存）" > "$ROOT/steps/scoped.sh"
run_of test "cargo test --workspace --all-features" > "$ROOT/steps/full.sh"
for f in mode scoped full; do
  [ -s "$ROOT/steps/$f.sh" ] || ng "run を取り出せない: $f"
done

# affected-mode: 完全一致の off / observe / on だけを受け付ける。skip-globs が空なら off
mode_case() { # 名前 mode skip-globs 期待の終了コード 期待の出力
  run_step "$ROOT/steps/mode.sh" AFFECTED_MODE="$2" SKIP_GLOBS="$3"
  expect "affected-mode: $1" "$RC:$(cat "$OUT")" "$4:$5"
}
mode_case "off" off 'docs/**' 0 "mode=off"
mode_case "observe" observe 'docs/**' 0 "mode=observe"
mode_case "on" on 'docs/**' 0 "mode=on"
mode_case "on で skip-globs が空" on '' 0 "mode=off"
mode_case "observe で skip-globs が空" observe '' 0 "mode=off"
mode_case "空白だけの skip-globs は空でない" on ' ' 0 "mode=on"
run_step "$ROOT/steps/mode.sh" AFFECTED_MODE=on SKIP_GLOBS=''
expect "skip-globs が空のときの通知" "$(grep -c '^::notice::skip-globs が空のため' "$LOG")" 1
for bad in On ON Observe 'on ' ' on' $'on\n' $'on\nobserve' '' 'true' '1' 'auto' "on'" 'o n' '::warning::x'; do
  mode_case "不正: [$bad]" "$bad" 'docs/**' 1 ""
  mode_case "不正（skip-globs が空）: [$bad]" "$bad" '' 1 ""
  case "$(cat "$LOG")" in
    *"::warning::x"*) ng "指定値をログに出さない: [$bad]" ;;
    *) ok ;;
  esac
done

# 範囲を絞った cargo test: --workspace だけを置き換え、--locked と --manifest-path を付ける
run_step "$ROOT/steps/scoped.sh" AFFECTED_MODE=on CARGO_SCOPE='-p a -p b-c -p d_e'
expect "範囲を絞った cargo test" "$RC:$(cat "$REC")" \
  "0:[test][--locked][--manifest-path][Cargo.toml][-p][a][-p][b-c][-p][d_e][--all-features]"
run_step "$ROOT/steps/scoped.sh" AFFECTED_MODE=on CARGO_SCOPE='-p only'
expect "1 つの crate" "$RC:$(cat "$REC")" "0:[test][--locked][--manifest-path][Cargo.toml][-p][only][--all-features]"
for m in observe off '' On; do
  run_step "$ROOT/steps/scoped.sh" AFFECTED_MODE="$m" CARGO_SCOPE='-p a'
  expect "mode が on でないのに scope がある: [$m]" "$RC:$(cat "$REC")" "1:"
done
for bad in '' '-p' '-p ' '--workspace' '-p a --workspace' '-p a -p' '-p a  -p b' ' -p a' '-p a ' '-p -a' '-pa' \
  '-p a;b' '-p a$(x)' '-p a/b' '-p a.b' $'-p a\n-p b' $'-p a\t-p b' '-p a -p b --exclude c' 'p a' '-p ä'; do
  run_step "$ROOT/steps/scoped.sh" AFFECTED_MODE=on CARGO_SCOPE="$bad"
  expect "不正な scope: [$bad]" "$RC:$(cat "$REC")" "1:"
done

# 全体実行の step は変更前のコマンドのまま
run_step "$ROOT/steps/full.sh"
expect "全体実行の cargo test" "$RC:$(cat "$REC")" "0:[test][--workspace][--all-features]"

# 通知は固定の文言の 1 行だけ
for job in $JOBS; do
  run_of "$job" "skip の通知" > "$ROOT/steps/notice.sh"
  run_step "$ROOT/steps/notice.sh"
  case "$RC:$(cat "$LOG")" in
    "0:::notice::変更が skip-globs に一致するパスだけのため "*"をスキップしました") ok ;;
    *) ng "$job: 通知: $RC:$(cat "$LOG")" ;;
  esac
  expect "$job: 通知は 1 行" "$(grep -c . "$LOG")" 1
done

# ---- deny: cargo-deny の導入 ----
# 導入済みの stable は更新せず、無いときだけ導入する。偽の rustup と cargo は呼び出しを REC に残す
mkdir -p "$ROOT/deny" || exit 2
cat > "$ROOT/deny/rustup" <<'EOF' || exit 2
#!/bin/sh
echo "rustup $*" >> "$RBC_REC"
case "$1 $2" in
  "run stable")
    [ -e "$RBC_STATE/stable" ] || exit 1
    if [ "$3" = cargo ] && [ -e "$RBC_STATE/no-cargo" ]; then exit 1; fi
    echo "$3 1.100.0" ;;
  "toolchain install")
    [ ! -e "$RBC_STATE/install-fails" ] || exit 1
    : > "$RBC_STATE/stable" ;;
esac
EOF
cat > "$ROOT/deny/cargo" <<'EOF' || exit 2
#!/bin/sh
if [ "$1" = deny ]; then
  [ -e "$RBC_STATE/deny" ] && echo "cargo-deny 0.20.2"
  exit 0
fi
echo "cargo[${RUSTUP_TOOLCHAIN:-}] $*" >> "$RBC_REC"
[ -z "${RBC_FAIL:-}" ] || exit 101
: > "$RBC_STATE/deny"
EOF
chmod +x "$ROOT/deny/rustup" "$ROOT/deny/cargo" || exit 2
run_of deny "Ensure cargo-deny (build with dedicated stable toolchain)" > "$ROOT/steps/deny.sh"
[ -s "$ROOT/steps/deny.sh" ] || ng "run を取り出せない: deny"

deny_case() { # 名前 状態のファイル（空白区切り） cargo install の失敗（空か 1）
  rm -rf "$ROOT/state"
  mkdir -p "$ROOT/state" || exit 2
  local f
  for f in $2; do : > "$ROOT/state/$f"; done
  run_step "$ROOT/steps/deny.sh" PATH="$ROOT/deny:$SYS_PATH" VERSION=0.20.2 RBC_STATE="$ROOT/state" RBC_FAIL="$3"
}
BUILD='cargo[stable] install --locked --force cargo-deny@0.20.2'
deny_case "導入済みの cargo-deny" "deny" ""
expect "cargo-deny が導入済みなら rustup を呼ばない" "$RC:$(cat "$REC")" "0:"
deny_case "stable あり" "stable" ""
expect "導入済みの stable は更新しない" "$RC:$(cat "$REC")" "0:rustup run stable rustc --version
rustup run stable cargo --version
$BUILD"
deny_case "stable なし" "" ""
expect "stable が無ければ導入する" "$RC:$(cat "$REC")" "0:rustup run stable rustc --version
rustup toolchain install stable --profile minimal
rustup run stable rustc --version
$BUILD"
deny_case "cargo の無い stable" "stable no-cargo" ""
expect "cargo が動かなければ導入する" "$RC:$(grep -c '^rustup toolchain install stable --profile minimal$' "$REC")" "0:1"
deny_case "stable の導入失敗" "install-fails" ""
expect "stable の導入に失敗したらビルドしない" "$RC:$(grep -c '^cargo' "$REC")" "1:0"
deny_case "ビルド失敗" "stable" 1
expect "cargo install の失敗で止まる" "$RC:$(grep -c '^::error::cargo-deny のインストールに失敗しました' "$LOG")" "1:1"
expect "失敗しても stable を更新しない" "$(grep -c 'toolchain install' "$REC")" 0

# 取り出した run を shellcheck にかける（入っていれば）
if command -v shellcheck > /dev/null 2>&1; then
  for f in mode scoped full notice deny; do
    if shellcheck -s bash "$ROOT/steps/$f.sh" > "$LOG" 2>&1; then ok; else ng "shellcheck: $f"; cat "$LOG"; fi
  done
else
  skip=$((skip + 1))
fi

printf 'bash=%s pass=%s fail=%s skip=%s\n' "$("$SUT_BASH" -c 'echo $BASH_VERSION')" "$pass" "$fail" "$skip"
[ "$fail" = 0 ]
