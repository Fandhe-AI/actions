#!/usr/bin/env bash
# 監視する workflow の BRANCH（既定は main）の最新の push run が赤なら open な Issue を 1 件、緑なら 0 件にする。
# 「観測 → 判定 → 書き込み 1 件」を、観測した状態が目標を満たすまで繰り返す。書き込みの成否は、次の周の観測で決める。
# 赤か緑かの判定に使うのは最新の run だけで、起動元の run は、監視対象の完了イベントであることと、取得した値が
# 古くないことの確認に使う。確かめられないときは失敗し、それより後の書き込みをしない。
# bash 3.2 互換。外部コマンドは gh と基本コマンドだけ。gh の出力はログに出さない
# （workflow 名などの外部由来の値が workflow command として解釈されないようにする）。
#
# 起動: bash -p（action.yml）。入力（環境変数）: action.yml の env:。出力（$GITHUB_OUTPUT）: result
set -euo pipefail

# 固定の文だけを渡す（外部由来の値を混ぜない）
die() {
  echo "::error::main-red-issue: $1"
  exit 1
}

# -p は、環境変数で渡された関数（組み込みの差し替えを含む）・SHELLOPTS・BASHOPTS・BASH_ENV を取り込ませない
[[ "$-" == *p* ]] || die "bash -p で起動する"
# runner に残った設定（GH_HOST・GH_ENTERPRISE_TOKEN・GITHUB_TOKEN・GH_DEBUG・GH_FORCE_TTY・PAGER など）で gh の接続先・
# 資格情報・出力が変わらないよう、子プロセスに渡す変数を許可リストに絞る（この script からは値を参照できる）。
# 変数名にならない名前の環境変数は bash では外せないので残りうるが、gh は読まない
for variable in $(compgen -e); do
  [[ "${variable}" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || continue
  case "${variable}" in
    PATH | HOME | USERPROFILE | SYSTEMROOT | SystemRoot | WINDIR | TMPDIR | TEMP | TMP | GH_TOKEN | GH_REPO) ;;
    HTTP_PROXY | HTTPS_PROXY | NO_PROXY | ALL_PROXY | http_proxy | https_proxy | no_proxy | all_proxy) ;;
    SSL_CERT_FILE | SSL_CERT_DIR) ;;
    *) export -n "${variable?}" ;;
  esac
done
export LC_ALL=C

finish() {
  echo "result=$1" >> "${GITHUB_OUTPUT}"
  echo "main-red-issue: $1"
  exit 0
}

# ID は 2^53 未満（jq が正確に扱える範囲）に収まる 15 桁まで。ラベル main-red:<id> も 50 文字に収まる
is_number() {
  [[ "$1" =~ ^[1-9][0-9]{0,14}$ ]]
}

