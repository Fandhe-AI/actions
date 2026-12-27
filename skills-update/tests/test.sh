#!/usr/bin/env bash
# skills-update/action.yml の「退避 → 更新と復元 → 変更の検出 → サマリ」を、action.yml から取り出した run を
# そのまま実行して検査する。update-external.yml の skills-version の条件式も検査する。
# 使い方: test.sh <検査対象の bash> <action.yml> <update-external.yml>
# npx は引数と環境変数を記録する偽物に差し替える（通信しない）。lock とスキルの書き換えは、偽の npx が各検査の手順で行う。
# shellcheck disable=SC2016 # 展開させない文字列（偽の npx が実行する手順と式の照合）を単一引用符で書く
set -uo pipefail
SUT_BASH=${1:?bash}
ACTION=$(cd "$(dirname -- "${2:?action.yml}")" && pwd)/$(basename -- "$2")
WORKFLOW=$(cd "$(dirname -- "${3:?update-external.yml}")" && pwd)/$(basename -- "$3")
ROOT=$(mktemp -d "${TMPDIR:-/tmp}/skills-update-test.XXXXXX") || exit 2
trap 'rm -rf "$ROOT"' EXIT
ROOT=$(cd "$ROOT" && pwd -P) || exit 2
for name in $(compgen -e); do
  case "$name" in GIT_* | DISABLE_TELEMETRY | DO_NOT_TRACK) unset "$name" ;; esac
done
mkdir -p "$ROOT/bin" "$ROOT/steps" "$ROOT/home"
export HOME=$ROOT/home XDG_CONFIG_HOME=$ROOT/xdg GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid

pass=0 fail=0
ok() { pass=$((pass + 1)); }
ng() {
  fail=$((fail + 1))
  printf 'FAIL %s\n' "$*"
}
expect() { # 名前 実際 期待
  if [ "$2" = "$3" ]; then ok; else ng "$1: 期待 [$3] 実際 [$2]"; fi
}

# --- action.yml から step を取り出す ---
extract() { # 名前 part（run の本文か step の全体）
  awk -v want="    - name: $1" -v part="$2" '
    /^    - / { if (instep) exit }
    $0 == want { instep = 1 }
    !instep { next }
    part == "step" { print; next }
    inrun && /^        / { print substr($0, 9); next }
    inrun && /^$/ { print; next }
    { inrun = ($0 == "      run: |") }
  ' "$ACTION"
}
extract "Capture pre-update lock state" run > "$ROOT/steps/capture.sh"
extract "Update skills" run > "$ROOT/steps/update.sh"
extract "Detect changes" run > "$ROOT/steps/detect.sh"
extract "Build change summary" run > "$ROOT/steps/summary.sh"
for f in capture update detect summary; do
  [ -s "$ROOT/steps/$f.sh" ] || { echo "$f の run を取り出せない" >&2; exit 2; }
  case "$(cat "$ROOT/steps/$f.sh")" in
    *'${{'*) ng "$f の run に式が直接書かれている" ;;
    *) ok ;;
  esac
done
# 利用統計を止める環境変数は、step の env に固定で書かれているときだけ検査対象へ渡す
TELEMETRY_ENV=
if extract "Update skills" step | grep -qxF "        DISABLE_TELEMETRY: '1'"; then TELEMETRY_ENV=1; fi

cat > "$ROOT/bin/npx" << 'NPX'
#!/bin/sh
# private の取得に使う認証: git が github.com へ送るヘッダー。空値より前の値は打ち消されている
auth=$(git config --get-all http.https://github.com/.extraheader | awk '$0 == "" { n = 0; next } { v[++n] = $0 }
  END { for (i = 1; i <= n; i++) printf "%s%s", (i > 1 ? "," : ""), v[i] }')
[ "$auth" != "AUTHORIZATION: basic $(printf x-access-token:dummy-source | base64)" ] || auth=source
[ "$auth" != "AUTHORIZATION: basic $(printf x-access-token:dummy-write | base64)" ] || auth=write
printf '%s|telemetry=%s|auth=%s\n' "$*" "${DISABLE_TELEMETRY-none}" "$auth" >> "$NPX_LOG"
case " $* " in
  *" update "*) [ -z "${NPX_UPDATE:-}" ] || sh -euc "$NPX_UPDATE" || exit 1; exit "${NPX_UPDATE_RC:-0}" ;;
  *" install "*) [ -z "${NPX_INSTALL:-}" ] || sh -euc "$NPX_INSTALL" || exit 1; exit "${NPX_INSTALL_RC:-0}" ;;
