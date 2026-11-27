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
# 実際の Cargo.lock を作る
lock() {
  LOG=$(cargo generate-lockfile --offline 2>&1) || { echo "Cargo.lock を作れない: $LOG" >&2; exit 2; }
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
lock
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
lock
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
mkdir tests; : > tests/t.rs
lock
changed crates/a/src/lib.rs; scoped "cargo: ルートのパッケージが使う member" "-p a -p root" 2/3
changed src/lib.rs; scoped "cargo: ルートのパッケージ" "-p root" 1/3
changed tests/data/x; scoped "cargo: ルートのパッケージの tests" "-p root" 1/3
changed proto/x; full "cargo: ルートのパッケージの target の外" unmapped-path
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
lock
changed b/src/lib.rs; scoped "cargo: exclude した path 依存を経由する逆依存" "-p a -p b -p d -p u" 4/5
changed ext/src/lib.rs; full "cargo: exclude した path 依存の変更" unmapped-path

# --- repo の中の別の workspace（cargo-fuzz の fuzz/ など）。その中の変更は全体実行にする（sibling-roots は未実装）
workspace '"a", "z"'
krate a a; krate z z
krate fuzz fuzzpkg "$(dep dependencies a ../a)"$'\n[workspace]'
lock
changed a/src/lib.rs; scoped "cargo: 別の workspace は member でない" "-p a" 1/2
changed fuzz/src/lib.rs; full "cargo: 別の workspace の中の変更" unmapped-path
changed a/src/lib.rs fuzz/src/lib.rs; full "cargo: 別の workspace の中の変更（member の変更と一緒）" unmapped-path
changed fuzz/Cargo.toml; full "cargo: 別の workspace の Cargo.toml" manifest-changed
changed fuzz/Cargo.lock; full "cargo: 別の workspace の Cargo.lock" build-config-changed

# --- package の dir の外にある target
workspace '"a", "b", "c", "z"'
krate a a $'[[test]]\nname = "t"\npath = "../shared/t.rs"'
krate b b $'[lib]\npath = "../z/b.rs"'
krate c c 'build = "../z/build.rs"'
krate z z
mkdir shared; : > shared/t.rs; : > z/b.rs; echo 'fn main() {}' > z/build.rs
lock
changed z/b.rs; full "cargo: dir の外の target を持つ member は常に含める" max-percent 4/4
krate d d; printf '[workspace]\nresolver = "2"\nmembers = ["a", "b", "c", "d", "z"]\n' > Cargo.toml
lock
scoped "cargo: dir の外の target（無関係な member は含めない）" "-p a -p b -p c -p z" 4/5
changed shared/t.rs; full "cargo: どの member にも属さない target" unmapped-path

# --- 同名・symlink・使えない名前・壊れた manifest
workspace '"a", "b", "z"' 'exclude = ["old"]'
krate a a "$(dep dependencies old ../old 'package = "b"')"; krate b b; krate old b; krate z z
sed 's/0\.1\.0/0.2.0/' old/Cargo.toml > old/new && mv old/new old/Cargo.toml
lock
changed z/src/lib.rs; full "cargo: member と同名の別のパッケージ" ambiguous-crate-name
# 間接依存の同名（--no-deps に現れない）。cargo は -p を曖昧として拒む
workspace '"a", "b", "z"' 'exclude = ["old", "ext"]'
krate a a "$(dep dependencies ext ../ext)"; krate b b; krate old b; krate z z; krate ext ext "$(dep dependencies b ../old)"
sed 's/0\.1\.0/0.2.0/' old/Cargo.toml > old/new && mv old/new old/Cargo.toml
lock
changed b/src/lib.rs; full "cargo: member と同名の間接依存" ambiguous-crate-name
LOG=$(cargo test --offline --no-run -p a -p b 2>&1); case "$LOG" in *"is ambiguous"*) ok ;; *) ng "cargo: -p は曖昧にならなかった: $LOG" ;; esac
workspace '"a", "link", "z"'
krate a a; krate real/l l; krate z z; ln -s real/l link
lock
changed real/l/src/lib.rs; full "cargo: symlink でたどる member の実体" symlinked-path
workspace '"a", "b"'
krate a a; krate b 'あ'
lock
changed a/src/lib.rs; full "cargo: ASCII でない crate 名" invalid-crate-name
workspace '"a", "b"'
krate a a; krate b b
changed a/src/lib.rs
full "cargo: Cargo.lock が無い" lockfile-invalid
lock
scoped "cargo: 対照" "-p a" 1/2
printf '::error::x\n$(id)\n' >> b/Cargo.toml; full "cargo: 壊れた manifest" metadata-failed
workspace '"a", "none"'
krate a a
changed a/src/lib.rs; full "cargo: 無い member" metadata-failed
workspace '"a", "b", "z"'
krate a a $'[dependencies]\nserde = "1"'; krate b b "$(dep dependencies a ../a)"; krate z z
# 未取得の registry 依存があると generate-lockfile は使えないので、Cargo.lock を直接書く
for name in a b z; do printf '[[package]]\nname = "%s"\nversion = "0.1.0"\n\n' "$name"; done > Cargo.lock
printf '[[package]]\nname = "serde"\nversion = "1.0.0"\nsource = "registry+https://github.com/rust-lang/crates.io-index"\n' >> Cargo.lock
git add -A
changed a/src/lib.rs; scoped "cargo: 未取得の registry 依存があっても --offline で動く" "-p a -p b" 2/3
if [ -z "$(git ls-files --others)" ] && [ -z "$(git ls-files --modified)" ]; then ok; else ng "cargo: 作業ツリーにファイルが増えた"; fi
mkdir -p "$ROOT/tmp link"; ln -s "$R" "$ROOT/tmp link/ws"; cd "$ROOT/tmp link/ws" || exit 2
MANIFEST=$PWD/Cargo.toml; scoped "cargo: 空白と symlink を含む作業ディレクトリ" "-p a -p b" 2/3