[ -n "${GITHUB_OUTPUT:-}" ] || die "GITHUB_OUTPUT が空"
is_number "${WORKFLOW_ID:-}" || die "workflow-id は先頭が 0 でない 15 桁以内の数字だけにする"
# 先頭の - は gh のオプションに、許可外の文字は Markdown や jq の値に影響しうるので受け付けない。git の ref 名の規則
# （git check-ref-format）で作れない名前も受け付けない: .. と //、. で始まる要素、末尾の / と .、.lock で終わる要素。
# @{ は @ と { を許可していないので使えない
if ! [[ "${BRANCH:-}" =~ ^[A-Za-z0-9_][A-Za-z0-9._/+-]{0,99}$ ]] || [[ "${BRANCH}" == *..* ]] || [[ "${BRANCH}" == *//* ]] ||
  [[ "${BRANCH}" == */.* ]] || [[ "${BRANCH}" == */ ]] || [[ "${BRANCH}" == *. ]] || [[ "${BRANCH}" == *.lock ]] ||
  [[ "${BRANCH}" == *.lock/* ]]; then
  die "branch は英数字か _ で始まる 100 文字以内の英数字と . _ / + - だけで、git の ref 名として正しいものにする（.. と //・. で始まる要素・末尾の / と .・.lock で終わる要素は使えない）"
fi
# GHES と ghe.com は接続先と資格情報の扱いが違い、検証できないので対象外にする
[ "${SERVER_URL:-}" = https://github.com ] || die "github.com 以外には対応していない"
[[ "${GH_REPO:-}" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] || die "GH_REPO の形式が OWNER/REPO ではない"
is_number "${REPOSITORY_ID:-}" || die "リポジトリの ID を読めない"
[ -n "${GH_TOKEN:-}" ] || die "GH_TOKEN が空"

# 監視する workflow の、このリポジトリの監視するブランチへの push の完了イベントだけで動く。
# 取得した値が古くないかを起動元の run と比べるので、起動元を確かめられなければ先へ進まない
if [ "${EVENT_NAME:-}" != workflow_run ] || [ "${EVENT_ACTION:-}" != completed ]; then
  die "workflow_run の completed から呼ぶ"
fi
[ "${TRIGGER_WORKFLOW_ID:-}" = "${WORKFLOW_ID}" ] || die "workflow-id が起動元の run の workflow と違う"
if [ "${TRIGGER_EVENT:-}" != push ] || [ "${TRIGGER_HEAD_BRANCH:-}" != "${BRANCH}" ] ||
  [ "${TRIGGER_HEAD_REPO_ID:-}" != "${REPOSITORY_ID}" ]; then
  die "起動元の run が、このリポジトリの監視するブランチへの push ではない"
fi
if ! is_number "${TRIGGER_RUN_ID:-}" || ! is_number "${TRIGGER_RUN_NUMBER:-}" || ! is_number "${TRIGGER_RUN_ATTEMPT:-}"; then
  die "起動元の run の番号を読めない"
fi
if ! is_number "${NOTIFY_RUN_ID:-}" || ! is_number "${NOTIFY_RUN_ATTEMPT:-}"; then
  die "通知の run の番号を読めない"
fi
command -v gh > /dev/null || die "gh CLI が見つからない"

WORK=$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/main-red-issue.XXXXXX")
trap 'rm -rf "${WORK}"' EXIT
ERR=${WORK}/stderr
mkdir "${WORK}/gh"
# 接続先を固定し、runner の gh の設定（hosts.yml・別名・proxy のソケットなど）を読ませない
export GH_TOKEN GH_REPO GH_HOST=github.com GH_CONFIG_DIR="${WORK}/gh"
export GH_PROMPT_DISABLED=1 GH_NO_UPDATE_NOTIFIER=1 GH_TELEMETRY=false NO_COLOR=1

# jq の式が env で参照する値は、ここで渡すものだけ
export WORKFLOW_ID BRANCH REPOSITORY_ID WORKFLOW_NAME="${WORKFLOW_NAME:-}"
export LABEL="main-red:${WORKFLOW_ID}"
export MARKER="<!-- main-red-issue:${WORKFLOW_ID} -->"
# この起動が起票した Issue の目印（応答を受け取れなかった起票を見つけるため。公開される run の ID と試行だけを入れる）
export RUN_MARKER="<!-- main-red-by:${NOTIFY_RUN_ID}-${NOTIFY_RUN_ATTEMPT} -->"
LABEL_PATH="repos/${GH_REPO}/labels/main-red%3A${WORKFLOW_ID}"
# 作成者の一覧は、この時刻より前に作られた Issue に届くまで読む（この起動の起票はこれより後。時計のずれに 10 分の余裕を取る）
LOOKUP_SINCE=$(($(date -u +%s) - 600))
is_number "${LOOKUP_SINCE}" || die "時刻を読めない"
export LOOKUP_SINCE
# 作成者の一覧を 1 回の観測で読む回数。k 回目は 1 ページ (101 - k) 件の k ページ目を読み、前の回と k - 1 件重ねる
# （lookup_created。12 回目は 1 ページ 89 件の 12 ページ目で、先頭から 1,068 件目まで届く）
LOOKUP_PAGES=12
# 1 回の起動で使う REST API の呼び出しの予算（GITHUB_TOKEN の上限は repo あたり毎時 1,000 回で、並行した通知と分け合う）。
# 呼び出しの前に数え、超えるなら呼ばずに失敗する。書き込みは、それを確かめる分まで残っているときだけ行う
API_BUDGET=300
CALLS=0

# 予算から REST API の呼び出しを n 回分取る。足りなければ呼ばずに失敗する
spend() { # 回数
  if [ $((CALLS + $1)) -gt "${API_BUDGET}" ]; then
    die "API の呼び出しが 1 回の起動の予算（${API_BUDGET} 回）に達した"
  fi
  CALLS=$((CALLS + $1))
}

# gh を呼び、標準出力を OUT に入れる。成否は終了コードだけで決め、応答の状態は見ない（標準エラーも本文も読まない）
gh_try() {
  local rc=0
  STATUS=""
  OUT=$(gh "$@" 2> "${ERR}") || rc=$?
  [ "${rc}" != 0 ] || return 0
  echo "main-red-issue: gh $1 が失敗した（終了コード ${rc}）"
  return 1
}

# gh api を --include 付きで呼ぶ。応答の状態は、gh が本文より前に書く状態行（HTTP/<版> <3 桁>）からだけ取り、STATUS に
# 「HTTP 404」の形で入れる（状態行が無ければ空）。状態は出力の 1 行目だけで決め、ヘッダの終わりの空行や本文の有無に
# よらない（本文の無い 403 や 204 も状態行で分類する）。本文（--jq の結果）は、ヘッダの後の空行より後を OUT に入れる
# （無ければ空。末尾の改行は残るが、読む側は read で 1 行目だけを読む）。本文や標準エラーに書かれた文字列からは状態を
# 取らない。成功は、終了コード 0 で状態が 2xx のときだけ
gh_status() { # gh api の引数
  local rc raw line re='^HTTP/[0-9.]+ ([1-5][0-9][0-9])( |$)'
  STATUS="" OUT=""
  # $(...) は末尾の改行を削るので、終了コードを末尾に付けて出力をそのまま受け取る
  raw=$(
    code=0
    gh api --include "$@" 2> "${ERR}" || code=$?
    printf '/%s' "${code}"
  )
  rc=${raw##*/} raw=${raw%/*}
  line=${raw%%$'\n'*}
  line=${line%$'\r'}
  if [[ "${line}" =~ ${re} ]]; then STATUS="HTTP ${BASH_REMATCH[1]}"; fi
  if [ -n "${STATUS}" ] && [[ "${raw}" == *$'\n\r\n'* ]]; then
    OUT=${raw#*$'\n\r\n'}
  fi
  if [ "${rc}" = 0 ] && [[ "${STATUS}" == "HTTP 2"* ]]; then return 0; fi
  OUT=""
  echo "main-red-issue: gh api が失敗した（終了コード ${rc} ${STATUS:-応答の状態なし}）"
  return 1
}

# workflow 名は定義の名前（gh が workflows API から引く）を使う。run の name は run-name を使う workflow では
# その評価結果になり、commit message などを含みうる。文字・数字と一部の記号だけを残し、Markdown・メンション・改行を落とす
LIST_JQ='.[0] // empty
  | [(.databaseId | tostring),
     (if env.WORKFLOW_NAME == "" or env.WORKFLOW_NAME == .workflowName then "same" else "differs" end),
     ((.workflowName // "") | gsub("[^\\p{L}\\p{M}\\p{N} ._/()+-]+"; " ") | gsub(" +"; " ")
       | .[0:80] | sub("^ "; "") | sub(" $"; ""))]
  | @tsv'
# 一覧は反映が遅れうるので、状態は run の単体取得の 1 応答から取る
RUN_JQ='[(.id | tostring), (.run_number | tostring), (.run_attempt | tostring),
     (.status // "none"), (if .conclusion == null or .conclusion == "" then "-" else .conclusion end),
     (if .event == "push" and .head_branch == env.BRANCH and (.workflow_id | tostring) == env.WORKFLOW_ID
         and (.repository.id | tostring) == env.REPOSITORY_ID and (.head_repository.id | tostring) == env.REPOSITORY_ID
      then "watched-push" else "other" end)]
  | @tsv'

# git/ref/tags/<branch> の応答の分類: exact（そのタグがある）/ under（その下の ref だけの配列）/ other（読めない）
TAG_JQ='if type == "object" then (if .ref == "refs/tags/" + env.BRANCH then "exact" else "other" end)
  elif type == "array" then
    (if any(.[]; .ref == "refs/tags/" + env.BRANCH) then "exact"
     elif length > 0 and all(.[]; (.ref | type) == "string" and (.ref | startswith("refs/tags/" + env.BRANCH + "/"))) then "under"
     else "other" end)
  else "other" end'
# git/ref/heads/<branch> の応答の分類: exact（そのブランチの ref）/ other
HEAD_JQ='if type == "object" and .ref == "refs/heads/" + env.BRANCH then "exact" else "other" end'
SEEN_NUMBER=0 SEEN_ATTEMPT=0 SEEN_STATUS="" NAME_NOTICED="" REF_CHECKED="" HEAD_READ=""
# 最新の run を RUN_ID / RUN_STATUS / RUN_CONCLUSION / NAME / SNAPSHOT に入れる。確かめられなければ 1
resolve_latest() {
  local id number attempt origin name_state
  spend 2 # gh run list --workflow は workflow の取得と run の一覧の 2 回
  gh_try run list --workflow "${WORKFLOW_ID}" --branch "${BRANCH}" --event push --limit 1 \
    --json databaseId,workflowName --jq "${LIST_JQ}" || return 1
  if [ -z "${OUT}" ]; then
    echo "main-red-issue: 監視するブランチへの push の run が見つからない"
    return 1
  fi
  IFS=$'\t' read -r RUN_ID name_state NAME <<< "${OUT}"
  if ! is_number "${RUN_ID}"; then
    echo "main-red-issue: 一覧の run の ID を読めない"
    return 1
  fi
  spend 1
  gh_try api "repos/${GH_REPO}/actions/runs/${RUN_ID}" --jq "${RUN_JQ}" || return 1
  IFS=$'\t' read -r id number attempt RUN_STATUS RUN_CONCLUSION origin <<< "${OUT}"
  if [ "${id}" != "${RUN_ID}" ] || ! is_number "${number}" || ! is_number "${attempt}" || [ "${origin}" != watched-push ]; then
    echo "main-red-issue: 最新の run が、監視する workflow のブランチへの push の run だと確かめられない"
    return 1
  fi
  case "${RUN_STATUS}" in
    completed | queued | in_progress | waiting | requested | pending) ;;
    *)
      echo "main-red-issue: run の状態が想定外"
      return 1
      ;;
  esac
  # 完了した run の conclusion が欠けていれば（null・空・項目なし）、観測できなかったものとして取り直す。未知の値は、
  # 値があるので「検証されないまま終わった」として扱う
  if [ "${RUN_STATUS}" = completed ] && [ "${RUN_CONCLUSION}" = - ]; then
    echo "main-red-issue: 完了した run の conclusion が無い"
    return 1
  fi
  # タグへの push の run も event が push で、head_branch にタグの名前が入る（run の API に完全な ref は無い）。監視する
  # ブランチと同じ名前のタグがあれば、この run がブランチへの push か確かめられないので、Issue を変えずに失敗する。
  # 無いことを確かめられなければ、観測できなかったものとして取り直す。run の ref は run ごとに決まっているので、
  # 確かめるのは run ごとに 1 回（タグへの push の run は、タグが作られた後にできる）。完全一致の取得で読み、状態行が
  # 404 なら無い、200 で応答の ref が完全に一致すれば有る。ref が「ディレクトリ」（refs/tags/<branch>/... がある）で
  # 配列が返ったときは、どれも refs/tags/<branch>/ の下なら無い（git では refs/tags/<branch> と同時には存在できない）。
  # それ以外の状態と読めない応答は、観測できなかったものとして取り直す。権限が無いときも 404 が返りうるので、タグの 404 を
  # 「無い」と認めるのは、この起動で監視するブランチの ref（refs/heads/<branch>）を同じ API で読めた後だけにする（ref を
  # 読める権限とブランチがあることを確かめる。権限は起動の間は変わらないので、起動ごとに 1 回）。読めなければ
  # （404・403・その他・読めない応答）、観測できなかったものとして取り直す
  if [ "${RUN_ID}" != "${REF_CHECKED}" ]; then
    if [ -z "${HEAD_READ}" ]; then
      spend 1
      if ! gh_status "repos/${GH_REPO}/git/ref/heads/${BRANCH}" --jq "${HEAD_JQ}" || [ "${OUT%%$'\n'*}" != exact ]; then
        echo "main-red-issue: 監視するブランチの ref を読めない（contents: read の権限と、ブランチがあることを確かめる）"
        return 1
      fi
      HEAD_READ=yes
    fi
    spend 1
    if gh_status "repos/${GH_REPO}/git/ref/tags/${BRANCH}" --jq "${TAG_JQ}"; then
      case "${OUT%%$'\n'*}" in
        exact) die "監視するブランチと同じ名前のタグ（${BRANCH}）があり、最新の run がブランチへの push か確かめられない" ;;
        under) ;;
        *)
          echo "main-red-issue: 同じ名前のタグの有無を読めない"
          return 1
          ;;
      esac
    elif [ "${STATUS}" != "HTTP 404" ]; then
      return 1
    else
      # 直前の「gh api が失敗した（… HTTP 404）」は、タグが無いことを確かめた想定どおりの応答と分かるように書く
      echo "main-red-issue: 監視するブランチと同じ名前のタグは無い（直前の HTTP 404 は想定どおりの応答）"
    fi
    REF_CHECKED=${RUN_ID}
  fi
  # 起動元の run より古い値と、起動元の run と矛盾する値は使わない
  if [ "${number}" -lt "${TRIGGER_RUN_NUMBER}" ]; then
    echo "main-red-issue: 一覧の最新の run が起動元の run より古い"
    return 1
  fi
  if [ "${RUN_ID}" = "${TRIGGER_RUN_ID}" ]; then
    if [ "${number}" != "${TRIGGER_RUN_NUMBER}" ] || [ "${attempt}" -lt "${TRIGGER_RUN_ATTEMPT}" ] ||
      { [ "${attempt}" = "${TRIGGER_RUN_ATTEMPT}" ] && [ "${RUN_STATUS}" != completed ]; }; then
      echo "main-red-issue: 取得した run の状態が起動元の完了より古い"
      return 1
    fi
  elif [ "${number}" = "${TRIGGER_RUN_NUMBER}" ]; then
    echo "main-red-issue: 最新の run の番号が起動元の run と矛盾する"
    return 1
  fi
  # 一覧の遅れで、この起動で見た run より前に戻った値は使わない
  if [ "${number}" -lt "${SEEN_NUMBER}" ] || { [ "${number}" = "${SEEN_NUMBER}" ] && [ "${attempt}" -lt "${SEEN_ATTEMPT}" ]; } ||
    { [ "${number} ${attempt} completed" = "${SEEN_NUMBER} ${SEEN_ATTEMPT} ${SEEN_STATUS}" ] && [ "${RUN_STATUS}" != completed ]; }; then
    echo "main-red-issue: 取得した run の状態が、前に取得したものより古い"
    return 1
  fi
  SEEN_NUMBER=${number} SEEN_ATTEMPT=${attempt} SEEN_STATUS=${RUN_STATUS}
  if [ "${name_state}" != same ] && [ -z "${NAME_NOTICED}" ]; then
    NAME_NOTICED=yes
    echo "main-red-issue: workflow-name が API の workflow 名と違う（Issue には API の値を使う）"
  fi
  SNAPSHOT="${RUN_ID} ${attempt} ${RUN_STATUS} ${RUN_CONCLUSION}"
}

# 管理対象の Issue（この action が作ったもの）の条件。一覧と単体取得と作成者の一覧で同じ式を使う。
# 本文の目印は、先頭のメタデータ（meta）だけから読む。meta は目印を照合する唯一の規則で、compose が本文の先頭に書く行と
# 同じ形だけを受け付ける: 1 行目が MARKER と完全に一致し、2 行目から、種別の目印か起票元の目印（main-red-by:<数字>-<数字>）と
# 完全に一致する行が途切れるまで。行は \n で分け、行末の \r を 1 つ除く（ブラウザで編集すると改行が \r\n になることがある）。
# 1 行目が違えば null。引用（>）・コードブロック・途中の行・前後に文字のある目印は一致しない（同じ bot の別の workflow が
# 作った Issue に、目印が引用やコード例として入っても管理対象にしない）。行に分けてから文字列の等しさで比べ、本文全体への
# ^ や $ は使わない（gh の --jq と jq で正規表現の行頭・行末の扱いが違いうる）
# shellcheck disable=SC2016 # jq の変数（$l など）を展開させない
COMMON_JQ='def meta: ((.body // "") | split("\n") | map(rtrimstr("\r"))) as $l
    | if $l[0] != env.MARKER then null
      else reduce $l[1:][] as $x ({open: true, lines: []};
          if .open and ($x == "<!-- main-red-kind:failure -->" or $x == "<!-- main-red-kind:unverified -->"
              or ($x != "" and ($x | sub("<!-- main-red-by:[0-9]{1,15}-[0-9]{1,15} -->"; "")) == ""))
          then .lines += [$x] else .open = false end)
        | .lines end;
  def mine: .pull_request == null and .user.login == "github-actions[bot]" and .user.type == "Bot"
    and (.repository_url | ascii_downcase) == ("https://api.github.com/repos/" + env.GH_REPO | ascii_downcase)
    and meta != null;
  def labeled: (.labels | map(.name | ascii_downcase) | index(env.LABEL)) != null;
  def kind: (meta // []) as $m | if any($m[]; . == "<!-- main-red-kind:failure -->") then "failure"
    elif any($m[]; . == "<!-- main-red-kind:unverified -->") then "unverified" else "none" end;
  def marks: [(meta // [])[] | select(startswith("<!-- main-red-by:")) | ltrimstr("<!-- main-red-by:") | rtrimstr(" -->")]
    | unique | join(",");
  def by_this_run: any((meta // [])[]; . == env.RUN_MARKER);
  def created_labeled: (env.CREATED // "") != "" and (.number | tostring) == env.CREATED and labeled;'
# ラベルの一覧の 1 ページ: 1 行目に件数・この起動の起票（CREATED）がラベル付きで現れたらその番号（管理対象の条件によらない。
# 無ければ -。タブが続くと read が詰めるので空にしない）・ラベルの付いた行の番号（管理対象の条件と本文によらない。無ければ -）・
# 全件の番号、続けて管理対象の open な Issue を「番号 種別 起票元の目印」で 1 行ずつ
LIST_OWN_JQ="${COMMON_JQ} ([(length | tostring),
  ([.[] | select(created_labeled) | .number | tostring] | if . == [] then \"-\" else join(\",\") end),
  ([.[] | select(labeled) | .number | tostring] | if . == [] then \"-\" else join(\",\") end),
  (map(.number | tostring) | join(\",\"))] | join(\"\t\")),
  (.[] | select(.state == \"open\" and mine and labeled) | [.number, kind, marks] | @tsv)"
# 種別と、本文の先頭のメタデータにある起票元の目印（数字と - だけ。更新で本文を置き換えるときに残す）
# 2 つ目は、この起動の起票（CREATED）がラベル付きなら created-labeled、そうでなければ -（管理対象の条件によらない。
# タブが続くと read が詰めるので空にしない）
INSPECT_JQ="${COMMON_JQ} [(if (.number | tostring) != env.ISSUE or .state != \"open\" or (mine | not) then \"other\"
  elif labeled then kind
  elif by_this_run then \"unlabeled\" else \"other\" end),
  (if (.number | tostring) == env.ISSUE and created_labeled then \"created-labeled\" else \"-\" end), marks] | @tsv"
# 作成者の一覧の 1 ページから、件数・最も古い作成時刻・全件の番号（一覧の順にカンマで並べる。無ければ -。タブが続くと
# read が詰めるので空にしない）・この起動の起票（番号/ラベルの有無）を読む
LOOKUP_JQ="${COMMON_JQ} [length, ([.[].created_at | fromdateiso8601] | min // 0),
  (map(.number | tostring) | if . == [] then \"-\" else join(\",\") end),
  ([.[] | select(mine and by_this_run)] | min_by(.number)
    | if . == null then \"\" else \"\\(.number)/\" + (if labeled then \"labeled\" else \"unlabeled\" end) end)] | @tsv"

# この起動で覚えること。読むのは observe（SEEN・MINE_LABELED・CREATE・CREATED）・judge・act だけ
CREATE=none     # この起動の起票: none（していない）/ unknown（送った。成否が不明。断られたものも）/ done（番号が分かった）
export CREATED="" # その番号（jq の created_labeled が読む）
SEEN=""         # 管理対象のラベルが付いているところを見た番号（起票の応答・作成者の一覧・読み直して確かめたラベルの一覧・
                # 単体取得のどれか）。単体取得の対象と予算の見積もり F に入る
MINE_LABELED="" # この起動の起票（番号が CREATED にある）にラベルが付いているのを見た番号。読み直しで捨てたラベルの一覧からも
                # 残す。ラベルが付かなかった起票（ORPHAN）と判定しない根拠にだけ使い、単体取得の対象や予算の見積もりには
                # 入れない（誤って入っても、その番号を close しない側にしか働かない）
LISTED_UNKNOWN="" # 起票の番号が分からない間に、ラベルの一覧（捨てた一覧を含む）でラベルが付いていた行の番号（管理対象かどうか・
                # 本文の目印によらない）。番号が分かったときに、その番号がここにあれば MINE_LABELED に入れる（created_is）。
                # 使うのはそれだけで、単体取得の対象や予算の見積もりには入れない。大きさはラベルの一覧の応答に載った行の
                # 数（1 ページ 100 件 × 読んだページ数）以下で、番号が分かったら空にする
CLOSED=""       # close の応答を受け取った番号
UPDATED=""      # 更新の応答を受け取った番号
LABEL_SENT=""   # ラベルの作成の応答を受け取った
RECHECK=""      # 直前の確認の単体取得で、一覧と違っていた番号（一覧が古い。以後は単体取得する）
DONE=""         # 単体取得で管理対象でない（close 済みなど）と確かめ、ラベルの一覧にも無い番号。一覧に戻るまで取得しない
REFUSED=""      # 断られた書き込み（<操作>/<番号>）。後回しにする
DID_CLOSE=""    # 緑の close を送り、断られなかった（result に使う）
DID_UPDATE=""   # 更新を送り、断られなかった（result に使う）
ORPHANED=""     # ラベルの付かなかった起票の close を送り、断られなかった
WRITES=0        # 書き込みを送った回数
MAX_WRITES=20

has() { # 並び 要素
  [[ "$1 " == *" $2 "* ]]
}

# ラベルが付いているところを見た。一度でも見たものは、後でラベルが無くなっていれば人が外したものとして扱う
saw_label() { # 番号
  has "${SEEN}" "$1" || SEEN="${SEEN} $1"
}

# この起動の起票にラベルが付いているのを見た事実を MINE_LABELED に記録する、ただ 1 つの場所。どの読み取りの応答でも
# （起票の応答・作成者の一覧・ラベルの一覧の初回と読み直しのページ・単体取得）、管理対象の条件や一覧の一致の判定より前に
# 呼ぶ。番号が CREATED にあればそれで分かり（応答の jq の created_labeled）、番号が分からない間は、ラベルの一覧でラベルが
# 付いていた行の番号をすべて LISTED_UNKNOWN に持ち、番号が分かったときに created_is がここへ合流させる（本文の目印は
# 人の編集で一時的に先頭のメタデータから外れうるので、番号が分からない間の記録には使わない）。SEEN には入れない
# （単体取得の対象と予算を増やさない）。MINE_LABELED には観測した Issue の番号だけを入れる。番号でない値は記録せずに 1
saw_mine_label() { # 番号
  if ! is_number "$1"; then
    echo "main-red-issue: ラベルを見た Issue の番号を読めない"
    return 1
  fi
  has "${MINE_LABELED}" "$1" || MINE_LABELED="${MINE_LABELED} $1"
}
# この起動の起票の番号が分かった（起票の応答か作成者の一覧）。番号が分からない間にラベルの一覧でラベルが付いていた番号なら、
# ラベルを見たものとする。照合は番号だけで、その番号が起票かどうかは作成者の一覧の厳密な規則（meta）で決めたもの
created_is() { # 番号
  CREATE="done" CREATED=$1
  if has "${LISTED_UNKNOWN}" "$1"; then saw_mine_label "$1" || return 1; fi
  LISTED_UNKNOWN=""
}
# ラベルの一覧の 1 ページの応答から、この起動の起票にラベルが付いているのを見た事実を記録する（初回と読み直しのページ）。
# 読めなければ 1
page_sightings() { # ページの応答
  local length created listed numbers number
  local -a sightings=()
  IFS=$'\t' read -r length created listed numbers <<< "${1%%$'\n'*}"
  # 「-」は該当する行が無いことを表す番兵で、番号ではないので記録しない
  if [ "${created}" != - ]; then
    [ -n "${created}" ] || return 1
    IFS=, read -ra sightings <<< "${created}"
    for number in "${sightings[@]}"; do saw_mine_label "${number}" || return 1; done
  fi
  [ -n "${listed}" ] || return 1
  if [ -z "${CREATED}" ] && [ "${listed}" != - ]; then
    IFS=, read -ra sightings <<< "${listed}"
    for number in "${sightings[@]}"; do
      if ! is_number "${number}"; then
        echo "main-red-issue: ラベルを見た Issue の番号を読めない"
        return 1
      fi
      has "${LISTED_UNKNOWN}" "${number}" || LISTED_UNKNOWN="${LISTED_UNKNOWN} ${number}"
    done
  fi
}

# この起動の起票を作成者の一覧から探す。新しい順に読み、見つかるか、LOOKUP_SINCE より前に作られた Issue か一覧の終わりに
# 届くまで読む（LOOKUP_PAGES 回・1,068 件まで。読み切れなければ確かめられないので 1）。見つからないことは、起票されて
# いない証拠にはしない（まだ現れていないだけかもしれない）。
# 一覧はページ番号で読むので、読んでいる間に前の Issue が削除・転送で減ると、この起動の起票が読み終えた範囲へ移って
# 見落とす。一覧には同じ bot の別の workflow の Issue も入り、先頭に増えることが多いので、読み直して比べると増えるたびに
# 確かめられなくなる。そこで、k 回目は 1 ページ (101 - k) 件の k ページ目（先頭から (k - 1)(101 - k) 件目の後ろ）を
# 読み、k 回目と k + 1 回目を k 件重ねる。前の回の最後の Issue が次の回にあれば、起票はその Issue より後ろ（次の回か、
# まだ読んでいない側）にある。ただし、起票が前の回を読んだ時点ですでに一覧にあった場合に限る（反映が遅れて後から先頭に
# 現れた起票は、読み終えた範囲にあってこの観測では見落とす。起票し直さずに待ち、次の観測で探す）。先頭に増えると、その Issue は重なりの中で後ろへずれるだけ
# なので、読み直さずに続ける。次の回に無ければ（縮んだか、重なりを超えて増えたか、その Issue が消えた）、つながりを
# 確かめられなかったことをログに出し、残りの回でも目印を探し続ける。見つけたときは確かな証拠なので、つながりによらず
# 使う。見つからなければ 1（観測し直す）: 終わりの条件（件数が 1 ページに満たない・古い Issue に届いた）で「まだ無い」と
# するのは、すべての回のつながりを確かめたときだけ（縮んで短くなったページで「まだ無い」としない）
lookup_created() {
  local page per_page length oldest numbers found number last="" broken=""
  for ((page = 1; page <= LOOKUP_PAGES; page++)); do
    per_page=$((101 - page))
    spend 1
    gh_try api -X GET "repos/${GH_REPO}/issues" -f state=all -f "creator=github-actions[bot]" -f sort=created -f direction=desc \
      -F "per_page=${per_page}" -F "page=${page}" --jq "${LOOKUP_JQ}" || return 1
    IFS=$'\t' read -r length oldest numbers found <<< "${OUT}"
    if ! [[ "${length}" =~ ^(0|[1-9][0-9]{0,2})$ ]] || ! [[ "${oldest}" =~ ^(0|[1-9][0-9]{0,14})$ ]]; then
      echo "main-red-issue: 作成者の一覧を読めない"
      return 1
    fi
    if [ -n "${found}" ]; then
      number=${found%/*}
      if ! is_number "${number}"; then
        echo "main-red-issue: 作成者の一覧の番号を読めない"
        return 1
      fi
      created_is "${number}" || return 1
      echo "main-red-issue: 作成者の一覧で、この起動の起票を見つけた"
      if [ "${found#*/}" = labeled ]; then saw_label "${number}"; saw_mine_label "${number}"; fi
      return 0
    fi
    if ! [[ "${numbers}" =~ ^(-|[1-9][0-9]{0,14}(,[1-9][0-9]{0,14})*)$ ]]; then
      echo "main-red-issue: 作成者の一覧の番号を読めない"
      return 1
    fi
    numbers=" ${numbers//,/ }"
    [ "${numbers}" != " -" ] || numbers=""
    if [ -n "${last}" ] && ! has "${numbers}" "${last}"; then
      echo "main-red-issue: 作成者の一覧で、前の回の最後の Issue を次の回で確かめられなかった（縮んだか、重なりを超えて増えたか、その Issue が消えた）"
      broken=yes
    fi
    if [ "${length}" -lt "${per_page}" ] || [ "${oldest}" -lt "${LOOKUP_SINCE}" ]; then
      if [ -n "${broken}" ]; then
        echo "main-red-issue: 作成者の一覧のつながりを確かめられないまま、この起動の起票が見つからない（観測し直す）"
        return 1
      fi
      echo "main-red-issue: 作成者の一覧に、この起動の起票がまだ無い"
      return 0
    fi
    last=${numbers##* }
  done
  echo "main-red-issue: 作成者の一覧を ${LOOKUP_PAGES} ページ読んでも、この起動の前に作られた Issue に届かない"
  return 1
}

# 観測: run・管理対象の Issue・この起動の起票・（起票が要るとき）ラベルを取り直す。確かめられなければ 1。
# 管理対象の open な Issue はラベルの一覧（全ページ）から読む。一覧は反映が遅れうるので、次の番号だけは単体取得で確かめる:
# 残す Issue（最小の番号）、応答を受け取った close・更新の対象で一覧に残っているもの、この起動で見た・起票した番号で一覧に
# 無いもの（ただし単体取得で管理対象でないと確かめ、一覧にも無いままの番号は取得しない）
observe() {
  local number kind marks entry
  OWN="" KINDS="" MARKS="" KEEP="" KEEP_KIND="" KEEP_BY="" ORPHAN="" LABEL_STATE="" FRESH="" LIST_PAGES=0
  resolve_latest || return 1
  # まだ何も書き込んでいなければ、未完了の run では Issue を調べない（judge が pending にする）
  if [ "${RUN_STATUS}" != completed ] && [ "${WRITES}" = 0 ]; then return 0; fi
  case "${CREATE}" in
    unknown) lookup_created || return 1 ;;
  esac
  read_list || return 1
  for number in $(tr ' ' '\n' <<< "${SEEN} ${CREATED}" | sort -nu); do
    if has "${LISTED}" "${number}"; then
      # 確定した一覧には同じ番号が無い（read_list）。念のため 1 行だけのときに読む
      entry=$(tr ' ' '\n' <<< "${LISTED_INFO}" | grep "^${number}/") || return 1
      [[ "${entry}" != *$'\n'* ]] || return 1
      kind=${entry#*/}
      marks=${kind#*/} kind=${kind%%/*}
      # 応答を受け取った close と、まだ失敗に見えない更新の対象と、直前の確認で一覧と違った番号は、一覧が古いかもしれないので
      # 取り直す
      if has "${CLOSED} ${RECHECK}" "${number}" || { has "${UPDATED}" "${number}" && [ "${kind}" != failure ]; }; then
        fetch_kind "${number}" || return 1
        kind=${FOUND} marks=${FOUND_BY}
      fi
    elif has "${DONE}" "${number}"; then
      continue
    else
      fetch_kind "${number}" || return 1
      kind=${FOUND} marks=${FOUND_BY}
      if [ "${kind}" = other ]; then DONE="${DONE} ${number}"; fi
    fi
    classify "${number}" "${kind}" "${marks}"
  done
  # 残す Issue は単体取得で確かめる（一覧から読んだものなら取り直し、管理対象でなくなっていれば次の番号を確かめる）
  while [ -n "${KEEP}" ] && ! has "${FRESH}" "${KEEP}"; do
    fetch_kind "${KEEP}" || return 1
    reclassify "${KEEP}" "${FOUND}" "${FOUND_BY}"
  done
  if [ -z "${OWN}" ] && [ "${RUN_STATUS}" = completed ] && [ "${RUN_CONCLUSION}" != success ]; then
    observe_label || return 1
  fi
}

# ラベルの一覧（作成者が bot のものだけ。管理対象の条件と同じ）を全ページ読み、管理対象の open な番号を LISTED に、
# 「番号/種別/目印」を LISTED_INFO に、読んだページ数を LIST_PAGES に入れる。人が同じラベルを付けた Issue は読まない。
# 一覧はページ番号で読むので、読んでいる間に前のページの Issue が減ると、後のページの Issue が読み終えたページへ移って
# 見落とし、増えると同じ Issue を 2 回読む。減ってから戻る・増えてから消えるように行き来すると、変化の前に読んだページは
# 読み直しても同じになる。そこで、複数ページなら、全ページを読んだ後に、同じ番号を 2 回読んでいないことと、全ページを
# 読み直して応答（そのページの全件の番号と管理対象の行）が最初と同じことを確かめる（行き来した変化も、変化の間に読んだ
# ページが読み直しと違うので捕まる）。どちらかが違えば、観測できなかったものとして先頭から観測し直す。確定した一覧には
# 同じ番号が無い。1 ページで収まれば 1 回の応答なので読み直さない。
# 読んだ内容（LISTED・LISTED_INFO と、SEEN・DONE への反映）は、読み直して同じと確かめた後にだけ反映する。捨てた一覧は
# この起動の状態を変えない（捨てた一覧で見た番号を、次の観測で単体取得しない）。ただし、この起動の起票にラベルが付いて
# いるのを見た事実（MINE_LABELED）と、起票の番号が分からない間にラベルが付いていた行の番号（LISTED_UNKNOWN）だけは、
# 初回と読み直しのどのページからも、一致の判定より前に page_sightings で残す（saw_mine_label を参照。ラベルが付かなかった
# 起票と判定しないためにだけ使い、単体取得の対象にも予算の見積もり F にも入らない）
read_list() {
  local page length sighted numbers number kind marks listed="" info="" all=""
  local -a got=()
  LISTED="" LISTED_INFO="" LIST_PAGES=0
  for ((page = 1; ; page++)); do
    spend 1
    LIST_PAGES=${page}
    gh_try api -X GET "repos/${GH_REPO}/issues" -f state=open -f "labels=${LABEL}" -f "creator=github-actions[bot]" \
      -F per_page=100 -F "page=${page}" --jq "${LIST_OWN_JQ}" || return 1
    got[page]=${OUT}
    IFS=$'\t' read -r length sighted _ numbers <<< "${OUT%%$'\n'*}"
    if ! page_sightings "${OUT}" || ! [[ "${length}" =~ ^(0|[1-9][0-9]{0,2})$ ]] ||
      ! [[ "${numbers}" =~ ^([1-9][0-9]*(,[1-9][0-9]*)*)?$ ]]; then
      echo "main-red-issue: Issue の一覧を読めない"
      return 1
    fi
    all="${all} ${numbers//,/ }"
    while IFS=$'\t' read -r number kind marks; do
      [ -n "${number}" ] || continue
      if ! is_number "${number}" || ! known_kind "${kind}" || ! [[ "${marks}" =~ ^([0-9]+-[0-9]+(,[0-9]+-[0-9]+)*)?$ ]]; then
        echo "main-red-issue: Issue の番号を読めない"
        return 1
      fi
      listed="${listed} ${number}" info="${info} ${number}/${kind}/${marks}"
    done <<< "$(sed 1d <<< "${OUT}")"
    [ "${length}" -ge 100 ] || break
  done
  if [ -n "$(tr ' ' '\n' <<< "${all}" | grep . | sort | uniq -d)" ]; then
    echo "main-red-issue: Issue の一覧で同じ番号を 2 回読んだ（先頭から観測し直す）"
    return 1
  fi
  for ((page = 1; LIST_PAGES > 1 && page <= LIST_PAGES; page++)); do
    spend 1
    gh_try api -X GET "repos/${GH_REPO}/issues" -f state=open -f "labels=${LABEL}" -f "creator=github-actions[bot]" \
      -F per_page=100 -F "page=${page}" --jq "${LIST_OWN_JQ}" || return 1
    # 読み直しのページで初めて見えたラベルも記録する（一覧を捨てる前に）
    page_sightings "${OUT}" || true
    if [ "${OUT}" != "${got[page]}" ]; then
      echo "main-red-issue: Issue の一覧が読んでいる間に変わった（先頭から観測し直す）"
      return 1
    fi
  done
  LISTED=${listed} LISTED_INFO=${info}
  for number in ${listed}; do
    saw_label "${number}"
    # 一覧に戻った番号は、また単体取得の対象にする
    DONE=" ${DONE} " && DONE=${DONE// ${number} / } && DONE=${DONE% }
  done
}

# 種別の分類: managed（管理対象）/ unlabeled / other
class_of() { # 種別
  case "$1" in
    failure | unverified | none) echo managed ;;
    *) echo "$1" ;;
  esac
}
judged_class() { # 番号。判定に使った観測での分類
  local entry
  for entry in ${KINDS}; do
    if [ "${entry%%/*}" = "$1" ]; then
      class_of "${entry#*/}"
      return
    fi
  done
  echo none-seen
}

known_kind() {
  case "$1" in failure | unverified | none) return 0 ;; esac
  return 1
}

# Issue を 1 件取り直し、種別を FOUND に、起票元の目印を FOUND_BY（「<run の ID>-<試行>」をカンマで並べたもの）に入れる。
# 種別は failure / unverified / none（管理対象。none は種別の目印が無い）、unlabeled（open で、先頭のメタデータに
# この起動の目印はあるがラベルが無い）、other（それ以外）、空（読めない）。取得した番号は FRESH に入れる
fetch_kind() { # 番号
  local sighted=""
  export ISSUE=$1
  spend 1
  if gh_status "repos/${GH_REPO}/issues/$1" --jq "${INSPECT_JQ}"; then
    IFS=$'\t' read -r FOUND sighted FOUND_BY <<< "${OUT}"
    [ "${sighted}" != created-labeled ] || saw_mine_label "$1"
  elif [ "${STATUS}" = "HTTP 410" ]; then
    FOUND=other FOUND_BY="" # 削除済み
  else
    return 1
  fi
  if ! [[ "${FOUND_BY}" =~ ^([0-9]+-[0-9]+(,[0-9]+-[0-9]+)*)?$ ]]; then
    echo "main-red-issue: Issue の状態を読めない"
    return 1
  fi
  case "${FOUND}" in
    failure | unverified | none) saw_label "$1" ;;
    unlabeled | other) ;;
    *)
      echo "main-red-issue: Issue の状態を読めない"
      return 1
      ;;
  esac
  has "${FRESH}" "$1" || FRESH="${FRESH} $1"
}

