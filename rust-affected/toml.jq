# Cargo.toml と cargo の設定のうち、判定に要る部分を読む。affected.sh から次の形で呼ぶ。
#   jq -n -r --rawfile text <ファイル> --arg kind manifest|config --arg base <設定の相対パスの基準> --arg root <ルート>
#     --arg mark <終端の印> -f toml.jq
#   出力  1 行目は override・unknown・ok。ok のときは続けて、設定が指すリポジトリの中のパス（1 行 1 件）と終端の印
# TOML の部分集合（注釈・見出し・ドット付きキー・文字列・配列・インラインテーブル・その他の値）だけを読み、それ以外の
# 書き方（複数行文字列・キーのエスケープ・BOM・UTF-8 として読めないバイトなど）は unknown（全体実行）にする。
# jq 1.6 で動く機能だけを使う。

def fail: error("unknown");

# 文字の列を字句に分ける。字句は {t: 種類, v: 値}。種類は nl・[・]・{・}・=・,・str・bare
def tokens:
  explode as $c
  | ($c | length) as $n
  | def bare_char: (. >= 48 and . <= 57) or (. >= 65 and . <= 90) or (. >= 97 and . <= 122)
      or . == 95 or . == 45 or . == 43 or . == 58 or . == 46;
    {i: 0, out: []}
  | until(.i >= $n;
      $c[.i] as $ch
      | if $ch == 10 then .out += [{t: "nl"}] | .i += 1
        elif $ch == 13 then (if $c[.i + 1] == 10 then .i += 1 else fail end)
        elif $ch == 32 or $ch == 9 then .i += 1
        elif $ch == 35 then until(.i >= $n or $c[.i] == 10; .i += 1)
        elif ($ch == 34 or $ch == 39) and $c[.i + 1] == $ch and $c[.i + 2] == $ch then
          # 複数行の文字列。中身は使わない（キーには書けない。値として使うときは esc と同じく判定しない）
          .i += 3
          | until(.i >= $n or ($c[.i] == $ch and $c[.i + 1] == $ch and $c[.i + 2] == $ch);
              if $ch == 34 and $c[.i] == 92 then .i += 2 else .i += 1 end)
          | if .i >= $n then fail else . end
          | .i += 3
          # 閉じる引用符の直前に、中身の引用符が 2 つまで続いてよい
          | if $c[.i] == $ch then .i += 1 else . end
          | if $c[.i] == $ch then .i += 1 else . end
          | .out += [{t: "str", v: "", esc: true}]
        elif $ch == 34 or $ch == 39 then
          .i += 1 | .s = [] | .esc = false
          | until(.i >= $n or $c[.i] == $ch or $c[.i] == 10;
              if $ch == 34 and $c[.i] == 92 then .esc = true | .s += [$c[.i], $c[.i + 1] // 0] | .i += 2
              else .s += [$c[.i]] | .i += 1 end)
          | if .i >= $n or $c[.i] == 10 then fail else . end
          | .out += [{t: "str", v: (.s | implode), esc: .esc}] | .i += 1
        elif [91, 93, 123, 125, 61, 44] | index([$ch]) then .out += [{t: ([$ch] | implode)}] | .i += 1
        elif ($ch | bare_char) then
          .s = [] | until(.i >= $n or ($c[.i] | bare_char | not); .s += [$c[.i]] | .i += 1)
          | .out += [{t: "bare", v: (.s | implode)}]
        else fail end)
  | .out + [{t: "nl"}];

# キー（ドット付き）を読む。.i から読み、.key に要素の配列を入れる。止まる字句は $stop。エスケープを含む要素は
# 中身を解かないので、.key_esc（要素ごとの真偽）で印を付け、使う側が判定に使わない（全体実行にする）
def read_key($stop):
  .key = [] | .key_esc = [] | .dot = true
  | until(.toks[.i].t == $stop;
      .toks[.i] as $k
      | if $k.t == "str" then
          (if .dot | not then fail else . end) | .key += [$k.v] | .key_esc += [$k.esc] | .dot = false | .i += 1
        elif $k.t == "bare" then
          # ドットを含む裸の字句は、ドットで分けて要素とドットに戻す
          ($k.v | split(".")) as $parts
          | reduce range(0; $parts | length) as $j (.;
              if $j > 0 then (if .dot then fail else . end) | .dot = true else . end
              | if $parts[$j] == "" then . else (if .dot | not then fail else . end) | .key += [$parts[$j]] | .key_esc += [false] | .dot = false end)
          | .i += 1
        else fail end)
  | if .dot or (.key | length) == 0 then fail else . end;

# 値を読む。.path に値の置き場所、.recs に {path, str?, bare?} を足す。配列とインラインテーブルは、要素の間に `,` を
# 求める（改行と注釈は配列の中と、TOML 1.1 のインラインテーブルの中で許す）。裸の値は真偽・数・日時の形だけ
def skip_nl: until(.toks[.i].t != "nl"; .i += 1);
def bare_value:
  test("\\A([+-]?(inf|nan|[0-9][0-9_]*(\\.[0-9][0-9_]*)?([eE][+-]?[0-9][0-9_]*)?|0x[0-9A-Fa-f_]+|0o[0-7_]+|0b[01_]+)|true|false|[0-9]{4}-[0-9]{2}-[0-9]{2}([Tt][0-9]{2}:[0-9]{2}(:[0-9]{2}(\\.[0-9]+)?)?([Zz]|[+-][0-9]{2}:[0-9]{2})?)?|[0-9]{2}:[0-9]{2}(:[0-9]{2}(\\.[0-9]+)?)?)\\z");
def read_value:
  .toks[.i] as $v
  | if $v.t == "str" then .recs += [{path: .path, str: $v.v, esc: $v.esc}] | .i += 1
    elif $v.t == "bare" then
      (if $v.v | bare_value then . else fail end) | .recs += [{path: .path, bare: $v.v}] | .i += 1
    elif $v.t == "[" then
      .i += 1 | skip_nl
      | until(.toks[.i].t == "]";
          read_value | skip_nl
          | if .toks[.i].t == "," then .i += 1 | skip_nl elif .toks[.i].t == "]" then . else fail end)
      | .i += 1
    elif $v.t == "{" then
      .i += 1 | .path as $base | skip_nl
      | until(.toks[.i].t == "}";
          read_key("=") | (if $kind == "config" and any(.key_esc[]; .) then fail else . end)
          | .path = $base + .key | .recs += [{path: .path}] | .i += 1
          | read_value | .path = $base | skip_nl
          | if .toks[.i].t == "," then .i += 1 | skip_nl elif .toks[.i].t == "}" then . else fail end)
      | .i += 1
    else fail end;

def parse:
  {toks: tokens, i: 0, table: [], recs: []}
  | (.toks | length) as $n
  | until(.i >= $n;
      .toks[.i] as $t
      | if $t.t == "nl" then .i += 1
        elif $t.t == "[" then
          .i += 1
          | (if .toks[.i].t == "[" then .i += 1 | .arr = true else .arr = false end)
          | read_key("]") | .i += 1
          # 先頭の要素（差し替えのキー）か、設定ではどの要素でも、エスケープを含めば判定できない
          | (if .key_esc[0] or ($kind == "config" and any(.key_esc[]; .)) then fail else . end)
          | (if .arr then (if .toks[.i].t == "]" then .i += 1 else fail end) else . end)
          | (if .toks[.i].t == "nl" then . else fail end)
          | .table = .key | .recs += [{path: .key}]
        else
          read_key("=")
          | (if (.table == [] and .key_esc[0]) or ($kind == "config" and any(.key_esc[]; .)) then fail else . end)
          | .i += 1 | .path = .table + .key | .recs += [{path: .path}] | read_value
          | (if .toks[.i].t == "nl" then . else fail end)
        end)
  | .recs;

# パスを基準のディレクトリから字句的に解決し、リポジトリの中ならルートからの相対パスを返す（外なら空）
def resolve($base):
  (if startswith("/") then . else $base + "/" + . end)
  | reduce (split("/")[] | select(. != "" and . != ".")) as $s ([];
      if $s == ".." then .[:-1] else . + [$s] end)
  | "/" + join("/")
  | if startswith($root + "/") then .[($root | length) + 1:] elif . == $root then fail else empty end
  | if test("[\u0000-\u001f\u007f\ufffd]") then fail else . end;

def flag_like: test("/|@|\\\\") or startswith("-L") or test("link-arg|linker=");

def config_refs($recs):
  $recs[]
  | .path as $p
  | ($p | length) as $len
  | if $p[0] == "unstable" then fail
    elif ($p[0] == "target" or $p[0] == "host") then
      (if $p[0] == "target" then $p[2] else (if $len >= 3 then $p[2] else $p[1] end) end) as $k
      | if $k == null then empty
        elif $k == "linker" or $k == "runner" then
          if .esc then fail elif .str == null then empty
          elif (.str | test("/")) then .str | resolve($base) else empty end
        elif $k == "rustflags" or $k == "rustdocflags" then
          if .esc then fail elif .str == null then empty elif (.str | flag_like) then fail else empty end
        else fail end
    elif $p[0] == "build" then
      if ($p[1] | IN("rustc", "rustc-wrapper", "rustc-workspace-wrapper", "rustdoc")) then
        if .esc then fail elif .str == null then empty
        elif (.str | test("/")) then .str | resolve($base) else empty end
      elif $p[1] == "target" then
        if .esc then fail elif .str == null then empty
        elif (.str | test("/|\\.json$")) then (.str | resolve($base)), (.str | resolve($root)) else empty end
      elif ($p[1] | IN("rustflags", "rustdocflags")) then
        if .esc then fail elif .str == null then empty elif (.str | flag_like) then fail else empty end
      else empty end
    elif $p[0] == "env" then
      # { value, relative = true } の value は .cargo の親からの相対パス。relative でない値がパスに見えるときは、
      # 基準（ビルドの作業ディレクトリ）が分からないので判定しない
      (.path[:2]) as $name
      | (any($recs[]; .path == $name + ["relative"] and .bare == "true")) as $relative
      | (any($recs[]; .path == $name + ["relative"] and (has("str") or (has("bare") and .bare != "true" and .bare != "false")))) as $odd
      | if .esc or $odd then fail
        elif $len == 3 and $p[2] == "relative" then
          (if $relative and (any($recs[]; .path == $name + ["value"] and .str != null) | not) then fail else empty end)
        elif .str == null then empty
        elif $relative and $len == 3 and $p[2] == "value" then .str | resolve($base)
        elif (.str | test("/|\\\\")) then fail
        else empty end
    else empty end;

def check:
  try (
    ($text | if test("\ufffd|\ufeff") then fail else . end | parse) as $recs
    | if $kind == "manifest" then
        if any($recs[]; .path[0] | IN("patch", "replace")) then "override" else "ok", $mark end
      else
        if any($recs[]; .path[0] | IN("patch", "paths", "include")) then "override"
        else ([config_refs($recs)] | unique) as $refs | "ok", $refs[], $mark end
      end
  ) catch "unknown";

check