new_repo
mkdir sub; printf '[workspace]\nresolver = "2"\nmembers = ["a", "z"]\n' > sub/Cargo.toml
krate sub/a a; krate sub/z z
(cd sub && cargo generate-lockfile --offline > /dev/null 2>&1) || exit 2
ln -s sub/a lnk; MANIFEST=lnk/../Cargo.toml
changed sub/a/src/lib.rs; full "cargo: symlink の先の .. を含む manifest のパス" symlinked-path

# --- PR の中の toolchain と cargo の設定を、判定のために実行しない・読まない
workspace '"a", "b", "z"'
krate a a; krate b b "$(dep dependencies a ../a)"; krate z z
lock
RAN=$ROOT/ran
mkdir -p tc/bin .cargo
printf '#!/bin/sh\n: >> "%s"\nexec false\n' "$RAN" > tc/bin/cargo; chmod +x tc/bin/cargo
cp tc/bin/cargo tc/bin/rustc; cp tc/bin/cargo tc/bin/wrapper
not_run() { if [ -e "$RAN" ]; then ng "$1: PR の中の実行ファイルが動いた"; mv "$RAN" "$RAN.$n.$fail"; else ok; fi; }
TC=$(printf '[toolchain]\npath = "%s/tc"\n' "$R")
for f in rust-toolchain.toml a/rust-toolchain.toml; do
  printf '%s\n' "$TC" > "$f"
  changed a/src/lib.rs "$f"; full "cargo: toolchain の path の変更（${f}）" build-config-changed; not_run "toolchain の変更"
  changed a/src/lib.rs tc/bin/cargo; full "cargo: toolchain の path の先の変更（${f}）" unmapped-path; not_run "toolchain の先の変更"
  changed a/src/lib.rs; scoped "cargo: 一覧に無い toolchain（${f}）" "-p a -p b" 2/3; not_run "一覧に無い toolchain"
  cd a || exit 2; MANIFEST=../Cargo.toml; scoped "cargo: member の dir から実行（${f}）" "-p a -p b" 2/3
  cd "$R" || exit 2; MANIFEST=Cargo.toml
  not_run "member の dir から実行"
done
# 検査が空振りでないこと（rustup の cargo なら、リポジトリの中で起動すると tc/bin/cargo が動く）
if [ -n "$(cd / && rustup --version 2> /dev/null)" ]; then
  cargo metadata --no-deps --format-version 1 --offline > /dev/null 2>&1
  if [ -e "$RAN" ]; then ok; mv "$RAN" "$RAN.control"; else ng "cargo: toolchain の path を使う対照が動かない"; fi
else
  skip 1 "rustup でない cargo" "toolchain の path を使う対照"