# ラベルの付かなかったこの起動の起票（close してよいもの）かどうか。判定（classify）と書き込み直前の確認（gh_write）は、
# その時点までに集めた観測の全体に対してこの同じ規則を評価する。調べる番号は SEEN か CREATED なので、SEEN に無ければこの
# 起動の起票。一度でもラベルを見ていれば（SEEN と、捨てた一覧や管理の印の無い行で見た MINE_LABELED）、人が外したものとして触らない
is_orphan() { # 番号 種別
  [ "$2" = unlabeled ] && ! has "${SEEN} ${MINE_LABELED}" "$1"
}

# 観測した 1 件を、管理対象（OWN と、最小の番号の KEEP）・ラベルの付かなかったこの起動の起票（ORPHAN）・KINDS / MARKS に入れる
classify() { # 番号 種別 目印
  case "$2" in
    failure | unverified | none)
      OWN="${OWN} $1"
      if [ -z "${KEEP}" ]; then KEEP=$1 KEEP_KIND=$2 KEEP_BY=$3; fi
      ;;
    unlabeled)
      if is_orphan "$1" "$2"; then ORPHAN=$1; fi
      ;;
  esac
  KINDS="${KINDS} $1/$2" MARKS="${MARKS} $1=$3"
}

# 単体取得で確かめた KEEP の種別で、OWN・KEEP・KINDS・MARKS を作り直す
reclassify() { # 番号 種別 目印
  local entry number kinds=${KINDS} all=${MARKS} marks
  OWN="" KINDS="" MARKS="" KEEP="" KEEP_KIND="" KEEP_BY="" ORPHAN=""
  for entry in ${kinds}; do
    number=${entry%%/*}
    if [ "${number}" = "$1" ]; then
      classify "$1" "$2" "$3"
    else
      marks=$(tr ' ' '\n' <<< "${all}" | sed -n "s/^${number}=//p")
      classify "${number}" "${entry#*/}" "${marks}"
    fi
  done
}

