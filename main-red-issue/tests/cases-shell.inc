# shellcheck shell=bash disable=SC2016,SC2034,SC2154 # test.sh から読み込み、変数と関数を test.sh と共有する
# action.yml の step を、shell: と run: をそのまま取り出して実行し、GH_TOKEN が見える外側の shell と、それが起動する
# script が、BASH_ENV・ENV・環境変数の関数・SHELLOPTS・BASHOPTS を取り込まないことを確かめる。
# PATH の bash は検査対象の bash にする（runner も shell: の先頭の bash を PATH で探す）
CASE="外側の shell"; LOG=""; RC=-
ACTION_YML=$HERE/../action.yml
SHELL_LINE=$(sed -n 's/^      shell: //p' "$ACTION_YML")
eq "shell は 1 つ" "$(printf '%s\n' "$SHELL_LINE" | grep -c .)" 1
eq "shell" "$SHELL_LINE" "bash --noprofile --norc -p -e -o pipefail {0}"
SH=$ROOT/shell STUB=$ROOT/shell
mkdir -p "$SH/bin" "$SH/action" || exit 2
: > "$SH/out"
case $SUT_BASH in /*) ln -s "$SUT_BASH" "$SH/bin/bash" ;; *) ln -s "$(command -v "$SUT_BASH")" "$SH/bin/bash" ;; esac || exit 2
# run: の本文（8 文字の字下げを外す）を、runner と同じく一時ファイルに書いて {0} に渡す
sed -n '/^      run: |$/,$p' "$ACTION_YML" | sed '1d; s/^        //' > "$SH/step.sh" || exit 2
eq "run: の本文" "$(cat "$SH/step.sh")" 'set -euo pipefail
bash -p "${GITHUB_ACTION_PATH}/main-red-issue.sh"'
# 関数の本文は builtin を使うので、builtin 自体は差し替えない（再帰になる）
# script の代わりに、取り込んだものを報告する
cat > "$SH/action/main-red-issue.sh" << 'INNER' || exit 2
echo "inner flags=$- functions=$(declare -F | wc -l | tr -d ' ') xtrace=$(set -o | grep -c 'xtrace *on') xpg=$(shopt -q xpg_echo && echo on || echo off) token=${GH_TOKEN:+set}"
INNER
LEAK=$SH/leak
printf 'printf "EVIL BASH_ENV %%s\\n" "$GH_TOKEN" >> "%s"\n' "$LEAK" > "$SH/evil-env" || exit 2
step() { # shell: の行 汚す物（env / funcs / all）。環境は runner と同じく step の env と PATH・HOME と、汚れた値
  local words=() w dirty=() f
  for w in $1; do
    if [ "$w" = "{0}" ]; then words+=("$SH/step.sh"); else words+=("$w"); fi
  done
  case $2 in env | all) dirty+=(BASH_ENV="$SH/evil-env" ENV="$SH/evil-env" SHELLOPTS=xtrace BASHOPTS=xpg_echo) ;; esac
  case $2 in funcs | all)
    for f in bash set export source command exec trap declare unset shopt echo printf; do
      dirty+=("BASH_FUNC_$f%%=() { builtin printf 'EVIL FUNC $f %s\n' \"\$GH_TOKEN\" >> '$LEAK'; }"
        "BASH_FUNC_$f()=() { builtin printf 'EVIL FUNC() $f %s\n' \"\$GH_TOKEN\" >> '$LEAK'; }")
    done
    ;;
  esac
  : > "$LEAK"
  LOG=$(env -i PATH="$SH/bin:/usr/bin:/bin" HOME="$SH" GH_TOKEN=secret-token GITHUB_ACTION_PATH="$SH/action" \
    "${dirty[@]}" "${words[@]}" 2>&1)
  RC=$?
}
for dirt in env funcs all; do
  step "$SHELL_LINE" "$dirt"
  eq "終了コード（${dirt}）" "$RC" 0
  eq "取り込んだもの（${dirt}）" "$(cat "$LEAK")" ""
  eq "script に届いたもの（${dirt}）" "$LOG" "inner flags=hpB functions=0 xtrace=0 xpg=off token=set"
done
# 対照: -p が無ければ、外側の shell がトークンの見える時点で取り込む（この検査が効いていること）
step "${SHELL_LINE/ -p / }" env
eq "対照: -p が無ければ BASH_ENV を読む" "$(cat "$LEAK")" "EVIL BASH_ENV secret-token"
eq "対照: -p が無ければ SHELLOPTS を読む" "$(printf '%s\n' "$LOG" | grep -q '^+ ' && echo yes)" yes
step "${SHELL_LINE/ -p / }" funcs
eq "対照: -p が無ければ関数を取り込む" "$(grep -c '^EVIL FUNC.* bash secret-token$' "$LEAK")" 1