fi
mv rust-toolchain.toml tc/x; mv a/rust-toolchain.toml tc/y
printf '[toolchain]\nchannel = "1.0.0-not-installed"\n' > rust-toolchain
changed a/src/lib.rs; scoped "cargo: 導入していない channel を取得しない" "-p a -p b" 2/3
changed a/src/lib.rs rust-toolchain; full "cargo: channel の変更" build-config-changed
mv rust-toolchain tc/z
printf '[build]\nrustc-wrapper = "%s/tc/bin/wrapper"\nrustc = "%s/tc/bin/rustc"\n' "$R" "$R" > .cargo/config.toml
changed a/src/lib.rs .cargo/config.toml; full "cargo: .cargo/config.toml の変更" build-config-changed; not_run "cargo の設定の変更"
changed a/src/lib.rs; scoped "cargo: 一覧に無い .cargo/config.toml" "-p a -p b" 2/3; not_run "一覧に無い cargo の設定"
cargo metadata --format-version 1 --offline > /dev/null 2>&1
if [ -e "$RAN" ]; then ok; mv "$RAN" "$RAN.control2"; else ng "cargo: rustc-wrapper を使う対照が動かない"; fi
# cargo には読ませないが、判定のために読む。読めなければ全体実行
printf '[[broken' > .cargo/config.toml; full "cargo: 壊れた .cargo/config.toml" unreadable-config
printf '[build]\njobs = 1\n' > .cargo/config.toml
mkdir "$R/rt"; RT=$R/rt; scoped "cargo: 一時ディレクトリがリポジトリの中" "-p a -p b" 2/3

# --- 差し替えを経由する依存（member でないパッケージの中の依存は --no-deps に現れない）
# 差し替える前の取得元は、ネットワークの要らない file:// の git リポジトリにする
UP=$ROOT/upstream
git init -q "$UP" && cd "$UP" || exit 2
krate . reg
{ git add -A && git -c user.name=t -c user.email=t@example.invalid commit -qm x; } || exit 2
workspace '"a", "b", "z"' "$(printf 'exclude = ["vendor"]\n[patch."file://%s"]\nreg = { path = "vendor/reg" }' "$UP")"
krate a a "$(printf '[dependencies]\nreg = { git = "file://%s" }' "$UP")"
krate b b; krate z z
krate vendor/reg reg "$(dep dependencies b ../../b)"
LOG=$(CARGO_NET_OFFLINE=false cargo generate-lockfile 2>&1) || { echo "Cargo.lock を作れない: $LOG" >&2; exit 2; }
# Cargo.lock が差し替えを反映していても、古ければ反映していなくても、差し替えがあれば全体実行にする
changed b/src/lib.rs; full "cargo: [patch] がある" dependency-override
changed z/src/lib.rs; full "cargo: [patch] がある（無関係な変更）" dependency-override
changed vendor/reg/src/lib.rs; full "cargo: [patch] の先の変更" dependency-override
# 見出しのキーを \x エスケープで書いた差し替え（TOML 1.1。cargo 1.100 は差し替えとして受理する。読めない版は metadata-failed）
workspace '"a", "b", "z"' "$(printf 'exclude = ["vendor"]\n["pa\\x74ch"."file://%s"]\nreg = { path = "vendor/reg" }' "$UP")"
krate a a "$(printf '[dependencies]\nreg = { git = "file://%s" }' "$UP")"
krate b b; krate z z
krate vendor/reg reg "$(dep dependencies b ../../b)"
if LOG=$(CARGO_NET_OFFLINE=false cargo generate-lockfile 2>&1); then
  # キーのエスケープは解かずに全体実行にする（読めない書き方）
  changed b/src/lib.rs; full "cargo: \\x エスケープの [patch]" unreadable-config
  LOG=$(CARGO_NET_OFFLINE=false cargo metadata --format-version 1 2> /dev/null | jq -r '.packages[] | select(.name == "reg") | .source // "path"')
  if [ "$LOG" = path ]; then ok; else ng "cargo: \\x エスケープの [patch] を cargo が差し替えとして扱っていない: $LOG"; fi
else
  changed b/src/lib.rs; full "cargo: \\x エスケープの [patch]（読めない版）" metadata-failed; ok