observe_label() {
  spend 1
  if gh_status "${LABEL_PATH}" --jq .name; then
    LABEL_STATE=exists
  elif [ "${STATUS}" = "HTTP 404" ]; then
    LABEL_STATE=missing
    echo "main-red-issue: ラベルが無い"
  else
    return 1
  fi
}

# 観測した状態から、次の 1 手を ACTION / TARGET に入れる。done（目標を満たした。RESULT）と fail（満たせない）と
# wait（待って観測し直す）は書き込まない
judge() {
  local entry number kind tasks=""
  ACTION="wait" TARGET="" RESULT="" KIND=unverified
  if [ "${RUN_CONCLUSION}" = failure ]; then KIND=failure; fi

  # 応答を受け取った書き込みが観測に現れていない間は、どの場合も、書き込みも終了もしない（反映の遅れか、人が戻したもの）
  for entry in ${KINDS}; do
    number=${entry%/*} kind=${entry#*/}
    case "${kind}" in
      failure | unverified | none | unlabeled)
        if has "${CLOSED}" "${number}"; then return 0; fi
        if has "${UPDATED}" "${number}" && [ "${kind}" != failure ]; then return 0; fi
        ;;
    esac
  done
  # 起票の成否が不明な間も、書き込みも終了もしない
  if [ "${CREATE}" = unknown ]; then return 0; fi

  # できる書き込みを、先に行うものから並べる。1 つでもあれば、done と fail と wait より優先する
  if [ -n "${ORPHAN}" ]; then tasks=" close-orphan/${ORPHAN}"; fi
  if [ "${RUN_STATUS}" != completed ]; then
    ACTION="done" RESULT=pending
  elif [ "${RUN_CONCLUSION}" = success ]; then
    for number in ${OWN}; do tasks="${tasks} close/${number}"; done
    ACTION="done" RESULT=${DID_CLOSE:+closed}
    RESULT=${RESULT:-nothing-to-close}
  elif [ -z "${OWN}" ]; then
    if [ "${CREATE}" = "done" ]; then
      # 起票は起動ごとに 1 件まで。起票したものが管理対象から外れたら、起票し直さない
      if [ -n "${ORPHANED}" ]; then ACTION=fail; fi
    elif [ "${LABEL_STATE}" = exists ]; then
      tasks=" create/"
    elif [ -z "${LABEL_SENT}" ]; then
      tasks=" label/"
    fi
  elif [ "${KIND}" = failure ] && [ "${KEEP_KIND}" != failure ]; then
    # 失敗のときは、残す Issue の種別が失敗でなければ置き換える（失敗から未検証へは戻さない）。重複を close するのはその後
    tasks="${tasks} update/${KEEP}"
  else
    # 番号が最小のものだけを残す（どの実行も同じ結論になる）
    for number in ${OWN}; do
      [ "${number}" = "${KEEP}" ] || tasks="${tasks} close-duplicate/${number}"
    done
    ACTION="done" RESULT=${DID_UPDATE:+updated}
    if [ "${KEEP}" = "${CREATED}" ]; then RESULT=opened; fi
    RESULT=${RESULT:-already-open}
  fi
  if [ -n "${tasks}" ]; then pick "${tasks}"; fi
}

