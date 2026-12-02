#!/usr/bin/env bash
# secret-scan の回帰テスト。使い方: test.sh <検査対象の bash> <secret-scan/scripts のディレクトリ>
# 一時ディレクトリに作ったリポジトリだけを使う。ダミーの値は実行時に連結して組み立てる（本ファイルが規則に当たらないように）。
set -uo pipefail
SUT_BASH=$1
SCRIPTS=$(cd "$2" && pwd) || exit 2
ROOT=$(mktemp -d "${TMPDIR:-/tmp}/ss-test.XXXXXX") || exit 2
trap 'rm -rf "$ROOT"' EXIT
ROOT=$(cd "$ROOT" && pwd -P) || exit 2
for name in $(compgen -e); do
  case "$name" in GIT_*) unset "$name" ;; esac
done
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_ATTR_NOSYSTEM=1
export HOME=$ROOT/home XDG_CONFIG_HOME=$ROOT/xdg
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
export TMPDIR=$ROOT/tmp
mkdir -p "$TMPDIR" "$HOME" || exit 2

# ダミー（実在しない値。実行時に組み立てる）
q='"' at='@' dash='-----'
D_VENDOR="gh""p_""Zz9dummyDUMMYdummyDUMMY0000"
D_KEY="${dash}BEGIN RSA PRIVATE"" KEY${dash}"
D_JWT="eyJ""hbGciOiJIUzI1NiJ9.eyJ""zdWIiOiJkdW1teSJ9.c2ln"
D_JWK="{${q}d${q}: ${q}$(printf 'Dd%.0s' {1..25})${q}}"
D_URL="postgres:""//dummyuser:dummypass${at}db.example.invalid:5432/x"
D_ASSIGN="api_key = ${q}DummyDummyDummy0123456789${q}"
SECRET_DIR="dir-ff0e9a7c"

n=0 pass=0 fail=0
ok() { pass=$((pass + 1)); echo "ok   $*"; }
ng() { fail=$((fail + 1)); echo "FAIL $*"; }

# new_repo: 一時リポジトリを作って cd する（準備の失敗はテスト全体を止める）
new_repo() {
  n=$((n + 1))
  R=$ROOT/r$n
  git init -q "$R" || exit 2
  cd "$R" || exit 2
  echo "plain text" > README.txt || exit 2
}
commit() {
  git add -A > /dev/null && git commit -q -m "${1:-c} ${D_VENDOR}" > /dev/null || exit 2
}
# scan [args...]: 検出器を走らせ、出力を OUT、終了コードを RC に入れる
scan() {
  RC=0
  OUT=$("$SUT_BASH" "$SCRIPTS/secret-scan.sh" "$@" 2>&1) || RC=$?
}
expect_rc() {
  local name=$1 want=$2
  if [ "$RC" = "$want" ]; then ok "$name"; else ng "$name (rc=$RC want=$want)"; fi
}
expect_out() {
  local name=$1 needle=$2
  if printf '%s\n' "$OUT" | grep -qF -- "$needle"; then ok "$name"; else ng "$name (missing: $needle)"; fi
}
expect_no() {
  local name=$1 needle=$2
  if printf '%s\n' "$OUT" | grep -qF -- "$needle"; then ng "$name (leaked)"; else ok "$name"; fi
}

# 1. 各規則の検出と、出力に値・パス・コミットの件名が出ないこと
for rule in vendor-token private-key jwt jwk-private credential-url assignment; do
  new_repo
  case "$rule" in
    vendor-token) v=$D_VENDOR ;;
    private-key) v=$D_KEY ;;
    jwt) v=$D_JWT ;;
    jwk-private) v=$D_JWK ;;
    credential-url) v=$D_URL ;;
    assignment) v=$D_ASSIGN ;;
  esac
  mkdir -p "$SECRET_DIR" && printf 'x\n%s\n' "$v" > "$SECRET_DIR/conf.txt"
  commit "subject-5f1c"
  scan HEAD
  expect_rc "$rule: exit 1" 1
  expect_out "$rule: rule count" "secret-scan: $rule: 1 line(s)"
  expect_no "$rule: no value" "$v"
  expect_no "$rule: no path" "$SECRET_DIR"
  expect_no "$rule: no subject" "subject-5f1c"
done