fi
# 差し替えを足した後に Cargo.lock を更新していない（古い Cargo.lock は差し替え先を経由する辺を持たない）
workspace '"a", "b", "z"' 'exclude = ["vendor"]'
krate a a "$(printf '[dependencies]\nreg = { git = "file://%s" }' "$UP")"
krate b b; krate z z
krate vendor/reg reg "$(dep dependencies b ../../b)"
LOG=$(CARGO_NET_OFFLINE=false cargo generate-lockfile 2>&1) || { echo "Cargo.lock を作れない: $LOG" >&2; exit 2; }
printf '[patch."file://%s"]\nreg = { path = "vendor/reg" }\n' "$UP" >> Cargo.toml
if grep -q '"b",' Cargo.lock; then ng "cargo: 古い Cargo.lock の前提が崩れた"; else ok; fi
changed b/src/lib.rs; full "cargo: 古い Cargo.lock と [patch]" dependency-override
LOG=$(CARGO_NET_OFFLINE=false cargo metadata --format-version 1 2> /dev/null | jq -r '.resolve.nodes[] | select(.id | test("/a#|^a ")) | .deps[].name' 2>&1)
case "$LOG" in *reg*) ok ;; *) ng "cargo: テストのときは差し替え先を経由する: $LOG" ;; esac
# 差し替えが無く、manifest の依存が Cargo.lock に無い（古い Cargo.lock）
workspace '"a", "b", "z"'
krate a a; krate b b; krate z z
lock
krate a a "$(dep dependencies b ../b)"
# member どうしの辺は metadata から取るので、Cargo.lock に a → b が無くても範囲は正しい
changed b/src/lib.rs; scoped "cargo: Cargo.lock に member どうしの辺が無い" "-p a -p b" 2/3
krate a a $'[dependencies]\nserde = "1"'
changed b/src/lib.rs; full "cargo: manifest の依存が Cargo.lock に無い" lockfile-invalid
# 差し替え先が member のとき
workspace '"a", "reg", "z"' "$(printf '[patch."file://%s"]\nreg = { path = "reg" }' "$UP")"
krate a a "$(printf '[dependencies]\nreg = { git = "file://%s" }' "$UP")"
krate reg reg; krate z z
LOG=$(CARGO_NET_OFFLINE=false cargo generate-lockfile 2>&1) || { echo "Cargo.lock を作れない: $LOG" >&2; exit 2; }
changed reg/src/lib.rs; full "cargo: member への [patch]" dependency-override

# cargo test を実行し、対象のテストの結果を出力から確かめる（終了コードだけでは、コンパイルエラーと区別できない）。
#   fail    終了コード 101、対象の Running の節が 1 つ、その中で「test 名前 ... FAILED」、「panicked at 位置」がある
#   pass    終了コード 0、対象の Running の節が 1 つ、その中で「test 名前 ... ok」と 1 件以上の passed
#   absent  終了コード 0、ビルドが終わり、対象の Running の節が無い（target がビルドされない）
TEST_T='Running tests/t\.rs \('
cargo_expect() { # 名前 期待 Running の行の正規表現 テスト名 panicked の位置（fail のとき） -- cargo test の引数…
  local name=$1 want=$2 bin=$3 test=$4 loc=$5 rc in=0 seen=0 result="" passed=0 line good=0
  shift 6
  LOG=$(cargo test --offline --no-fail-fast "$@" 2>&1)
  rc=$?
  while IFS= read -r line; do
    case "$line" in
      *' Running '* | *' Doc-tests '*)
        if [[ "$line" =~ $bin ]]; then in=1 seen=$((seen + 1)); else in=0; fi
        ;;
    esac
    [ "$in" = 1 ] || continue
    case "$line" in
      "test $test ... ok") result=ok ;;
      "test $test ... FAILED") result=FAILED ;;
      "test result: "*) passed=${line#*. }; passed=${passed%% passed*} ;;
    esac
  done <<< "$LOG"
  case "$want" in
    fail) [ "$rc" = 101 ] && [ "$seen" = 1 ] && [ "$result" = FAILED ] && grep -qF "panicked at $loc" <<< "$LOG" && good=1 ;;
    pass) [ "$rc" = 0 ] && [ "$seen" = 1 ] && [ "$result" = ok ] && [ "$passed" -ge 1 ] 2> /dev/null && good=1 ;;
    absent) [ "$rc" = 0 ] && [ "$seen" = 0 ] && grep -q '^ *Finished ' <<< "$LOG" && good=1 ;;
  esac
  if [ "$good" = 1 ]; then ok; else ng "$name: 期待 ${want}、rc=$rc 節=$seen 結果=$result passed=$passed: $LOG"; fi
}

