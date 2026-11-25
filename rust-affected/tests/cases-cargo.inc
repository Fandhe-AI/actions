# shellcheck shell=bash disable=SC2016,SC2034,SC2154 # 変数と関数を test.sh と共有する。$ を含む文字列はそのまま渡す
# 実際の cargo workspace を作って検査する（外部の crate を使わず --offline）

workspace() { # members の並び [ルートの Cargo.toml に足す内容]
  new_repo
  printf '[workspace]\nresolver = "2"\nmembers = [%s]\n%s\n' "$1" "${2:-}" > Cargo.toml || exit 2
}
krate() { # dir 名前 [Cargo.toml に足す内容]
  mkdir -p "$1/src" || exit 2
  printf '[package]\nname = "%s"\nversion = "0.1.0"\nedition = "2021"\n%s\n' "$2" "${3:-}" > "$1/Cargo.toml" || exit 2
  printf 'pub fn f() -> u32 { 1 }\n' > "$1/src/lib.rs" || exit 2
}
dep() { # 節 名前 path [足す内容]
  printf '[%s]\n%s = { path = "%s"%s }\n' "$1" "$2" "$3" "${4:+, $4}"
}

# --- 逆依存の連鎖・build 依存・dev 依存だけの利用
workspace '"crates/*"'
krate crates/base base
krate crates/mid mid "$(dep dependencies base ../base)"
krate crates/top top "$(dep dependencies mid ../mid)"
krate crates/builder builder "$(dep build-dependencies mid ../mid)"
echo 'fn main() {}' > crates/builder/build.rs
krate crates/devonly devonly "$(dep dev-dependencies mid ../mid)"
krate crates/after after "$(dep dependencies devonly ../devonly)"
krate crates/alone alone
changed crates/base/src/lib.rs; scoped "cargo: 連鎖・build・dev" "-p base -p builder -p devonly -p mid -p top" 5/7
changed crates/top/src/lib.rs; scoped "cargo: 末端" "-p top" 1/7
changed crates/builder/build.rs; scoped "cargo: build script" "-p builder" 1/7
changed crates/devonly/tests/t.rs; scoped "cargo: dev だけで使う側" "-p after -p devonly" 2/7
changed crates/new/src/lib.rs; full "cargo: 消えた member" unmapped-path

# --- rename・optional・target 別・[workspace.dependencies]・循環する dev 依存・入れ子
workspace '"crates/*", "crates/outer/inner"' "$(dep workspace.dependencies base crates/base)"
krate crates/base base "$(dep dev-dependencies user ../user)"
krate crates/user user "$(dep dependencies zz ../base 'package = "base"')"
krate crates/opt opt "$(dep dependencies base ../base 'optional = true')"
krate crates/win win "$(dep 'target."cfg(windows)".dependencies' base ../base)"
krate crates/winbuild winbuild "$(dep 'target."cfg(windows)".build-dependencies' b2 ../opt/../base/ 'package = "base"')"
krate crates/windev windev "$(dep 'target."cfg(windows)".dev-dependencies' base ../base)"
krate crates/inherit inherit $'[dependencies]\nbase.workspace = true'
krate crates/versioned versioned "$(dep dependencies base ../base 'version = "0.1"')"
krate crates/selfdev selfdev "$(dep dev-dependencies selfdev .)"
krate crates/outer outer
krate crates/outer/inner inner
krate crates/zz zz
changed crates/base/src/lib.rs
scoped "cargo: rename・optional・target 別・継承・版つき・循環" "-p base -p inherit -p opt -p user -p versioned -p win -p winbuild -p windev" 8/12
changed crates/user/src/lib.rs; scoped "cargo: 循環する dev 依存" "-p base -p user" 2/12
changed crates/zz/src/lib.rs; scoped "cargo: 別名と同じ名前の member" "-p zz" 1/12
changed crates/selfdev/src/lib.rs; scoped "cargo: 自分への dev 依存" "-p selfdev" 1/12
changed crates/outer/inner/src/lib.rs; scoped "cargo: 入れ子の member" "-p inner" 1/12
changed crates/outer/src/inner.rs; scoped "cargo: 入れ子の外側" "-p outer" 1/12
changed crates/outer/src/lib.rs crates/zz/src/lib.rs
scoped "cargo: 決定的（1）" "-p outer -p zz" 2/12; FIRST=$OUT
changed crates/zz/src/lib.rs crates/outer/src/lib.rs; run_sut
if [ "$OUT" = "$FIRST" ]; then ok; else ng "cargo: 決定的（2）: $OUT"; fi

