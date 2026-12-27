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
printf '%s|telemetry=%s|insteadof=%s\n' "$*" "${DISABLE_TELEMETRY-none}" \
  "$(git config --global --get-regexp '^url\..*insteadof$' | wc -l | tr -d ' ')" >> "$NPX_LOG"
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
  TOKEN=dummy SOURCE_TOKEN='' SKILLS=${2-} SKILLS_VERSION=$1 step update || RC=update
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
UPDATE='update --project --yes|telemetry=1|insteadof=1'
RESTORE='install --frozen-lockfile --agent universal|telemetry=1|insteadof=1'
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
  "--yes skills@1.12.2 update one two --project --yes|telemetry=1|insteadof=1" 'one, two'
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

# --- update-external.yml の skills-version の条件式 ---
expect "skills-version の行数" "$(grep -cE '^ +skills-version:' "$WORKFLOW")" 1
expr_re="^ +skills-version: \\\$\{\{ contains\(fromJSON\('(\[[^']*\])'\), github\.repository\) && '([0-9.]+)' \|\| '([0-9.]+)' \}\}\$"
if [[ "$(grep -E '^ +skills-version:' "$WORKFLOW")" =~ $expr_re ]]; then
  list=${BASH_REMATCH[1]} yes=${BASH_REMATCH[2]} no=${BASH_REMATCH[3]}
  expect "先行リポの一覧" "$(jq -r 'sort | .[]' <<< "$list" | tr '\n' ' ')" \
    "Fandhe-AI/agent-org-ops Fandhe-AI/fandhe-multi-platform Fandhe-AI/hobby-keyboard Fandhe-AI/local-server Fandhe-AI/template-frontend-react_router "
  # contains(配列, 値) は要素との一致（大文字・小文字を区別しない）
  version_of() { jq -r --arg r "$1" --arg y "$yes" --arg n "$no" \
    'if any(.[]; ascii_downcase == ($r | ascii_downcase)) then $y else $n end' <<< "$list"; }
  for r in agent-org-ops hobby-keyboard local-server fandhe-multi-platform template-frontend-react_router; do
    expect "条件式: $r" "$(version_of "Fandhe-AI/$r")" 1.12.2
  done
  for r in Fandhe-AI/actions Fandhe-AI/agent-cli-skills Fandhe-AI/fandhe-auth Fandhe-AI/fandhe-workshop \
    Fandhe-AI/freelance-workos-app Fandhe-AI/local-server-x Fandhe-AI/agent-org other/local-server; do
    expect "条件式: $r" "$(version_of "$r")" 1.5.22
  done
  calls "先行リポの版" "$yes" "$(with 1.12.2)"
  calls "ほかのリポの版" "$no" "$(only 1.5.22)"
else
  ng "skills-version が想定の条件式でない"
fi

echo "pass=$pass fail=$fail"
[ "$fail" = 0 ] && [ "$pass" -ge 96 ]
