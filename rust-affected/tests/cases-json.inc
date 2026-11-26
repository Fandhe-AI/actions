# shellcheck shell=bash disable=SC2016,SC2034,SC2154 # 変数と関数を test.sh と共有する。$ を含む文字列はそのまま渡す
# 偽の cargo が返す固定の JSON で、グラフの計算・入力の検証・内部エラーを検査する（cargo を使わない）

FAKE=$ROOT/fake
mkdir -p "$FAKE" || exit 2
printf '#!/bin/sh\necho x >> "$RA_TEST_JSON.ran"\ncat "$RA_TEST_JSON"\n' > "$FAKE/cargo" && chmod +x "$FAKE/cargo" || exit 2

# member を「名前:dir:依存,依存」で書く。依存は「種別>名前」（n normal・b build・d dev）
json_repo() {
  new_repo
  TEST_PATH=$FAKE:$REAL_PATH
  export RA_TEST_JSON=$ROOT/meta$n.json
  local spec name dir deps
  mkdir -p "$R" || exit 2
  : > Cargo.toml
  for spec in "$@"; do
    IFS=: read -r name dir deps <<< "$spec"
    mkdir -p "$dir/src" && : > "$dir/Cargo.toml" && : > "$dir/src/lib.rs" || exit 2
  done
  # Cargo.lock は workspace_root（既定はルート）に置く。LOCK_DIR で変える
  for spec in "$@"; do printf '[[package]]\nname = "%s"\nversion = "0.1.0"\n\n' "${spec%%:*}"; done > "${LOCK_DIR:-.}/Cargo.lock" || exit 2
  printf '%s\n' "$@" | jq -Rn --arg root "$R" --arg ws "$R${LOCK_DIR:+/$LOCK_DIR}" '
    [inputs | split(":") | {name: .[0], dir: (if .[1] == "." then $root else $root + "/" + .[1] end), deps: (.[2] // "")}] as $m
    | ($m | map({(.name): .dir}) | add) as $dirs
    | {
        packages: [$m[] | {
          name, id: ("path+file://" + .dir), manifest_path: (.dir + "/Cargo.toml"),
          targets: [{name, kind: ["lib"], src_path: (.dir + "/src/lib.rs")}], features: {},
          dependencies: [.deps | split(",")[] | split(">") | {
            name: .[1], source: null, req: "*", rename: null, optional: false, target: null, path: $dirs[.[1]], features: [],
            kind: ({n: null, b: "build", d: "dev"}[.[0]])
          }]
        }],
        workspace_members: [$m[] | "path+file://" + .dir],
        workspace_root: $ws, resolve: null, version: 1
      }' > "$RA_TEST_JSON" || exit 2
}

# 作った JSON を jq の式で書き換える
raw_edit_json() {
  jq --arg root "$R" "$1" "$RA_TEST_JSON" > "$RA_TEST_JSON.new" && mv "$RA_TEST_JSON.new" "$RA_TEST_JSON" || exit 2
}
# 同上。式で足した依存に features を補い、依存先を Cargo.lock にも足す
edit_json() {
  local name
  raw_edit_json "$1 | .packages[].dependencies[] |= ({features: []} + .)"
  for name in $(jq -r '[.packages[].dependencies[].name] | unique[]' "$RA_TEST_JSON"); do
    grep -q "^name = \"$name\"\$" "$R/${LOCK_DIR:-.}/Cargo.lock" || lock_add "$name"
  done
}

# Cargo.lock に、member でないパッケージを「名前 依存…」で足す（版は 9.0.0）
lock_add() {
  local name=$1 d
  shift
  {
    printf '[[package]]\nname = "%s"\nversion = "9.0.0"\nsource = "registry+https://example.invalid/i]x"\n' "$name"
    [ "$#" = 0 ] || printf 'dependencies = [\n'
    for d in "$@"; do printf ' "%s",\n' "$d"; done
    [ "$#" = 0 ] || printf ']\n'
    printf '\n'
  } >> "$R/${LOCK_DIR:-.}/Cargo.lock" || exit 2
}

# --- 閉包
CHAIN=(a:crates/a: 'b:crates/b:n>a' 'c:crates/c:n>b' 'd:crates/d:b>c' 'e:crates/e:d>b' 'f:crates/f:n>e' 'g:crates/g:d>e' z:crates/z:)
json_repo "${CHAIN[@]}"
changed crates/a/src/lib.rs; scoped "逆依存の連鎖・build・dev は直接だけ" "-p a -p b -p c -p d -p e" 5/8
changed crates/c/src/lib.rs; scoped "途中の crate" "-p c -p d" 2/8
changed crates/e/src/lib.rs; scoped "dev で使う側の逆依存" "-p e -p f -p g" 3/8
changed crates/z/src/lib.rs; scoped "孤立した crate" "-p z" 1/8
changed crates/z/src/lib.rs crates/c/src/lib.rs; scoped "複数の crate" "-p c -p d -p z" 3/8
changed crates/c/src/lib.rs crates/z/src/lib.rs crates/c/src/lib.rs; scoped "一覧の順序と重複に依らない" "-p c -p d -p z" 3/8
changed crates/a/x crates/a/y; scoped "同じ crate の複数のファイル" "-p a -p b -p c -p d -p e" 5/8
changed crates/z/src/gone.rs crates/z/none/deep/gone.rs; scoped "削除されて無いファイル" "-p z" 1/8
edit_json '.packages |= reverse | .workspace_members |= sort_by(.) | .packages[].dependencies |= reverse'
changed crates/a/src/lib.rs; scoped "JSON の順序に依らない" "-p a -p b -p c -p d -p e" 5/8
json_repo B:B: a:a:n\>B _x:_x:n\>B 1:1:n\>B 'a-b:a-b:n>B' 'a_b:a_b:n>B' z:z:
changed B/src/lib.rs; scoped "名前の順序はバイト順" "-p 1 -p B -p _x -p a -p a-b -p a_b" 6/7
json_repo 'a:a:d>b' 'b:b:n>a,d>b' z:z:
changed a/src/lib.rs; scoped "循環する dev 依存（a）" "-p a -p b" 2/3
changed b/src/lib.rs; scoped "循環する dev 依存（b）" "-p a -p b" 2/3
json_repo 'a:a:n>b' 'b:b:n>c' 'c:c:b>a' z:z:
changed c/src/lib.rs; scoped "normal の循環でも止まる" "-p a -p b -p c" 3/4
json_repo a:a: 'b:b:d>a,n>a' 'c:c:n>b' z:z:
changed a/src/lib.rs; scoped "同じ相手への dev と normal" "-p a -p b -p c" 3/4
json_repo a:a: 'b:b:d>a' 'c:c:b>b' 'd:d:d>c' z:z:
changed a/src/lib.rs; scoped "dev で使う側の先へはたどらない" "-p a -p b" 2/5
json_repo a:a: 'b:b:n>a' z:z:
edit_json '.packages[1].dependencies[0] += {rename: "z", optional: true, target: "cfg(windows)"}'
changed a/src/lib.rs; scoped "rename・optional・target 別の依存" "-p a -p b" 2/3
edit_json '.packages[1].dependencies[0].rename = "a b|c\n::error::x"'
scoped "rename の中身は使わない" "-p a -p b" 2/3

# --- 変更ファイルの対応づけ
json_repo a:crates/a: ab:crates/ab: in:crates/a/in: z:z:
changed crates/a/x; scoped "最長一致はセグメント単位（a）" "-p a" 1/4
changed crates/ab/x; scoped "最長一致はセグメント単位（ab）" "-p ab" 1/4
changed crates/a/in/x; scoped "入れ子の member は内側" "-p in" 1/4
changed crates/a/inx/in/y; scoped "入れ子の member と似た名前" "-p a" 1/4
changed crates/abc/x; full "接頭辞だけ似たパス" unmapped-path
changed README.md; full "どの member にも属さない" unmapped-path
changed crates/a/x README.md; full "1 件でも属さなければ全体実行" unmapped-path
mkdir -p crates/a/vendored/src; : > crates/a/vendored/Cargo.toml
changed crates/a/vendored/src/x; full "member の中の member でないパッケージ" unmapped-path
changed crates/a/vendoredx; scoped "その隣のファイル" "-p a" 1/4
rm crates/a/vendored/Cargo.toml; ln -s nowhere crates/a/vendored/Cargo.toml
changed crates/a/vendored/src/x; full "指し先の無い Cargo.toml も境界とみなす" unmapped-path
json_repo root:.: a:crates/a: z:z:
changed src/lib.rs; scoped "ルートのパッケージ" "-p root" 1/3
changed crates/a/x; scoped "ルートのパッケージより内側の member" "-p a" 1/3
mkdir -p "crates/a/s p" && : > "crates/a/s p/-x @+.rs"
changed "crates/a/s p/-x @+.rs"; scoped "空白・記号を含むパス" "-p a" 1/3
changed "src/-rf" src/- src/-- "src/ x" "src/-p z"; scoped "- で始まるパス" "-p root" 1/3
# ルートのパッケージが持つのは、自分の target のファイルとディレクトリの中だけ
edit_json '.packages[0].targets += ([ "build.rs", "tests/t.rs", "examples/e/main.rs", "crates/lib.rs", "tool/bin.rs"] | map({src_path: ($root + "/" + .)}))'
mkdir -p tests examples/e
for p in src/lib.rs src/deep/x.rs build.rs tests/t.rs tests/data/x.json examples/e/x.rs crates/lib.rs tool/y.rs; do
  changed "$p"; scoped "ルートのパッケージの target: $p" "-p root" 1/3
done
for p in README.md other.rs proto/x.proto testdata/x examples/x.rs benches/b.rs crates/x crates/new/src/lib.rs srcx/lib.rs build.rs.bak Makefile -rf - docs/src/lib.rs; do
  changed src/lib.rs "$p"; full "ルートのパッケージの target の外: $p" unmapped-path
done
json_repo root:.: 'a:crates/a:n>root' z:z:
changed src/lib.rs; scoped "ルートのパッケージを使う member" "-p a -p root" 2/3
mkdir -p "$ROOT/r$((n + 1))/sub/ws"; LOCK_DIR=sub/ws
json_repo a:sub/ws/a: z:sub/ws/z: top:sub/ws:
changed sub/ws/src/x; scoped "サブディレクトリの workspace のルートのパッケージ" "-p top" 1/3
changed sub/ws/README.md; full "その target の外" unmapped-path
mkdir -p "$ROOT/r$((n + 1))/sub/ws"
json_repo top:sub/ws: z:z:
edit_json '.packages[0].targets += [{src_path: ($root + "/sub/ws/build.rs")}]'
changed sub/ws/build.rs; scoped "member を内包しないルートのパッケージの target" "-p top" 1/2
changed sub/ws/README.md; full "その target の外（member を内包しない）" unmapped-path
json_repo_sub() { mkdir -p "$ROOT/r$((n + 1))/sub/ws"; LOCK_DIR=sub/ws; json_repo "$@"; LOCK_DIR=""; }
json_repo_sub a:sub/ws/a: z:sub/ws/z:
rm Cargo.toml; : > sub/ws/Cargo.toml
MANIFEST=sub/ws/Cargo.toml; changed sub/ws/a/x; scoped "サブディレクトリの workspace" "-p a" 1/2
MANIFEST=$R/sub/ws/Cargo.toml; scoped "manifest の絶対パス" "-p a" 1/2
MANIFEST=sub/ws/Cargo.toml; changed ws/a/x; full "workspace の外のパス" unmapped-path
changed sub/ws/README.md; full "workspace のルートのファイル" unmapped-path
mkdir -p deep/dir; cd deep/dir || exit 2
MANIFEST=../../sub/ws/Cargo.toml; changed sub/ws/a/x; scoped "リポジトリのサブディレクトリから実行" "-p a" 1/2
MANIFEST=-x/Cargo.toml; full "- で始まる manifest のパス" invalid-manifest-path
mkdir -- -x; : > -x/Cargo.toml; scoped "- で始まる manifest のパス（実在）" "-p a" 1/2
MANIFEST=none/Cargo.toml; full "manifest が無い" invalid-manifest-path
: > other.toml; MANIFEST=other.toml; full "Cargo.toml でない manifest" invalid-manifest-path
MANIFEST=-x; full "manifest がディレクトリ" invalid-manifest-path
cd "$R" || exit 2; MANIFEST=sub/ws/Cargo.toml
CDPATH=/:$R; export CDPATH; scoped "CDPATH の影響を受けない" "-p a" 1/2; unset CDPATH
GIT_DIR=/nonexistent; export GIT_DIR; scoped "GIT_DIR の影響を受けない" "-p a" 1/2; unset GIT_DIR
ln -s "$R" "$ROOT/link$n"; cd "$ROOT/link$n" || exit 2
scoped "symlink をたどった作業ディレクトリ" "-p a" 1/2
MANIFEST=$ROOT/link$n/sub/ws/Cargo.toml; scoped "symlink を含む manifest のパス" "-p a" 1/2
mkdir -p "$ROOT/outside$n"; : > "$ROOT/outside$n/Cargo.toml"
MANIFEST=$ROOT/outside$n/Cargo.toml; full "リポジトリの外の manifest（絶対）" invalid-manifest-path
MANIFEST=../outside$n/Cargo.toml; cd "$R" || exit 2; full "リポジトリの外の manifest（相対）" invalid-manifest-path
ln -s "$ROOT/outside$n" out; MANIFEST=out/Cargo.toml; full "リポジトリの外を指す symlink の先の manifest" invalid-manifest-path
MANIFEST=sub/ws/Cargo.toml
edit_json '.workspace_root = ($root | rtrimstr("/r" + ($root | split("/r")[-1])))'; full "workspace のルートがリポジトリの外" metadata-invalid
edit_json '.workspace_root = $root + "x"'; full "workspace のルートが名前の似たルート" metadata-invalid
edit_json '.workspace_root = $root + "/sub/../sub/ws"'; full "workspace のルートが正規でない" metadata-invalid

# --- manifest と通常ファイルでないもの
json_repo root:.: a:a: z:z:
for p in Cargo.toml a/Cargo.toml a/tests/fixture/Cargo.toml gone/Cargo.toml a/cargo.TOML; do
  changed a/x "$p"; full "manifest の変更: $p" manifest-changed
done
changed a/xCargo.toml a/Cargo.toml.orig a/Cargo.tom; scoped "manifest に似た名前" "-p a" 1/3
ln -s lib.rs a/src/link; changed a/src/link; full "symlink" special-file
ln -s nowhere a/src/dangling; changed a/src/dangling; full "指し先の無い symlink" special-file
changed a; full "ディレクトリ（submodule など）" special-file
changed a/src; full "ディレクトリに変わったパス" special-file
mkfifo a/fifo; changed a/fifo; full "FIFO" special-file

# --- cargo を起動する前に全体実行にするパス
json_repo root:.: a:a: z:z:
for p in Cargo.lock a/Cargo.lock a/cargo.LOCK rust-toolchain rust-toolchain.toml a/rust-toolchain a/src/Rust-Toolchain.TOML .cargo .cargo/config .cargo/config.toml \
  a/.cargo/config.toml a/.CARGO/x .github .github/workflows/x.yml .GitHub/x .gitmodules .GITMODULES .lfsconfig .gitattributes a/.gitattributes .gitignore a/.GitIgnore; do
  changed a/x z/x "$p"; full "設定の変更: $p" build-config-changed
  if [ -e "$RA_TEST_JSON.ran" ]; then ng "設定の変更で cargo を起動した: $p"; mv "$RA_TEST_JSON.ran" "$RA_TEST_JSON.ran0"; else ok; fi
done
changed a/x a/Cargo.toml; full "manifest の変更では cargo を起動しない" manifest-changed
if [ -e "$RA_TEST_JSON.ran" ]; then ng "manifest の変更で cargo を起動した"; else ok; fi
changed a/rust-toolchain.toml.md a/xrust-toolchain a/.cargox/y a/x.cargo a/.github/x a/.gitmodules a/Cargo.lock.orig a/.gitignored
scoped "設定に似た名前" "-p a" 1/3
if [ -e "$RA_TEST_JSON.ran" ]; then ok; else ng "cargo の起動を検出できていない"; fi

# --- 一覧の検証
json_repo root:.: a:a: z:z:
for p in /a/x a/ a//x ./a/x a/./x ../x a/../z/x . .. 'a/x.' 'a/x ' 'a /x' 'a./x' ' ' '/'; do
  changed a/x "$p"; full "正規でないパス: [$p]" unsafe-path
done
for p in 'a/*' 'a/?' 'a/[x]' 'a/$(id)' 'a/`id`' 'a/;id' 'a/x|y' 'a/"q"' "a/'q'" 'a/\x' 'a/x%0Ay' 'a/::set-output' 'a/x=y' 'a/{x,y}' 'a/~' 'a/あ' \
  $'a/\xff' $'a/x\ty' $'a/x\r' $'a/\x01' $'a/\x1b[0m' $'a/\x7f' 'a/x<<EOF' 'a/#x' 'a/!x' 'a/&x'; do
  changed a/x "$p"; full "許可していない文字: $(printf %q "$p")" unsafe-path
done
changed a/x ""; full "空行" unsafe-path
changed a/x :rust-affected:end; full "終端の印と同じ行" unsafe-path
printf 'a/x\0y\n' > "$LIST"; full "NUL" unsafe-path
printf 'a/x' > "$LIST"; full "末尾に改行が無い" invalid-code-files
printf 'a/x\nz/x' > "$LIST"; full "最後の行だけ改行が無い" invalid-code-files
: > "$LIST"; full "空の一覧" invalid-code-files
LIST=""; full "code-files が空" no-code-files
LIST=$ROOT/none; full "一覧が無い" invalid-code-files
LIST=$ROOT; full "一覧がディレクトリ" invalid-code-files
mkfifo "$ROOT/fifo"; LIST=$ROOT/fifo; full "一覧が FIFO" invalid-code-files
LIST=-; full "一覧が -" invalid-code-files
printf 'a/x\n' > ./-n; LIST=-n; scoped "一覧のファイル名が - で始まる" "-p a" 1/3
changed a/x
ensure_hist; OUT=$(env -u CODE_FILES PATH="$TEST_PATH" "$SUT_BASH" "$SUT" 2>&1); RC=$?
if [ "$RC" = 0 ] && [ "$OUT" = $'scope=\nreason=no-code-files\naffected-count=\nmember-count=' ]; then ok; else ng "CODE_FILES が未設定: $OUT"; fi
PERCENT=100
i=0; : > "$LIST"; while [ "$i" -lt 3000 ]; do echo "a/deep/er/dir/f$i.rs"; i=$((i + 1)); done > "$LIST"
scoped "3000 ファイル" "-p a" 1/3
printf 'a/f%.0s' $(seq 1 1500) > "$LIST"; echo >> "$LIST"; scoped "長いパス" "-p a" 1/3

# --- 割合
json_repo a:a: b:b: c:c: 'd:d:n>c'
changed a/x; PERCENT=26; scoped "割合が上限未満" "-p a" 1/4
PERCENT=25; full "割合が上限と同じ" max-percent 1/4
PERCENT=24; full "割合が上限を超える" max-percent 1/4
PERCENT=0; full "上限 0 は常に全体実行" max-percent 1/4
changed a/x b/x c/x; PERCENT=100; full "全 crate" max-percent 4/4
changed a/x
for p in 101 070 -1 +5 7.0 ' 70' 70% abc 1e1 '$(id)' 'a[$(id)]' 0x10 1000 $'70\n1'; do
  PERCENT=$p; full "不正な割合: [$p]" invalid-max-percent
done
json_repo a:a: b:b: c:c:
changed a/x; PERCENT=34; scoped "割り切れない割合（未満）" "-p a" 1/3
PERCENT=33; full "割り切れない割合（以上）" max-percent 1/3

json_repo a:a: b:b: c:c: d:d:
default_percent() { # 名前 期待する出力
  ensure_hist; OUT=$(env -u MAX_PERCENT -u MANIFEST_PATH PATH="$TEST_PATH" CODE_FILES="$LIST" "$SUT_BASH" "$SUT" 2>&1); RC=$?
  if [ "$RC" = 0 ] && [ "$OUT" = "$2" ]; then ok; else ng "$1: rc=$RC $OUT"; fi
}
changed a/x b/x c/x; default_percent "既定の割合（75%）" $'scope=\nreason=max-percent\naffected-count=3\nmember-count=4'
changed a/x b/x; default_percent "既定の割合（50%）" $'scope=-p a -p b\nreason=scoped\naffected-count=2\nmember-count=4'
json_repo a:a: b:b: c:c: d:d: e:e: f:f: g:g: h:h: i:i: j:j:
changed a/x b/x c/x d/x e/x f/x g/x; default_percent "既定の割合（70%）" $'scope=\nreason=max-percent\naffected-count=7\nmember-count=10'
changed a/x b/x c/x d/x e/x f/x; default_percent "既定の割合（60%）" $'scope=-p a -p b -p c -p d -p e -p f\nreason=scoped\naffected-count=6\nmember-count=10'

json_repo a:a: b:b: c:c: d:d: e:e: f:f: g:g: h:h: i:i: j:j: k:k: l:l: m:m:
changed a/x b/x c/x d/x e/x f/x g/x h/x i/x; default_percent "既定の割合（69.2%）" $'scope=-p a -p b -p c -p d -p e -p f -p g -p h -p i\nreason=scoped\naffected-count=9\nmember-count=13'

# --- crate 名
for bad in '"a b"' '""' '"-a"' '"--no-run"' '"a\n"' '"a\n::error::x"' '"a;id"' '"$(id)"' '"a|b"' '"あ"' '"a/b"' '"a@1"' '"a.b"' '"*"'; do
  json_repo a:a: b:b: z:z:
  edit_json ".packages[1].name = $bad"
  changed a/x; full "使えない crate 名: $bad" invalid-crate-name
done
json_repo a:a: b:b: z:z:
edit_json '.packages[0].dependencies = [{name: "b", source: "registry+x", req: "*", kind: "dev"}]'
changed a/x; full "member と同じ名前の registry の crate" ambiguous-crate-name
edit_json '.packages[0].dependencies = [{name: "b", source: null, req: "*", kind: null, path: "/elsewhere/b"}]'
full "member と同じ名前の外の path 依存" ambiguous-crate-name
edit_json '.packages[0].dependencies = [{name: "serde", source: "registry+x", req: "*", kind: null, rename: "b"}]'
changed z/x; scoped "別名だけが member と同じ registry の crate" "-p z" 1/3
edit_json '.packages[0].dependencies = [{name: "x", source: "git+https://example.invalid/x", req: "*", kind: "dev"}]'
scoped "git 依存" "-p z" 1/3
changed b/x; scoped "別名と同じ名前の member" "-p b" 1/3

# --- グラフに現れない依存を持つ member は常に含める
json_repo a:a: 'b:b:n>a' 'c:c:d>a' z:z: y:y:
edit_json '.packages[0].dependencies = [{name: "ext", source: null, req: "*", kind: null, path: ($root + "/ext")}]'
changed z/x; scoped "member でない path 依存（normal）" "-p a -p b -p c -p z" 4/5
edit_json '.packages[0].dependencies[0].kind = "build" | .packages[0].dependencies[0].path = "/elsewhere"'
scoped "member でない path 依存（build・リポジトリの外）" "-p a -p b -p c -p z" 4/5
edit_json '.packages[0].dependencies[0].kind = "dev"'
scoped "member でない path 依存（dev）" "-p a -p z" 2/5
json_repo a:a: 'b:b:n>a' in:a/in: z:z:
edit_json '.packages[0].targets += [{src_path: ($root + "/shared/t.rs")}]'
changed z/x; scoped "dir の外の target" "-p a -p b -p z" 3/4
edit_json '.packages[0].targets[1].src_path = ($root + "/a/../z/t.rs")'
scoped "正規化されていない target" "-p a -p b -p z" 3/4
edit_json '.packages[0].targets[1].src_path = ($root + "/a/in/t.rs")'
scoped "入れ子の member の中の target" "-p a -p b -p z" 3/4
edit_json '.packages[0].targets[1].src_path = "/elsewhere/t.rs"'
scoped "リポジトリの外の target" "-p a -p b -p z" 3/4
edit_json '.packages[0].targets[1].src_path = ($root + "/a/build.rs")'
scoped "dir の中の target" "-p z" 1/4

# --- symlink・submodule
json_repo a:a: 'b:b:n>a' z:z:
ln -s ../shared a/src/gen; git add -A
changed z/x; full "member の中の symlink（全 crate）" max-percent 3/3
json_repo a:a: 'b:b:n>a' z:z: y:y:
: > LICENSE; : > z/s.rs; ln -s ../LICENSE a/LICENSE; ln -s ../LICENSE z/LICENSE; ln -s ../../z/s.rs a/src/s.rs; git add -A
changed z/x; scoped "通常ファイルを指す symlink の先が変わっていない" "-p z" 1/4
changed z/s.rs z/x; scoped "通常ファイルを指す symlink の先の変更" "-p a -p b -p z" 3/4
mv z/s.rs "$ROOT/gone$n"; changed z/s.rs; scoped "symlink の先の削除" "-p a -p b -p z" 3/4
json_repo a:a: 'b:b:n>a' z:z: y:y:
ln -s ../../z/src a/src/zsrc; git add -A
changed y/x; scoped "ディレクトリを指す symlink" "-p a -p b -p y" 3/4
json_repo a:a: 'b:b:n>a' z:z: y:y:
mkdir .claude; ln -s ../a .claude/l; ln -s a top; git add -A
changed z/x; scoped "member の外の symlink" "-p z" 1/4
ln -s nowhere $'a/src/new\nline'; git add -A
full "改行を含む名前の symlink（後段に 1 行で渡せない）" unsafe-path
json_repo a:a: 'b:b:n>a' z:z: y:y:
git update-index --add --cacheinfo "160000,0123456789012345678901234567890123456789,a/sub" || exit 2
changed z/x; scoped "member の中の submodule" "-p a -p b -p z" 3/4
json_repo a:a: 'b:b:n>a' z:z: y:y:
git update-index --add --cacheinfo "160000,0123456789012345678901234567890123456789,a" || exit 2
changed z/x; scoped "member の dir と同じ submodule" "-p z" 1/4
changed a; full "member の dir と同じ submodule の更新" special-file
json_repo root:.: a:a: z:z:
mkdir .claude tests; : > tests/t.rs; ln -s ../a .claude/l; git add -A
changed z/x; scoped "ルートのパッケージの target の外の symlink（先が変わらない）" "-p z" 1/3
edit_json '.packages[0].targets += [{src_path: ($root + "/tests/t.rs")}]'
ln -s ../a tests/data; git add -A; scoped "ルートのパッケージの target の中の symlink" "-p root -p z" 2/3
# ルートの package の target の外の symlink（例: build.rs が読む fixtures/shared）は共有の場所にあり、どの crate も
# 読みうるので、指す先の一覧のパスが変われば全体実行
json_repo root:.: 'a:a:n>root' b:b: z:z:
edit_json '.packages[0].targets += [{src_path: ($root + "/build.rs")}]'
mkdir -p fixtures b/data && echo x > b/data/x.json && : > build.rs && ln -s ../b/data fixtures/shared && git add -A || exit 2
changed b/data/x.json; full "ルートの package の target の外の symlink の先の変更" unowned-link
changed z/x; scoped "ルートの package の target の外の symlink（先が変わらない）" "-p z" 1/4
changed z/x; SKIPPED=b/data/x.json; scoped "ルートの package の target の外の symlink（skip された変更だけ）" "-p z" 1/4; SKIPPED=""
json_repo root:.: b:b: z:z:
mkdir -p fixtures b/data && echo x > b/data/x.json && ln -s ../b/data/x.json fixtures/one.json && git add -A || exit 2
changed b/data/x.json; full "ルートの package の target の外のファイルの symlink の先の変更" unowned-link
changed z/x; scoped "ルートの package の target の外のファイルの symlink（先が変わらない）" "-p z" 1/3
# どの member にも属さない symlink（ルートの package が無い）。指す先の一覧のパスの変更は、読む crate が分からないので全体実行
json_repo b:b: z:z: y:y:
mkdir -p fixtures b/data && echo x > b/data/x.json && ln -s ../b/data fixtures/shared && ln -s ../b/data/x.json fixtures/one.json &&
  git add -A || exit 2
changed b/data/x.json; full "どの member にも属さない symlink の先の変更" unowned-link
mv fixtures/one.json "$ROOT/one$n" && git add -A || exit 2
changed b/data/x.json; full "どの member にも属さないディレクトリの symlink の先の変更" unowned-link
changed B/Data/x.json; full "どの member にも属さないディレクトリの symlink の先の変更（大文字小文字）" unowned-link
changed z/x; scoped "どの member にも属さない symlink（先が変わらない）" "-p z" 1/3
changed b/src/lib.rs; scoped "どの member にも属さない symlink（先の外の変更）" "-p b" 1/3
changed z/x; SKIPPED=b/data/x.json; scoped "どの member にも属さない symlink（skip された変更だけ）" "-p z" 1/3; SKIPPED=""
json_repo b:b: z:z: y:y:
mkdir -p fixtures b/data && echo x > b/data/x.json && ln -s ../b/data/x.json fixtures/one.json && git add -A || exit 2
changed b/data/x.json; full "どの member にも属さないファイルの symlink の先の変更" unowned-link
# 通常ファイルを指す symlink の実体は、経路のディレクトリの symlink と、symlink を指す symlink をたどって決める
json_repo b:b: z:z: y:y:
mkdir -p fixtures b/data && echo x > b/data/x.json && ln -s ../b/data z/alias && ln -s ../z/alias/x.json fixtures/one.json &&
  git add -A || exit 2
changed b/data/x.json; full "どの member にも属さないファイルの symlink（経路のディレクトリの symlink）" unowned-link
changed z/x; scoped "どの member にも属さないファイルの symlink（経路のディレクトリの symlink・先が変わらない）" "-p z" 1/3
json_repo b:b: z:z: y:y:
mkdir -p fixtures b/data && echo x > b/data/x.json && ln -s ../b/data/x.json z/link.json && ln -s ../z/link.json fixtures/two.json &&
  git add -A || exit 2
changed b/data/x.json; full "どの member にも属さないファイルの symlink（symlink を指す symlink）" unowned-link
json_repo b:b: z:z: y:y:
mkdir -p fixtures b/data && echo x > b/data/x.json && ln -s ../b/data/X.JSON fixtures/one.json && git add -A || exit 2
changed b/data/x.json; full "どの member にも属さないファイルの symlink（大文字小文字だけ違う綴り）" unowned-link
changed z/x; SKIPPED=b/data/x.json; scoped "どの member にも属さないファイルの symlink（skip された変更だけ）" "-p z" 1/3; SKIPPED=""
json_repo b:b: z:z: y:y:
mkdir -p fixtures b/data/sub y/d && ln -s ../../y/d b/data/sub/link && ln -s ../b/data fixtures/shared && git add -A || exit 2
changed z/x; full "どの member にも属さない symlink の先に別の symlink" unowned-link
json_repo b:b: z:z: y:y:
mkdir -p fixtures && ln -s ../nowhere fixtures/gone && git add -A || exit 2
changed z/x; scoped "どの member にも属さない、指す先の無い symlink（指す先に変更が無い）" "-p z" 1/3
changed nowhere; full "どの member にも属さない、指す先の無い symlink（指す先の追加）" unowned-link
json_repo b:b: z:z: y:y:
mkdir -p fixtures b/data && ln -s ../gone/x.json fixtures/x.json && ln -s b/data gone && git add -A || exit 2
changed z/x; scoped "どの member にも属さない、指す先の無い symlink（経路の symlink の先は変わらない）" "-p z" 1/3
changed b/data/x.json; full "どの member にも属さない、指す先の無い symlink（経路の symlink の先の追加）" unowned-link
json_repo b:b: z:z: y:y:
mkdir -p fixtures && ln -s ../gone/x.json fixtures/x.json && ln -s nowhere gone && git add -A || exit 2
changed z/x; full "どの member にも属さない、指す先の無い symlink（経路に指す先の無い symlink）" unowned-link
json_repo b:b: z:z: y:y:
mkdir -p fixtures && ln -s "../../no-such-dir-$n/x" fixtures/up && git add -A || exit 2
changed z/x; scoped "どの member にも属さない、指す先の無い symlink（.. でリポジトリの外）" "-p z" 1/3
json_repo b:b: z:z: y:y:
mkdir -p fixtures && ln -s /nowhere/else fixtures/out && ln -s "$R/b/new.json" fixtures/abs && git add -A || exit 2
changed z/x; scoped "どの member にも属さない、指す先の無い symlink（外を指す・中を指す絶対パス）" "-p z" 1/3
changed b/new.json; full "どの member にも属さない、指す先の無い symlink（中を指す絶対パスの追加）" unowned-link
json_repo b:b: z:z: y:y:
mkdir fixtures && BLOB=$(printf 'a\0b' | git hash-object -w --stdin) && git update-index --add --cacheinfo "120000,$BLOB,fixtures/nul" || exit 2
changed z/x; full "どの member にも属さない symlink の中身に NUL（解けない）" unowned-link
BLOB=$(printf 'a\nb' | git hash-object -w --stdin) && git update-index --add --cacheinfo "120000,$BLOB,fixtures/nul" || exit 2
full "どの member にも属さない symlink の中身に改行（解けない）" unowned-link
# 経路の存在しない要素（またはディレクトリでない要素）の後の .. は、カーネルでは打ち消されず指す先が無くなる
json_repo b:b: z:z: y:y:
mkdir -p fixtures && echo x > b/data.json && ln -s ../b/tmp/../data.json fixtures/d && git add -A || exit 2
changed b/tmp/x; full "どの member にも属さない、指す先の無い symlink（無いディレクトリの後の ..）" unowned-link
json_repo b:b: z:z: y:y:
mkdir -p fixtures && echo x > b/data.json && : > b/tmp && ln -s ../b/tmp/../data.json fixtures/d && git add -A || exit 2
changed z/x; full "どの member にも属さない、指す先の無い symlink（ファイルの後の ..）" unowned-link
# 経路の symlink（指す先の無いもの）と大文字小文字だけ違う綴り
json_repo b:b: z:z: y:y:
mkdir -p fixtures && ln -s ../GONE/x.json fixtures/x.json && ln -s nowhere gone && git add -A || exit 2
changed z/x; full "どの member にも属さない、指す先の無い symlink（経路の symlink と大文字小文字だけ違う）" unowned-link
# symlink の位置と member の dir が大文字小文字だけ違う（区別しない FS では同じ member の中）
json_repo b:b: z:z: y:y:
BLOB=$(printf 'nowhere' | git hash-object -w --stdin) && git update-index --add --cacheinfo "120000,$BLOB,B/link" || exit 2
changed z/x; full "member の dir と大文字小文字だけ違う位置の symlink" unowned-link
json_repo root:.: b:b: z:z:
BLOB=$(printf 'nowhere' | git hash-object -w --stdin) && git update-index --add --cacheinfo "120000,$BLOB,B/link" || exit 2
changed z/x; full "member の dir と大文字小文字だけ違う位置の symlink（ルートの package がある）" unowned-link
# 中身が PATH_MAX を超える symlink は読まずに判定できないとする
json_repo b:b: z:z: y:y:
mkdir fixtures && BLOB=$(head -c 5000 /dev/zero | tr '\0' a | git hash-object -w --stdin) &&
  git update-index --add --cacheinfo "120000,$BLOB,fixtures/long" || exit 2
changed z/x; full "どの member にも属さない symlink の中身が長すぎる" unowned-link
# ASCII の外の大文字小文字の畳み込み（ケルビン記号 U+212A は k と同じ名前になる FS がある）。変更パスは ASCII に
# 限る（それ以外は unsafe-path）ので、ASCII の外の綴りが現れるのは symlink の中身だけ
KELVIN=$(printf '\342\204\252')
: > "$ROOT/fold-probe-k" || exit 2
FOLDS_KELVIN=0
[ ! -e "$ROOT/fold-probe-${KELVIN}" ] || FOLDS_KELVIN=1
json_repo a:a: b:b: z:z:
mkdir -p a/src b && echo x > b/k.json && ln -s ../b/k.json a/fixture && git add -A || exit 2
BLOB=$(printf 'x2\n' | git hash-object -w --stdin) && git update-index --add --cacheinfo "100644,$BLOB,b/${KELVIN}.json" || exit 2
changed "b/${KELVIN}.json"; full "ASCII の外の綴りの変更パス（一覧）" unsafe-path
# skip-globs で除外された変更（全差分にだけあるもの）も ASCII に限る。一覧は ASCII
changed b/src/lib.rs; SKIPPED="b/${KELVIN}.json"; full "ASCII の外の綴りの変更パス（全差分にだけある）" unsafe-path; SKIPPED=""
if [ -e "$R/b/${KELVIN}.json" ]; then
  # 大文字小文字を ASCII の外まで畳む FS（APFS など）でだけ、ケルビン記号の綴りのリンクから ASCII のファイルを開ける
  json_repo a:a: b:b: z:z:
  mkdir -p a/src b && echo x > b/k.json && ln -s "../b/${KELVIN}.json" a/fixture && git add -A || exit 2
  changed b/k.json; scoped "ASCII の外の綴りのリンクが指す、畳むと同じファイルの変更（member の中）" "-p a -p b" 2/3
  json_repo a:a: b:b: z:z:
  mkdir -p fixtures b && echo x > b/k.json && ln -s "../b/${KELVIN}.json" fixtures/one.json && git add -A || exit 2
  changed b/k.json; full "ASCII の外の綴りのリンクが指す、畳むと同じファイルの変更" unowned-link
  changed z/x; scoped "ASCII の外の綴りのリンクが指す、畳むと同じファイル（変わらない）" "-p z" 1/3
else
  skip 3 "大文字小文字を ASCII の外まで畳む FS ではない" "ASCII の外の綴りのリンクが指す、畳むと同じファイル"
fi
# ASCII の外の文字を含むディレクトリを指すリンクは、配下の一覧のパスと別のリンクをディレクトリの同一性で比べる
json_repo b:b: z:z: y:y:
mkdir -p fixtures "b/d${KELVIN}" && echo x > "b/d${KELVIN}/x" && ln -s "../b/d${KELVIN}" fixtures/dir && git add -A || exit 2
changed z/x; scoped "ASCII の外の名前のディレクトリを指すリンク（配下が変わらない）" "-p z" 1/3
changed b/src/lib.rs; scoped "ASCII の外の名前のディレクトリを指すリンク（外の変更）" "-p b" 1/3
if [ -e "$R/b/dk/x" ]; then
  # 畳むと同じ ASCII の綴りのパス（b/dk/x）の変更は、そのディレクトリの中の変更
  changed b/dk/x; full "ASCII の外の名前のディレクトリを指すリンク（畳むと同じ綴りの配下の変更）" unowned-link
  changed b/dk/s/y; full "ASCII の外の名前のディレクトリを指すリンク（畳むと同じ綴りの 2 階層下の変更）" unowned-link
  ln -s ../../z b/dk/inner && git update-index --add --cacheinfo "120000,$(printf ../../z | git hash-object -w --stdin),b/dk/inner" || exit 2
  changed z/x; full "ASCII の外の名前のディレクトリを指すリンク（畳むと同じ綴りの配下に別のリンク）" unowned-link
  # 自分を含む（畳むと同じ綴りの位置にある）ASCII の外の名前のディレクトリを指すリンクは、自分を配下のリンクに数えない
  json_repo b:b: z:z: y:y:
  mkdir -p "fixtures/d${KELVIN}" && ln -s . "fixtures/d${KELVIN}/up" &&
    git update-index --add --cacheinfo "120000,$(printf . | git hash-object -w --stdin),fixtures/dk/up" || exit 2
  changed z/x; scoped "自分を含む ASCII の外の名前のディレクトリを指すリンク（配下に別のリンクが無い）" "-p z" 1/3
else
  skip 4 "大文字小文字を ASCII の外まで畳む FS ではない" "ASCII の外の名前のディレクトリを指すリンク"
fi
# ASCII の外の名前のファイルを指すリンクは、全差分のうち同じファイル（-ef）のどれかが一覧にあれば c。git の checkout は
# ハードリンクを作らないが、作業ツリーで後から作られたもの（追跡していない別名を含む）も同じファイルとして扱う
json_repo b:b: z:z: y:y:
mkdir -p fixtures b && echo x > b/k.json && ln b/k.json b/a.json && ln b/k.json "b/d${KELVIN}x.json" &&
  ln -s "../b/d${KELVIN}x.json" fixtures/one.json && git add -A -- b/k.json b/a.json fixtures || exit 2
changed b/k.json; SKIPPED=b/a.json; full "ASCII の外の名前のファイルを指すリンク（同じファイルの片方だけ一覧）" unowned-link; SKIPPED=""
changed z/x; SKIPPED=b/a.json; scoped "ASCII の外の名前のファイルを指すリンク（同じファイルが skip だけ）" "-p z" 1/3; SKIPPED=""
# ASCII の名前のファイルを指すリンクでも、指す先がハードリンクなら、同じファイルの別の名前の変更を見る
json_repo b:b: z:z: y:y:
mkdir -p fixtures b && echo x > b/k.json && ln b/k.json b/a.json && ln -s ../b/k.json fixtures/one.json && git add -A || exit 2
changed b/a.json; full "ハードリンクのファイルを指すリンク（別の名前の変更）" unowned-link
changed b/a.json; SKIPPED=b/k.json; full "ハードリンクのファイルを指すリンク（指す名前は skip・別の名前は一覧）" unowned-link; SKIPPED=""
changed z/x; SKIPPED=b/a.json; scoped "ハードリンクのファイルを指すリンク（別の名前が skip だけ）" "-p z" 1/3; SKIPPED=""
changed z/x; scoped "ハードリンクのファイルを指すリンク（変わらない）" "-p z" 1/3
# 同一性の照合に使う道具の失敗は、照合を省かず internal-error にする
broken_path() { # 失敗させる道具
  local d=$ROOT/broken-$n-$1
  mkdir -p "$d" && printf '#!/bin/sh\nexit 2\n' > "$d/$1" && chmod +x "$d/$1" || exit 2
  TEST_PATH=$d:$FAKE:$REAL_PATH
}
broken_path ls; changed b/a.json; full "ハードリンクのファイルを指すリンク（ls が失敗）" internal-error
broken_path find; changed b/a.json; full "ハードリンクのファイルを指すリンク（find が失敗）" internal-error
broken_path xargs; changed b/a.json; full "ハードリンクのファイルを指すリンク（xargs が失敗）" internal-error
# 実物の道具の出力を sed で変える偽の道具を WRAP_DIR に作る。実物の出力を一時ファイルに受けてから変えるので、実物と sed の
# どちらかが失敗すると印 $RA_WRAP_MARK.fail を残して非ゼロで終わり、出力が変わったときだけ印 $RA_WRAP_MARK.ok を残す
WRAP_N=0
wrap_tool() { # 道具 sed の式 [実物をそのまま呼ぶ条件の sh の式]
  WRAP_N=$((WRAP_N + 1)) WRAP_DIR=$ROOT/wrap-$WRAP_N
  mkdir -p "$WRAP_DIR" && printf '%s\n' "$2" > "$WRAP_DIR/expr.sed" && {
    printf '#!/bin/sh\nreal='\''%s'\''\nexpr='\''%s'\''\nif %s; then exec "$real" "$@"; fi\n' \
      "$(PATH=$REAL_PATH command -v "$1")" "$WRAP_DIR/expr.sed" "${3:-false}"
    cat << 'EOF'
m=${RA_WRAP_MARK:?} out=$RA_WRAP_MARK.out.$$
"$real" "$@" > "$out" && sed -f "$expr" "$out" > "$out.new" || { : > "$m.fail"; exit 97; }
cmp -s "$out" "$out.new" || : > "$m.ok"
cat "$out.new"
EOF
  } > "$WRAP_DIR/$1" && chmod +x "$WRAP_DIR/$1" || exit 2
}
# 偽の道具を通す検査。検査ごとに印の場所を決めて走らせ、検査対象の結果とは別に、変換が行われ（ok の印がある）、実物と
# sed のどちらも失敗していない（fail の印が無い）ことを 1 件として確かめる
wrapped() { # 検査の関数 名前 その他の引数…
  WRAP_N=$((WRAP_N + 1))
  export RA_WRAP_MARK=$ROOT/wrap-mark-$WRAP_N
  "$@"
  if [ -e "$RA_WRAP_MARK.ok" ] && [ ! -e "$RA_WRAP_MARK.fail" ]; then ok; else ng "$2: 偽の道具の変換が行われていないか、実物か sed が失敗した"; fi
  unset RA_WRAP_MARK
}
# リンク数を調べる find の出力が、渡したパスのどれとも完全に一致しない行を含むなら（終了コードが 0 でも）internal-error
odd_find() { wrap_tool find "$1" && TEST_PATH=$WRAP_DIR:$FAKE:$REAL_PATH; } # 出力に通す sed の式
odd_find 'p'; changed z/x; wrapped scoped "ハードリンクのファイルを指すリンク（find が同じ行を重ねて出す）" "-p z" 1/3
odd_find 's/.*/"&"/'; changed z/x; wrapped full "ハードリンクのファイルを指すリンク（find が名前を引用する）" internal-error
odd_find 'y/abcdefghijklmnopqrstuvwxyz/ABCDEFGHIJKLMNOPQRSTUVWXYZ/'; changed z/x; wrapped full "ハードリンクのファイルを指すリンク（find が名前を大文字にする）" internal-error
odd_find '$s/$/\
\/nowhere\/extra/'; changed z/x; wrapped full "ハードリンクのファイルを指すリンク（find が渡していないパスを出す）" internal-error
TEST_PATH=$FAKE:$REAL_PATH
# 行き先の inode を 1 件ずつ求める ls（絶対パスで呼ぶ）だけが失敗するか、想定外の出力なら、解けないとして c
odd_ls() { # 絶対パスで呼ばれたときの sh の本文
  local d=$ROOT/oddls-$n
  mkdir -p "$d" && printf '#!/bin/sh\ncase "$3" in /*) %s ;; esac\nexec "%s" "$@"\n' "$1" "$(PATH=$REAL_PATH command -v ls)" > "$d/ls" &&
    chmod +x "$d/ls" || exit 2
  TEST_PATH=$d:$FAKE:$REAL_PATH
}
odd_ls 'exit 2'; changed z/x; full "ハードリンクのファイルを指すリンク（行き先の ls が失敗）" unowned-link
odd_ls 'echo "x y"; exit 0'; changed z/x; full "ハードリンクのファイルを指すリンク（行き先の ls の想定外の出力）" unowned-link
# まとめて求める ls（相対パスで呼ぶ）の出力が、渡したパスと対応しない（件数が違う・番号と名前の形でない）なら、
# 終了コードが 0 でも照合を省かず internal-error
odd_bulk_ls() { wrap_tool ls "$1" 'case "$3" in /*) true ;; *) false ;; esac' && TEST_PATH=$WRAP_DIR:$FAKE:$REAL_PATH; } # sed の式
odd_bulk_ls 's/^/  /'; changed z/x; wrapped scoped "ハードリンクのファイルを指すリンク（まとめて求める ls の番号の前の空白が多い）" "-p z" 1/3
odd_bulk_ls '$d'; changed z/x; wrapped full "ハードリンクのファイルを指すリンク（まとめて求める ls の行が足りない）" internal-error
odd_bulk_ls '$p'; changed z/x; wrapped full "ハードリンクのファイルを指すリンク（まとめて求める ls の行が多い）" internal-error
odd_bulk_ls '1s/^ *[0-9]*/?/'; changed z/x; wrapped full "ハードリンクのファイルを指すリンク（まとめて求める ls の番号が無い）" internal-error
odd_bulk_ls '1s/^\( *[0-9]*\)/\1x/'; changed z/x; wrapped full "ハードリンクのファイルを指すリンク（まとめて求める ls の番号の後が空白でない）" internal-error
odd_bulk_ls '1s/^\( *[0-9]*\) .*/\1/'; changed z/x; wrapped full "ハードリンクのファイルを指すリンク（まとめて求める ls の名前が無い）" internal-error
odd_bulk_ls '1s/^\( *[0-9]* \)/\1x/'; changed z/x; wrapped full "ハードリンクのファイルを指すリンク（まとめて求める ls の名前が渡したパスと違う）" internal-error
# -f を無視して名前の順（C の順）に並べ替える ls でも、渡す前に揃えてあるので対応は崩れない
SLS=$ROOT/sortls-$n
mkdir -p "$SLS" && printf '#!/bin/sh\ncase "$3" in /*) exec "%s" "$@" ;; esac\nshift 2\nexec "%s" -di1L -- "$@"\n' \
  "$(PATH=$REAL_PATH command -v ls)" "$(PATH=$REAL_PATH command -v ls)" > "$SLS/ls" && chmod +x "$SLS/ls" || exit 2
TEST_PATH=$SLS:$FAKE:$REAL_PATH
changed b/a.json; full "ハードリンクのファイルを指すリンク（並べ替える ls・別の名前の変更）" unowned-link
changed z/x; scoped "ハードリンクのファイルを指すリンク（並べ替える ls・変わらない）" "-p z" 1/3
# 別の順（ここでは逆順。ロケールの順なども同じ）に並べ替える ls は、名前が渡したパスと一致しないので internal-error
RLS=$ROOT/revls-$n
mkdir -p "$RLS" && printf '#!/bin/sh\ncase "$3" in /*) exec "%s" "$@" ;; esac\nshift 2\nexec "%s" -di1Lr -- "$@"\n' \
  "$(PATH=$REAL_PATH command -v ls)" "$(PATH=$REAL_PATH command -v ls)" > "$RLS/ls" && chmod +x "$RLS/ls" || exit 2
TEST_PATH=$RLS:$FAKE:$REAL_PATH
changed b/a.json; full "ハードリンクのファイルを指すリンク（逆順に並べ替える ls・別の名前の変更）" internal-error
changed z/x; full "ハードリンクのファイルを指すリンク（逆順に並べ替える ls・変わらない）" internal-error
TEST_PATH=$FAKE:$REAL_PATH
min_path() { # 除く道具（無ければ空）
  local d=$ROOT/min-$n-${1:-none} t
  mkdir -p "$d" || exit 2
  for t in git jq mktemp cat tr tail grep sed sort comm wc awk readlink xargs find sh ls rm; do # 下の TOOLS と同じ
    [ "$t" = "$1" ] || ln -s "$(PATH=$REAL_PATH command -v "$t")" "$d/$t" || exit 2
  done
  [ "$1" = cargo ] || ln -s "$FAKE/cargo" "$d/cargo" || exit 2
  TEST_PATH=$d
}
# 同一性で比べる分岐も、前提の道具（下の「1 つだけ欠けた PATH」と同じ一覧）だけで動く
min_path ""; changed b/a.json; full "前提の道具だけの PATH で同一性の照合" unowned-link
TEST_PATH=$FAKE:$REAL_PATH
# 呼び出し元が GNU ls の QUOTING_STYLE で名前を引用させていても、literal で上書きするので判定は変わらない。
# 上書きしても引用する ls なら、名前が渡したパスと一致しないので internal-error（全体実行）に倒す。
# 引用されて形の変わる名前（空白を含む）の別名と、追跡していない symlink を通した配下の変更で確かめる
# Q_WRAP が空でなければ偽の道具（wrap_tool）を通す検査として、変換が行われたことも確かめる
Q_WRAP=""
q_expect() { # 名前 期待（scoped か理由） [scope 件数]。Q_FORCE が空でなければ、期待によらず Q_FORCE の理由で全体実行
  local w=${Q_WRAP:+wrapped}
  if [ -n "$Q_FORCE" ]; then
    ${w:+"$w"} full "$1" "$Q_FORCE"
  elif [ "$2" = scoped ]; then
    ${w:+"$w"} scoped "$1" "$3" "$4"
  else
    ${w:+"$w"} full "$1" "$2"
  fi
}
quoting_cases() { # 名前 PATH の先頭に足すディレクトリ（空なら足さない） QUOTING_STYLE（空なら設定しない） [Q_FORCE [QCOLOR]]
  Q_FORCE=${4:-}
  json_repo b:b: z:z: y:y:
  mkdir -p fixtures b && echo x > b/k.json && ln b/k.json "b/a b.json" && ln -s ../b/k.json fixtures/one.json && git add -A || exit 2
  TEST_PATH=${2:+$2:}$FAKE:$REAL_PATH QSTYLE=$3 QCOLOR=${5:-}
  changed "b/a b.json"; q_expect "$1: ハードリンクのファイルを指すリンク（空白を含む別の名前の変更）" unowned-link
  changed z/x; SKIPPED="b/a b.json"; q_expect "$1: ハードリンクのファイルを指すリンク（空白を含む別の名前が skip だけ）" scoped "-p z" 1/3; SKIPPED=""
  json_repo b:b: z:z: y:y:
  mkdir -p fixtures b && echo x > b/k.json && ln b/k.json "b/a b.json" && ln b/k.json "b/d${KELVIN}x.json" &&
    ln -s "../b/d${KELVIN}x.json" fixtures/one.json && git add -A -- b/k.json "b/a b.json" fixtures || exit 2
  TEST_PATH=${2:+$2:}$FAKE:$REAL_PATH QSTYLE=$3 QCOLOR=${5:-}
  changed z/x; SKIPPED="b/a b.json"; q_expect "$1: ASCII の外の名前のファイルを指すリンク（同じファイルが skip だけ）" scoped "-p z" 1/3; SKIPPED=""
  changed "b/a b.json"; q_expect "$1: ASCII の外の名前のファイルを指すリンク（同じファイルの空白を含む名前の変更）" unowned-link
  json_repo b:b: z:z: y:y:
  mkdir -p fixtures "b/d${KELVIN}" && echo x > "b/d${KELVIN}/x" && ln -s "../b/d${KELVIN}" fixtures/dir && ln -s "d${KELVIN}" "b/al ias" &&
    git add -A -- fixtures "b/d${KELVIN}" || exit 2
  TEST_PATH=${2:+$2:}$FAKE:$REAL_PATH QSTYLE=$3 QCOLOR=${5:-}
  changed "b/al ias/x"; q_expect "$1: ASCII の外の名前のディレクトリを指すリンク（別名を通した配下の変更）" unowned-link
  changed z/x; q_expect "$1: ASCII の外の名前のディレクトリを指すリンク（配下が変わらない）" scoped "-p z" 1/3
  TEST_PATH=$FAKE:$REAL_PATH QSTYLE="" Q_FORCE=""
}
# 偽の ls: 先頭の番号の後の名前を、GNU ls の QUOTING_STYLE=shell-always と同じく ' で囲む。1 つは常に囲み、
# もう 1 つは GNU ls と同じく QUOTING_STYLE=literal のときだけそのまま出す（gls の無い macOS でも上書きの有無を見る）
Q_SED="s/^\( *[0-9][0-9]*\) \(.*\)\$/\1 '\2'/"
# ls に色を付けさせる設定（macOS の /bin/ls は CLICOLOR と CLICOLOR_FORCE があると、端末でなくても名前に色を付ける）が
# あっても、外して呼ぶので判定は変わらない
quoting_cases "ls に色を付けさせる設定" "" "" "" 1
Q_WRAP=1
wrap_tool ls "$Q_SED"
quoting_cases "常に名前を引用して出す偽の ls" "$WRAP_DIR" "" internal-error
wrap_tool ls "$Q_SED" '[ "${QUOTING_STYLE-}" = literal ]'
quoting_cases "QUOTING_STYLE に従って引用する偽の ls（shell-always）" "$WRAP_DIR" shell-always
Q_WRAP=""
# 実際の ls（GNU と uutils。どちらも QUOTING_STYLE を読む）に、呼び出し元が QUOTING_STYLE の各値を渡しても判定は
# 変わらない。PATH の ls が GNU でも uutils でもなければ gls（macOS の coreutils）を ls として使う。Linux でどちらも
# 検出できなければ、検査を黙って弱めないよう失敗にする（飛ばすのは macOS で gls が無いときだけ）
QLS_DIR=none QLS_KIND="" LS_VERSION=$(PATH=$REAL_PATH ls --version 2> /dev/null)
case "$LS_VERSION" in
  *"(GNU coreutils)"*) QLS_DIR="" QLS_KIND="GNU ls" ;;
  *"(uutils coreutils)"*) QLS_DIR="" QLS_KIND="uutils ls" ;;
  *)
    case "$(PATH=$REAL_PATH gls --version 2> /dev/null)" in
      *"(GNU coreutils)"*)
        QLS_DIR=$ROOT/gnu-ls QLS_KIND="gls"
        mkdir -p "$QLS_DIR" && ln -s "$(PATH=$REAL_PATH command -v gls)" "$QLS_DIR/ls" || exit 2
        ;;
    esac
    ;;
