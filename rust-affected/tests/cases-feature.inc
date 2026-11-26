# shellcheck shell=bash disable=SC2016,SC2034,SC2154 # 変数と関数を test.sh と共有する。$ を含む文字列はそのまま渡す
# 範囲に入れた member 自身の feature を増やせる member を足す（辺の種類ごと）

# c を d が dev 依存で使い、y が d に依存する。u は y の、v は y の dev の利用者。y の依存と [features] を式で変える
feature_case() { # 名前 期待する scope 件数 y（.packages[2]）を変える式
  json_repo c:c: 'd:d:d>c' 'y:y:n>d' 'u:u:n>y' 'v:v:d>y' z:z:
  edit_json ".packages[2] |= ($4)"
  changed c/x; scoped "feature: $1" "$2" "$3"
}
for kind in null '"build"' '"dev"'; do
  feature_case "$kind の features が空" "-p c -p d" 2/6 ".dependencies[0].kind = $kind"
  feature_case "$kind の features" "-p c -p d -p y" 3/6 ".dependencies[0] += {kind: $kind, features: [\"x\"]}"
  feature_case "$kind の features（default）" "-p c -p d -p y" 3/6 ".dependencies[0] += {kind: $kind, features: [\"default\"]}"
  feature_case "$kind の optional・target 別" "-p c -p d -p y" 3/6 ".dependencies[0] += {kind: $kind, features: [\"x\"], optional: true, target: \"cfg(windows)\"}"
  feature_case "$kind の default-features だけ" "-p c -p d" 2/6 ".dependencies[0] += {kind: $kind, uses_default_features: false}"
  feature_case "$kind の rename" "-p c -p d -p y" 3/6 ".dependencies[0] += {kind: $kind, features: [\"x\"], rename: \"r\"}"
  feature_case "$kind の [features] の 依存/feature" "-p c -p d -p y" 3/6 ".dependencies[0].kind = $kind | .features = {p: [], q: [\"p\", \"d/x\"]}"
  feature_case "$kind の [features] の 依存?/feature" "-p c -p d -p y" 3/6 ".dependencies[0] += {kind: $kind, optional: true} | .features = {q: [\"d?/x\"]}"
  feature_case "$kind の [features] の rename/feature" "-p c -p d -p y" 3/6 ".dependencies[0] += {kind: $kind, rename: \"r\"} | .features = {q: [\"r/x\"]}"
  feature_case "$kind の [features] の dep: と自分の feature" "-p c -p d" 2/6 ".dependencies[0] += {kind: $kind, optional: true} | .features = {d: [\"dep:d\"], q: [\"d\"]}"
done
feature_case "2 つ目の宣言だけが当たる" "-p c -p d -p y" 3/6 '.dependencies += [.dependencies[0] + {kind: "dev", target: "cfg(unix)", features: ["x"]}]'
feature_case "1 つ目の宣言だけが当たる" "-p c -p d -p y" 3/6 '.dependencies += [.dependencies[0] + {kind: "build"}] | .dependencies[0].features = ["x"]'
feature_case "同じ依存の 2 つの名前の片方だけを指す" "-p c -p d -p y" 3/6 '.dependencies += [.dependencies[0] + {rename: "r", target: "cfg(unix)"}] | .features = {q: ["r/x"]}'
feature_case "別の依存の feature" "-p c -p d" 2/6 '.dependencies += [{name: "ext", source: "registry+x", kind: null, features: ["x"]}] | .features = {q: ["ext/x"]}'
feature_case "元の名前と同じ別名の別の依存" "-p c -p d" 2/6 '.dependencies[0].rename = "r" | .dependencies += [{name: "ext", source: "registry+x", kind: null, rename: "d"}] | .features = {q: ["d/x"]}'

# 固定点と、足した member の扱い
chain() { json_repo c:c: 'd:d:d>c' 'y:y:n>d' 'w:w:n>y' 'x:x:b>w' 'k:k:n>x' 'u:u:n>y' z:z:; }
chain; edit_json '(.packages[2, 3, 4].dependencies[0]) += {features: ["x"]}'
changed c/x; scoped "feature: 足した member の feature を増やす member も足す" "-p c -p d -p w -p x -p y" 5/8
changed d/x; scoped "feature: 変更した crate の feature" "-p d -p k -p u -p w -p x -p y" 6/8
changed z/x; scoped "feature: 関係のない変更" "-p z" 1/8
chain; edit_json '(.packages[2, 4].dependencies[0]) += {features: ["x"]}'
changed c/x; scoped "feature: 途中で途切れた連鎖" "-p c -p d -p y" 3/8
PERCENT=38; scoped "feature: 割合は足した後の数で判定する（未満）" "-p c -p d -p y" 3/8
PERCENT=37; full "feature: 割合は足した後の数で判定する（以上）" max-percent 3/8
json_repo c:c: 'd:d:d>c' 'y:y:d>d,d>y' 'w:w:d>y,n>d' z:z:
edit_json '.packages[2].dependencies[].features = ["x"] | .packages[3].dependencies[0].features = ["x"]'
changed c/x; scoped "feature: 循環と自分への dev 依存" "-p c -p d -p w -p y" 4/5
json_repo a:a: 'b:b:n>a' 'y:y:n>b' z:z: q:q:
edit_json '.packages[2].dependencies[0].features = ["x"] | .packages[4].dependencies = [{name: "ext", source: null, path: "/elsewhere/ext", kind: "dev"}] | .packages[3].dependencies = [.packages[0] | {name: "q", source: null, path: ($root + "/q"), kind: "dev", features: ["x"]}]'
changed y/x; scoped "feature: 常に含める member の feature を増やす member も足す" "-p q -p y -p z" 3/5