# --- runner の配列の要素は分けずに渡る（空白を含むパスのスクリプトがそのまま動く）
workspace '"a", "b", "z"'
krate a a; krate b b; krate z z
echo '#[test] fn t() {}' >> b/src/lib.rs
HOST=$(rustc -vV 2> /dev/null | sed -n 's/^host: //p')
mkdir -p .cargo && printf '[target.%s]\nrunner = ["a/test runner.sh", "--marker"]\n' "$HOST" > .cargo/config.toml || exit 2
printf '#!/bin/sh\n[ "$1" = --marker ] || exit 9\nshift\necho ran >> "%s/runner-ran.%s"\nexec "$@"\n' "$ROOT" "$n" > 'a/test runner.sh' && chmod +x 'a/test runner.sh' || exit 2
lock
LIB_B='Running unittests src/lib\.rs \(.*[/\\]b-[0-9a-f]+(\.exe)?\)'
cargo_expect "runner の配列: 空白を含むパスのスクリプトが動く" pass "$LIB_B" t "" -- -p b
if [ -s "$ROOT/runner-ran.$n" ]; then ok; else ng "runner の配列: スクリプトが動いていない"; fi
changed 'a/test runner.sh'; full "runner の配列: スクリプトの変更" config-reference-changed
changed a/src/lib.rs; scoped "runner の配列: 指していない変更" "-p a" 1/3

# --- 設定の rustc-wrapper が member の中のスクリプトを指す（その変更は全 crate のコンパイルに効く）
workspace '"a", "b", "z"'
krate a a; krate b b; krate z z
echo '#[test] fn t() { assert!(!cfg!(wrapped)); }' >> b/src/lib.rs
mkdir -p .cargo && printf '[build]\nrustc-wrapper = "a/w.sh"\n' > .cargo/config.toml || exit 2
printf '#!/bin/sh\nexec "$@"\n' > a/w.sh && chmod +x a/w.sh || exit 2
lock
LIB_B='Running unittests src/lib\.rs \(.*[/\\]b-[0-9a-f]+(\.exe)?\)'
cargo_expect "rustc-wrapper: 変更前は b のテストが通る" pass "$LIB_B" t "" -- -p b
printf '#!/bin/sh\nexec "$@" --cfg wrapped\n' > a/w.sh
changed a/w.sh; full "rustc-wrapper: 指す先のスクリプトの変更" config-reference-changed
# cargo は wrapper の中身を指紋に含めないので、新しい target ディレクトリで確かめる
CARGO_TARGET_DIR=$ROOT/target-wrapper cargo_expect "rustc-wrapper: a の中の変更で b のテストが落ちる" fail "$LIB_B" t b/src/lib.rs:2: -- --workspace
changed a/src/lib.rs; scoped "rustc-wrapper: 指していない変更" "-p a" 1/3

# --- 範囲に入れた member 自身の feature は --workspace と同じにする
# dev 依存で使う側の feature を別の member が有効にする（required-features のテストが範囲から外れない）
workspace '"c", "d", "y", "z1", "z2"'
krate c c
krate d d "$(dep dev-dependencies c ../c)"$'\n[features]\nx = []\n[[test]]\nname = "t"\nrequired-features = ["x"]'
mkdir d/tests; echo '#[test] fn t() { assert_eq!(c::f(), 1); }' > d/tests/t.rs
krate y y "$(dep dependencies d ../d 'features = ["x"]')"
krate z1 z1; krate z2 z2
lock
echo 'pub fn f() -> u32 { 2 }' > c/src/lib.rs
changed c/src/lib.rs; scoped "feature: dev で使う側の feature を有効にする member を足す" "-p c -p d -p y" 3/5
read -r -a scope <<< "${SCOPE:---workspace}"
cargo_expect "feature: 範囲で required-features のテストが落ちる" fail "$TEST_T" t d/tests/t.rs:1: -- "${scope[@]}"
cargo_expect "feature: --workspace でも落ちる" fail "$TEST_T" t d/tests/t.rs:1: -- --workspace
# 検査が空振りでないこと（y を足さなければ target がビルドされない）
cargo_expect "feature: y を足さない範囲" absent "$TEST_T" t "" -- -p c -p d
# 呼び出し側が --all-features を付けても、範囲で同じテストが落ちる（feature の引数は判定に渡す）
FEAT=--all-features; scoped "feature: --all-features" "-p c -p d -p y" 3/5; FEAT=""
cargo_expect "feature: --all-features の範囲" fail "$TEST_T" t d/tests/t.rs:1: -- "${scope[@]}" --all-features
echo 'pub fn f() -> u32 { 1 }' > c/src/lib.rs
cargo_expect "feature: 正しい変更では範囲のテストが通る" pass "$TEST_T" t "" -- "${scope[@]}"
# 範囲で選ばない crate の feature を指定すると cargo が拒否する（FEATURE_ARGS が --features なら全体実行にする理由）
krate z1 z1 $'[features]\nextra = []'; lock
if LOG=$(cargo test --offline --no-run --workspace --features extra 2>&1); then ok; else ng "feature: --workspace --features extra: $LOG"; fi
LOG=$(cargo test --offline --no-run "${scope[@]}" --features extra 2>&1); RC=$?
case "$RC:$LOG" in 101:*"contain"*"feature"*"extra"*) ok ;; *) ng "feature: -p と --features extra: rc=$RC $LOG" ;; esac
for f in "--features extra" "-F extra" "--no-default-features" "--all-features --features extra" " --all-features"; do
  FEAT=$f; full "feature: FEATURE_ARGS=[$f]" feature-args
