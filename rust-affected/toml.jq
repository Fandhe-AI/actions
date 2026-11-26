# Cargo.toml と cargo の設定のうち、判定に要る部分を読む。affected.sh から次の形で呼ぶ。
#   jq -n -r --rawfile text <ファイル> --arg kind manifest|config --arg base <設定の相対パスの基準> --arg root <ルート>
#     --arg mark <終端の印> -f toml.jq
#   出力  1 行目は override・unknown・ok。ok のときは続けて、設定が指すリポジトリの中のパス（1 行 1 件）と終端の印
# TOML の部分集合（注釈・見出し・ドット付きキー・文字列・配列・インラインテーブル・その他の値）だけを読み、それ以外の
# 書き方（複数行文字列・キーのエスケープ・BOM・UTF-8 として読めないバイトなど）は unknown（全体実行）にする。
# jq 1.6 で動く機能だけを使う。

def fail: error("unknown");

# 文字の列を字句に分ける。字句は {t: 種類, v: 値}。種類は nl・[・]・{・}・=・,・str・bare。
# 行ごとに 1 つの正規表現で先頭から順に切り出し、字句の間に隙間（どの字句にも当たらない文字）があれば読めない書き方に
# する。jq の match は長い文字列で遅いので、行に分けてから切り出し、4096 文字を超える行は読まない。
# 複数行の文字列は行をまたいで追い、中身は使わない（キーには書けず、値として使うときは esc と同じく判定しない）
def ml_body($q): if $q == "\"" then "(?:[^\"\\\\]|\\\\[\\s\\S]|\\\\$|\"(?!\"\"))*" else "(?:[^']|'(?!''))*" end;
def line_tokens:
  [match("(?<ws>[ \\t]+)|(?<com>#.*$)"
      + "|(?<mlb>\"\"\"" + ml_body("\"") + "\"{3,5})|(?<mlbo>\"\"\"" + ml_body("\"") + "$)"
      + "|(?<mll>'''" + ml_body("'") + "'{3,5})|(?<mllo>'''" + ml_body("'") + "$)"
      + "|(?<bas>\"(?:[^\"\\\\]|\\\\.)*\")|(?<lit>'[^']*')"
      + "|(?<pun>[\\[\\]{}=,])|(?<bare>[A-Za-z0-9_+\\-:.]+)"; "g")];
def tokens:
  split("\n")
  | (length - 1) as $last
  | [foreach (to_entries[]) as $e ({ml: null};
      ($e.value | if endswith("\r") then .[:-1] else . end) as $line
      | if ($line | length) > 4096 then fail else . end
      # 複数行の文字列の中なら、閉じる引用符までを飛ばす
      | (if .ml == null then {rest: $line, ml: null}
         else .ml as $q
           | ($line | [match("\\A" + ml_body($q) + (if $q == "\"" then "\"{3,5}" else "'{3,5}" end))]) as $close
           | if $close == [] then {rest: "", ml: .ml} else {rest: $line[$close[0].length:], ml: null} end
         end)
      | .rest as $rest
      | ($rest | line_tokens) as $m
      | (reduce $m[] as $x (0; if . == $x.offset then . + $x.length else fail end)) as $covered
      | if $covered != ($rest | length) then fail else . end
      | .out = [$m[]
          | (.captures | map(select(.string != null)) | .[0]) as $c
          | if $c.name == "ws" or $c.name == "com" then empty
            elif $c.name == "mlb" or $c.name == "mll" or $c.name == "mlbo" or $c.name == "mllo" then {t: "str", v: "", esc: true}
            elif $c.name == "bas" then {t: "str", v: $c.string[1:-1], esc: ($c.string | test("\\\\"))}
            elif $c.name == "lit" then {t: "str", v: $c.string[1:-1], esc: false}
            elif $c.name == "pun" then {t: $c.string}
            else {t: "bare", v: $c.string} end]
      | (if ($m | length) > 0 and ($m[-1].captures | map(select(.string != null)) | .[0].name | IN("mlbo", "mllo"))
         then .ml = ($m[-1].captures | map(select(.string != null)) | .[0].string[:1]) else . end)
      # 閉じていない複数行の文字列で終わる行は、字句の区切りの改行を出さない（文字列の中の改行）
      | .nl = (.ml == null)
      | if $e.key == $last and .ml != null then fail else . end;
      (.out[]), (if .nl and $e.key != $last then {t: "nl"} else empty end))]
  | . + [{t: "nl"}];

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