esac
if [ "$QLS_DIR" != none ]; then
  for style in shell-always shell c escape; do
    quoting_cases "$QLS_KIND の QUOTING_STYLE=$style" "$QLS_DIR" "$style"
  done
elif [ "$(uname -s)" = Linux ]; then
  echo "Linux で GNU の ls も uutils の ls も検出できない（QUOTING_STYLE の各値の検査を走らせられない）: ${LS_VERSION%%$'\n'*}" >&2
  exit 2
else
  skip 24 "GNU の ls も gls も無い" "GNU ls の QUOTING_STYLE の各値（4 値 × 6 件）での同一性の照合"
fi
# member の中のリンクは、同じファイルが skip された変更にだけあっても書く（持ち主を再テストする）
json_repo a:a: b:b: z:z:
mkdir -p a/src b && echo x > b/k.json && ln b/k.json b/a.json && ln -s ../b/k.json a/fixture && git add -A || exit 2
changed z/x; SKIPPED=b/a.json; scoped "member の中の、ハードリンクのファイルを指すリンク（別の名前が skip だけ）" "-p a -p z" 2/3; SKIPPED=""
# git の checkout はハードリンクを作らない（同じ中身の 2 つのファイルも別のファイルになる）
json_repo b:b: z:z:
{ echo same > b/one.json && echo same > b/two.json && git add -A && git commit -qm two && git clone -q . "$R.clone"; } > /dev/null 2>&1 ||
  exit 2