# 2. 検出なし・走査したファイル数（kebab-case の語・変数の参照は検出しない）
new_repo
echo "id: ask-this-question-about-everything-here" > kebab.txt
# shellcheck disable=SC2016 # 展開させない例示値
mkdir -p a && echo 'password = "${DB_PASSWORD}"' > a/b.txt && echo "url = https:""//x-access-token:\${TOKEN}${at}github.com/o/r" > a/c.txt
commit
scan HEAD
expect_rc "clean: exit 0" 0
expect_out "clean: count" "secret-scan: total: 0 finding(s) (4 file(s) checked)"

# 3. .env 系ファイル（雛形は除外）。env-file は除外の一覧より前に掛かる
new_repo
mkdir -p "$SECRET_DIR" && echo "A=1" > "$SECRET_DIR/.env" && echo "A=1" > .env.example && echo "A=1" > .env.sample
commit
scan HEAD
expect_rc ".env: exit 1" 1
expect_out ".env: count" "secret-scan: env-file: 1 file(s)"
expect_no ".env: no path" "$SECRET_DIR"
printf '%s/**\n' "$SECRET_DIR" > "$ROOT/ex-env"
scan --exclude-from "$ROOT/ex-env" HEAD
expect_rc ".env: still detected under an excluded path" 1
printf '**\n' > "$ROOT/ex-all"
scan --exclude-from "$ROOT/ex-all" HEAD
expect_rc ".env: reported as a finding even when every file is excluded" 1
expect_out ".env: count when every file is excluded" "secret-scan: env-file: 1 file(s)"

# 4. 除外（glob の pathspec）。コメント・空行・前後の空白を許す
new_repo
mkdir -p vendor/x docs && printf '%s\n' "$D_KEY" > vendor/x/k.txt && printf '%s\n' "$D_ASSIGN" > docs/a.lock
commit
scan HEAD
expect_rc "exclude: detected without the list" 1
printf '# comment\n\n  vendor/**  \n**/*.lock\r\n' > "$ROOT/ex1"
scan --exclude-from "$ROOT/ex1" HEAD
expect_rc "exclude: excluded paths are not scanned" 0
expect_out "exclude: file count" "(1 file(s) checked)"
printf 'vendor/**\n' > "$ROOT/ex2"
scan --exclude-from "$ROOT/ex2" HEAD
expect_rc "exclude: partial list still detects the rest" 1
printf '**\n' > "$ROOT/ex3"
scan --exclude-from "$ROOT/ex3" HEAD
expect_rc "exclude: everything excluded -> 2" 2
expect_out "exclude: everything excluded message" "secret-scan: no files were selected for scanning; aborting"
printf ':(literal)x\n' > "$ROOT/ex4"
scan --exclude-from "$ROOT/ex4" HEAD
expect_rc "exclude: pathspec magic is rejected" 2
expect_out "exclude: invalid message" "secret-scan: invalid exclude pattern; aborting"
printf '!vendor\n' > "$ROOT/ex5"
scan --exclude-from "$ROOT/ex5" HEAD
expect_rc "exclude: negation is rejected" 2
scan --exclude-from "$ROOT/missing" HEAD
expect_rc "exclude: missing list -> 2" 2
mkdir -p "$ROOT/rel" && cp "$ROOT/ex1" "$ROOT/rel/ex1" && cd "$ROOT/rel" || exit 2
scan --repo "$R" --exclude-from ex1 HEAD
expect_rc "exclude: a relative list path is read from the caller's directory" 0
cd "$R" || exit 2

# 5. 走査できないとき（fail-closed）
new_repo
git commit -q --allow-empty -m empty || exit 2
scan HEAD
expect_rc "empty tree -> 2" 2
expect_out "empty tree message" "secret-scan: the revision has no files to scan; aborting"
commit
scan does-not-exist
expect_rc "unknown revision -> 2" 2
scan -- HEAD
expect_rc "option-like argument -> 2" 2
scan HEAD extra
expect_rc "two revisions -> 2" 2
scan --repo "$ROOT/no-such-dir" HEAD
expect_rc "missing repository -> 2" 2
mkdir -p "$ROOT/not-git"
scan --repo "$ROOT/not-git" HEAD
expect_rc "not a repository -> 2" 2
expect_no "not a repository: no raw diagnostics" "fatal"

# 6. NUL を含むファイル・binary 属性・作業ツリーなし（bare）・--repo の相対パス
new_repo
printf 'abc\000%s\n' "$D_KEY" > blob.bin
echo '* binary' > .gitattributes
commit
scan HEAD
expect_rc "NUL / binary: exit 1" 1
expect_out "NUL / binary: counted once" "secret-scan: private-key: 1 line(s)"
git clone -q --bare "$R" "$ROOT/bare$n.git" || exit 2
cd "$ROOT" || exit 2
scan --repo "bare$n.git" HEAD
expect_rc "bare repository via a relative --repo" 1