# member でないパッケージを経由する経路（feature が分からない）
json_repo c:c: 'd:d:d>c' y:y: 'u:u:n>y' z:z:
lock_add mid d; lock_add ext mid; lock_add other mid2; lock_add mid2
for kind in null '"build"' '"dev"'; do
  edit_json ".packages[2].dependencies = [{name: \"ext\", source: \"registry+x\", kind: $kind}] | .packages[4].dependencies = [{name: \"other\", source: \"registry+x\", kind: null}]"
  changed c/x; scoped "feature: 外部のパッケージを経由する経路（${kind}）" "-p c -p d -p y" 3/5
done

# required-features が依存先の feature（依存/feature）を指す target。依存先の member と、それに依存しうる member すべて
# （種類を問わない逆依存の閉包）を足す（build 依存では、-p で選んでもホスト向けの組の default が有効とは限らない）
required() { json_repo c:c: 'd:d:d>c,n>b' b:b: 'y:y:n>b' 'w:w:n>y' 'u:u:d>b' z:z: 'k:k:b>w'; }
ALL="-p b -p c -p d -p k -p u -p w -p y"
required; changed c/x; scoped "required-features: 指定なし" "-p c -p d" 2/8
edit_json '.packages[1].targets += [{src_path: ($root + "/d/tests/t.rs"), "required-features": ["own"]}] | .packages[3].dependencies[0].features = ["x"]'
scoped "required-features: 自分の feature だけ" "-p c -p d" 2/8
edit_json '.packages[1].targets[1]["required-features"] = ["own", "b/x"]'
scoped "required-features: 依存先と、それに依存しうる member すべて" "$ALL" 7/8
changed z/x; scoped "required-features: 関係のない変更" "-p z" 1/8
required; edit_json '.packages[1].dependencies[1].rename = "r" | .packages[1].targets += [{src_path: ($root + "/d/tests/t.rs"), "required-features": ["r/x"]}]'
changed c/x; scoped "required-features: rename" "$ALL" 7/8
required; edit_json '.packages[1].dependencies[1].kind = "build" | .packages[1].targets += [{src_path: ($root + "/d/tests/t.rs"), "required-features": ["b/x"]}]'
changed c/x; scoped "required-features: build 依存" "$ALL" 7/8
required; edit_json '.packages[1].dependencies += [.packages[1].dependencies[1] | .name = "z" | .path = ($root + "/z")] | .packages[1].targets += [{src_path: ($root + "/d/tests/t.rs"), "required-features": ["b/x"]}]'
changed c/x; scoped "required-features: 指していない依存先は足さない" "$ALL" 7/8
required; edit_json '.packages[3].targets += [{src_path: ($root + "/y/tests/t.rs"), "required-features": ["b/x"]}]'
changed c/x; scoped "required-features: 範囲に入らない member の required-features は見ない" "-p c -p d" 2/8
changed y/x; scoped "required-features: 変更した member の required-features" "-p b -p d -p k -p u -p w -p y" 6/8
# 逆依存の閉包は、member でないパッケージを経由する経路もたどる
json_repo c:c: 'd:d:d>c,n>b' b:b: q:q: z:z:
lock_add mid b; lock_add ext mid
edit_json '.packages[3].dependencies = [{name: "ext", source: "registry+x", kind: "build"}] | .packages[1].targets += [{src_path: ($root + "/d/tests/t.rs"), "required-features": ["b/x"]}]'
changed c/x; scoped "required-features: 外部のパッケージを経由して依存する member" "-p b -p c -p d -p q" 4/5
required; edit_json '.packages[1].targets += [{src_path: ($root + "/d/tests/t.rs"), "required-features": ["b/x"]}] | .packages[2].dependencies = [{name: "ext", source: "registry+x", kind: "dev"}] | .packages[2].targets += [{src_path: ($root + "/b/tests/t.rs"), "required-features": ["ext/x"]}]'
changed c/x; full "required-features: 足した member が外部の crate の feature を指す" external-required-feature
for kind in null '"build"' '"dev"'; do
  required; edit_json ".packages[1].dependencies += [{name: \"ext\", source: \"registry+x\", kind: $kind}] | .packages[1].targets += [{src_path: (\$root + \"/d/tests/t.rs\"), \"required-features\": [\"ext/x\"]}]"
  changed c/x; full "required-features: 外部の crate の feature（${kind}）" external-required-feature
  changed z/x; scoped "required-features: 外部の crate の feature（${kind}、範囲の外）" "-p z" 1/8
done
INC_END=cases-feature