# --- ルートのパッケージ・member でないパッケージ
new_repo
krate . root "$(dep dependencies a crates/a)"$'\n[workspace]\nmembers = ["crates/a", "crates/z"]\nexclude = ["vendor", "crates/a/fixtures"]'
krate crates/a a
krate crates/z z
krate vendor/v v
krate crates/a/fixtures/f f
changed crates/a/src/lib.rs; scoped "cargo: ルートのパッケージが使う member" "-p a -p root" 2/3
changed src/lib.rs; scoped "cargo: ルートのパッケージ" "-p root" 1/3
changed vendor/v/src/lib.rs; full "cargo: exclude したパッケージ" unmapped-path
changed crates/a/fixtures/f/src/lib.rs; full "cargo: member の中の exclude したパッケージ" unmapped-path
MANIFEST=crates/z/Cargo.toml; changed crates/a/src/lib.rs; scoped "cargo: member の manifest からでも workspace 全体" "-p a -p root" 2/3

# --- member でない path 依存を経由する依存（--no-deps に現れない）
workspace '"a", "b", "z", "d", "u"' 'exclude = ["ext"]'
krate ext ext "$(dep dependencies b ../b)"
krate a a "$(dep dependencies ext ../ext)"
krate b b
krate d d "$(dep dev-dependencies ext ../ext)"
krate u u "$(dep dependencies a ../a)"
krate z z
changed b/src/lib.rs; scoped "cargo: exclude した path 依存を経由する逆依存" "-p a -p b -p d -p u" 4/5
changed ext/src/lib.rs; full "cargo: exclude した path 依存の変更" unmapped-path

# --- package の dir の外にある target
workspace '"a", "b", "c", "z"'
krate a a $'[[test]]\nname = "t"\npath = "../shared/t.rs"'
krate b b $'[lib]\npath = "../z/b.rs"'
krate c c 'build = "../z/build.rs"'
krate z z
mkdir shared; : > shared/t.rs; : > z/b.rs; echo 'fn main() {}' > z/build.rs
changed z/b.rs; full "cargo: dir の外の target を持つ member は常に含める" max-percent 4/4
krate d d; printf '[workspace]\nresolver = "2"\nmembers = ["a", "b", "c", "d", "z"]\n' > Cargo.toml
scoped "cargo: dir の外の target（無関係な member は含めない）" "-p a -p b -p c -p z" 4/5
changed shared/t.rs; full "cargo: どの member にも属さない target" unmapped-path

# --- 同名・symlink・使えない名前・壊れた manifest
workspace '"a", "b", "z"' 'exclude = ["old"]'
krate a a "$(dep dependencies old ../old 'package = "b"')"; krate b b; krate old b; krate z z
sed 's/0\.1\.0/0.2.0/' old/Cargo.toml > old/new && mv old/new old/Cargo.toml
changed z/src/lib.rs; full "cargo: member と同名の別のパッケージ" ambiguous-crate-name
workspace '"a", "link", "z"'
krate a a; krate real/l l; krate z z; ln -s real/l link
changed real/l/src/lib.rs; full "cargo: symlink でたどる member の実体" unmapped-path
workspace '"a", "b"'
krate a a; krate b 'あ'
changed a/src/lib.rs; full "cargo: ASCII でない crate 名" invalid-crate-name
workspace '"a", "b"'
krate a a; krate b b
changed a/src/lib.rs
scoped "cargo: 対照" "-p a" 1/2
printf '::error::x\n$(id)\n' >> b/Cargo.toml; full "cargo: 壊れた manifest" metadata-failed
workspace '"a", "none"'
krate a a
changed a/src/lib.rs; full "cargo: 無い member" metadata-failed
workspace '"a", "b", "z"'
krate a a $'[dependencies]\nserde = "1"'; krate b b "$(dep dependencies a ../a)"; krate z z
git add -A
changed a/src/lib.rs; scoped "cargo: 未取得の registry 依存があっても --offline で動く" "-p a -p b" 2/3
if [ -z "$(git ls-files --others)" ] && [ -z "$(git ls-files --modified)" ]; then ok; else ng "cargo: 作業ツリーにファイルが増えた"; fi
mkdir -p "$ROOT/tmp link"; ln -s "$R" "$ROOT/tmp link/ws"; cd "$ROOT/tmp link/ws" || exit 2
MANIFEST=$PWD/Cargo.toml; scoped "cargo: 空白と symlink を含む作業ディレクトリ" "-p a -p b" 2/3