# 値を読む。.path に値の置き場所、emit で {path, str?, bare?} を足す。配列とインラインテーブルは、要素の間に `,` を
# 求める（改行と注釈は配列の中と、TOML 1.1 のインラインテーブルの中で許す）。裸の値は真偽・数・日時の形だけ
# 読んだものを .cur に足し、256 件ごとに .chunks へ移す（1 つの配列に足し続けると、足すたびに写しができて遅い）
def emit($r): .cur += [$r] | if (.cur | length) >= 256 then .chunks += [.cur] | .cur = [] else . end;
def skip_nl: until(.toks[.i].t != "nl"; .i += 1);
def bare_value:
  test("\\A([+-]?(inf|nan|[0-9][0-9_]*(\\.[0-9][0-9_]*)?([eE][+-]?[0-9][0-9_]*)?|0x[0-9A-Fa-f_]+|0o[0-7_]+|0b[01_]+)|true|false|[0-9]{4}-[0-9]{2}-[0-9]{2}([Tt][0-9]{2}:[0-9]{2}(:[0-9]{2}(\\.[0-9]+)?)?([Zz]|[+-][0-9]{2}:[0-9]{2})?)?|[0-9]{2}:[0-9]{2}(:[0-9]{2}(\\.[0-9]+)?)?)\\z");
def read_value:
  .toks[.i] as $v
  | if $v.t == "str" then emit({path: .path, str: $v.v, esc: $v.esc, arr: (.arr_pos != null), idx: .arr_pos}) | .i += 1
    elif $v.t == "bare" then
      (if $v.v | bare_value then . else fail end) | emit({path: .path, bare: $v.v}) | .i += 1
    elif $v.t == "[" then
      # 配列の中の値には要素の位置を付ける（引数つきのプログラムは、配列なら要素の境界を保ち、先頭がプログラム）
      .i += 1 | .arr_stack += [.arr_pos] | .arr_pos = 0 | skip_nl
      | until(.toks[.i].t == "]";
          read_value | .arr_pos += 1 | skip_nl
          | if .toks[.i].t == "," then .i += 1 | skip_nl elif .toks[.i].t == "]" then . else fail end)
      | .i += 1 | .arr_pos = .arr_stack[-1] | .arr_stack = .arr_stack[:-1]
    elif $v.t == "{" then
      .i += 1 | .path as $base | skip_nl
      | until(.toks[.i].t == "}";
          read_key("=") | (if $kind == "config" and any(.key_esc[]; .) then fail else . end)
          | .path = $base + .key | emit({path: .path}) | .i += 1
          | read_value | .path = $base | skip_nl
          | if .toks[.i].t == "," then .i += 1 | skip_nl elif .toks[.i].t == "}" then . else fail end)
      | .i += 1
    else fail end;

def parse:
  {toks: tokens, i: 0, table: [], cur: [], chunks: [], arr_pos: null, arr_stack: []}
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
          | .table = .key | emit({path: .key})
        else
          read_key("=")
          | (if (.table == [] and .key_esc[0]) or ($kind == "config" and any(.key_esc[]; .)) then fail else . end)
          | .i += 1 | .path = .table + .key | emit({path: .path}) | read_value
          | (if .toks[.i].t == "nl" then . else fail end)
        end)
  | [.chunks[][], .cur[]];

# パスを基準のディレクトリにつないだ絶対パスにする（.. と symlink は affected.sh が作業ツリー上でたどって解く）。
# ASCII の表示できる文字以外を含むものは、大文字小文字を区別しない FS で別の名前に畳み込まれうるので判定しない
def resolve($base):
  if test("[^ -~]") then fail else . end
  | if startswith("/") then . else $base + "/" + . end;