# 7. 呼び出し元の GIT_* と git 設定に左右されないこと
new_repo
printf '%s\n' "$D_KEY" > k.txt
commit
RC=0
OUT=$(GIT_DIR=/nonexistent GIT_CONFIG_PARAMETERS="'diff.noprefix=true'" "$SUT_BASH" "$SCRIPTS/secret-scan.sh" HEAD 2>&1) || RC=$?
expect_rc "caller GIT_* is ignored" 1
git config diff.noprefix true && git config color.diff always && git config diff.relative true || exit 2
mkdir -p sub && echo x > sub/y && commit && cd sub || exit 2
scan HEAD
expect_rc "repository config and subdirectory do not hide findings" 1
cd "$R" || exit 2

# 8. --show-paths（手元用）はパスを出す
new_repo
mkdir -p "$SECRET_DIR" && printf '%s\n' "$D_KEY" > "$SECRET_DIR/k.txt"
commit
scan --show-paths HEAD
expect_rc "show-paths: exit 1" 1
expect_out "show-paths: path" "$SECRET_DIR/k.txt"
expect_no "show-paths: no value" "$D_KEY"

# 9. 陰性対照
RC=0
OUT=$("$SUT_BASH" "$SCRIPTS/canary.sh" 2>&1) || RC=$?
expect_rc "canary: exit 0" 0
expect_no "canary: no value" "PRIVATE KEY"
# 検出器を壊すと陰性対照が失敗すること（常に 0 を返す・常に 2 を返す）
mkdir -p "$ROOT/broken" && cp "$SCRIPTS/canary.sh" "$ROOT/broken/" || exit 2
printf '#!/usr/bin/env bash\necho "secret-scan: total: 0 finding(s) (1 file(s) checked)"\nexit 0\n' > "$ROOT/broken/secret-scan.sh"
RC=0
OUT=$("$SUT_BASH" "$ROOT/broken/canary.sh" 2>&1) || RC=$?
expect_rc "canary: always-pass scanner -> 1" 1
printf '#!/usr/bin/env bash\necho "%s"\necho "secret-scan: internal error; aborting" >&2\nexit 2\n' "$D_KEY" > "$ROOT/broken/secret-scan.sh"
RC=0
OUT=$("$SUT_BASH" "$ROOT/broken/canary.sh" 2>&1) || RC=$?
expect_rc "canary: failing scanner -> 2" 2
expect_out "canary: fixed diagnostic is forwarded" "secret-scan: internal error; aborting"
expect_no "canary: other scanner output is not forwarded" "PRIVATE"
# 検出器の固定の診断文は、陰性対照の転送の一覧にすべて載っていること
grep -o '"secret-scan: [^"$]*; aborting"' "$SCRIPTS/secret-scan.sh" | tr -d '"' | sort -u > "$ROOT/diag-scanner"
"$SUT_BASH" "$SCRIPTS/canary.sh" --list-diagnostics | sort -u > "$ROOT/diag-canary"
missing=$(comm -23 "$ROOT/diag-scanner" "$ROOT/diag-canary")
if [ -s "$ROOT/diag-scanner" ] && [ -z "$missing" ]; then ok "canary: diagnostics list covers the scanner"; else ng "canary: diagnostics list ($missing)"; fi