if [ -f "$R.clone/b/one.json" ] && [ ! "$R.clone/b/one.json" -ef "$R.clone/b/two.json" ]; then ok; else ng "checkout が同じ中身のファイルをハードリンクにした"; fi
# 大文字小文字を区別する FS では、畳むと同じ名前の別のリンクが経路にあれば、自分自身として除かない
json_repo b:b: z:z: y:y:
mkdir -p fixtures && ln -s nowhere fixtures/link && git add -A || exit 2
if [ ! -e fixtures/Link ] && [ ! -L fixtures/Link ]; then
  ln -s link/x fixtures/Link && git add -A || exit 2
  changed z/x; full "経路に、畳むと自分と同じ名前の別の指す先の無いリンク" unowned-link
else
  skip 1 "大文字小文字を区別しない FS" "経路に、畳むと自分と同じ名前の別の指す先の無いリンク"
fi
# パスの空白（dir_contains の引数）
if [ "${FOLDS_KELVIN}" = 1 ]; then
  json_repo b:b: z:z: y:y:
  mkdir -p fixtures "b/d${KELVIN} x" && echo x > "b/d${KELVIN} x/f" && ln -s "../b/d${KELVIN} x" fixtures/dir && git add -A || exit 2
  changed "b/dk x/y z"; full "ASCII の外の名前のディレクトリを指すリンク（空白を含む畳むと同じ綴りの配下の変更）" unowned-link
  changed z/x; scoped "ASCII の外の名前のディレクトリを指すリンク（空白を含む・配下が変わらない）" "-p z" 1/3
