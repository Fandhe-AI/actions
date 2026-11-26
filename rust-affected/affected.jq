# 再テストする crate を求める。affected.sh から次の形で呼ぶ。
#   入力      `cargo metadata --no-deps --format-version 1` の出力を -s で読んだ配列（要素は 1 つ）
#   $root     リポジトリのルートの絶対パス
#   $max      全体実行にする割合（%）
#   $changed  「最も近い Cargo.toml のあるディレクトリ<TAB>変更ファイル」の行（ルートからの相対。ルートは空）
#   $links    「印 `git ls-files -s` の行」。指す先が変わったか分からない symlink と submodule。印は c（skip-globs で
#             除外されなかった変更が指す先にある、または分からない）か s（submodule は常に s）
#   $lock     workspace の Cargo.lock の中身
#   出力      「理由|再テストする crate の数|member の数|scope」の 1 行。scope が空なら全体実行
# 想定した形と違うものはすべて全体実行にする。jq 1.6 で動く機能だけを使う。

def stop($reason): error({reason: $reason});
def need(cond): if cond then . else stop("metadata-invalid") end;
def need_lock(cond): if cond then . else stop("lockfile-invalid") end;
def is_text: type == "string" and length > 0;
def has_dots: test("(\\A|/)\\.{0,2}(/|\\z)");
def parent: split("/")[:-1] | join("/");

# ルートからの相対パス。ルートの外と、正規化されていないパス（`.`・`..`・空のセグメント）は null
def relative: if startswith($root + "/") then .[($root | length) + 1:] | if has_dots then null else . end else null end;