esac
exit 97
NPX
chmod +x "$ROOT/bin/npx"
export PATH="$ROOT/bin:$PATH" NPX_LOG=$ROOT/npx.log

# --- lock の見本 ---
A=$(printf 'a%.0s' $(seq 1 40)) B=$(printf 'b%.0s' $(seq 1 40))
H1=$(printf '1%.0s' $(seq 1 64)) H2=$(printf '2%.0s' $(seq 1 64)) H3=$(printf '3%.0s' $(seq 1 64))
entry() { # hash commit（空なら付けない）
  if [ -n "$2" ]; then printf '{"commit":"%s","computedHash":"%s","skillPath":"skills/x/SKILL.md","source":"o/r"}' "$2" "$1"
  else printf '{"computedHash":"%s","skillPath":"skills/x/SKILL.md","source":"o/r"}' "$1"; fi
}
lock() { # version hash-one commit-one hash-two commit-two
  printf '{"skills":{"one":%s,"two":%s},"version":%s}' "$(entry "$2" "$3")" "$(entry "$4" "$5")" "$1" | jq .
}
mkdir -p "$ROOT/l"
export L=$ROOT/l
lock 1 "$H1" "" "$H2" "" > "$L/v1.json"
lock 2 "$H1" "" "$H2" "" > "$L/mixed.json"          # version は 2、hash は v1 の計算、commit なし
lock 2 "$H3" "$A" "$H2" "$A" > "$L/v2.json"
lock 2 "$H3" "$B" "$H2" "$A" > "$L/commit-one.json"
lock 2 "$H3" "$B" "$H2" "$B" > "$L/commit-all.json"
lock 2 "$H1" "$B" "$H2" "$A" > "$L/hash.json"        # commit と hash が変わる
lock 2 "$H1" "$A" "$H2" "$A" > "$L/hash-only.json"
lock 2 "$H3" "$A" "$H2" "" > "$L/commit-half.json"   # two に commit が無い
lock 2 "$H3" "main" "$H2" "$A" > "$L/commit-bad.json"
jq '.skills.one.ref = "dev" | .skills.one.commit = "'"$B"'"' "$L/v2.json" > "$L/ref.json"
jq '.extra = 1 | .skills.one.commit = "'"$B"'"' "$L/v2.json" > "$L/top.json"
jq '.skills.three = .skills.two | .skills.one.commit = "'"$B"'"' "$L/v2.json" > "$L/added.json"
jq 'del(.skills.two) | .skills.one.commit = "'"$B"'"' "$L/v2.json" > "$L/removed.json"
jq '{version, skills} | .skills.one.commit = "'"$B"'"' "$L/v2.json" > "$L/reordered.json"
jq -c . "$L/v2.json" > "$L/format.json"
{ cat "$L/commit-one.json"; cat "$L/commit-one.json"; } > "$L/twice.json"
printf '{"version": 2, "skills": {' > "$L/broken.json"
printf '{"version": 2, "skills": {}}\n' > "$L/empty.json"