else
  skip 2 "大文字小文字を ASCII の外まで畳む FS ではない" "空白を含む ASCII の外の名前のディレクトリ"
fi
# 指す先の無いリンクの行き先に ASCII の外の文字があれば、畳んで比べられないので c
json_repo a:a: b:b: z:z:
mkdir -p fixtures b && ln -s "../b/${KELVIN}.json" fixtures/one.json && git add -A || exit 2
changed b/k.json; full "指す先の無いリンクの行き先に ASCII の外の文字" unowned-link
# ディレクトリを指す symlink の、配下のリンクとしての自分自身は数えない（#285）
json_repo b:b: z:z: y:y:
mkdir -p fixtures && echo x > fixtures/d.txt && ln -s . fixtures/loop && git add -A || exit 2
changed z/x; scoped "自分を含むディレクトリを指す symlink（配下に別のリンクが無い）" "-p z" 1/3
changed fixtures/d.txt; full "自分を含むディレクトリを指す symlink（配下の変更）" unowned-link
ln -s ../b fixtures/other && git add -A || exit 2
changed z/x; full "自分を含むディレクトリを指す symlink（配下に別のリンク）" unowned-link
json_repo b:b: z:z: y:y:
mkdir -p fixtures/sub && ln -s .. fixtures/sub/up && git add -A || exit 2
changed z/x; scoped "祖先を指す symlink（配下に別のリンクが無い）" "-p z" 1/3
json_repo b:b: z:z: y:y:
mkdir -p fixtures/d && ln -s ../.. fixtures/d/root && git add -A || exit 2
changed z/x; full "リポジトリのルートを指す symlink（配下に一覧のパス）" unowned-link
# 指す先の無い symlink の経路に自分自身（解けない循環。どの変更でも直らない）
json_repo b:b: z:z: y:y:
mkdir -p fixtures && ln -s loop/x fixtures/loop && git add -A || exit 2
changed z/x; scoped "自分を経路に含む、指す先の無い symlink" "-p z" 1/3
ln -s nowhere fixtures/gone && ln -s gone/x fixtures/via && git add -A || exit 2
changed z/x; full "指す先の無い symlink の経路に別の指す先の無い symlink" unowned-link
json_repo b:b: z:z: y:y:
git update-index --add --cacheinfo "160000,0123456789012345678901234567890123456789,vendor/sub" || exit 2
changed z/x; scoped "どの member にも属さない submodule（参照の更新なしに中身は変わらない）" "-p z" 1/3
json_repo a:a: z:z:
mv a/src a/real; ln -s real a/src
changed z/x; full "target のパスの途中の symlink（未追跡）" symlinked-path
json_repo a:a: z:z:
mv a/src/lib.rs a/l.rs; ln -s ../l.rs a/src/lib.rs
changed z/x; full "target のファイルの symlink" symlinked-path
json_repo a:a: z:z:
mv a/Cargo.toml a/c; ln -s c a/Cargo.toml
changed z/x; full "manifest の symlink" symlinked-path
json_repo a:deep/a: z:z:
mv deep real; ln -s real deep
changed z/x; full "member の dir の祖先の symlink" symlinked-path
json_repo a:a: z:z:
edit_json '.packages[0].targets += [{src_path: ($root + "/a/none.rs")}]'
changed z/x; scoped "無い target のファイル" "-p z" 1/2
fsm=$ROOT/fsm; printf '#!/bin/sh\n: > %s.ran\n' "$fsm" > "$fsm"; chmod +x "$fsm"; git config core.fsmonitor "$fsm"
scoped "git の fsmonitor" "-p z" 1/2; if [ -e "$fsm.ran" ]; then ng "fsmonitor を起動した"; else ok; fi