# 断られたものを後回しにして、先頭の書き込みを選ぶ。すべて断られていれば、先頭からもう一度試す
pick() { # 書き込みの並び
  local task first=""
  for task in $1; do
    first=${first:-${task}}
    if ! has "${REFUSED}" "${task}"; then
      ACTION=${task%%/*} TARGET=${task#*/}
      return 0
    fi
  done
  REFUSED=""
  ACTION=${first%%/*} TARGET=${first#*/}
}

changed() {
  echo "main-red-issue: 判定した後に状態が変わった"
}

# 書き込みの唯一の入口。判定に使った観測の直後に、run・ラベルの一覧（管理対象の番号・種別・目印）・（ラベルの作成と起票では）
# ラベル・残す Issue・対象の Issue を取り直し、判定したときと同じときだけ書き込む。結果は WRITE に入れる:
# none（書き込んでいない）/ ok / refused（状態行が 4xx。408 を除く。サーバーが断った）/ unknown（それ以外。成否が分からない）
gh_write() { # メソッド、以降は gh api の引数
  local snapshot=${SNAPSHOT} listed=${LISTED_INFO} label=${LABEL_STATE} number
  WRITE=none
  resolve_latest || return 1
  if [ "${SNAPSHOT}" != "${snapshot}" ]; then
    changed
    return 1
  fi
  read_list || return 1
  if [ "${LISTED_INFO}" != "${listed}" ]; then
    changed
    return 1
  fi
  if [ -z "${TARGET}" ]; then
    observe_label || return 1
    if [ "${LABEL_STATE}" != "${label}" ]; then
      changed
      return 1
    fi
  fi
  if [ -n "${TARGET}" ]; then
    # 残す Issue は種別と目印まで（更新に使う）、それ以外の対象は管理対象かどうか（ラベルの付かなかった起票かどうか）を比べる。
    # 対象の種別は一覧から読んだもので古いことがあり、close には使わないので比べない
    for number in $(printf '%s\n' "${KEEP}" "${TARGET}" | uniq); do
      fetch_kind "${number}" || return 1
      if [ "${number}" = "${KEEP}" ]; then
        has "${KINDS}" "${number}/${FOUND}" && has "${MARKS}" "${number}=${FOUND_BY}" && continue
      elif [ "$(judged_class "${number}")" = "$(class_of "${FOUND}")" ]; then
        continue
      else
        # 一覧が古かった番号は、この後の観測で単体取得する
        has "${RECHECK}" "${number}" || RECHECK="${RECHECK} ${number}"
      fi
      changed
      return 1
    done
    # ラベルの付かなかった起票の close は、直前の一覧と単体取得で集めた観測（印が消えた行で見たラベルを含む）までを入れて、
    # 判定と同じ規則で評価し直す。判定時の分類と比べるだけでは、確認の途中で見たラベルを見落とす（FOUND は最後に取得した対象のもの）
    if [ "${ACTION}" = close-orphan ] && ! is_orphan "${TARGET}" "${FOUND}"; then
      changed
      return 1
    fi
  fi
  spend 1
  WRITE=unknown
  WRITES=$((WRITES + 1))
  echo "main-red-issue: ${ACTION} ${TARGET}"
  if gh_status -X "$@"; then
    WRITE=ok
    return 0
  fi
  case "${STATUS}" in
    "HTTP 408") ;;
    "HTTP 4"*) WRITE=refused ;;
  esac
  return 1
}