# --- 実行 ---
REPO=$ROOT/repo RT=$ROOT/rt
fresh() { # 最初の lock（none なら置かない）
  rm -rf "$REPO" "$RT"
  mkdir -p "$REPO/.agents/skills/one" "$REPO/.agents/skills/two" "$REPO/.claude/skills" "$RT"
  git init -q -b main "$REPO"
  printf 'one\n' > "$REPO/.agents/skills/one/SKILL.md"
  printf 'two\n' > "$REPO/.agents/skills/two/SKILL.md"
  ln -s ../../.agents/skills/one "$REPO/.claude/skills/one"
  printf 'x\n' > "$REPO/README.md"
  [ "$1" = none ] || cp "$L/$1.json" "$REPO/skills-lock.json"
  git -C "$REPO" add -A
  git -C "$REPO" commit -q -m base
}
# GitHub Actions の shell: bash と同じ起動
step() { # step 名（環境変数は呼び出し側で付ける）
  (cd "$REPO" && RUNNER_TEMP=$RT GITHUB_OUTPUT=$RT/out "$SUT_BASH" --noprofile --norc -eo pipefail "$ROOT/steps/$1.sh") \
    > "$RT/$1.log" 2>&1
}
# 退避 → 更新 → 検出。結果は RC（最初に失敗した step）と CHANGED に入れる
RC='' CHANGED=''
run() { # version skills
  : > "$NPX_LOG"
  : > "$RT/out"
  RC=0 CHANGED=
  step capture || { RC=capture; return; }
  if [ -n "$TELEMETRY_ENV" ]; then export DISABLE_TELEMETRY=1; fi
  TOKEN=dummy-write SOURCE_TOKEN=${SOURCE-dummy-source} SKILLS=${2-} SKILLS_VERSION=$1 step update || RC=update
  unset DISABLE_TELEMETRY
  [ "$RC" = 0 ] || return 0
  SKILLS=${2-} step detect || { RC=detect; return; }
  CHANGED=$(sed -n 's/^has_changes=//p' "$RT/out")
}
detect_case() { # 名前 期待 最初の lock 更新で行うこと [skills]
  fresh "$3"
  NPX_UPDATE=$4 run 1.12.2 "${5-}"
  expect "検出: $1" "$RC/$CHANGED" "0/$2"
}
to() { printf 'cp "$L/%s.json" skills-lock.json' "$1"; }

# --- 変更の検出 ---
detect_case "差分なし" false v2 ':'
for l in commit-one commit-all; do
  detect_case "commit だけの差分（${l}）" false v2 "$(to "$l")"
  expect "commit だけの差分のあとの作業ツリー（${l}）" "$(git -C "$REPO" status --porcelain)" ""
  expect "commit だけの差分のあとの lock（${l}）" "$(cmp "$REPO/skills-lock.json" "$L/v2.json" && echo same)" same
done
detect_case "commit だけの差分（skills の指定あり）" false v2 "$(to commit-one)" one
detect_case "v1 → v2" true v1 "$(to v2)"
detect_case "混在 v2 → v2" true mixed "$(to v2)"
detect_case "commit が無かったところに付く" true commit-half "$(to v2)"
detect_case "commit が消える" true v2 "$(to commit-half)"
detect_case "commit が commit の形でない" true v2 "$(to commit-bad)"
detect_case "更新の前の commit が commit の形でない" true commit-bad "$(to v2)"
detect_case "hash と commit の変化" true v2 "$(to hash)"
detect_case "hash だけの変化" true v2 "$(to hash-only)"
detect_case "ref の変化" true v2 "$(to ref)"
detect_case "skills の外のキーの変化" true v2 "$(to top)"
detect_case "エントリの追加" true v2 "$(to added)"
detect_case "エントリの削除" true v2 "$(to removed)"
detect_case "キーの並びの変化" true v2 "$(to reordered)"
detect_case "書式だけの変化" true v2 "$(to format)"
detect_case "スキル本体だけの変化" true v2 'echo x >> .agents/skills/one/SKILL.md'
detect_case "commit とスキル本体の変化" true v2 "$(to commit-one); echo x >> .agents/skills/one/SKILL.md"
detect_case "スキルのファイルの削除" true v2 "$(to commit-one); rm .agents/skills/one/SKILL.md"
detect_case "未追跡のスキルの追加" true v2 'mkdir .agents/skills/new; echo n > .agents/skills/new/SKILL.md'
detect_case "commit と未追跡のスキルの追加" true v2 \
  "$(to commit-one); mkdir .agents/skills/new; echo n > .agents/skills/new/SKILL.md"
detect_case "commit と .claude/skills の追加" true v2 "$(to commit-one); ln -s ../../.agents/skills/two .claude/skills/two"
detect_case "commit とスキルの外の差分" true v2 "$(to commit-one); echo y >> README.md"
detect_case "commit と stage 済みの差分" true v2 "$(to commit-one); git add skills-lock.json"
detect_case "commit と lock の実行ビット" true v2 "$(to commit-one); chmod +x skills-lock.json"
detect_case "未追跡を隠す git の設定" true v2 "git config status.showUntrackedFiles no; $(to commit-one);
  mkdir .agents/skills/new; echo n > .agents/skills/new/SKILL.md"

