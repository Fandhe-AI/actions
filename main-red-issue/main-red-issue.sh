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
# 先頭の - は gh のオプションに、許可外の文字は Markdown や jq の値に影響しうるので受け付けない
if ! [[ "${BRANCH:-}" =~ ^[A-Za-z0-9_][A-Za-z0-9._/+-]{0,99}$ ]] || [[ "${BRANCH}" == *..* ]]; then
  die "branch は英数字か _ で始まる 100 文字以内の英数字と . _ / + - だけにする（.. は使えない）"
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

# gh の標準出力を OUT に、失敗したときの HTTP ステータスを STATUS に入れる。ログにはステータスだけを出す
gh_try() {
  local rc=0
  OUT=$(gh "$@" 2> "${ERR}") || rc=$?
  [ "${rc}" != 0 ] || return 0
  # 1 行目の最後のもの（gh: <本文> (HTTP 502)）。応答の本文に書かれた別のステータスを拾わない
  STATUS=$(head -n 1 "${ERR}" | grep -oE 'HTTP [0-9]{3}' | tail -n 1) || STATUS=""
  echo "main-red-issue: gh $1 が失敗した（終了コード ${rc} ${STATUS:-HTTP ステータスなし}）"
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
     (.status // "none"), (.conclusion // "none"),
     (if .event == "push" and .head_branch == env.BRANCH and (.workflow_id | tostring) == env.WORKFLOW_ID
         and (.repository.id | tostring) == env.REPOSITORY_ID and (.head_repository.id | tostring) == env.REPOSITORY_ID
      then "watched-push" else "other" end)]
  | @tsv'

SEEN_NUMBER=0 SEEN_ATTEMPT=0 SEEN_STATUS="" NAME_NOTICED=""
# 最新の run を RUN_ID / RUN_STATUS / RUN_CONCLUSION / NAME / SNAPSHOT に入れる。確かめられなければ 1
resolve_latest() {
  local id number attempt origin name_state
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

# 管理対象の Issue（この action が作ったもの）の条件。一覧と単体取得で同じ式を使う
COMMON_JQ='def mine: .pull_request == null and .user.login == "github-actions[bot]" and .user.type == "Bot"
    and (.repository_url | ascii_downcase) == ("https://api.github.com/repos/" + env.GH_REPO | ascii_downcase)
    and ((.body // "") | contains(env.MARKER));
  def labeled: (.labels | map(.name | ascii_downcase) | index(env.LABEL)) != null;
  def kind: if .body | contains("<!-- main-red-kind:failure -->") then "failure"
    elif .body | contains("<!-- main-red-kind:unverified -->") then "unverified" else "none" end;'
LIST_OWN_JQ="${COMMON_JQ} .[] | select(mine) | .number"
INSPECT_JQ="${COMMON_JQ} if (.number | tostring) != env.ISSUE or .state != \"open\" or (mine | not) then \"other\"
  elif labeled then kind
  elif .body | contains(env.RUN_MARKER) then \"unlabeled\" else \"other\" end"
# この起動が起票した Issue を、ラベルによらず作成者の一覧（新しい順の 1 ページ）から探す
LOOKUP_JQ="${COMMON_JQ} [.[] | select(mine and (.body | contains(env.RUN_MARKER))) | .number] | min // empty"

CREATE=none       # この起動の起票: none（していない）/ refused（断られた）/ unknown（成否が不明）/ done（番号が分かった）
CREATED=""        # その番号
CREATE_LABELED="" # 起票の応答でラベルが付いていれば yes
SEEN=""           # この起動で管理対象として見た番号
CLOSED=""         # close の応答を受け取った番号
UPDATED=""        # 更新の応答を受け取った番号
REFUSED=""        # 書き込みを断られた番号（後回しにする）
DID_CLOSE=""      # 緑の close を試みて、断られなかった
DID_UPDATE=""     # 更新を試みて、断られなかった

has() { # 番号の並び 番号
  [[ "$1 " == *" $2 "* ]]
}

# この起動の起票を作成者の一覧から探す。見つからないことは、起票されていない証拠にはしない（まだ現れていないだけかもしれない）
lookup_created() {
  gh_try api -X GET "repos/${GH_REPO}/issues" -f state=all -f "creator=github-actions[bot]" -f sort=created -f direction=desc \
    -F per_page=100 --jq "${LOOKUP_JQ}" || return 1
  if [ -n "${OUT}" ]; then CREATE="done" CREATED=${OUT}; fi
}

# 観測: run・管理対象の Issue・この起動の起票・（起票が要るとき）ラベルを取り直し、STATE にまとめる。
# 一覧は反映が遅れうるので、Issue の状態は 1 件ずつの取得で決め、この起動で見た番号も調べる。確かめられなければ 1
observe() {
  local number candidates
  OWN="" KINDS="" KEEP="" KEEP_KIND="" ORPHAN="" LABEL_STATE=""
  resolve_latest || return 1
  case "${CREATE}" in
    refused | unknown) lookup_created || return 1 ;;
  esac
  gh_try api -X GET --paginate "repos/${GH_REPO}/issues" -f state=open -f "labels=${LABEL}" -F per_page=100 \
    --jq "${LIST_OWN_JQ}" || return 1
  candidates=${OUT}
  for number in ${SEEN} ${CREATED}; do
    candidates="${candidates}"$'\n'"${number}"
  done
  for number in $(printf '%s\n' "${candidates}" | sort -nu); do
    inspect "${number}" || return 1
  done
  if [ -z "${OWN}" ] && [ "${RUN_STATUS}" = completed ] && [ "${RUN_CONCLUSION}" != success ]; then
    observe_label || return 1
  fi
  STATE="${SNAPSHOT}|${KINDS}|${LABEL_STATE}"
}

# Issue を 1 件取り直し、種別を FOUND に入れる
fetch_kind() { # 番号
  export ISSUE=$1
  if gh_try api "repos/${GH_REPO}/issues/$1" --jq "${INSPECT_JQ}"; then
    FOUND=${OUT}
  elif [ "${STATUS}" = "HTTP 410" ]; then
    FOUND=other # 削除済み
  else
    return 1
  fi
}

inspect() { # 番号
  if ! is_number "$1"; then
    echo "main-red-issue: Issue の番号を読めない"
    return 1
  fi
  fetch_kind "$1" || return 1
  case "${FOUND}" in
    failure | unverified | none)
      OWN="${OWN} $1"
      if [ -z "${KEEP}" ]; then KEEP=$1 KEEP_KIND=${FOUND}; fi
      has "${SEEN}" "$1" || SEEN="${SEEN} $1"
      ;;
    unlabeled)
      # 起票の応答でラベルを確かめたものは、人が外したので触らない
      if [ "$1" = "${CREATED}" ] && [ "${CREATE_LABELED}" != yes ]; then ORPHAN=$1; fi
      ;;
    other) ;;
    *)
      echo "main-red-issue: Issue の状態を読めない"
      return 1
      ;;
  esac
  KINDS="${KINDS} $1/${FOUND}"
}