done
FEAT=""

# required-features は依存先の feature（依存/feature）も指せる
workspace '"base", "c", "d", "en", "z1", "z2"'
krate base base $'[features]\nextra = []'; krate c c; krate en en "$(dep dependencies base ../base 'features = ["extra"]')"
krate d d "$(dep dependencies bb ../base 'package = "base"')"$'\n'"$(dep dev-dependencies c ../c)"$'\n[[test]]\nname = "t"\nrequired-features = ["bb/extra"]'
mkdir d/tests; echo '#[test] fn t() { assert_eq!(c::f(), 1); }' > d/tests/t.rs
krate z1 z1; krate z2 z2
lock
echo 'pub fn f() -> u32 { 2 }' > c/src/lib.rs
changed c/src/lib.rs; scoped "feature: required-features が依存先の feature を指す" "-p base -p c -p d -p en" 4/6
read -r -a scope <<< "${SCOPE:---workspace}"
cargo_expect "feature: 依存先の feature を指す required-features のテストが範囲で落ちる" fail "$TEST_T" t d/tests/t.rs:1: -- "${scope[@]}"
cargo_expect "feature: --workspace でも落ちる（依存先の feature）" fail "$TEST_T" t d/tests/t.rs:1: -- --workspace
cargo_expect "feature: en を足さない範囲" absent "$TEST_T" t "" -- -p c -p d -p base
# build 依存の feature は、ホスト向けの組で見る（resolver 2 以降はターゲット向けと別。-p で選んでも default は有効にならない）
for resolver in 1 2; do
  workspace '"c1", "c2", "c3", "z1", "z2"'
  printf '[workspace]\nresolver = "%s"\nmembers = ["c1", "c2", "c3", "z1", "z2"]\n' "$resolver" > Cargo.toml
  krate c3 c3 $'[features]\ndefault = ["fa"]\nfa = []'
  krate c1 c1 "$(dep build-dependencies c3 ../c3)"
  krate c2 c2 "$(dep build-dependencies r ../c3 'package = "c3", default-features = false')"$'\n[[test]]\nname = "t"\nrequired-features = ["r/fa"]'
  echo 'fn main() {}' > c1/build.rs; echo 'fn main() {}' > c2/build.rs
  mkdir c2/tests; echo '#[test] fn t() { panic!("c2 broken") }' > c2/tests/t.rs
  krate z1 z1; krate z2 z2
  lock
  changed c2/src/lib.rs; scoped "feature: build 依存の required-features（resolver ${resolver}）" "-p c1 -p c2 -p c3" 3/5
  read -r -a scope <<< "${SCOPE:---workspace}"
  cargo_expect "feature: build 依存の required-features のテストが範囲で落ちる（resolver ${resolver}）" fail "$TEST_T" t c2/tests/t.rs:1: -- "${scope[@]}"
  cargo_expect "feature: --workspace でも落ちる（resolver ${resolver}）" fail "$TEST_T" t c2/tests/t.rs:1: -- --workspace
  if [ "$resolver" = 2 ]; then
    cargo_expect "feature: c1 を足さない範囲ではビルドされない（resolver 2）" absent "$TEST_T" t "" -- -p c2 -p c3
  fi
done