# --- feature の引数
json_repo a:a: 'b:b:n>a' z:z:
changed a/x
FEAT=""; scoped "FEATURE_ARGS が空" "-p a -p b" 2/3
FEAT=--all-features; scoped "FEATURE_ARGS が --all-features" "-p a -p b" 2/3
rm -f "$RA_TEST_JSON.ran"
for f in "--features x" "--features=x" "-F x" "-Fx" "--no-default-features" "--all-features --no-default-features" \
  "--all-features --features x" " --all-features" "--all-features " $'--all-features\n' $'\t--all-features' "--all-features=true" \
  "--ALL-features" "--all-feature" "--all-features;id" '$(id)' "-p z" "--workspace" "--" "-" "x" "'--all-features'" '"--all-features"'; do
  FEAT=$f; full "FEATURE_ARGS=$(printf %q "$f")" feature-args
  if [ -e "$RA_TEST_JSON.ran" ]; then ng "feature の引数で cargo を起動した: $f"; mv "$RA_TEST_JSON.ran" "$RA_TEST_JSON.ran.$n"; else ok; fi
done
FEAT=""
ensure_hist; OUT=$(env -u FEATURE_ARGS PATH="$TEST_PATH" CODE_FILES="$LIST" MAX_PERCENT=100 "$SUT_BASH" "$SUT" 2>&1); RC=$?
if [ "$RC" = 0 ] && [ "$OUT" = $'scope=-p a -p b\nreason=scoped\naffected-count=2\nmember-count=3' ]; then ok; else ng "FEATURE_ARGS が未設定: $OUT"; fi

# --- cargo に読ませるパスの symlink（cargo を起動する前に拒否する）
not_run() { # 名前
  if [ -e "$RA_TEST_JSON.ran" ]; then ng "$1: cargo を起動した"; mv "$RA_TEST_JSON.ran" "$RA_TEST_JSON.ran.$n.$fail"; else ok; fi
}
json_repo a:sub/a: z:sub/z:
: > sub/Cargo.toml; mkdir -p "$ROOT/outside$n"; : > "$ROOT/outside$n/Cargo.toml"
changed sub/a/x; MANIFEST=sub/Cargo.toml; scoped "manifest の対照" "-p a" 1/2
rm -f "$RA_TEST_JSON.ran"
mv sub/Cargo.toml sub/real.toml; ln -s "$ROOT/outside$n/Cargo.toml" sub/Cargo.toml
full "manifest がリポジトリの外のファイルを指す symlink" symlinked-path; not_run "manifest の symlink（外）"
rm sub/Cargo.toml; ln -s real.toml sub/Cargo.toml
full "manifest がリポジトリの中のファイルを指す symlink" symlinked-path; not_run "manifest の symlink（中）"
rm sub/Cargo.toml; mv sub/real.toml sub/Cargo.toml
ln -s sub lnk; MANIFEST=lnk/Cargo.toml; full "manifest のパスの途中のリポジトリの中の symlink" symlinked-path; not_run "パスの途中の symlink"
MANIFEST=lnk/../sub/Cargo.toml; full "manifest のパスの途中の symlink と .." symlinked-path; not_run "symlink と .."
MANIFEST=$R/lnk/Cargo.toml; full "manifest の絶対パスの途中の symlink" symlinked-path; not_run "絶対パスの途中の symlink"
MANIFEST=./sub/./Cargo.toml; scoped "manifest のパスの . " "-p a" 1/2
MANIFEST=sub/a/../Cargo.toml; scoped "manifest のパスの .. " "-p a" 1/2
ln -s "$R" "$ROOT/into$n"; MANIFEST=$ROOT/into$n/sub/Cargo.toml; scoped "リポジトリに入るまでの symlink は許す" "-p a" 1/2
MANIFEST=$'sub/Cargo.toml\n'; full "manifest のパスに改行" invalid-manifest-path
MANIFEST=sub; full "manifest のパスがディレクトリ" invalid-manifest-path
mkdir $'s\nd'; : > $'s\nd/Cargo.toml'; rm -f "$RA_TEST_JSON.ran"
MANIFEST=$'s\nd/Cargo.toml'; full "manifest のパスの途中に改行" invalid-manifest-path; not_run "manifest のパスの改行"
mkfifo sub/fifo; MANIFEST=sub/fifo; full "manifest のパスが FIFO" invalid-manifest-path
rm -f "$RA_TEST_JSON.ran"; MANIFEST=sub/Cargo.toml
# 追跡している symlink
symlink_case() { # 名前 期待（scoped か理由） symlink の置き場所 指し先
  json_repo a:a: z:z:
  mkdir -p "$(dirname -- "$3")" "$ROOT/outdir$n" "${R}x" .agents && : > "$ROOT/outdir$n/Cargo.toml" || exit 2
  ln -s "$4" "$3" && git add -A -- "$3" || exit 2
  rm -f "$RA_TEST_JSON.ran"
  changed z/x
  if [ "$2" = scoped ]; then scoped "追跡している symlink: $1" "-p z" 1/2; else full "追跡している symlink: $1" "$2"; not_run "追跡している symlink: $1"; fi
}
symlink_case "Cargo.toml という名前（中）" symlinked-path a/x/Cargo.toml ../Cargo.toml
symlink_case "Cargo.toml という名前（外）" symlinked-path a/x/Cargo.toml "$ROOT/outdir$((n + 1))/Cargo.toml"
symlink_case "大文字の CARGO.TOML" symlinked-path y/CARGO.TOML ../a/Cargo.toml
symlink_case "指し先の無い Cargo.toml" symlinked-path y/Cargo.toml nowhere
symlink_case "リポジトリの外のディレクトリ" symlinked-path y/ext "$ROOT/outdir$((n + 1))"
symlink_case "リポジトリの外のディレクトリ（相対）" symlinked-path y/ext "../../outdir$((n + 1))"
symlink_case "/ を指す" symlinked-path y/root /
json_repo a:a: z:z:
mkdir -p y && ln -s .. y/root && git add -A -- y/root || exit 2
changed z/x; full "追跡している symlink: リポジトリのルートを指す（どの member にも属さず、指す先に変更がある）" unowned-link
symlink_case "リポジトリの中のディレクトリ" scoped .claude/skills ../.agents
symlink_case "リポジトリの外のファイル" scoped y/LICENSE "$ROOT/outdir$((n + 1))/Cargo.toml"
symlink_case "指し先の無いもの" scoped y/gone nowhere
symlink_case "Cargo.toml に似た名前" scoped y/Cargo.toml.bak ../a/Cargo.toml
symlink_case "Cargo.toml で終わる名前" scoped y/xCargo.toml ../a/Cargo.toml
# 指し先の名前が改行で終わる（末尾の改行を落とすとリポジトリのルートと同じパスになる）
json_repo a:a: z:z:
mkdir "$R"$'\n' && ln -s "$R"$'\n' y && git add -A -- y || exit 2
changed z/x; full "追跡している symlink: 改行で終わる名前のリポジトリの外のディレクトリ" symlinked-path
symlink_case "名前の似たリポジトリの外のディレクトリ" symlinked-path y/ext "$ROOT/r$((n + 1))x"
json_repo a:a: z:z:
ln -s "$ROOT" y; changed z/x; scoped "追跡していない symlink は見ない（信頼する環境）" "-p z" 1/2
# 一覧のファイル
json_repo a:a: z:z:
changed z/x; mv "$LIST" "$LIST.real"; ln -s "$LIST.real" "$LIST"; full "一覧が symlink" invalid-code-files

# --- 全差分（skip-globs で除外される前）
json_repo root:.: a:a: z:z:
mkdir -p .cargo && : > .cargo/config.toml
changed a/x
scoped "全差分: 対照" "-p a" 1/3
for p in .cargo/config.toml Cargo.toml a/Cargo.toml Cargo.lock a/CARGO.LOCK rust-toolchain rust-toolchain.toml .github/workflows/x.yml \
  .gitmodules a/.gitattributes .gitignore; do
  SKIPPED=$p
  case "$p" in *[Cc]argo.toml | *CARGO.TOML) want=manifest-changed ;; *) want=build-config-changed ;; esac
  full "全差分: 除外された $p" "$want"
done
for p in a/build.rs a/src/lib.rs z/src/x.RS docs/x.rs; do
  SKIPPED=$p; full "全差分: 除外された Rust のソース $p" skipped-source
done
SKIPPED=$'docs/x.md\na/README.md\nz/notes.txt\n.claude/a.md'; scoped "全差分: 除外された文書" "-p a" 1/3
SKIPPED=$'a/x y.md'; scoped "全差分: 空白を含む除外" "-p a" 1/3
SKIPPED=""; DIFF_LINKS=a/link; full "全差分: 通常ファイルから symlink への変更" special-file
DIFF_LINKS=docs/link; full "全差分: 除外された symlink の変更" special-file
DIFF_LINKS=""; DIFF_GITLINKS=vendor/sub; full "全差分: submodule の追加" special-file
DIFF_GITLINKS=""
DIFF_NEWLINKS=docs/new-link; full "全差分: 除外された symlink の追加" special-file
DIFF_NEWLINKS=""
for p in 'a/x\y' $'a/\xe3\x81\x82' 'a/x.' 'a/x '; do
  SKIPPED=$p; full "全差分: 判定できないパス $(printf %q "$p")" unsafe-path
done
SKIPPED=""
# 一覧が全差分の部分集合でない
changed a/x; ensure_hist; HIST=manual
changed a/x a/y; full "全差分: 一覧に全差分に無いパス" code-files-mismatch
changed z/x; full "全差分: 一覧のパスが全差分と違う" code-files-mismatch
changed a/x; scoped "全差分: 同じ一覧" "-p a" 1/3
HIST=auto HIST_KEY=""
# 差分の基準
changed a/x
for e in push pull_request_target merge_group schedule "" PULL_REQUEST; do
  EVENT=$e; full "全差分: イベント [$e]" not-pull-request
done
EVENT=pull_request
ensure_hist; GOOD_EXP=$EXP GOOD_PRH=$PRH
EXP_FORCE=$GOOD_PRH; full "全差分: HEAD が github.sha でない" unverified-diff
EXP_FORCE=""; PRH_FORCE=$GOOD_EXP; full "全差分: 第 2 親が PR の head でない" unverified-diff
for bad in "" x 0123 "${GOOD_EXP} " "${GOOD_EXP}x" "$(printf %s "$GOOD_EXP" | tr a-f A-F)"; do
  EXP_FORCE=$bad PRH_FORCE=""; [ -n "$bad" ] || EXP_FORCE=" "
  full "全差分: github.sha が不正 [$bad]" unverified-diff
  EXP_FORCE="" PRH_FORCE=$bad; [ -n "$bad" ] || PRH_FORCE=" "
  full "全差分: PR の head が不正 [$bad]" unverified-diff
done
EXP_FORCE="" PRH_FORCE=""
HIST=manual EXP=$GOOD_PRH PRH=$GOOD_PRH; git update-ref --no-deref HEAD "$GOOD_PRH"
full "全差分: 親が 1 つ" unverified-diff
OTHER=$(git commit-tree -m other "$(git rev-parse "$GOOD_EXP^{tree}")")
THREE=$(git commit-tree -m three -p "$(git rev-parse "$GOOD_EXP^1")" -p "$GOOD_PRH" -p "$OTHER" "$(git rev-parse "$GOOD_EXP^{tree}")")
git update-ref --no-deref HEAD "$THREE"; EXP=$THREE; full "全差分: 親が 3 つ" unverified-diff
git update-ref --no-deref HEAD "$GOOD_EXP"; EXP=$GOOD_EXP; scoped "全差分: 戻した対照" "-p a" 1/3
# refs/replace と grafts で基準を偽装できない
# 置き換えや grafts が効くと、base が head と同じツリーになり、一覧が差分に無い（code-files-mismatch）
GOOD_BASE=$(git rev-parse "$GOOD_EXP^1")
git replace "$GOOD_BASE" "$OTHER"; scoped "全差分: refs/replace を使わない" "-p a" 1/3; git replace -d "$GOOD_BASE" > /dev/null
printf '%s %s %s\n' "$GOOD_EXP" "$OTHER" "$GOOD_PRH" > .git/info/grafts; scoped "全差分: grafts を使わない" "-p a" 1/3; mv .git/info/grafts .git/info/grafts.off
HIST=auto HIST_KEY=""
# git diff の失敗と想定外の出力
fake_git_diff() { # sh の本文（git diff のときだけ実行する）
  mkdir -p "$ROOT/fakegit" && printf '#!/bin/sh\nif [ "$1" = diff ]; then %s; fi\nexec "%s" "$@"\n' "$1" "$(PATH=$REAL_PATH command -v git)" > "$ROOT/fakegit/git" &&
    chmod +x "$ROOT/fakegit/git" || exit 2
  TEST_PATH=$ROOT/fakegit:$FAKE:$REAL_PATH
}
fake_git_diff 'exit 1'; full "全差分: git diff が失敗" diff-failed
fake_git_diff "printf ':100644 100644 a b M'; exit 0"; full "全差分: 途中で切れた（meta）" diff-failed
fake_git_diff "printf ':100644 100644 %s %s M\\0a/x' $GOOD_EXP $GOOD_EXP; exit 0"; full "全差分: 途中で切れた（path）" unsafe-path
fake_git_diff "printf ':100644 100644 %s %s R100\\0a/x\\0a/y\\0' $GOOD_EXP $GOOD_EXP; exit 0"; full "全差分: 想定外の status" diff-failed
fake_git_diff "printf 'junk\\0a/x\\0'; exit 0"; full "全差分: 想定外の行" diff-failed
fake_git_diff "printf ':100644 100644 %s %s M\\0a/x\\0:100644 100644 %s %s M\\0a/x\\ny\\0' $GOOD_EXP $GOOD_EXP $GOOD_EXP $GOOD_EXP; exit 0"
full "全差分: 改行を含むパス" unsafe-path
fake_git_diff "printf ':100644 100644 %s %s M\\0a/x\\0' $GOOD_EXP $GOOD_EXP; exit 0"; scoped "全差分: 偽の diff の対照" "-p a" 1/3
fake_git_diff "printf ':100644 100644 %s %s M\\0a/x\\0:100644 100644 %s %s M\\0a/y.rs\\0' $GOOD_EXP $GOOD_EXP $GOOD_EXP $GOOD_EXP; exit 0"
full "全差分: 偽の diff の除外された Rust のソース" skipped-source
TEST_PATH=$FAKE:$REAL_PATH

# member の中の symlink が、skip-globs で除外されたファイルを指す
json_repo a:a: 'b:b:n>a' z:z: y:y:
mkdir -p docs && echo x > docs/x.md && ln -s ../docs/x.md a/README.md && git add -A || exit 2
changed z/x; scoped "全差分: 除外されたファイルを指す symlink の対照" "-p z" 1/4
SKIPPED=docs/x.md; scoped "全差分: 除外されたファイルを指す symlink" "-p a -p b -p z" 3/4
SKIPPED=""