observe_label() {
  if gh_try api "${LABEL_PATH}" --jq .name; then
    LABEL_STATE=exists
  elif [ "${STATUS}" = "HTTP 404" ]; then
    LABEL_STATE=missing
    echo "main-red-issue: ラベルが無い"
  else
    return 1
  fi
}

# 観測した状態から、次の 1 手を ACTION / TARGET に、目標を満たしていれば ACTION=done と RESULT に入れる
judge() {
  local number rest=""
  ACTION="" TARGET="" RESULT="" KIND=unverified
  if [ "${RUN_CONCLUSION}" = failure ]; then KIND=failure; fi
  if [ -n "${ORPHAN}" ]; then
    ACTION=close-orphan TARGET=${ORPHAN}
    return 0
  fi
  if [ "${CREATE}" = unknown ]; then
    ACTION="wait" # 不明な起票がある間は、もう一度起票も、終了もしない
    return 0
  fi
  if [ "${RUN_STATUS}" != completed ]; then
    ACTION="done" RESULT=pending
    return 0
  fi
  if [ "${RUN_CONCLUSION}" = success ]; then
    if [ -z "${OWN}" ]; then
      ACTION="done" RESULT=${DID_CLOSE:+closed}
      RESULT=${RESULT:-nothing-to-close}
      return 0
    fi
    ACTION="close" rest=${OWN}
  elif [ -z "${OWN}" ]; then
    if [ "${CREATE}" = "done" ]; then
      ACTION="wait" # 起票は起動ごとに 1 件まで。起票したものが管理対象から外れたら、起票し直さない
    elif [ "${LABEL_STATE}" = missing ]; then
      ACTION=label
    else
      ACTION=create
    fi
    return 0
  else
    # 未検証として知らせた後に失敗したら、1 度だけ内容を失敗に置き換える（失敗から未検証へは戻さない）
    if [ "${KIND}" = failure ] && [ "${KEEP_KIND}" = unverified ]; then
      ACTION=update TARGET=${KEEP}
      if has "${UPDATED}" "${TARGET}"; then ACTION="wait"; fi
      return 0
    fi
    # 番号が最小のものだけを残す（どの実行も同じ結論になる）
    for number in ${OWN}; do
      [ "${number}" = "${KEEP}" ] || rest="${rest} ${number}"
    done
    if [ -z "${rest}" ]; then
      ACTION="done" RESULT=${DID_UPDATE:+updated}
      if [ "${KEEP}" = "${CREATED}" ]; then RESULT=opened; fi
      RESULT=${RESULT:-already-open}
      return 0
    fi
    ACTION=close-duplicate
  fi
  # close の対象。応答を受け取ったものは反映を待ち、断られたものは後回しにする
  for number in ${rest}; do
    if ! has "${CLOSED}" "${number}" && ! has "${REFUSED}" "${number}"; then
      TARGET=${number}
      return 0
    fi
  done
  REFUSED=""
  for number in ${rest}; do
    if ! has "${CLOSED}" "${number}"; then
      TARGET=${number}
      return 0
    fi
  done
  ACTION="wait"
}