# default は -p で選んだ member では有効なので、default-features だけの違いでは足さない
for resolver in 1 2; do
  workspace '"c", "d", "y", "z1", "z2"'
  printf '[workspace]\nresolver = "%s"\nmembers = ["c", "d", "y", "z1", "z2"]\n' "$resolver" > Cargo.toml
  krate c c
  krate d d "$(dep dev-dependencies c ../c)"$'\n[features]\ndefault = ["x"]\nx = []\n[[test]]\nname = "t"\nrequired-features = ["x"]'
  mkdir d/tests; echo '#[test] fn t() { assert_eq!(c::f(), 1); }' > d/tests/t.rs
  krate y y "$(dep dependencies d ../d 'default-features = false')"
  krate z1 z1; krate z2 z2 "$(dep dependencies d ../d)"
  lock
  echo 'pub fn f() -> u32 { 2 }' > c/src/lib.rs
  changed c/src/lib.rs; scoped "feature: default-features だけの違い（resolver ${resolver}）" "-p c -p d" 2/5
  read -r -a scope <<< "${SCOPE:---workspace}"
  cargo_expect "feature: default のテストが範囲で落ちる（resolver ${resolver}）" fail "$TEST_T" t d/tests/t.rs:1: -- "${scope[@]}"
done

# --- 対象外の挙動の記録: 範囲に入らない依存先の feature は --workspace と -p で変わる（affected.sh の「対象外」）
workspace '"base", "enabler", "plain", "needs", "z1", "z2"'
krate base base $'[features]\nextra = []'
printf 'pub fn f() -> u32 { if cfg!(feature = "extra") { 2 } else { 1 } }\n#[cfg(feature = "extra")]\npub fn g() {}\n' > base/src/lib.rs
krate enabler enabler "$(dep dependencies base ../base 'features = ["extra"]')"
krate plain plain "$(dep dependencies base ../base)"
echo '#[test] fn t() { assert_eq!(base::f(), 1); }' >> plain/src/lib.rs
krate needs needs "$(dep dependencies base ../base)"
echo 'pub fn h() { base::g() }' >> needs/src/lib.rs
krate z1 z1; krate z2 z2
lock
changed plain/src/lib.rs; scoped "feature: 依存先の feature を有効にする member は足さない" "-p plain" 1/6
PLAIN='Running unittests src/lib\.rs \(.*[/\\]plain-[0-9a-f]+(\.exe)?\)'
cargo_expect "feature: --workspace では依存先の feature で落ちる" fail "$PLAIN" t plain/src/lib.rs:2: -- --workspace
cargo_expect "feature: -p では通る" pass "$PLAIN" t "" -- -p plain
changed needs/src/lib.rs; scoped "feature: 宣言していない依存先の feature に頼る member" "-p needs" 1/6
if LOG=$(cargo build --offline --workspace 2>&1); then ok; else ng "feature: --workspace でビルドできない: $LOG"; fi
LOG=$(cargo build --offline -p needs 2>&1); RC=$?
case "$RC:$LOG" in 101:*"needs/src/lib.rs"*) case "$LOG" in *"g"*E0425* | *E0425*"g"*) ok ;; *) ng "feature: -p needs のエラーが違う: $LOG" ;; esac ;; *) ng "feature: -p 単独でビルドできた: rc=$RC $LOG" ;; esac
changed base/src/lib.rs; scoped "feature: 依存先の変更は全員を含む" "-p base -p enabler -p needs -p plain" 4/6
# dev で使う側の先へはたどらない（定義どおり）
workspace '"base", "x", "y", "z"'
krate base base; krate x x "$(dep dev-dependencies base ../base)"; krate y y "$(dep dependencies x ../x)"; krate z z
lock
changed base/src/lib.rs; scoped "dev で使う側の先へはたどらない" "-p base -p x" 2/4

# --- changed-paths の code-files をそのまま渡せる
workspace '"a", "b", "z"'
krate a a; krate b b "$(dep dependencies a ../a)"; krate z z
printf 'x\n' > CLAUDE.md
lock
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
HIST=manual EXP=$(git rev-parse HEAD) PRH=$PR
scoped "changed-paths の code-files" "-p a -p b" 2/3
EVENT=push; full "changed-paths の code-files（PR 以外）" not-pull-request; EVENT=pull_request
EXP=$PR; full "changed-paths の code-files（HEAD が違う）" unverified-diff; EXP=$(git rev-parse HEAD)
PRH=$BASE; full "changed-paths の code-files（PR の head が違う）" unverified-diff; PRH=$PR
: > "$ROOT/cp-out"
GITHUB_OUTPUT=$ROOT/cp-out RUNNER_TEMP=$ROOT/cp-rt SKIP_GLOBS=CLAUDE.md ALWAYS_RUN_GLOBS='' EVENT_NAME=push \
  EXPECTED_SHA='' PR_HEAD_SHA='' "$SUT_BASH" "$HERE/../../changed-paths/changed-paths.sh" > /dev/null 2>&1