# --- changed-paths の code-files をそのまま渡せる
workspace '"a", "b", "z"'
krate a a; krate b b "$(dep dependencies a ../a)"; krate z z
printf 'x\n' > CLAUDE.md
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
{ git add -A && git commit -qm base && git checkout -q -b pr; } || exit 2
BASE=$(git rev-parse HEAD) || exit 2
echo x >> CLAUDE.md; echo '// x' >> a/src/lib.rs; echo x > 'a/-s p.txt'
{ git add -A && git commit -qm change; } || exit 2
PR=$(git rev-parse HEAD) || exit 2
{ git checkout -q --detach "$BASE" && git merge -q --no-ff --no-edit "$PR"; } || exit 2
mkdir -p "$ROOT/cp-rt" && : > "$ROOT/cp-out" || exit 2
GITHUB_OUTPUT=$ROOT/cp-out RUNNER_TEMP=$ROOT/cp-rt SKIP_GLOBS=CLAUDE.md ALWAYS_RUN_GLOBS='' EVENT_NAME=pull_request \
  EXPECTED_SHA=$(git rev-parse HEAD) PR_HEAD_SHA=$PR "$SUT_BASH" "$HERE/../../changed-paths/changed-paths.sh" > /dev/null 2>&1
LIST=$(sed -n 's/^code-files=//p' "$ROOT/cp-out")
if [ "$(wc -l < "${LIST:-/dev/null}")" -eq 2 ]; then ok; else ng "changed-paths の出力: $(cat "$ROOT/cp-out")"; fi
scoped "changed-paths の code-files" "-p a -p b" 2/3
: > "$ROOT/cp-out"
GITHUB_OUTPUT=$ROOT/cp-out RUNNER_TEMP=$ROOT/cp-rt SKIP_GLOBS=CLAUDE.md ALWAYS_RUN_GLOBS='' EVENT_NAME=push \
  EXPECTED_SHA='' PR_HEAD_SHA='' "$SUT_BASH" "$HERE/../../changed-paths/changed-paths.sh" > /dev/null 2>&1
LIST=$(sed -n 's/^code-files=//p' "$ROOT/cp-out"); full "changed-paths が全体実行を返したとき" no-code-files

# --- 求めた範囲を cargo test に渡すと、影響を受けた crate の失敗を見つけ、無関係な crate は実行しない
workspace '"crates/*"'
krate crates/base base
krate crates/user user "$(dep dependencies base ../base)"
krate crates/devuser devuser "$(dep dev-dependencies base ../base)"
krate crates/alone alone
for name in user devuser; do
  mkdir -p "crates/$name/tests"; echo '#[test] fn t() { assert_eq!(base::f(), 1); }' > "crates/$name/tests/t.rs"
done
echo '#[test] fn must_not_run() { panic!(); }' >> crates/alone/src/lib.rs
changed crates/base/src/lib.rs; scoped "cargo test: 範囲" "-p base -p devuser -p user" 3/4
read -r -a scope <<< "${SCOPE:---workspace}"
if LOG=$(cargo test --offline "${scope[@]}" 2>&1); then ok; else ng "cargo test: 正しい変更: $LOG"; fi
echo 'pub fn f() -> u32 { 2 }' > crates/base/src/lib.rs
LOG=$(cargo test --offline --no-fail-fast "${scope[@]}" 2>&1)
if [ "$(grep -c '^test t \.\.\. FAILED' <<< "$LOG")" = 2 ] && ! grep -q must_not_run <<< "$LOG"; then ok; else ng "cargo test: 壊れた変更: $LOG"; fi
if [ -n "$(git status --porcelain --ignored -- target)" ]; then ng "target が作業ツリーに残った"; else ok; fi