changed() {
  echo "main-red-issue: 判定した後に状態が変わった"
}

# 書き込みの唯一の入口。直前に観測し直し、判定したときの状態（run・管理対象の Issue の集合・残す Issue・ラベル）と
# 同じときだけ書き込む。観測には時間がかかるので、最後に run と、残す Issue・対象の Issue をもう一度確かめる。結果は WRITE に入れる:
# none（書き込んでいない）/ ok / refused（HTTP 4xx。サーバーが断った）/ unknown（それ以外。成否が分からない）
gh_write() { # メソッド、以降は gh api の引数
  local judged=${STATE} snapshot number
  WRITE=none
  observe || return 1
  if [ "${STATE}" != "${judged}" ]; then
    changed
    return 1
  fi
  snapshot=${SNAPSHOT}
  resolve_latest || return 1
  if [ "${SNAPSHOT}" != "${snapshot}" ]; then
    changed
    return 1
  fi
  if [ -n "${TARGET}" ]; then
    for number in $(printf '%s\n' "${KEEP}" "${TARGET}" | uniq); do
      fetch_kind "${number}" || return 1
      if ! has "${KINDS}" "${number}/${FOUND}"; then
        changed
        return 1
      fi
    done
  fi
  WRITE=unknown
  echo "main-red-issue: ${ACTION} ${TARGET}"
  if gh_try api -X "$@"; then
    WRITE=ok
    return 0
  fi
  case "${STATUS}" in
    "HTTP 408") ;;
    "HTTP 4"*) WRITE=refused ;;
  esac
  return 1
}

create_label() {
  gh_write POST "repos/${GH_REPO}/labels" -f "name=${LABEL}" -f color=B60205 \
    -f "description=CI の赤の通知（main-red-issue が管理）" --jq .name
}

close_issue() { # 番号 理由
  gh_write PATCH "repos/${GH_REPO}/issues/$1" -f state=closed -f "state_reason=$2" --jq .state || return 1
  [ "${OUT}" = closed ] || return 1
  CLOSED="${CLOSED} $1"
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

create_issue() {
  local number labels rc=0
  compose "${RUN_MARKER}"
  gh_write POST "repos/${GH_REPO}/issues" -f "title=${TITLE}" -f "body=${BODY}" -f "labels[]=${LABEL}" \
    --jq "${COMMON_JQ} [(.number | tostring), (if labeled then \"yes\" else \"no\" end)] | @tsv" || rc=1
  case "${WRITE}" in
    none) return 1 ;;
    refused)
      CREATE=refused
      return 1
      ;;
  esac
  CREATE=unknown
  [ "${rc}" = 0 ] || return 1
  IFS=$'\t' read -r number labels <<< "${OUT}"
  is_number "${number}" || return 1
  CREATE="done" CREATED=${number} CREATE_LABELED=${labels}
}

# 題名と本文を今の内容に置き換える（close 済みでも開き直さない）
update_issue() { # 番号
  compose
  gh_write PATCH "repos/${GH_REPO}/issues/$1" -f "title=${TITLE}" -f "body=${BODY}" --jq "${COMMON_JQ} kind" || return 1
  [ "${OUT}" = failure ] || return 1
  UPDATED="${UPDATED} $1"
}

# 判定した 1 手を行う。進んだと言えるとき（応答を受け取ったとき）だけ 0
act() {
  local rc=0
  WRITE=none
  case "${ACTION}" in
    label) create_label || rc=1 ;;
    create) create_issue || rc=1 ;;
    update) update_issue "${TARGET}" || rc=1 ;;
    close) close_issue "${TARGET}" completed || rc=1 ;;
    close-duplicate | close-orphan) close_issue "${TARGET}" not_planned || rc=1 ;;
    *) return 1 ;; # wait
  esac
  case "${WRITE}" in
    ok | unknown)
      if [ "${ACTION}" = close ]; then DID_CLOSE=yes; fi
      if [ "${ACTION}" = update ]; then DID_UPDATE=yes; fi
      if [ "${ACTION}" = close-orphan ]; then ORPHANED=yes; fi
      ;;
    refused) REFUSED="${REFUSED} ${TARGET}" ;;
  esac
  return "${rc}"
}

# 進まなかった周（観測できない・状態が変わった・応答が無い・反映を待つ）は 3 回まで待ってやり直す。
# 進んだ周も含めて 20 周までにする（書き込みが続いても必ず終わる）
ORPHANED=""
waits="5 10 20"
for ((round = 0; round < 20; round++)); do
  if observe; then
    judge
    if [ "${ACTION}" = "done" ]; then finish "${RESULT}"; fi
    if [ -n "${ORPHANED}" ] && [ -z "${OWN}${ORPHAN}" ]; then die "起票した Issue にラベルが付かなかった"; fi
    if act; then continue; fi
  fi
  [ -n "${waits}" ] || die "目標の状態にできなかったか、確かめられなかった（この run を再実行すると、その時点の状態で判定し直す）"
  delay=${waits%% *}
  waits=${waits#"${delay}"}
  waits=${waits# }
  sleep "${delay}"
done
die "書き込みの回数が上限に達した"