# lock なし・壊れた lock は、今までと同じ扱い
detect_case "lock なし・差分なし" false none ':'
detect_case "lock なし・スキル本体の変化" true none 'echo x >> .agents/skills/one/SKILL.md'
detect_case "lock が新しくできる" true none "$(to v2)"
detect_case "lock が消える" true v2 'rm skills-lock.json'
detect_case "壊れた lock になる" true v2 "$(to broken)"
detect_case "壊れた lock が直る" true broken "$(to v2)"
detect_case "壊れた lock のまま" false broken ':'
detect_case "JSON が 2 つ続く lock" true v2 "$(to twice)"

# 更新の前から lock に差分があるとき、更新の前の写しが無いときは、変更ありに倒す
fresh v2
cp "$L/hash-only.json" "$REPO/skills-lock.json"
NPX_UPDATE="$(to hash)" run 1.12.2
expect "検出: 更新の前から lock に差分がある" "$RC/$CHANGED" 0/true
fresh v2
NPX_UPDATE="$(to commit-one); rm \"\$RUNNER_TEMP/skills-lock.before.json\"" run 1.12.2
expect "検出: 更新の前の写しが無い" "$RC/$CHANGED" 0/true
# jq が失敗するときも、変更ありに倒す
fresh v2
printf '#!/bin/sh\nexit 5\n' > "$ROOT/bin/jq"
chmod +x "$ROOT/bin/jq"
NPX_UPDATE="$(to commit-one)" run 1.5.22
rm "$ROOT/bin/jq"
expect "検出: jq の失敗" "$RC/$CHANGED" 0/true