# 10. fetch.sh（file:// の取得元。トークンは .git に残らず出力にも出ない）
new_repo
printf '%s\n' "$D_KEY" > k.txt
commit
SRC=$R
HEAD_SHA=$(git rev-parse HEAD)
echo clean > k.txt && commit
MERGE_SHA=$(git rev-parse HEAD)
TOKEN_VALUE="tok""en-0d1e2f-not-real"
RC=0
OUT=$(SECRET_SCAN_TOKEN=$TOKEN_VALUE "$SUT_BASH" "$SCRIPTS/fetch.sh" --url "file://$SRC" --dir "$ROOT/fetched" "$HEAD_SHA" "$MERGE_SHA" 2>&1) || RC=$?
expect_rc "fetch: exit 0" 0
expect_no "fetch: no token in output" "$TOKEN_VALUE"
if grep -rqF -- "$TOKEN_VALUE" "$ROOT/fetched" 2> /dev/null; then ng "fetch: token left in the repository"; else ok "fetch: no token in the repository"; fi
if [ -z "$(git -C "$ROOT/fetched" ls-files 2> /dev/null)" ]; then ok "fetch: no working tree"; else ng "fetch: working tree was populated"; fi
RC=0
OUT=$("$SUT_BASH" "$SCRIPTS/fetch.sh" --url "file://$SRC" --dir "$ROOT/fetched2" 0123456789012345678901234567890123456789 2>&1) || RC=$?
expect_rc "fetch: unknown commit -> 2" 2
expect_out "fetch: fixed message" "secret-scan-fetch: failed to fetch the scan targets"
RC=0
OUT=$("$SUT_BASH" "$SCRIPTS/fetch.sh" --url "file://$SRC" --dir "$ROOT/fetched" "$HEAD_SHA" 2>&1) || RC=$?
expect_rc "fetch: existing directory -> 2" 2
for bad in "ext::sh -c true" "http://example.invalid/x.git" "/plain/path"; do
  RC=0
  OUT=$("$SUT_BASH" "$SCRIPTS/fetch.sh" --url "$bad" --dir "$ROOT/fetched3" "$HEAD_SHA" 2>&1) || RC=$?
  expect_rc "fetch: rejected url ($bad) -> 2" 2
done
RC=0
OUT=$("$SUT_BASH" "$SCRIPTS/fetch.sh" --url "file://$SRC" --dir "$ROOT/fetched4" HEAD 2>&1) || RC=$?
expect_rc "fetch: non-SHA target -> 2" 2

# 11. ci.sh（陰性対照 → head とマージ結果の走査。値・パス・件名を出さない）
RC=0
OUT=$("$SUT_BASH" "$SCRIPTS/ci.sh" --repo "$ROOT/fetched" "head=$HEAD_SHA" "merge-result=$MERGE_SHA" 2>&1) || RC=$?
expect_rc "ci: findings in head -> 1" 1
expect_out "ci: canary ran" "secret-scan-canary: the scanner detected"
expect_out "ci: head scanned" "secret-scan-ci: scanning head: $HEAD_SHA"
expect_out "ci: merge result scanned" "secret-scan-ci: scanning merge-result: $MERGE_SHA"
expect_out "ci: merge result clean" "secret-scan-ci: merge-result: no findings"
expect_no "ci: no value" "PRIVATE KEY"
expect_no "ci: no path" "k.txt"
expect_no "ci: no subject" "$D_VENDOR"
RC=0
OUT=$("$SUT_BASH" "$SCRIPTS/ci.sh" --repo "$ROOT/fetched" "head=$MERGE_SHA" "merge-result=$MERGE_SHA" 2>&1) || RC=$?
expect_rc "ci: clean -> 0" 0
expect_out "ci: same commit is scanned once" "is the same commit as an earlier target; already scanned"
RC=0
OUT=$("$SUT_BASH" "$SCRIPTS/ci.sh" --repo "$ROOT/fetched" "head=$MERGE_SHA" "merge-result=0123456789012345678901234567890123456789" 2>&1) || RC=$?
expect_rc "ci: missing target -> 2" 2
printf 'k.txt\n' > "$ROOT/ex-ci"
RC=0
OUT=$("$SUT_BASH" "$SCRIPTS/ci.sh" --repo "$ROOT/fetched" --exclude-from "$ROOT/ex-ci" "head=$HEAD_SHA" 2>&1) || RC=$?
expect_rc "ci: exclude list is passed through" 0
RC=0
OUT=$("$SUT_BASH" "$SCRIPTS/ci.sh" --repo "$ROOT/fetched" "Head=$HEAD_SHA" 2>&1) || RC=$?
expect_rc "ci: invalid label -> 2" 2
RC=0
OUT=$("$SUT_BASH" "$SCRIPTS/ci.sh" --repo "$ROOT/fetched" 2>&1) || RC=$?
expect_rc "ci: no target -> 2" 2
# 陰性対照が失敗したら走査しない
cp "$SCRIPTS/ci.sh" "$ROOT/broken/ci.sh" || exit 2
printf '#!/usr/bin/env bash\nexit 0\n' > "$ROOT/broken/secret-scan.sh"
RC=0
OUT=$("$SUT_BASH" "$ROOT/broken/ci.sh" --repo "$ROOT/fetched" "head=$MERGE_SHA" 2>&1) || RC=$?
expect_rc "ci: canary failure -> 2" 2
expect_no "ci: no scan after a canary failure" "secret-scan-ci: scanning"

echo "pass=$pass fail=$fail"
[ "$fail" -eq 0 ] && [ "$pass" -gt 0 ]