# --- 依存の差し替え（Cargo.toml の [patch]・[replace]、設定の [patch]・paths・include）。toml.jq がテーブルとキーの
# 位置を読む。読めない書き方は unreadable-config
override_case() { # 名前 期待（scoped か理由） 書くファイル 中身
  json_repo a:a: z:z:
  mkdir -p "$(dirname -- "$3")" && printf '%s\n' "$4" >> "$3" || exit 2
  git add -A > /dev/null 2>&1
  changed a/x
  if [ "$2" = scoped ]; then scoped "差し替え: $1" "-p a" 1/2; else full "差し替え: $1" "$2"; fi
}
for line in '[patch.crates-io]' '[patch."https://example.invalid/x"]' '[ patch . crates-io ]' '["patch".x]' "['patch'.x]" '[replace]' \
  '[ replace ]' '[[patch.x]]' 'patch.crates-io.x = { path = "x" }' 'patch = { crates-io = {} }' "'patch'.x = {}" '"replace" = {}' \
  '  [patch.x]' $'\t[patch.x]' '[patch]' "['patch'.'file:///x']" $'[ patch\t.\t"x" ]' $'[patch."x"]\r' '[patch."file:\x2f\x2fx"]' \
  $'[workspace]\n[patch.x]' $'[package]\nname = "a"\n\n[replace]'; do
  override_case "Cargo.toml: $(printf %q "$line")" dependency-override Cargo.toml "$line"
done
# 先頭のキーのエスケープ（cargo 1.100 は \x・\u・\U を解いて差し替えとして受理する）と、読めない書き方
for line in '["pa\x74ch"."file:///x"]' '["\x70atch".x]' '"pa\x74ch".x.reg = { path = "x" }' $'["\x5cu0070atch".x]' '["\U00000070atch".x]' \
  $'"pa\\x74ch".x.reg = {}\r' '  "pa\x74ch" = { x = {} }' '"a\x" = 1' 'patch = {' $'  continued \x5c' $'[target."cfg(windows)".x\x5cu0079]' \
  $'\xef\xbb\xbf[workspace]' $'x = """\nunterminated' $'x = "a\nb"' 'x = 1 2' $'a = 1\na = 2 = 3' '[a' $'[a]\r\rb = 1' \
  $'[\xd0\xb0]' 'x = ＝' $'x = "\xff"' '[[a]' 'a..b = 1' '.a = 1' 'a. = 1'; do
  override_case "Cargo.toml: 読めない $(printf %q "$line")" unreadable-config Cargo.toml "$line"
done
# 差し替えでないもの（[package] などの中の include・paths を含む）
for line in 'dispatch2 = { version = "1" }' '# patch the crate' 'description = "patch tool"' '[workspace.metadata.patch]' \
  'replace-with = "vendored"' '[source.crates-io]' 'patches = 1' 'patch-x = 1' '[workspace.dependencies]' 'paths = ["x"]' 'include = ["x"]' \
  $'[package]\ninclude = ["src/**"]' $'[workspace.package]\ninclude = ["x"]\nexclude = ["y"]' $'[package]\nreadme = "R.md"\ninclude = [\n  "a",\n  "b",\n]' \
  $'[package]\nfoo.patch = 1' $'x = """\n[patch.x]\n"""' $'x = \'\'\'\n[patch]\n\'\'\'' $'members = [\n  ["patch"],\n]' \
  '["a"."b\x"]' '["a=b"."c\x"]' '# a \ comment' 'x = "a\\b"' 'rustflags = ["-C", "link-arg=/x\\y"]' 'x = { "a\x" = 1 }' '"раtch".x = 1' \
  '[workspace.metadata]' $'x = {\n  patch = 1,\n}' $'[target."cfg(a = \\"b\\")".dependencies]\nx = 1' $'x = 1979-05-27T07:32:00Z\ny = -1.5e3\nz = true'; do
  override_case "Cargo.toml: 差し替えでない $(printf %q "$line")" scoped Cargo.toml "$line"
done
# 複数行の文字列の閉じる引用符の直前に、中身の引用符が続く
override_case "Cargo.toml: 差し替えでない 複数行の文字列の末尾の引用符（基本）" scoped Cargo.toml $'x = """a"""""\n[patch2]'
override_case "Cargo.toml: 差し替えでない 複数行の文字列の末尾の引用符（リテラル）" scoped Cargo.toml $'x = \'\'\'a\'\'\'\'\'\n[workspace]'
for f in .cargo/config.toml .cargo/config a/.cargo/config.toml .CARGO/Config.toml docs/y/.Cargo/CONFIG docs/x/.cargo/config.toml; do
  override_case "設定 $f" dependency-override "$f" 'paths = ["../x"]'
done
override_case "設定の include" dependency-override .cargo/config.toml 'include = "other.toml"'
override_case "設定の [patch]" dependency-override .cargo/config.toml '[patch.crates-io]'
override_case "設定のドット付きの patch" dependency-override .cargo/config.toml 'patch.crates-io.x = { path = "x" }'
override_case "設定の差し替えでないもの" scoped .cargo/config.toml $'[build]\nrustflags = []\n[source.crates-io]\nreplace-with = "v"\n[alias]\nx = """run"""'
override_case "設定の [package] 風の include" scoped .cargo/config.toml $'[alias]\ninclude = "run"'
override_case "設定でない .cargo のファイル" scoped .cargo/other.toml 'paths = ["x"]'
override_case "設定のキーのエスケープ" unreadable-config .cargo/config.toml $'[build]\n"rustc-wr\\x61pper" = "w"'
override_case "設定の読めない書き方" unreadable-config .cargo/config.toml $'[build\nx = 1'
json_repo a:a: z:z:
mkdir -p .cargo && printf 'paths = ["x"]\n' > "$ROOT/cfg$n" && ln -s "$ROOT/cfg$n" .cargo/config.toml && git add -A
changed a/x; full "差し替え: 設定が symlink" dependency-override
json_repo a:a: z:z:
mkdir -p .cargo && printf 'paths = ["x"]\n' > .cargo/config.toml
changed a/x; full "差し替え: 追跡していないルートの設定" dependency-override
json_repo a:a: z:z:
mkdir -p "$CARGO_HOME" && printf '[patch.crates-io]\n' > "$CARGO_HOME/config.toml"
changed a/x; full "差し替え: CARGO_HOME の設定" dependency-override
mv "$CARGO_HOME/config.toml" "$CARGO_HOME/config.toml.off"; scoped "差し替え: CARGO_HOME の設定を外した対照" "-p a" 1/2
mkdir -p "$ROOT/.cargo" && printf '[patch.crates-io]\n' > "$ROOT/.cargo/config"
full "差し替え: リポジトリの祖先の設定" dependency-override
mv "$ROOT/.cargo/config" "$ROOT/.cargo/config.off"; mkdir -p "$ROOT/.cargo/config.toml"
full "差し替え: 祖先の設定がディレクトリ" dependency-override
mv "$ROOT/.cargo/config.toml" "$ROOT/.cargo/config.dir"; scoped "差し替え: 祖先の設定を外した対照" "-p a" 1/2
MANIFEST=a/Cargo.toml; scoped "差し替え: member の manifest から（対照）" "-p a" 1/2
mv Cargo.toml c.toml; full "差し替え: workspace のルートの Cargo.toml が無い" dependency-override
ln -s c.toml Cargo.toml; full "差し替え: workspace のルートの Cargo.toml が symlink" dependency-override
MANIFEST=Cargo.toml

# --- 設定がビルド全体に効くファイルを指す（その変更は crate の中にあっても全体実行）
ref_case() { # 名前 期待（scoped か理由） 設定のファイル 中身 変更するパス（code-files）[skip されたパス]
  json_repo a:a: 'b:b:n>a' z:z: y:y:
  mkdir -p "$(dirname -- "$3")" && printf '%s\n' "$(v=${4//@R@/$R}; v=${v//@ROOT@/$ROOT}; printf '%s' "${v//@B@/${R##*/}}")" > "$3" && git add -A > /dev/null 2>&1 || exit 2
  changed "$5"; SKIPPED=${6:-}
  case "$2" in -p*) scoped "設定の参照先: $1" "$2" ;; *) full "設定の参照先: $1" "$2" ;; esac
  SKIPPED=""
}
for key in rustc rustc-wrapper rustc-workspace-wrapper rustdoc; do
  ref_case "build.$key" config-reference-changed .cargo/config.toml $'[build]\n'"$key = \"a/w.sh\"" a/w.sh
  ref_case "build.${key}（skip された変更）" config-reference-changed .cargo/config.toml $'[build]\n'"$key = \"a/w.sh\"" z/x a/w.sh
  ref_case "build.${key}（指していない変更）" "-p z" .cargo/config.toml $'[build]\n'"$key = \"a/w.sh\"" z/x
done
ref_case "ドット付きキー" config-reference-changed .cargo/config.toml 'build.rustc-wrapper = "a/w.sh"' a/w.sh
ref_case "インラインテーブル" config-reference-changed .cargo/config.toml 'build = { rustc-wrapper = "a/w.sh" }' a/w.sh
ref_case "target.runner" config-reference-changed .cargo/config.toml $'[target.x86_64-unknown-linux-gnu]\nrunner = "a/run.sh"' a/run.sh
ref_case "target.runner（配列）" config-reference-changed .cargo/config.toml $'[target.x86_64-unknown-linux-gnu]\nrunner = ["a/run.sh", "--x"]' a/run.sh
ref_case "target.runner（cfg）" config-reference-changed .cargo/config.toml $'[target.\'cfg(unix)\']\nrunner = "a/run.sh"' a/run.sh
ref_case "target.linker" config-reference-changed .cargo/config.toml $'[target.x86_64-unknown-linux-gnu]\nlinker = "a/ld.sh"' a/ld.sh
ref_case "host.linker" config-reference-changed .cargo/config.toml $'[host]\nlinker = "a/ld.sh"' a/ld.sh
ref_case "build.target の target spec" config-reference-changed .cargo/config.toml $'[build]\ntarget = "a/spec.json"' a/spec.json
ref_case "build.target の target spec（ルートの直下）" config-reference-changed a/.cargo/config.toml $'[build]\ntarget = "spec.json"' a/spec.json
ref_case "[env] の relative なパス" config-reference-changed .cargo/config.toml $'[env]\nX = { value = "a/data", relative = true }' a/data/f.json
ref_case "[env] の relative なパス（配下でない）" "-p a -p b" .cargo/config.toml $'[env]\nX = { value = "a/data", relative = true }' a/database.rs
ref_case "下の階層の設定の基準" config-reference-changed a/.cargo/config.toml $'[target.x86_64-unknown-linux-gnu]\nrunner = "./run.sh"' a/run.sh
ref_case "下の階層の設定の基準（..）" config-reference-changed a/.cargo/config.toml $'[build]\nrustc-wrapper = "../z/w.sh"' z/w.sh
ref_case "パスの .. の正規化" config-reference-changed .cargo/config.toml $'[build]\nrustc-wrapper = "z/../a/w.sh"' a/w.sh
ref_case "名前の似たファイル" "-p a -p b" .cargo/config.toml $'[build]\nrustc-wrapper = "a/w"' a/w2.sh
ref_case "PATH から探す名前" "-p a -p b" .cargo/config.toml $'[build]\nrustc-wrapper = "w.sh"' a/w.sh
ref_case "リポジトリの外の絶対パス" "-p a -p b" .cargo/config.toml $'[build]\nrustc-wrapper = "/usr/local/bin/w"' a/w.sh
ref_case "リポジトリのルートを指す" unreadable-config .cargo/config.toml $'[build]\nrustc-wrapper = "./"' a/x
for body in $'[build]\nrustflags = ["-L", "a"]' $'[build]\nrustflags = ["-C", "link-arg=@a/args"]' $'[target.x]\nrustflags = ["-Clinker=a/ld"]' \
  $'[build]\nrustdocflags = ["--html-in-header", "a/h.html"]' $'[env]\nX = "a/b"' $'[env]\nX = { value = "a/b" }' $'[env]\nX = { relative = true }' \
  $'[env]\nX = { value = "a", relative = "yes" }' $'[target.x86_64-unknown-linux-gnu.mylib]\nrustc-link-search = ["a"]' $'[unstable]\nbuild-std = ["std"]' \
  $'[build]\nrustc-wrapper = "a/w\\x2esh"' $'[target.x]\nrunner = """a/run.sh"""'; do
  ref_case "読めない $(printf %q "$body")" unreadable-config .cargo/config.toml "$body" z/x