# パスを含む member（$by_dir の値）のうち、dir が最も長いもの。セグメント単位で比べる
def nearest_member($by_dir):
  split("/") as $seg
  | [range(($seg | length) - 1; -1; -1) as $n | $by_dir[$seg[:$n] | join("/")] // empty][0];

# 変更されたパスの持ち主。workspace のルートの package の dir は全 member を含む共有の場所なので、自分の target の
# ファイルと、target のあるディレクトリ（package の dir 自身と、他の member を含むディレクトリを除く）の中だけを持つ
def owner($by_dir; $shared):
  . as $path
  | nearest_member($by_dir) as $m
  | if $m == null then null
    elif all($shared[]; . != $m.dir) then $m
    elif any($m.sources[]; relative as $source
      | $source != null and ($source == $path
        or (($source | parent) as $d
          | $d != $m.dir
            and ($path | startswith($d + "/"))
            and (any($by_dir | keys[]; startswith($d + "/")) | not))))
    then $m
    else null end;

# 依存 1 件を {name, alias, path, features, kind} にする。alias は [features] から指す名前、kind は hard（normal / build）
# か dev。optional・target・default-features・version は見ない（辺を必ず有効とみなすので、広がる向きにしか効かない）
def dependency:
  need(type == "object" and (.name | is_text) and has("kind") and has("source"))
  | need(.source == null or (.source | is_text))
  # jq は UTF-8 として読めないバイトを U+FFFD に置き換えるので、それや制御文字を含むパスは比べない
  | need(.path == null or (.path | is_text and all(explode[]; . >= 32 and . != 127 and . != 65533)))
  | need(.rename == null or (.rename | is_text))
  | need(.path != null or .source != null)
  | need((.features | type) == "array" and all(.features[]; is_text))
  | {name, path, features, alias: (.rename // .name),
     kind: (if .kind == null or .kind == "build" then "hard"
            elif .kind == "dev" then "dev"
            else stop("metadata-invalid") end)};

def required_features: if has("required-features") then .["required-features"] else [] end;

# member 1 件を {name, dir, deps, sources, enables, requires} にする。dir はルートからの相対（ルート自身は空）。enables は
# [features] の値の `依存/feature` と `依存?/feature` が、requires は target の required-features の `依存/feature` が指す
# 依存（alias）
def member:
  need(type == "object" and (.name | is_text) and (.id | is_text) and (.manifest_path | is_text))
  | need((.dependencies | type) == "array" and (.targets | type) == "array")
  | need(all(.targets[]; type == "object" and (.src_path | is_text)
      and (required_features | type == "array" and all(.[]; is_text))))
  | need((.features | type) == "object" and all(.features[]; type == "array" and all(.[]; is_text)))
  | (.manifest_path | relative) as $manifest
  | need($manifest != null and ($manifest | test("(\\A|/)Cargo\\.toml\\z")))
  | {
      name,
      dir: ($manifest | parent),
      deps: [.dependencies[] | dependency],
      sources: [.targets[].src_path],
      enables: [.features[][] | select(contains("/")) | split("/")[0] | rtrimstr("?")],
      requires: [.targets[] | required_features | .[] | select(contains("/")) | split("/")[0]]
    }
  | need((.enables + .requires) - [.deps[].alias] == []);

# Cargo.lock の [[package]] を {name, deps} にする。cargo が書く形（v1〜v4）だけを許し、それ以外の行が 1 行でもあれば
# 使わない（TOML として正しくても、読み落とした辺の先を落とすため）。`[` で始まる行で区切り、区切りごとに全体を
# 1 つの正規表現と照合する。文字列の中のエスケープと制御文字、UTF-8 として読めないバイト（U+FFFD）も許さない
def lock_char: "[^\"\\\\\\x00-\\x1f\\x7f\ufffd]";
def lock_word: "[^\"\\\\ \\x00-\\x1f\\x7f\ufffd]";
def lock_id: "\(lock_word)+(?: \(lock_word)+(?: \\(\(lock_char)+\\))?)?";
def lock_entry($header):
  "\\A\\[\($header)\\]\\]\\nname = \"(?<name>\(lock_word)+)\"\\nversion = \"(?<version>\(lock_word)+)\"\\n"
  + "(?<source>source = \"\(lock_char)+\"\\n)?(?:checksum = \"\(lock_char)+\"\\n)?"
  + "(?:dependencies = \\[\\n(?<deps>(?: \"\(lock_id)\",\\n)+)\\]\\n|replace = \"(?<replace>\(lock_word)+) \(lock_char)+\"\\n)?\\n*\\z";
def locked_packages:
  need_lock(endswith("\n"))
  # 行末の CRLF は区切りごとに LF にする（全体の gsub は大きい Cargo.lock で極端に遅い）
  | [("\n" + .) | split("\n[")[] | . + "\n" | split("\r\n") | join("\n")]
  | need_lock(.[0] | test("\\A\\n(?:#[^\\x00-\\x1f\\x7f\ufffd]*\\n)*\\n*(?:version = [34]\\n+)?\\z"))
  | .[1:] as $sections
  # 並びは [[package]]、[[patch.unused]]、[metadata]（v1 の checksum）。後ろの 2 つに依存の辺は無い
  | need_lock([$sections[] | if startswith("[package]]\n") then "p"
                             elif startswith("[patch.unused]]\n") then "u"
                             elif startswith("metadata]\n") then "m"
                             else stop("lockfile-invalid") end] | join("") | test("\\Ap+u*m?\\z"))
  | need_lock(all($sections[] | select(startswith("[patch")); test(lock_entry("patch\\.unused"))))
  | need_lock(all($sections[] | select(startswith("metadata")); test("\\Ametadata\\]\\n(?:\"checksum \(lock_char)+\" = \"\(lock_char)+\"\\n)*\\n*\\z")))
  | [$sections[] | select(startswith("[package"))
      | [capture(lock_entry("package"))]
      | need_lock(length == 1) | .[0]
      | need_lock(.replace == null or .replace == .name)
      | {name, source, id: [.name, .version, .source], deps: [(.deps // "") | split("\n")[:-1][] | .[2:-2] | split(" ")[0]]}]
  | need_lock((map(.id) | unique | length) == length)
  | (reduce .[] as $p ({}; .[$p.name] = true)) as $names
  | need_lock(all(.[].deps[]; $names[.]));

def closure($rdeps):
  . as $set
  | ([$set[], ($set[] | $rdeps[.] // [] | .[])] | unique) as $next
  | if ($next | length) == ($set | length) then $next else $next | closure($rdeps) end;

# 増えなくなるまで、$unify で feature を増やしうる member を足し、required-features が `依存/feature` で指す member
# （$required）について、その member に依存しうるものすべて（$everyone。種類を問わない逆依存の閉包）を足す
def unify_closure($unify; $required; $everyone):
  closure($unify) as $set
  | ($set + ([$set[] | $required[.] // [] | .[]] | unique | closure($everyone)) | unique) as $next
  | if ($next | length) == ($set | length) then $set else $next | unify_closure($unify; $required; $everyone) end;

def graph:
  need(length == 1) | .[0]
  | need(type == "object" and .version == 1)
  | need((.packages | type) == "array" and (.workspace_members | type) == "array")
  | need((.packages | length) > 0)
  | .workspace_members as $ids
  | need(all(.packages[]; type == "object" and (.name | type) == "string"))
  # -p に渡せる名前だけにする。`\A` と `\z` を使う（`$` は末尾の改行の手前にも一致する）。先頭の - はオプションになる
  | if all(.packages[]; .name | test("\\A[A-Za-z0-9_][A-Za-z0-9_-]*\\z")) then . else stop("invalid-crate-name") end
  | need(([.packages[].id] | sort) == ($ids | sort))
  | [(.workspace_root | if . == $root then "" else relative end), ""] as $shared
  | need($shared[0] != null)
  | [.packages[] | member] as $members
  | (reduce $members[] as $m ({}; .[$m.dir] = $m)) as $by_dir
  | (reduce $members[] as $m ({}; .[$m.dir | ascii_downcase] = $m)) as $by_dir_folded
  | (reduce $members[] as $m ({}; .[$m.name] = $m.dir)) as $by_name
  | need(($by_dir | length) == ($members | length) and ($by_name | length) == ($members | length))

  # -p は名前だけで指すので、同じ名前のパッケージが他にあると（版違いの間接依存など）曖昧になり失敗する
  | ($lock | locked_packages) as $locked
  | (reduce $locked[] as $p ({}; .[$p.name] += 1)) as $seen
  | need_lock(all($members[]; $seen[.name] != null))
  | if all($members[]; $seen[.name] == 1) then . else stop("ambiguous-crate-name") end
  # source のあるものは member ではなく、member の載っていない古い Cargo.lock
  | need_lock(all($locked[]; .source == null or (.name as $n | $by_name | has($n) | not)))
  # 依存の名前が無い Cargo.lock は古く、cargo test が解決し直すので、その先の辺が分からない
  | need_lock(all($members[].deps[]; $seen[.name] != null))

  # 依存先は名前や別名（rename）ではなく path で member に対応づける。optional と target 別の依存も常に辺にする。
  # member でない依存先は名前の節点にする
  | [
      $members[] as $m | $m.deps[]
      | (if .path == null then null
         elif .path == $root then ""
         else .path | relative end) as $dir
      | (if $dir == null then null else $by_dir[$dir].name end) as $to
      | .name as $name
      | need($to == null or $to == $name)
      # member と同じ名前なのに member の path でないもの（差し替えられた member の可能性もある）
      | if $to == null and ($by_name | has($name)) then stop("ambiguous-crate-name") else . end
      | .alias as $alias
      | {from: $m.name, to: $name, kind, outside: ($to == null and .path != null), member: ($to != null),
         enables: ((.features | length) > 0 or any($m.enables[]; . == $alias)),
         required: any($m.requires[]; . == $alias)}
    ] as $edges

  # member でない path 依存の先は --no-deps に現れず、Cargo.lock が古ければそこから member へ戻る辺も見えない。
  # package の dir の外（別の member の中を含む）にある target と、member が持つパス（owner。ルートの package では
  # 自分の target のファイルとディレクトリの中だけ）にある symlink と submodule（$links）の先は、dir の対応づけでは
  # 変更が分からない。これらを持つ member は常に再テストする。持ち主の無い symlink（どの member にも属さないものと、
  # ルートの package の dir の中の共有の場所にあるもの）はどの crate も読みうるので、印が c なら全体実行にする
  | [$edges[] | select(.outside and .kind == "hard") | .from] as $opaque
  | [$edges[] | select(.outside and .kind == "dev") | .from] as $opaque_dev
  | [
      $members[] as $m
      | select(any($m.sources[]; relative as $p | $p == null or ($p | nearest_member($by_dir)).name != $m.name))
      | $m.name
    ] as $scattered
  | [$links | split("\n")[] | select(. != "")
      | (split("\t")[1:] | join("\t")) as $path
      | need(test("\\A[cs] (120000|160000) "))
      | {flag: .[:1], member: ($path | owner($by_dir; $shared)), nearest: ($path | nearest_member($by_dir)),
         folded: ($path | ascii_downcase | nearest_member($by_dir_folded))}
    ] as $link_recs
  # 大文字小文字を区別しない FS では、member の dir と綴りだけ違う位置も同じ member の中になる。区別して選んだ最も近い
  # member と違う member に当たるなら、読む crate が分からない
  | if any($link_recs[]; (.member == null and .flag == "c") or (.folded != null and .folded.dir != .nearest.dir))
    then stop("unowned-link") else . end
  | [$link_recs[] | .member // empty | .name] as $linked

  | [
      $changed | need(endswith("\n")) | .[:-1] | split("\n")[] | split("\t")
      | need(length == 2)
      | . as [$nearest, $path]
      | ($path | owner($by_dir; $shared)) as $m
      | if $m == null or $m.dir != $nearest then stop("unmapped-path") else $m.name end
    ] as $touched

  # 差し替え（[patch] など）や外の path 依存を経由して member に戻る辺は、Cargo.lock の member でないパッケージの
  # 依存に現れる。それらの節点も通して逆向きにたどり、最後に member だけを残す
  | (reduce ($edges[] | select(.kind == "hard")) as $e ({}; .[$e.to] += [$e.from])) as $direct
  | [$locked[] | select(.name as $n | $by_name | has($n) | not) | .name as $n | .deps[] | {from: $n, to: .}] as $foreign
  | (reduce $foreign[] as $e ($direct; .[$e.to] += [$e.from])) as $rdeps
  | ($touched + $opaque + $scattered + $linked | unique | closure($rdeps)) as $closure
  | (reduce $closure[] as $n ({}; .[$n] = true)) as $in_closure
  | [$edges[] | select(.kind == "dev" and $in_closure[.to]) | .from] as $dev_users
  | ($closure + $dev_users + $opaque_dev | unique | map(select(. as $n | $by_name | has($n)))) as $base

  # 範囲に入れた member 自身の feature の集合を --workspace のときと同じにする（違うと、その member の cfg(feature) と
  # required-features のテストが外れる）。member の feature を増やせるのは、その依存の宣言の features と、依存する側の
  # [features] の `依存/feature`、feature の分からない member でないパッケージの依存だけなので、それらの持ち主を足す。
  # 足した member の feature も同じでなければならない（`依存/feature` が有効かどうかが決まる）ので、増えなくなるまで
  # 繰り返す。default は -p で選んだ member では必ず有効なので（--no-default-features を付けない限り）、default-features
  # の違いは見ない。足した member は変わっていないので、その逆依存と dev の利用者は足さない。
  # required-features が `依存/feature` を指す target は、依存先の feature でも外れる。依存先が build 依存のとき、cargo は
  # その feature をホスト向けの組で見るので（resolver 2 以降はターゲット向けと別に統合する）、-p で選んでも default が
  # 有効になるとは限らない。そのため依存先の member と、それに依存しうる member すべて（種類を問わない逆依存の閉包）を
  # 足して、依存先の両方の組を --workspace と同じにする（member でない依存先の feature は分からないので全体実行にする）
  | (reduce ($edges[] | select(if .member then .enables else true end)) as $e ({}; .[$e.to] += [$e.from])) as $enablers
  | (reduce $foreign[] as $e ($enablers; .[$e.to] += [$e.from])) as $unify
  | (reduce ($edges[] | select(.required and .member)) as $e ({}; .[$e.from] += [$e.to])) as $required
  | (reduce ($edges[] | select(.member)) as $e ($unify; .[$e.to] += [$e.from])) as $everyone
  | ($base | unify_closure($unify; $required; $everyone) | map(select(. as $n | $by_name | has($n)))) as $affected
  | if any($edges[] | select(.required and (.member | not)); .from as $n | any($affected[]; . == $n))
    then stop("external-required-feature") else . end

  | ($affected | length) as $count
  | ($members | length) as $total
  | if $count * 100 >= $max * $total
    then "max-percent|\($count)|\($total)|"
    else "scoped|\($count)|\($total)|\($affected | map("-p " + .) | join(" "))"
    end;

try graph catch (if type == "object" and has("reason") then "\(.reason)|||" else "metadata-invalid|||" end)