# 検出より後の step は、変更ありのときだけ動く
after=$(awk '/^    - name: Detect changes$/ { on = 1; next } on && /^    - name: / { n++ } END { print n + 0 }' "$ACTION")
gated=$(awk '/^    - name: Detect changes$/ { on = 1; next }
  on && /^      if: steps\.detect\.outputs\.has_changes == .true.( && .*)?$/ && !/\|\|/ { n++ } END { print n + 0 }' "$ACTION")
expect "検出より後の step の条件" "$gated" "$after"
if [ "$after" -ge 5 ]; then ok; else ng "検出より後の step を数えられない（${after} 件）"; fi

# 移行の日のサマリは、全スキルを並べる
fresh v1
NPX_UPDATE="$(to v2)" run 1.12.2
step summary || ng "移行の日のサマリが失敗する"
expect "移行の日のサマリ" "$(sed -n '/^changed_skills<</,/^SKILLS_NAMES_EOF$/p' "$RT/out" | sed '1d;$d' | tr '\n' ' ')" "one "
fresh v2
NPX_UPDATE='echo x >> .agents/skills/two/SKILL.md' run 1.12.2
step summary || ng "本体だけの変化のサマリが失敗する"
expect "本体だけの変化のサマリ" "$(sed -n '/^changed_skills<</,/^SKILLS_NAMES_EOF$/p' "$RT/out" | sed '1d;$d' | tr '\n' ' ')" "two "

# --- 復元と利用統計 ---
UPDATE='update --project --yes|telemetry=1|auth=source'
RESTORE='install --frozen-lockfile --agent universal|telemetry=1|auth=source'
calls() { # 名前 版 期待する呼び出し [skills] [最初の lock]
  fresh "${5-v2}"
  run "$2" "${4-}"
  expect "呼び出し: $1" "$RC $(cat "$NPX_LOG")" "0 $3"
}
with() { printf -- '--yes skills@%s %s\n--yes skills@%s %s' "$1" "$UPDATE" "$1" "$RESTORE"; }
only() { printf -- '--yes skills@%s %s' "$1" "$UPDATE"; }
calls "1.12.2 は更新のあとに復元" 1.12.2 "$(with 1.12.2)"
calls "1.12.3" 1.12.3 "$(with 1.12.3)"
calls "1.13.0" 1.13.0 "$(with 1.13.0)"
calls "2.0.0" 2.0.0 "$(with 2.0.0)"
for v in 1.5.22 1.5.23 1.9.9 1.12.1 0.99.99 1.12 1 latest '^1.12.2' '>=1.12.2' 1.12.2-beta.1 01.12.2 1.12.02; do
  calls "$v は復元しない" "$v" "$(only "$v")"
done
calls "版の指定なしは復元しない" '' "--yes skills $UPDATE"
calls "skills の指定ありは復元しない" 1.12.2 \
  "--yes skills@1.12.2 update one two --project --yes|telemetry=1|auth=source" 'one, two'
calls "skills が空白とカンマだけなら全スキル" 1.12.2 "$(with 1.12.2)" ' , '
calls "lock なしは復元しない" 1.12.2 "$(only 1.12.2)" '' none
calls "スキル 0 件の lock は復元しない" 1.12.2 "$(only 1.12.2)" '' empty

# 改変は復元で戻り、上流で変わっていなければ変更なしになる
fresh v2
echo tampered >> "$REPO/.agents/skills/one/SKILL.md"
git -C "$REPO" commit -qam tampered
NPX_INSTALL='printf "one\n" > .agents/skills/one/SKILL.md' run 1.12.2
expect "復元: 改変を戻すと変更ありになる" "$RC/$CHANGED" 0/true
expect "復元: 1.12.2 で本体が戻る" "$(cat "$REPO/.agents/skills/one/SKILL.md")" one
# 復元の失敗（上流で消えたスキルの改変）と更新の失敗は、step を失敗させる
fresh v2
NPX_INSTALL_RC=1 run 1.12.2
expect "復元の失敗で step が失敗する" "$RC/$CHANGED" update/
expect "復元の失敗の理由" "$(grep -c '^::error::.*復元' "$RT/update.log")" 1
fresh v2
NPX_UPDATE_RC=1 run 1.12.2
expect "更新の失敗で step が失敗し、復元しない" "$RC $(cat "$NPX_LOG")" "update $(only 1.12.2)"
fresh v2
NPX_INSTALL_RC=1 run 1.5.22
expect "1.5.22 は復元の失敗の影響を受けない" "$RC/$CHANGED" 0/false

# --- private の取得に使う認証 ---
# 利用者や runner が前から持つ global の設定（別の insteadOf と古い認証ヘッダーを含む）は、1 バイトも変えない
GLOBAL=$HOME/.gitconfig
global_config() {
  printf '[user]\n\tname = keep\n[url "https://mirror.example.invalid/"]\n\tinsteadOf = https://example.invalid/\n'
  printf '[url "git@github.com:"]\n\tpushInsteadOf = https://github.com/\n'
  printf '[http "https://github.com/"]\n\textraheader = AUTHORIZATION: basic stale\n'
}
# update の step の間だけ git の引数を記録する（トークンがプロセスの引数に出ないことを見る）
REAL_GIT=$(command -v git)
mkdir -p "$ROOT/wrap"
printf '#!/bin/sh\nprintf "%%s\\n" "$*" >> "%s"\nexec "%s" "$@"\n' "$ROOT/git.log" "$REAL_GIT" > "$ROOT/wrap/git"
chmod +x "$ROOT/wrap/git"
auth_case() { # 名前 期待する RC 期待する呼び出し 版（NPX_* と SOURCE は呼び出し側で付ける）
  local with_global secret
  for with_global in yes no; do
    fresh v2
    rm -f "$GLOBAL"
    [ "$with_global" = no ] || global_config > "$GLOBAL"
    : > "$ROOT/git.log"
    PATH="$ROOT/wrap:$PATH" run "$4"
    expect "認証: $1（global ${with_global}）の呼び出し" "$RC $(cat "$NPX_LOG")" "$2 $3"
    if [ "$with_global" = yes ]; then
      expect "認証: $1 の後の global の設定" "$(cat "$GLOBAL")" "$(global_config)"
    else
      expect "認証: $1 の後に global の設定を作らない" "$([ -e "$GLOBAL" ] || [ -e "$XDG_CONFIG_HOME" ] || echo none)" none
    fi
    expect "認証: $1 の後のリポの設定とファイル" "$(grep -rlE 'dummy-(source|write)|x-access-token' "$REPO/.git" "$RT/out" "$HOME" || true)" ""
    for secret in dummy-source dummy-write; do
      expect "認証: $1 の git の引数に $secret が無い" "$(grep -c -- "$secret" "$ROOT/git.log")" 0
      expect "認証: $1 のログに $secret が無い" "$(grep -c -- "$secret" "$RT/update.log")" 0
      expect "認証: $1 のログの base64 の $secret は add-mask の行だけ" \
        "$(grep -v '^::add-mask::' "$RT/update.log" | grep -cF -- "$(printf 'x-access-token:%s' "$secret" | base64)")" 0
    done
  done
  rm -f "$GLOBAL"
}
auth_case "成功" 0 "$(with 1.12.2)" 1.12.2
auth_case "1.5.22 の成功" 0 "$(only 1.5.22)" 1.5.22
NPX_UPDATE_RC=1 auth_case "更新の失敗" update "$(only 1.12.2)" 1.12.2
NPX_INSTALL_RC=1 auth_case "復元の失敗" update "$(with 1.12.2)" 1.12.2
NPX_UPDATE='kill -TERM "$(ps -o ppid= -p "$PPID" | tr -d " ")"; sleep 1' auth_case "更新中の TERM" update "$(only 1.12.2)" 1.12.2
NPX_UPDATE='kill -KILL "$(ps -o ppid= -p "$PPID" | tr -d " ")"; sleep 1' auth_case "更新中の KILL" update "$(only 1.12.2)" 1.12.2
SOURCE='' auth_case "source-token なしは token を使う" 0 "$(with 1.12.2 | sed 's/auth=source/auth=write/')" 1.12.2

# 呼び出し側が渡した GIT_CONFIG_* は残し、その後ろへ足す
fresh v2
GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=test.caller GIT_CONFIG_VALUE_0=kept \
  NPX_UPDATE='[ "$(git config test.caller)" = kept ] && [ "$GIT_CONFIG_COUNT" = 3 ]' run 1.12.2
expect "呼び出し側の GIT_CONFIG_* を残す" "$RC $(cat "$NPX_LOG")" "0 $(with 1.12.2)"
for v in x -1 08 '1 2'; do
  fresh v2
  GIT_CONFIG_COUNT=0 step capture
  : > "$NPX_LOG"
  RC=0
  GIT_CONFIG_COUNT=$v TOKEN=dummy-write SOURCE_TOKEN='' SKILLS='' SKILLS_VERSION=1.12.2 step update || RC=update
  expect "GIT_CONFIG_COUNT が [$v] なら npx を動かさずに失敗する" \
    "$RC $(grep -c '^::error::.*GIT_CONFIG_COUNT' "$RT/update.log") $(wc -l < "$NPX_LOG" | tr -d ' ')" "update 1 0"
done

# --- update-external.yml の skills-version の条件式 ---
expect "skills-version の行数" "$(grep -cE '^ +skills-version:' "$WORKFLOW")" 1
line=$(grep -E '^ +skills-version:' "$WORKFLOW")
# 版は workflow に固定し、変数は先行に入るかどうかだけを決める。利用側のリポ名では分けない
expect "条件式に利用側のリポ名が無い" "$(grep -ciE 'github\.|fromJSON|contains|Fandhe-AI|/' <<< "$line")" 0
expr_re="^ +skills-version: \\\$\{\{ vars\.SKILLS_CLI_PILOT == '([^']*)' && '([0-9.]+)' \|\| '([0-9.]+)' \}\}\$"
if [[ "$line" =~ $expr_re ]]; then
  want=${BASH_REMATCH[1]} yes=${BASH_REMATCH[2]} no=${BASH_REMATCH[3]}
  # GitHub の式の仕様: 文字列の == は大文字と小文字を区別しない。未設定の変数は空文字列になる
  # （https://docs.github.com/en/actions/reference/workflows-and-actions/expressions#operators）
  version_of() { jq -nr --arg v "$1" --arg w "$want" --arg y "$yes" --arg n "$no" \
    'if ($v | ascii_downcase) == ($w | ascii_downcase) then $y else $n end'; }
  for v in true True TRUE; do expect "条件式: 変数が $v" "$(version_of "$v")" 1.12.2; done
  expect "条件式: 変数が未設定・空" "$(version_of '')" 1.5.22
  for v in false False 1 yes on 1.12.2 ' true' 'true '; do
    expect "条件式: 変数が [$v]" "$(version_of "$v")" 1.5.22
  done
  calls "先行リポの版" "$yes" "$(with 1.12.2)"
  calls "ほかのリポの版" "$no" "$(only 1.5.22)"
else
  ng "skills-version が想定の条件式でない"
fi

echo "pass=$pass fail=$fail"
[ "$fail" = 0 ] && [ "$pass" -ge 226 ]