done
ref_case "対象外のキー" "-p z" .cargo/config.toml $'[build]\njobs = 2\nrustflags = ["-C", "opt-level=s"]\n[term]\ncolor = "never"\n[target.x]\nrustflags = ["-C", "target-feature=+crt-static"]' z/x
# --- 指す先の書き方（空白での分割・symlink・大文字小文字・外の symlink・取得元と認証のプログラム）
ref_case "runner の引数つきの文字列（先頭の語）" config-reference-changed .cargo/config.toml $'[target.x86_64-unknown-linux-gnu]\nrunner = "a/run.sh --flag"' a/run.sh
ref_case "runner の引数つきの文字列（引数の相対パスは基準が分からない）" unreadable-config .cargo/config.toml $'[target.x86_64-unknown-linux-gnu]\nrunner = "run.sh  a/arg"' a/arg
ref_case "runner の引数つきの文字列（関係のない変更）" "-p z" .cargo/config.toml $'[target.x86_64-unknown-linux-gnu]\nrunner = "a/run.sh --flag"' z/x
ref_case "linker は空白で分けない（全体が 1 つのパス）" config-reference-changed .cargo/config.toml $'[target.x86_64-unknown-linux-gnu]\nlinker = "a/ld.sh --x"' 'a/ld.sh --x'
ref_case "linker は空白で分けない（先頭だけの変更）" "-p a -p b" .cargo/config.toml $'[target.x86_64-unknown-linux-gnu]\nlinker = "a/ld.sh --x"' a/ld.sh
ref_case "rustc-wrapper は空白で分けない" "-p a -p b" .cargo/config.toml $'[build]\nrustc-wrapper = "a/w.sh --x"' a/w.sh
ref_case "大文字小文字の違う綴り" config-reference-changed .cargo/config.toml $'[target.x86_64-unknown-linux-gnu]\nlinker = "./A/LD.SH"' a/ld.sh
ref_case "大文字小文字の違う変更" config-reference-changed .cargo/config.toml $'[target.x86_64-unknown-linux-gnu]\nlinker = "a/ld.sh"' A/LD.sh
ref_case "ASCII 以外の文字（畳み込みで同じ名前になりうる）" unreadable-config .cargo/config.toml $'[target.x86_64-unknown-linux-gnu]\nlinker = "a/l\xe2\x84\xaad.sh"' z/x
# linker の値の @R@ はリポジトリのルート、@ROOT@ は検査の一時ディレクトリ
symlink_ref_case() { # 名前 期待 linker の値 準備のコマンド 変更するパス
  local value
  json_repo a:a: 'b:b:n>a' z:z: y:y:
  eval "${4//@N@/$n}" || exit 2
  value=${3//@R@/$R}
  value=${value//@ROOT@/$ROOT}
  value=${value//@N@/$n}
  value=${value//@B@/${R##*/}}
  value=${value//@RU@/$(printf '%s' "$R" | tr '[:lower:]' '[:upper:]')}
  value=${value//@RS@/${R/s/$'\xc5\xbf'}}
  mkdir -p .cargo && printf '[target.x86_64-unknown-linux-gnu]\nlinker = "%s"\n' "$value" > .cargo/config.toml && git add -A > /dev/null 2>&1 || exit 2
  changed "$5"
  case "$2" in -p*) scoped "設定の参照先: $1" "$2" ;; *) full "設定の参照先: $1" "$2" ;; esac
}
symlink_ref_case "経路の最後の symlink（リポジトリの中）" unreadable-config "./a/lnk.sh" 'echo x > a/ld.sh && ln -s ld.sh a/lnk.sh' a/ld.sh
symlink_ref_case "経路の途中の symlink（リポジトリの中）" unreadable-config "./a/dl/ld.sh" 'mkdir -p real && echo x > real/ld.sh && ln -s ../real a/dl' a/x
symlink_ref_case "ルートの直下の symlink" unreadable-config "./lnk/ld.sh" 'mkdir -p real && ln -s real lnk' a/x
symlink_ref_case "symlink でない対照" config-reference-changed "./a/ld.sh" 'echo x > a/ld.sh' a/ld.sh
symlink_ref_case "ルートを指す外の symlink を通る絶対パス" config-reference-changed "@ROOT@/into-@N@/a/ld.sh" 'ln -s "$R" "$ROOT/into-@N@"' a/ld.sh
symlink_ref_case "外の symlink の後の .." config-reference-changed "@ROOT@/into-@N@/../@B@/a/ld.sh" 'ln -s "$R" "$ROOT/into-@N@"' a/ld.sh
symlink_ref_case "外の symlink が外を指す" "-p a -p b" "@ROOT@/away-@N@/ld.sh" 'mkdir -p "$ROOT/elsewhere-@N@" && ln -s "$ROOT/elsewhere-@N@" "$ROOT/away-@N@"' a/ld.sh
symlink_ref_case "外の最後の要素の symlink" unreadable-config "@ROOT@/wl-@N@" 'echo x > a/ld.sh && ln -s "$R/a/ld.sh" "$ROOT/wl-@N@"' a/ld.sh
symlink_ref_case "大文字小文字の違うルート" config-reference-changed "@RU@/a/ld.sh" ':' a/ld.sh
symlink_ref_case "ルートそのもの" unreadable-config "@R@" ':' a/x
# 大文字小文字を区別しない FS では ASCII 以外の文字が ASCII に畳み込まれる（U+017F は s）。ルートの別の綴りになりうる
symlink_ref_case "ASCII 以外の文字でルートを綴る" unreadable-config "@RS@/a/ld.sh" ':' a/ld.sh
# 依存の取得元・認証のプログラム・証明書
ref_case "[source] の directory" config-reference-changed .cargo/config.toml $'[source.v]\ndirectory = "a/vendor"' a/vendor/x/lib.rs
ref_case "[source] の directory（裸の名前）" config-reference-changed a/.cargo/config.toml $'[source.v]\ndirectory = "vendor"' a/vendor/x/lib.rs
ref_case "[source] の local-registry" config-reference-changed .cargo/config.toml $'[source.v]\nlocal-registry = "a/reg"' a/reg/index
ref_case "[source] の file:// の取得元" config-reference-changed .cargo/config.toml $'[source.v]\nregistry = "file://@R@/a/idx"' a/idx/config.json
ref_case "[source] の https の取得元" "-p a -p b" .cargo/config.toml $'[source.v]\nregistry = "sparse+https://example.invalid/i/"\nreplace-with = "w"' a/x
ref_case "[registries] の index（file://）" config-reference-changed .cargo/config.toml $'[registries.my]\nindex = "file://@R@/a/idx"' a/idx/f
ref_case "[registries] の credential-provider（引数つき）" config-reference-changed .cargo/config.toml $'[registries.my]\ncredential-provider = "a/cred.sh --x"' a/cred.sh
ref_case "[registry] の global-credential-providers" config-reference-changed .cargo/config.toml $'[registry]\nglobal-credential-providers = ["cargo:token", "a/gcp.sh --y"]' a/gcp.sh
ref_case "[credential-alias]" config-reference-changed .cargo/config.toml $'[credential-alias]\nmy = "a/al.sh x"' a/al.sh
ref_case "http.cainfo" config-reference-changed .cargo/config.toml $'[http]\ncainfo = "a/ca.pem"' a/ca.pem
# 指す先を読む表の文字列のエスケープは、表を問わず判定しない（\x2f は /）。読まない表のエスケープは見ない
for body in $'[credential-alias]\nfoo = "a\\x2fcred.sh --x"' $'[target.x86_64-unknown-linux-gnu]\nrunner = "a\\x2frun.sh"' \
  $'[host]\nlinker = "a\\x2fld.sh"' $'[build]\nrustc-wrapper = "a\\x2fw.sh"' $'[env]\nX = { value = "a\\x2fd", relative = true }' \
  $'[source.v]\ndirectory = "a\\x2fvendor"' $'[registries.my]\ncredential-provider = "a\\x2fc.sh"' \
  $'[registry]\nglobal-credential-providers = ["a\\x2fg.sh"]' $'[http]\ncainfo = "a\\x2fca.pem"'; do
  ref_case "エスケープ $(printf %q "$body")" unreadable-config .cargo/config.toml "$body" z/x
done
ref_case "指す先を読まない表のエスケープ" "-p z" .cargo/config.toml $'[alias]\nfoo = "a\\x2fb"\n[term]\ncolor = "n\\x65ver"' z/x
# 引数つきのプログラムの配列は要素の境界を保つ（cargo は要素を分けずに渡す）。先頭は設定の場所を基準に解き、
# 引数は実行するときの作業ディレクトリ（テストは crate ごとに違う）が基準なので、/ を含む相対パスは判定しない
R1='[target.x86_64-unknown-linux-gnu]'
ref_case "runner の配列の要素の空白（先頭）" config-reference-changed .cargo/config.toml "$R1"$'\nrunner = ["a/test runner.sh", "--x"]' 'a/test runner.sh'
ref_case "runner の配列の要素の空白（先頭の一部だけの変更）" "-p a -p b" .cargo/config.toml "$R1"$'\nrunner = ["a/test runner.sh", "--x"]' a/test
ref_case "runner の文字列の空白（先頭の語）" "-p a -p b" .cargo/config.toml "$R1"$'\nrunner = "a/test runner.sh"' 'a/test runner.sh'
ref_case "runner の文字列の空白（先頭の語の変更）" config-reference-changed .cargo/config.toml "$R1"$'\nrunner = "a/test runner.sh"' a/test
ref_case "runner の配列の引数の相対パス" unreadable-config .cargo/config.toml "$R1"$'\nrunner = ["bash", "a/test runner.sh"]' z/x
ref_case "runner の文字列の引数の相対パス" unreadable-config .cargo/config.toml "$R1"$'\nrunner = "bash a/r.sh"' z/x
ref_case "runner の配列の引数の絶対パス" config-reference-changed .cargo/config.toml "$R1"$'\nrunner = ["bash", "@R@/a/test runner.sh"]' 'a/test runner.sh'
ref_case "runner の引数のパスでない語" "-p z" .cargo/config.toml "$R1"$'\nrunner = ["bash", "--flag", "x.sh"]' z/x
ref_case "credential-provider の配列の要素の空白" config-reference-changed .cargo/config.toml $'[registries.my]\ncredential-provider = ["a/c d.sh", "--x"]' 'a/c d.sh'
ref_case "credential-provider の配列の引数の相対パス" unreadable-config .cargo/config.toml $'[registries.my]\ncredential-provider = ["c.sh", "a/x"]' z/x
ref_case "global-credential-providers の要素は文字列形式" config-reference-changed .cargo/config.toml $'[registry]\nglobal-credential-providers = ["a/g h.sh"]' a/g
ref_case "global-credential-providers の空白を含む要素の全体" config-reference-changed .cargo/config.toml $'[registry]\nglobal-credential-providers = ["a/g h.sh"]' 'a/g h.sh'
ref_case "credential-alias の配列の要素の空白" config-reference-changed .cargo/config.toml $'[credential-alias]\nmy = ["a/al s.sh", "x"]' 'a/al s.sh'
# file の URL のパーセントエンコード・クエリ・フラグメントは解かずに判定しない。生のパスはリポジトリの外で、
# 解くと中になる URL（%2F・%2E）と、クエリ・フラグメントの後の .. で生のパスだけ別の場所になる URL も同じ
for url in 'file://@ROOT@/x%2F..%2F@B@/a/idx' 'file://@ROOT@/x/%2E%2E/@B@/a/idx' 'file://@R@/a/local%20index' 'file:///@R@/a?x' \
  'file://@R@/a#f' 'file://@R@/a/idx?x' 'file://@R@/a/idx#f' 'file://@R@/a/idx?/../../z' 'file://@R@/a/idx#/../../z' 'file:@R@/a' 'file:ab@R@/a/idx' 'file://host/@R@/a'; do
  ref_case "file の URL: $url" unreadable-config .cargo/config.toml "[source.v]"$'\n'"registry = \"$url\"" a/idx/f
done
# URL の解析は \ を / として扱い、前後の空白と途中のタブを除く。生の文字列ではリポジトリの外や URL でないものに見える
ref_case "file の URL: \\ の区切り" unreadable-config .cargo/config.toml $'[source.v]\nregistry = \'file://@ROOT@/x\\..\\@B@/a/idx\'' a/idx/f
ref_case "file の URL: 途中のタブ" unreadable-config .cargo/config.toml $'[source.v]\nregistry = \'file://@ROOT@/x/.\t./@B@/a/idx\'' a/idx/f
ref_case "file の URL: 先頭の空白（source）" unreadable-config .cargo/config.toml $'[source.v]\nregistry = " file://@R@/a/idx"' a/idx/f
ref_case "file の URL: 先頭の空白（registries）" unreadable-config .cargo/config.toml $'[registries.my]\nindex = " file://@R@/a/idx"' a/idx/f
# URL のパスの正規化（空のセグメントの後の .. は空のセグメントを打ち消す）と、ファイルのパスの解き方がずれる書き方
for url in 'file://@R@/a/idx//../f' 'file://@R@/a/./idx' 'file://@R@/z/../a/idx' 'file://@R@/a/idx/.' 'file://@R@//a/idx'; do
  ref_case "file の URL のパスの形: $url" unreadable-config .cargo/config.toml "[source.v]"$'\n'"registry = \"$url\"" a/idx/f/config.json
done
ref_case "file の URL のパスの形: 末尾の /" config-reference-changed .cargo/config.toml $'[source.v]\nregistry = "file://@R@/a/idx/"' a/idx/f
# 設定のパスも、存在しない要素（またはファイル）の後の .. は字句的に打ち消さない
ref_case "パスの無いディレクトリの後の .." unreadable-config .cargo/config.toml $'[env]\nX = { value = "a/tmp/../d.json", relative = true }' a/tmp/x
ref_case "パスのファイルの後の .." unreadable-config .cargo/config.toml $'[build]\nrustc-wrapper = "a/Cargo.toml/../w.sh"' z/x
# URL を受け取るキーだけを URL として読む。ソース名・トークンなどの値は検査しない（ソースの表はすべて読む）
ref_case "replace-with のソース名の空白" "-p z" .cargo/config.toml $'[source.crates-io]\nreplace-with = "local mirror"' z/x
ref_case "replace-with の先のソースの directory" config-reference-changed .cargo/config.toml \
  $'[source.crates-io]\nreplace-with = "local mirror"\n[source."local mirror"]\ndirectory = "a/vendor"' a/vendor/x
ref_case "[registries] の token の空白" "-p z" .cargo/config.toml $'[registries.my]\ntoken = "a b/c"' z/x
ref_case "[registry] の default の空白" "-p z" .cargo/config.toml $'[registry]\ndefault = "my reg"' z/x
ref_case "[source] の branch の /" "-p z" .cargo/config.toml $'[source.g]\ngit = "https://e.invalid/r"\nbranch = "a/x"' z/x
ref_case "[registries] の index の URL でないパス" config-reference-changed .cargo/config.toml $'[registries.my]\nindex = "a/idx"' a/idx/f
ref_case "[source] の git の file の URL" config-reference-changed .cargo/config.toml $'[source.g]\ngit = "file://@R@/a/repo"' a/repo/x
ref_case "[source] の git の file の URL の %" unreadable-config .cargo/config.toml $'[source.g]\ngit = "file://@R@/a/re%70o"' a/repo/x
ref_case "file の URL: 大文字の scheme" config-reference-changed .cargo/config.toml $'[source.v]\nregistry = "FILE://@R@/a/idx"' a/idx/f
ref_case "file の URL: sparse+file" config-reference-changed .cargo/config.toml $'[source.v]\nregistry = "sparse+file://@R@/a/idx"' a/idx/f
ref_case "file の URL: registries の index の %" unreadable-config .cargo/config.toml $'[registries.my]\nindex = "file://@R@/a/i%64x"' a/idx/f
ref_case "file:// の書き方の誤り" unreadable-config .cargo/config.toml $'[source.v]\nregistry = "file://host/x"' a/x
# 大きなファイルは読まない
json_repo a:a: z:z:
mkdir -p .cargo && awk 'BEGIN { for (i = 0; i < 6000; i++) printf "# %060d\n", i }' > .cargo/config.toml && git add -A > /dev/null 2>&1 || exit 2
changed a/x; full "設定の大きさの上限" unreadable-config
awk 'BEGIN { for (i = 0; i < 1000; i++) printf "# %060d\n", i }' > .cargo/config.toml; scoped "設定の大きさの上限（未満）" "-p a" 1/2
mv .cargo/config.toml .cargo/config.off && awk 'BEGIN { for (i = 0; i < 6000; i++) printf "# %060d\n", i }' >> Cargo.toml
full "Cargo.toml の大きさの上限" unreadable-config
json_repo a:a: z:z:
printf 'x = "%s"\n' "$(awk 'BEGIN { for (i = 0; i < 4100; i++) printf "a" }')" >> Cargo.toml
changed a/x; full "Cargo.toml の長すぎる行" unreadable-config
printf 'x = "%s"\n' "$(awk 'BEGIN { for (i = 0; i < 4000; i++) printf "a" }')" > Cargo.toml; scoped "Cargo.toml の長い行（上限未満）" "-p a" 1/2

json_repo a:a: 'b:b:n>a' z:z:
mkdir -p "$CARGO_HOME" && printf '[build]\nrustc-wrapper = "%s/a/w.sh"\n' "$R" > "$CARGO_HOME/config.toml"
changed a/w.sh; full "設定の参照先: CARGO_HOME の設定がリポジトリの中を指す" config-reference-changed
mv "$CARGO_HOME/config.toml" "$CARGO_HOME/config.toml.ref"; scoped "設定の参照先: CARGO_HOME の設定を外した対照" "-p a -p b" 2/3
# CARGO_HOME の設定の相対パスは CARGO_HOME の親が基準
printf '[build]\nrustc-wrapper = "%s/a/w.sh"\n' "${R##*/}" > "$CARGO_HOME/config.toml"
full "設定の参照先: CARGO_HOME の設定の相対パス" config-reference-changed
mv "$CARGO_HOME/config.toml" "$CARGO_HOME/config.toml.rel"

# --- 想定外の JSON
bad_json() { # 名前 jq の式
  json_repo a:a: 'b:b:n>a' z:z:
  raw_edit_json "$2"
  changed a/x; full "想定外の JSON: $1" metadata-invalid
}
bad_json "配列" '[.]'
bad_json "null" 'null'
bad_json "文字列" '"x"'
bad_json "空のオブジェクト" '{}'
bad_json "version が違う" '.version = 2'
bad_json "workspace_root が無い" 'del(.workspace_root)'
bad_json "workspace_root が相対" '.workspace_root = "."'
bad_json "workspace_root に改行" '.workspace_root += "\n"'
bad_json "src_path に改行" '.packages[0].targets[0].src_path += "\nx"'
bad_json "src_path に NUL" '.packages[0].targets[0].src_path += "\u0000"'
bad_json "version が無い" 'del(.version)'
bad_json "packages が空" '.packages = [] | .workspace_members = []'
bad_json "packages が null" '.packages = null'
bad_json "packages がオブジェクト" '.packages = {}'
bad_json "packages の要素が null" '.packages[1] = null'
bad_json "workspace_members が無い" 'del(.workspace_members)'
bad_json "member でないパッケージ" '.workspace_members = .workspace_members[:2]'
bad_json "member の欠落" '.packages = .packages[:2]'
bad_json "id の重複" '.packages[2].id = .packages[1].id'
bad_json "id が無い" 'del(.packages[0].id)'
bad_json "名前が数値" '.packages[0].name = 1'
bad_json "名前の重複" '.packages[2].name = "b"'
bad_json "dir の重複" '.packages[2].manifest_path = .packages[1].manifest_path'
bad_json "manifest_path が無い" 'del(.packages[0].manifest_path)'
bad_json "manifest_path が相対" '.packages[0].manifest_path = "a/Cargo.toml"'
bad_json "manifest_path がルートの外" '.packages[0].manifest_path = "/elsewhere/a/Cargo.toml"'
bad_json "manifest_path が名前の似たルート" '.packages[0].manifest_path = $root + "x/a/Cargo.toml"'
bad_json "manifest_path が名前の似たルート（区切りなし）" '.packages[0].manifest_path = $root + "xa/Cargo.toml"'
bad_json "manifest_path が .. を含む" '.packages[0].manifest_path = $root + "/z/../a/Cargo.toml"'
bad_json "manifest_path が // を含む" '.packages[0].manifest_path = $root + "//a/Cargo.toml"'
bad_json "manifest が Cargo.toml でない" '.packages[0].manifest_path = $root + "/a/script.rs"'
bad_json "manifest の名前の末尾だけ同じ" '.packages[0].manifest_path = $root + "/a/xCargo.toml"'
bad_json "manifest の名前の後ろに改行" '.packages[0].manifest_path += "\n"'
bad_json "Windows のパス" '.packages[0].manifest_path = "C:\\r\\a\\Cargo.toml"'
bad_json "targets が無い" 'del(.packages[0].targets)'
bad_json "src_path が空" '.packages[0].targets[0].src_path = ""'
bad_json "src_path が無い" '.packages[0].targets[0].src_path = null'
bad_json "dependencies が無い" 'del(.packages[1].dependencies)'
bad_json "dependencies がオブジェクト" '.packages[1].dependencies = {}'
bad_json "依存が文字列" '.packages[1].dependencies[0] = "a"'
bad_json "依存の名前が無い" 'del(.packages[1].dependencies[0].name)'
bad_json "依存の名前と path の不一致" '.packages[1].dependencies[0].name = "z"'
bad_json "kind が未知" '.packages[1].dependencies[0].kind = "artifact"'
bad_json "kind が無い" 'del(.packages[1].dependencies[0].kind)'
bad_json "kind が false" '.packages[1].dependencies[0].kind = false'
bad_json "source が無い" 'del(.packages[1].dependencies[0].source)'
bad_json "source も path も無い" 'del(.packages[1].dependencies[0].path)'
bad_json "required-features が文字列" '.packages[0].targets[0]["required-features"] = "x"'
bad_json "required-features がオブジェクト" '.packages[1].targets[0]["required-features"] = {x: "a/x"}'
bad_json "required-features が null" '.packages[0].targets[0]["required-features"] = null'
bad_json "required-features が false" '.packages[0].targets[0]["required-features"] = false'
bad_json "required-features の要素が数値" '.packages[0].targets[0]["required-features"] = [1]'
bad_json "required-features が知らない依存を指す" '.packages[0].targets[0]["required-features"] = ["q/x"]'
bad_json "features が無い（依存）" 'del(.packages[1].dependencies[0].features)'
bad_json "features が文字列（依存）" '.packages[1].dependencies[0].features = "x"'
bad_json "features の要素が数値（依存）" '.packages[1].dependencies[0].features = [1]'
bad_json "features の要素が空（依存）" '.packages[1].dependencies[0].features = [""]'
bad_json "features が無い" 'del(.packages[0].features)'
bad_json "features が配列" '.packages[0].features = []'
bad_json "features の値が文字列" '.packages[0].features = {x: "y"}'
bad_json "features の値の要素が数値" '.packages[0].features = {x: [1]}'
bad_json "features が知らない依存を指す" '.packages[1].features = {x: ["q/y"]}'
bad_json "features が空の依存を指す" '.packages[1].features = {x: ["/y"]}'
bad_json "features が別名でなく元の名前を指す" '.packages[1].dependencies[0].rename = "r" | .packages[1].features = {x: ["a/y"]}'
bad_json "rename が空" '.packages[1].dependencies[0].rename = ""'
bad_json "rename が数値" '.packages[1].dependencies[0].rename = 1'
bad_json "path に U+FFFD" '.packages[1].dependencies[0].path += "\ufffd"'
bad_json "path に改行" '.packages[1].dependencies[0].path += "\n"'
bad_json "src_path に U+FFFD" '.packages[0].targets[0].src_path += "\ufffd"'
bad_json "path が空" '.packages[1].dependencies[0].path = ""'
bad_json "path が false" '.packages[1].dependencies[0].path = false'
json_repo a:a: z:z:
changed a/x
cat "$RA_TEST_JSON" "$RA_TEST_JSON" > "$RA_TEST_JSON.2"; RA_TEST_JSON=$RA_TEST_JSON.2; full "JSON が 2 つ" metadata-invalid
: > "$RA_TEST_JSON"; full "空の出力" metadata-invalid
head -c 200 "$ROOT/meta$n.json" > "$RA_TEST_JSON"; full "途中で切れた JSON" metadata-invalid
echo 'not json' > "$RA_TEST_JSON"; full "JSON でない出力" metadata-invalid

# --- 内部エラー
json_repo a:a: z:z:
changed a/x
BROKEN=$ROOT/broken; mkdir -p "$BROKEN"
fake_tool() { # 名前 sh の本文
  rm -f "$BROKEN"/*
  printf '#!/bin/sh\n%s\n' "$2" > "$BROKEN/$1" && chmod +x "$BROKEN/$1" || exit 2
  TEST_PATH=$BROKEN:$FAKE:$REAL_PATH
}
scoped "対照" "-p a" 1/2
fake_tool cargo 'cat "$RA_TEST_JSON"; echo "::error::x" >&2; exit 101'; full "cargo が失敗（出力あり）" metadata-failed
fake_tool cargo 'echo "::warning::x" >&2; cat "$RA_TEST_JSON"'; scoped "cargo の警告をログに流さない" "-p a" 1/2
# shellcheck disable=SC2016
fake_tool cargo '[ "$*" = "metadata --no-deps --format-version 1 --offline --manifest-path $RA_TEST_ROOT/Cargo.toml" ] || exit 9
[ "$(pwd -P)" = / ] && [ "$RUSTUP_AUTO_INSTALL" = 0 ] && [ -z "$(cat)" ] || exit 9
cat "$RA_TEST_JSON"'
export RA_TEST_ROOT=$R; unset RUSTUP_AUTO_INSTALL; scoped "cargo の引数・作業ディレクトリ・自動導入の抑止" "-p a" 1/2
ensure_hist; REST=$(printf 'stdin\n' | { PATH=$TEST_PATH CODE_FILES=$LIST MAX_PERCENT=100 RUNNER_TEMP=$RT "$SUT_BASH" "$SUT"; cat; })
if [ "$REST" = $'scope=-p a\nreason=scoped\naffected-count=1\nmember-count=2\nstdin' ]; then ok; else ng "標準入力を読んだ: $REST"; fi
export RUSTUP_AUTO_INSTALL=0
fake_tool rustup 'echo x >> "$RA_TEST_JSON.rustup"'; scoped "rustup を起動しない" "-p a" 1/2
if [ -e "$RA_TEST_JSON.rustup" ]; then ng "rustup を起動した"; else ok; fi
fake_tool x x; printf 'def length: 0; def map(f): []; def explode: error("x");\n' > "$HOME/.jq"; scoped "HOME の .jq を読まない" "-p a" 1/2; mv "$HOME/.jq" "$HOME/jq"
fake_tool git 'exit 128'; full "git が失敗" repo-root-failed
fake_tool git 'echo relative'; full "ルートが相対パス" repo-root-failed
fake_tool git 'echo /nonexistent'; full "ルートが無い" repo-root-failed
fake_tool git 'echo'; full "ルートが空" repo-root-failed
fake_tool git 'echo /'; full "ルートが /" invalid-manifest-path
export REAL_GIT_BIN; REAL_GIT_BIN=$(PATH=$REAL_PATH command -v git)
# shellcheck disable=SC2016
fake_tool git 'case "$*" in *ls-files*) exit 1 ;; esac; exec "$REAL_GIT_BIN" "$@"'; full "ls-files が失敗" repo-root-failed
fake_tool grep 'exit 2'; full "grep が失敗" internal-error
export REAL_JQ; REAL_JQ=$(PATH=$REAL_PATH command -v jq)
fake_tool jq 'echo "::error::x" >&2; exit 5'; full "jq が失敗（最初の呼び出しはルートの往復）" repo-root-failed
fake_tool jq 'exit 0'; full "jq の出力が空（ルートの往復）" repo-root-failed
# shellcheck disable=SC2016
fake_tool jq 'case "$1" in -nj) exec "$REAL_JQ" "$@" ;; esac; exit 5'; full "パスを読む jq が失敗" metadata-invalid
# shellcheck disable=SC2016
fake_tool jq 'case "$1" in -nj) printf "/elsewhere"; exit 0 ;; esac; exec "$REAL_JQ" "$@"'; full "ルートが往復で変わる" repo-root-failed
# 以降は 2 回目の jq（-f）だけを差し替える
fake_jq() { fake_tool jq 'case "$*" in *"/affected.jq"*) ;; *) exec "$REAL_JQ" "$@" ;; esac
'"$1"; }
fake_jq 'exit 5'; full "グラフの jq が失敗" graph-failed
fake_jq 'exit 0'; full "グラフの jq の出力が空" graph-failed
for out in 'scoped|1|2|' 'scoped|1|2|a' 'scoped|1|2|-p a;id' 'scoped|1|2|-p --no-run' 'scoped|1|2|-p a --exclude b' 'scoped|1|2|-p a|' 'scoped|1|2|-p a|x' 'scoped||2|-p a' \
  'scoped|x|2|-p a' 'scoped|1|0|-p a' 'max-percent|1|2|-p a' 'unknown|1|2|' 'max-percent|1|2 3|' 'scoped|1|2|-p a ' 'scoped|1|2|-p  a' 'x' '|||'; do
  fake_jq "printf '%s\\n' '$out'"
  if [ "$out" = 'scoped|1|2|-p a|' ]; then scoped "末尾の区切りだけは空とみなす" "-p a" 1/2; else full "jq の想定外の出力: $out" graph-failed; fi
done
fake_jq "printf 'scoped|1|2|-p a\\nscope=-p z\\n'"; full "jq の出力が 2 行" graph-failed
fake_tool mktemp 'exit 1'; full "mktemp が失敗" internal-error
fake_tool tr 'exit 1'; full "tr が失敗" internal-error
fake_tool cat 'exit 1'; full "cat が失敗" invalid-code-files
fake_tool tail 'exit 1'; full "tail が失敗" internal-error
fake_tool tail 'echo x'; full "tail の想定外の出力" invalid-code-files
fake_tool sed 'exit 1'; full "sed が失敗" internal-error
fake_tool sort 'exit 1'; full "sort が失敗" internal-error
fake_tool comm 'exit 1'; full "comm が失敗" internal-error
fake_tool comm 'exit 0'; scoped "comm の出力が空（一覧が部分集合で、除外された変更が無いのと同じ）" "-p a" 1/2
# 1 つだけ欠けた PATH
# 前提の道具は、使う分岐に入るかどうかによらず最初に確かめる（missing-tool）
TOOLS="cargo git jq mktemp cat tr tail grep sed sort comm wc awk readlink xargs find sh ls rm"
for missing in $TOOLS; do
  MIN=$ROOT/min.$missing; mkdir -p "$MIN"
  for name in $TOOLS; do
    [ "$name" != "$missing" ] || continue
    if [ "$name" = cargo ]; then ln -sf "$FAKE/cargo" "$MIN/cargo"; else ln -sf "$(PATH=$REAL_PATH command -v "$name")" "$MIN/$name"; fi
  done
  TEST_PATH=$MIN; full "$missing が無い" missing-tool
done
TEST_PATH=$FAKE:$REAL_PATH
mkdir -p "$R/sub" "$ROOT/other/sub"; cp "$SUT" "$(dirname -- "$SUT")/affected.jq" "$(dirname -- "$SUT")/toml.jq" "$R/sub/" || exit 2
SAVE=$SUT; SUT=sub/affected.sh; export CDPATH=$ROOT/other; scoped "相対パスで呼んだときの CDPATH" "-p a" 1/2; unset CDPATH; SUT=$SAVE
mkdir -p "$ROOT/nojq"; cp "$SUT" "$ROOT/nojq/affected.sh"; cp "$(dirname -- "$SUT")/toml.jq" "$ROOT/nojq/"; SAVE=$SUT; SUT=$ROOT/nojq/affected.sh
full "affected.jq が無い" graph-failed
mkdir -p "$ROOT/notoml"; cp "$SAVE" "$(dirname -- "$SAVE")/affected.jq" "$ROOT/notoml/"; SUT=$ROOT/notoml/affected.sh
full "toml.jq が無い" unreadable-config
SUT=$ROOT/nojq/affected.sh
sed 's/^max_percent=.*/&; echo "${UNBOUND_FOR_TEST}"/' "$SAVE" > "$SUT"
ensure_hist; OUT=$(PATH=$TEST_PATH CODE_FILES=$LIST RUNNER_TEMP=$RT "$SUT_BASH" "$SUT" 2> /dev/null); RC=$?
if [ "$RC" = 0 ] && [ "$OUT" = $'scope=\nreason=internal-error\naffected-count=\nmember-count=' ]; then ok; else ng "未束縛の変数: rc=$RC $OUT"; fi
sed 's/^max_percent=.*/&; false/' "$SAVE" > "$SUT"
full "set -e による終了" internal-error
SUT=$SAVE
SAVE_RT=$RT; RT=$ROOT/none/rt; run_sut
if [ "$RC" = 0 ] && [ "$REASON" = internal-error ] && [ -z "$SCOPE" ]; then ok; else ng "RUNNER_TEMP が無い: $OUT"; fi
RT=$SAVE_RT
if [ -e /dev/full ]; then
  ensure_hist; if PATH=$TEST_PATH CODE_FILES=$LIST "$SUT_BASH" "$SUT" > /dev/full 2> /dev/null; then ng "出力が書けないのに成功した"; else ok; fi
else
  skip 1 "/dev/full が無い" "出力が書けないときの失敗"
fi
ensure_hist; if PATH=$TEST_PATH CODE_FILES=$LIST "$SUT_BASH" "$SUT" >&- 2> /dev/null; then ng "出力が閉じているのに成功した"; else ok; fi
WRAP=$ROOT/nocase-bash; printf '#!/bin/sh\nBASHOPTS=nocasematch exec "%s" "$@"\n' "$SUT_BASH" > "$WRAP"; chmod +x "$WRAP"
SAVE_BASH=$SUT_BASH; SUT_BASH=$WRAP; scoped "BASHOPTS=nocasematch" "-p a" 1/2; MANIFEST=cargo.TOML; full "manifest の綴りは区別する" invalid-manifest-path
SUT_BASH=$SAVE_BASH MANIFEST=Cargo.toml
cd / || exit 2; MANIFEST=$R/Cargo.toml; full "リポジトリの外で実行" repo-root-failed
# 一時ディレクトリがリポジトリの中でも、その rust-toolchain などを読まない（cargo は / で起動する）
cd "$R" || exit 2; MANIFEST=Cargo.toml; mkdir rt; RT=$R/rt; scoped "RUNNER_TEMP がリポジトリの中" "-p a" 1/2
RT=$SAVE_RT
for c in $'\n' $'\t' $'\x01' $'\n\n'; do
  for d in "x${c}y" "x${c}"; do
    json_repo a:a: z:z:
    # 末尾の改行を落とすと別のディレクトリになる場合も、別のディレクトリを見ない
    mkdir -p "$ROOT/ctl${n}x" && mv "$R" "$ROOT/ctl$n$d" && cd "$ROOT/ctl$n$d" || exit 2
    changed a/x; full "ルートの制御文字: $(printf %q "$d")" repo-root-failed
  done
done
INC_END=cases-json