LIST=$(sed -n 's/^code-files=//p' "$ROOT/cp-out"); full "changed-paths が全体実行を返したとき" no-code-files

# skip-globs で除外された変更も、判定に要るものは全差分から見る（changed-paths の code-files には載らない）
cp_case() { # 名前 期待（scope か理由） skip-globs 変更するパス…
  local name=$1 want=$2 skip=$3 p
  shift 3
  workspace '"a", "b", "z"'
  krate a a; krate b b "$(dep dependencies a ../a)"; krate z z
  mkdir -p .cargo docs && printf '[build]\n' > .cargo/config.toml && echo x > docs/x.md && echo x > a/README.md || exit 2
  lock
  { git add -A && git commit -qm base && git checkout -q -b pr; } || exit 2
  BASE=$(git rev-parse HEAD) || exit 2
  for p in "$@"; do mkdir -p "$(dirname -- "$p")" && echo "// $p" >> "$p" || exit 2; done
  { git add -A && git commit -qm change; } || exit 2
  PR=$(git rev-parse HEAD) || exit 2
  { git checkout -q --detach "$BASE" && git merge -q --no-ff --no-edit "$PR"; } || exit 2
  : > "$ROOT/cp-out" || exit 2
  GITHUB_OUTPUT=$ROOT/cp-out RUNNER_TEMP=$ROOT/cp-rt SKIP_GLOBS=$skip ALWAYS_RUN_GLOBS='' EVENT_NAME=pull_request \
    EXPECTED_SHA=$(git rev-parse HEAD) PR_HEAD_SHA=$PR "$SUT_BASH" "$HERE/../../changed-paths/changed-paths.sh" > /dev/null 2>&1
  LIST=$(sed -n 's/^code-files=//p' "$ROOT/cp-out")
  [ -n "$LIST" ] || { ng "skip-globs: $name: changed-paths が一覧を返さない: $(cat "$ROOT/cp-out")"; return; }
  HIST=manual EXP=$(git rev-parse HEAD) PRH=$PR
  case "$want" in -p*) scoped "skip-globs: $name" "$want" ;; *) full "skip-globs: $name" "$want" ;; esac
}
cp_case ".cargo/config.toml を skip" build-config-changed $'.cargo/**' a/src/lib.rs .cargo/config.toml
cp_case "Cargo.toml を skip" manifest-changed $'**/Cargo.toml' a/src/lib.rs a/Cargo.toml
cp_case "Cargo.lock を skip" build-config-changed $'Cargo.lock' a/src/lib.rs Cargo.lock
cp_case "rust-toolchain.toml を skip" build-config-changed $'rust-toolchain.toml' a/src/lib.rs rust-toolchain.toml
cp_case "build.rs を skip" skipped-source $'**/build.rs' a/src/lib.rs z/build.rs
cp_case "Rust のソースを skip" skipped-source $'z/src/**' a/src/lib.rs z/src/lib.rs
cp_case "文書を skip" "-p a -p b" $'docs/**\n**/*.md' a/src/lib.rs docs/x.md a/README.md z/README.md
cp_case "skip しない" "-p z" $'docs/**' z/src/lib.rs docs/x.md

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
lock
changed crates/base/src/lib.rs; scoped "cargo test: 範囲" "-p base -p devuser -p user" 3/4
read -r -a scope <<< "${SCOPE:---workspace}"
LOG=$(cargo test --offline --no-fail-fast "${scope[@]}" 2>&1); RC=$?
if [ "$RC" = 0 ] && [ "$(grep -c '^test t \.\.\. ok$' <<< "$LOG")" = 2 ] && ! grep -q must_not_run <<< "$LOG"; then ok; else ng "cargo test: 正しい変更: $LOG"; fi
echo 'pub fn f() -> u32 { 2 }' > crates/base/src/lib.rs
LOG=$(cargo test --offline --no-fail-fast "${scope[@]}" 2>&1); RC=$?
if [ "$RC" = 101 ] && [ "$(grep -c '^test t \.\.\. FAILED$' <<< "$LOG")" = 2 ] && grep -qF 'panicked at crates/user/tests/t.rs:1:' <<< "$LOG" &&
  grep -qF 'panicked at crates/devuser/tests/t.rs:1:' <<< "$LOG" && ! grep -q must_not_run <<< "$LOG"; then ok; else ng "cargo test: 壊れた変更: $LOG"; fi
if [ -n "$(git status --porcelain --ignored -- target)" ]; then ng "target が作業ツリーに残った"; else ok; fi
INC_END=cases-cargo