# 判定した run から TITLE・BODY を作る（KIND は judge が決める）。conclusion は固定の語彙だけを出す
compose() { # [本文に足す目印]
  local summary guide conclusion=${RUN_CONCLUSION} name=${NAME:-名前不明の workflow}
  case "${conclusion}" in
    failure | cancelled | timed_out | startup_failure | action_required | stale | neutral | skipped) ;;
    *) conclusion=unknown ;;
  esac
  if [ "${KIND}" = failure ]; then
    TITLE="${BRANCH} の CI が失敗: ${name}"
    summary="\`${BRANCH}\` の最新の実行が**失敗**しました。"
    guide="原因を直すか、一時的な失敗なら再実行してください。"
  else
    TITLE="${BRANCH} の CI が検証されないまま終了: ${name}"
    summary="\`${BRANCH}\` の最新の実行が、**検証されないまま終わりました**（検証に失敗したとは限りません）。"
    guide="再実行するか、次の push で \`${BRANCH}\` を検証してください。"
  fi
  BODY="${MARKER}
<!-- main-red-kind:${KIND} -->
${1:+$1
}${summary}

- workflow: \`${name}\`
- conclusion: \`${conclusion}\`
- 実行: https://github.com/${GH_REPO}/actions/runs/${RUN_ID}

${guide}

この内容は通知したときのものです。\`${BRANCH}\` の最新の実行が成功すると、この Issue は自動で close されます。"
}

# 起票する。送ったら、番号を読めなければ成否が不明とし、作成者の一覧から探す。サーバーが断った（4xx）ときも、起票されて
# いることがある（サーバーの不具合）ので同じに扱う。作成者の一覧もラベルの一覧も反映が遅れうるので、一覧に無いことは
# 起票されていない証拠にならない（遅れて先頭に現れた起票は、読み終えた範囲にあって見落としうる）。成否が不明な間は judge が
# 書き込みも終了もしないので、この起動では起票し直さない（見つからなければ失敗する）
create_issue() {
  local number labels
  compose "${RUN_MARKER}"
  gh_write POST "repos/${GH_REPO}/issues" -f "title=${TITLE}" -f "body=${BODY}" -f "labels[]=${LABEL}" \
    --jq "${COMMON_JQ} [(.number | tostring), (if labeled then \"labeled\" else \"unlabeled\" end)] | @tsv" || OUT=""
  [ "${WRITE}" != none ] || return 0
  CREATE=unknown
  IFS=$'\t' read -r number labels <<< "${OUT}"
  if is_number "${number}"; then
    created_is "${number}"
    if [ "${labels}" = labeled ]; then saw_label "${number}"; saw_mine_label "${number}"; fi
  fi
}

# 判定した書き込みを 1 件行い、結果を覚える。応答を受け取ったときだけ 0。
# 応答を受け取った書き込みは、その内容によらず繰り返さない（反映は judge が観測で確かめる）
act() {
  case "${ACTION}" in
    label)
      gh_write POST "repos/${GH_REPO}/labels" -f "name=${LABEL}" -f color=B60205 \
        -f "description=CI の赤の通知（main-red-issue が管理）" --jq .name || true
      ;;
    create) create_issue ;;
    update)
      # 起票元の目印は残す（応答を受け取れなかった起票を、起票した通知が探す手がかり）
      compose "$(tr ',' '\n' <<< "${KEEP_BY}" | sed -n 's/^\(.\{1,\}\)$/<!-- main-red-by:\1 -->/p')"
      gh_write PATCH "repos/${GH_REPO}/issues/${TARGET}" -f "title=${TITLE}" -f "body=${BODY}" --jq .number || true
      ;;
    close)
      gh_write PATCH "repos/${GH_REPO}/issues/${TARGET}" -f state=closed -f state_reason=completed --jq .number || true
      ;;
    close-duplicate | close-orphan)
      gh_write PATCH "repos/${GH_REPO}/issues/${TARGET}" -f state=closed -f state_reason=not_planned --jq .number || true
      ;;
  esac
  case "${WRITE}" in
    none) return 1 ;;
    refused)
      REFUSED="${REFUSED} ${ACTION}/${TARGET}"
      return 1
      ;;
  esac
  case "${ACTION}" in
    close) DID_CLOSE=yes ;;
    update) DID_UPDATE=yes ;;
    close-orphan) ORPHANED=yes ;;
  esac
  [ "${WRITE}" = ok ] || return 1
  case "${ACTION}" in
    label) LABEL_SENT=yes ;;
    update) UPDATED="${UPDATED} ${TARGET}" ;;
    close | close-duplicate | close-orphan) CLOSED="${CLOSED} ${TARGET}" ;;
  esac
}

# 書き込みの前に確保する API の呼び出しの数を NEED に入れる。書いた後に、予算の都合で確かめられなくなることが無いように、
# その書き込みの後に要りうる最大の回数を取る。直前の観測の一覧のページ P と、単体取得しうる番号の数 F と、残りの待ちの
# 数 R から、一覧を p ページ読む回数を L(p) = 2p（複数ページなら全ページを読み直す。1 ページなら 1）とする。
# 見積もった後に一覧が 1 ページ増えうる（待つ間や書いた後の観測の間の並行した起票）ので、どの一覧の項も 1 ページ多く数え、
# 起票はさらに起票する 1 件の分を足す
#   直前の確認 K = run 3 + タグ 1 + 一覧 L(P + 1) + ラベルか Issue 2
#   観測 1 回 O = run 3 + タグ 1 + 一覧 L(P + 1)（起票は L(P + 2)）+ 単体取得 F + ラベル 1
#     + 作成者の一覧 LOOKUP_PAGES（起票だけ。起票の後、成否が不明な間は judge が書き込まない）
#   F = この起動で見た・起票した番号（SEEN ∪ CREATED）のうち DONE でないものの数（起票は起票する 1 件を足す）。observe は
#     これらを、一覧から消えていれば（人が close したものなど）すべて単体取得する。書き込みの対象もこの中にある
#   書いた後の観測の回数 N = 確かめる観測 1 + 待った後の観測 R + 待ちを使い切った後の観測 1
# として K + 1 + N × O。起票はさらに、ラベルが付かなかったときの close とその確認を、起票の後の値（起票した番号は F に
# 入っていて、作成者の一覧は読まない）で K' + 1 + N × (O - 作成者の一覧) だけ足す（K' は一覧を L(P + 2) で数えた K）
list_cost() { # ページ数。複数ページなら全ページを読み直す
  if [ "$1" -le 1 ]; then echo 1; else echo $((2 * $1)); fi
}
reserve() {
  local check observe lookup=0 grow=0 rounds=2 delay number known=0
  for delay in ${waits}; do rounds=$((rounds + 1)); done
  for number in $(tr ' ' '\n' <<< "${SEEN} ${CREATED}" | sort -nu); do
    has "${DONE}" "${number}" || known=$((known + 1))
  done
  case "${ACTION}/${CREATE}" in
    create/*) lookup=${LOOKUP_PAGES} ;;
  esac
  [ "${ACTION}" != create ] || grow=1
  check=$((3 + 1 + $(list_cost $((LIST_PAGES + 1))) + 2))
  observe=$((3 + 1 + $(list_cost $((LIST_PAGES + 1 + grow))) + known + grow + 1))
  NEED=$((check + 1 + rounds * (observe + lookup)))
  if [ "${ACTION}" = create ]; then
    NEED=$((NEED + 3 + 1 + $(list_cost $((LIST_PAGES + 2))) + 2 + 1 + rounds * observe))
  fi
}

# 終わるのは、観測した状態が目標を満たしたとき（done）と、失敗したときだけ。書き込みは MAX_WRITES 回まで、
# 進まなかった周（観測できない・待つ・状態が変わった・断られた・応答が無い）の待ちは 3 回までなので、必ず終わる。
# 書き込みが上限に達した後も観測と判定は行い、書き込みが要るときだけ失敗する
waits="5 10 20"
while true; do
  if observe; then
    judge
    case "${ACTION}" in
      "done") finish "${RESULT}" ;;
      fail) die "起票した Issue にラベルが付かなかった" ;;
      "wait") ;;
      *)
        [ "${WRITES}" -lt "${MAX_WRITES}" ] || die "書き込みが 1 回の起動の上限（${MAX_WRITES} 回）に達した"
        reserve
        echo "main-red-issue: 予算 ${API_BUDGET} 回のうち ${CALLS} 回を使い、この書き込みに ${NEED} 回を確保する"
        if [ $((CALLS + NEED)) -gt "${API_BUDGET}" ]; then
          die "API の呼び出しの予算（${API_BUDGET} 回）が、次の書き込みとその確認に足りない"
        fi
        # 起票は、ラベルが付かなかったときの close の分も、書き込みの上限に残しておく
        if [ "${ACTION}" = create ] && [ $((WRITES + 2)) -gt "${MAX_WRITES}" ]; then
          die "書き込みの上限（${MAX_WRITES} 回）に、起票とその後始末の分が残っていない"
        fi
        if act; then continue; fi
        ;;
    esac
  fi
  if [ -z "${waits}" ]; then
    # 待ちを使い切っても、書き込まずにもう一度だけ観測し、目標を満たしていれば正常に終わる（並行した通知が進めた場合など）
    if observe; then
      judge
      [ "${ACTION}" != "done" ] || finish "${RESULT}"
    fi
    die "目標の状態にできなかったか、確かめられなかった（この run を再実行すると、その時点の状態で判定し直す）"
  fi
  delay=${waits%% *}
  waits=${waits#"${delay}"}
  waits=${waits# }
  sleep "${delay}"
done