# cargo の「引数つきのプログラム」（runner・credential-provider・credential-alias）が指すファイル。文字列は空白で分けた
# 各語、配列は各要素をそのまま見る（cargo は配列の要素を分けずに渡す。runner は cargo 1.100 で確認）。
# global-credential-providers は要素の 1 つずつが文字列形式のプログラム（cargo の文書による。実際の cargo では未確認）
# なので、要素ごとに分ける（$split_elements）。分けない場合にも備え、空白を含む要素は全体もパスとして見る。
# 先頭（プログラム）は設定の場所を基準に解く。引数はそのまま渡され、基準は実行するときの作業ディレクトリ（テストは
# crate ごとに違う）なので、絶対パスだけを解き、/ を含む相対パスは判定しない（/ を含まない語はファイルとみなさない）
def program_refs($split_elements):
  def args: .[] | if startswith("/") then resolve($base) elif test("/") then fail else empty end;
  if .str == null then empty
  elif .arr and ($split_elements | not) then
    if .idx == 0 then (if (.str | test("/")) then .str | resolve($base) else empty end) else [.str] | args end
  else
    (if $split_elements and (.str | test("/") and test("[ \t]")) then .str | resolve($base) else empty end),
    ([.str | splits("[ \t]+") | select(. != "")]
      | (.[0] // "" | if test("/") then resolve($base) else empty end), (.[1:] | args))
  end;
def program_refs: program_refs(false);

# URL の形。{file: パス}（file の URL。scheme の前に sparse+ などが付いてもよい）、{external: true}（他の scheme）、
# {plain: true}（URL でない）。URL の解析は前後の空白と途中のタブ・改行を除き、file の URL の \ を / として扱い、
# パーセントエンコードを解く（cargo はその後のパスを読む）。生の文字列と読む場所がずれないよう、ASCII の表示できる
# 文字以外を含む値と、file の URL のパスに英数字と ._/+@- 以外（ホスト部・% エンコード・クエリ・フラグメント・\ など）を
# 含むものは判定しない。URL の . と .. の扱い（空のセグメントの後の .. は空のセグメントを打ち消す）はファイルのパスと
# 違うので、パスは空・.・.. のセグメントを含まないもの（末尾の / だけは許す）に限る
def url_form:
  if test("[^!-~]") then fail else . end
  | ascii_downcase as $l
  | if ($l | test("\\A([a-z][a-z0-9.-]*\\+)*file:")) then
      .[(($l | index("file:")) + 5):] as $rest
      | if ($rest | startswith("//") | not) or ($rest[2:] | startswith("/") | not) or ($rest | test("[^A-Za-z0-9._/+@-]"))
          or ($rest[2:] | split("/") | .[1:] as $seg | any($seg[:-1][]; . == "" or . == "." or . == "..")
            or $seg[-1] == "." or $seg[-1] == "..")
        then fail
        else {file: $rest[2:]} end
    elif ($l | test("\\A[a-z][a-z0-9.+-]*:")) then {external: true}
    else {plain: true} end;

# URL を受け取るキーの値が指すファイル。file の URL はそのパス、他の scheme は無し、URL でないもので / を含むものは
# パスとして見る
def url_refs:
  (.str | url_form) as $u
  | if $u.file then $u.file | resolve($base)
    elif $u.external then empty
    elif (.str | test("/")) then .str | resolve($base)
    else empty end;

def flag_like: test("/|@|\\\\") or startswith("-L") or test("link-arg|linker=");

# 設定の 1 件が指すファイル（絶対パス）を返す。指す先を読む表はこの分岐だけで決め、どの分岐にも当たらない表は
# not-a-reference-table のエラーにする（config_refs がそれで「指す先を読まない表」と判断する）
def table_refs($recs):
  .path as $p
  | ($p | length) as $len
  | if $p[0] == "unstable" then fail
    elif ($p[0] == "target" or $p[0] == "host") then
      (if $p[0] == "target" then $p[2] else (if $len >= 3 then $p[2] else $p[1] end) end) as $k
      | if $k == null then empty
        # linker は空白で分けない（文字列全体が実行ファイルのパス）。runner は空白で分け、先頭が実行ファイルで残りが引数
        elif $k == "linker" then
          if .str == null then empty elif (.str | test("/")) then .str | resolve($base) else empty end
        elif $k == "runner" then
          program_refs
        elif $k == "rustflags" or $k == "rustdocflags" then
          if .str == null then empty elif (.str | flag_like) then fail else empty end
        else fail end
    elif $p[0] == "build" then
      # rustc・rustc-wrapper・rustc-workspace-wrapper・rustdoc は空白で分けない（cargo 1.100 で確認）
      if ($p[1] | IN("rustc", "rustc-wrapper", "rustc-workspace-wrapper", "rustdoc")) then
        if .str == null then empty elif (.str | test("/")) then .str | resolve($base) else empty end
      elif $p[1] == "target" then
        if .str == null then empty
        elif (.str | test("/|\\.json$")) then (.str | resolve($base)), (.str | resolve($root)) else empty end
      elif ($p[1] | IN("rustflags", "rustdocflags")) then
        if .str == null then empty elif (.str | flag_like) then fail else empty end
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
    # 依存の取得元と認証のプログラム、TLS の証明書。テストのビルドが読む依存の中身や、取得の手順を変えうる
    # URL を受け取るキー（[source] の registry・git、[registries]・[registry] の index）だけを URL として読む。
    # replace-with（ソース名）・branch・tag・rev・token・protocol・default などは名前か値で、ファイルを指さない
    # （replace-with が指すソースの directory などは、そのソースの表を読むときに見る。表はすべて読む）
    elif $p[0] == "source" then
      if .str == null then empty
      elif ($p[-1] | IN("directory", "local-registry")) then .str | resolve($base)
      elif ($p[-1] | IN("registry", "git")) then url_refs
      else empty end
    elif $p[0] == "registries" or $p[0] == "registry" then
      if .str == null then empty
      elif $p[-1] == "credential-provider" then program_refs
      elif $p[-1] == "global-credential-providers" then program_refs(true)
      elif $p[-1] == "index" then url_refs
      else empty end
    elif $p[0] == "credential-alias" then
      program_refs
    elif $p[0] == "http" then
      if .str != null and ($p[-1] | IN("cainfo", "proxy-cainfo")) then .str | resolve($base) else empty end
    else error("not-a-reference-table") end;

# 指す先を読む表（table_refs が扱う表）の文字列は、エスケープを解かないので、エスケープを含めば判定しない。
# 扱う表かどうかは、同じ表のキーだけの記録で table_refs を試して決める（表の一覧を別に持たない）
def config_refs($recs):
  $recs[]
  | (try ({path: .path} | [table_refs($recs)] | true)
     catch (if . == "not-a-reference-table" then false else true end)) as $handled
  | if ($handled | not) then empty
    elif .esc and has("str") then fail
    else table_refs($recs) end;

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
