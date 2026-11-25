# 再テストする crate を求める。affected.sh から次の形で呼ぶ。
#   入力      `cargo metadata --no-deps --format-version 1` の出力を -s で読んだ配列（要素は 1 つ）
#   $root     リポジトリのルートの絶対パス
#   $max      全体実行にする割合（%）
#   $changed  「最も近い Cargo.toml のあるディレクトリ<TAB>変更ファイル」の行（ルートからの相対。ルートは空）
#   出力      「理由|再テストする crate の数|member の数|scope」の 1 行。scope が空なら全体実行
# 想定した形と違うものはすべて全体実行にする。jq 1.6 で動く機能だけを使う。

def stop($reason): error({reason: $reason});
def need(cond): if cond then . else stop("metadata-invalid") end;
def is_text: type == "string" and length > 0;
def has_dots: test("(\\A|/)\\.{0,2}(/|\\z)");

# ルートからの相対パス。ルートの外と、正規化されていないパス（`.`・`..`・空のセグメント）は null
def relative: if startswith($root + "/") then .[($root | length) + 1:] | if has_dots then null else . end else null end;

# パスを含む member（$by_dir の値）のうち、dir が最も長いもの。セグメント単位で比べる
def owner($by_dir):
  split("/") as $seg
  | [range(($seg | length) - 1; -1; -1) as $n | $by_dir[$seg[:$n] | join("/")] // empty][0];

# 依存 1 件を {name, kind, path} にする。kind は hard（normal / build）か dev
def dependency:
  need(type == "object" and (.name | is_text) and has("kind") and has("source"))
  | need(.source == null or (.source | is_text))
  | need(.path == null or (.path | is_text))
  | need(.path != null or .source != null)
  | {name, path, kind: (if .kind == null or .kind == "build" then "hard"
                        elif .kind == "dev" then "dev"
                        else stop("metadata-invalid") end)};

# member 1 件を {name, dir, deps, sources} にする。dir はルートからの相対（ルート自身は空）
def member:
  need(type == "object" and (.name | is_text) and (.id | is_text) and (.manifest_path | is_text))
  | need((.dependencies | type) == "array" and (.targets | type) == "array")
  | need(all(.targets[]; type == "object" and (.src_path | is_text)))
  | (.manifest_path | relative) as $manifest
  | need($manifest != null and ($manifest | test("(\\A|/)Cargo\\.toml\\z")))
  | {
      name,
      dir: ($manifest | if . == "Cargo.toml" then "" else .[:-11] end),
      deps: [.dependencies[] | dependency],
      sources: [.targets[].src_path]
    };

def closure($rdeps):
  . as $set
  | ([$set[], ($set[] | $rdeps[.] // [] | .[])] | unique) as $next
  | if ($next | length) == ($set | length) then $next else $next | closure($rdeps) end;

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
  | [.packages[] | member] as $members
  | (reduce $members[] as $m ({}; .[$m.dir] = $m.name)) as $by_dir
  | (reduce $members[] as $m ({}; .[$m.name] = $m.dir)) as $by_name
  | need(($by_dir | length) == ($members | length) and ($by_name | length) == ($members | length))

  # 依存先は名前や別名（rename）ではなく path で member に対応づける。optional と target 別の依存も常に辺にする
  | [
      $members[] as $m | $m.deps[]
      | (if .path == null then null
         elif .path == $root then ""
         else .path | relative end) as $dir
      | (if $dir == null then null else $by_dir[$dir] end) as $to
      | .name as $name
      | need($to == null or $to == $name)
      # member と同じ名前の別のパッケージがあると -p が曖昧になり、差し替えられた member の可能性も残る
      | if $to == null and ($by_name | has($name)) then stop("ambiguous-crate-name") else . end
      | {from: $m.name, to: $to, kind, local: (.path != null)}
    ] as $edges

  # member でない path 依存の先は --no-deps に現れず、そこから member へ戻る依存がありうる。package の dir の外
  # （別の member の中を含む）にある target の変更も、dir の対応づけでは分からない。どちらも常に再テストする
  | [$edges[] | select(.to == null and .local and .kind == "hard") | .from] as $opaque
  | [$edges[] | select(.to == null and .local and .kind == "dev") | .from] as $opaque_dev
  | [
      $members[] as $m
      | select(any($m.sources[]; relative as $p | $p == null or ($p | owner($by_dir)) != $m.name))
      | $m.name
    ] as $scattered

  | [
      $changed | need(endswith("\n")) | .[:-1] | split("\n")[] | split("\t")
      | need(length == 2)
      | . as [$nearest, $path]
      | ($path | owner($by_dir)) as $name
      | if $name == null or $by_name[$name] != $nearest then stop("unmapped-path") else $name end
    ] as $touched

  | (reduce ($edges[] | select(.to != null and .kind == "hard")) as $e ({}; .[$e.to] += [$e.from])) as $rdeps
  | ($touched + $opaque + $scattered | unique | closure($rdeps)) as $closure
  | (reduce $closure[] as $n ({}; .[$n] = true)) as $in_closure
  | [$edges[] | select(.to != null and .kind == "dev" and $in_closure[.to]) | .from] as $dev_users
  | ($closure + $dev_users + $opaque_dev | unique) as $affected

  | ($affected | length) as $count
  | ($members | length) as $total
  | if $count * 100 >= $max * $total
    then "max-percent|\($count)|\($total)|"
    else "scoped|\($count)|\($total)|\($affected | map("-p " + .) | join(" "))"
    end;

try graph catch (if type == "object" and has("reason") then "\(.reason)|||" else "metadata-invalid|||" end)
