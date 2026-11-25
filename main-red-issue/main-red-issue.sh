#!/usr/bin/env bash
# 監視する workflow の BRANCH（既定は main）の最新の push run を調べ、成功以外なら Issue を起票し、成功なら close する。
# 赤か緑かの判定に使うのは最新の run だけで、起動元の run は、監視対象の完了イベントであることと、取得した値が
# 古くないことの確認に使う。確かめられないとき（起動元が監視対象でない・空・不一致・取得の失敗）は失敗し、
# それより後の書き込みをしない。
# bash 3.2 互換。外部コマンドは gh と基本コマンドだけ。gh の出力はログに出さない
# （workflow 名などの外部由来の値が workflow command として解釈されないようにする）。
#
# 入力（環境変数）: action.yml の env:
# 出力（$GITHUB_OUTPUT）: result
# shellcheck disable=SC2329 # retry 経由で呼ぶ関数がある
set -euo pipefail

# runner に残った設定（GH_HOST・GH_ENTERPRISE_TOKEN・GITHUB_TOKEN・GH_DEBUG・GH_FORCE_TTY・PAGER など）で gh の接続先・
# 資格情報・出力が変わらないよう、子プロセスに渡す環境変数を許可リストに絞る（この script からは値を参照できる）。
# PATH と、proxy・証明書の設定は runner のものを使う
shopt -u nocasematch
# shellcheck disable=SC2046 # 名前だけの一覧
unset -f $(compgen -A function) 2> /dev/null || true
for variable in $(compgen -e); do
  case "${variable}" in
    PATH | HOME | USERPROFILE | SYSTEMROOT | SystemRoot | WINDIR | TMPDIR | TEMP | TMP | GH_TOKEN | GH_REPO) ;;
    HTTP_PROXY | HTTPS_PROXY | NO_PROXY | ALL_PROXY | http_proxy | https_proxy | no_proxy | all_proxy) ;;
    SSL_CERT_FILE | SSL_CERT_DIR) ;;
    *) export -n "${variable?}" 2> /dev/null || true ;; # 変数名にならない名前は gh も読まない
  esac
done
export LC_ALL=C

# 固定の文だけを渡す（外部由来の値を混ぜない）
die() {
  echo "::error::main-red-issue: $1"
  exit 1
}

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
LABEL_PATH="repos/${GH_REPO}/labels/main-red%3A${WORKFLOW_ID}"

# gh の標準出力を OUT に入れる。失敗したときは HTTP ステータスだけをログに出す
gh_try() {
  local rc=0 status
  OUT=$(gh "$@" 2> "${ERR}") || rc=$?
  [ "${rc}" != 0 ] || return 0
  status=$(grep -oE 'HTTP [0-9]{3}' "${ERR}" | tail -n 1) || status=""
  echo "main-red-issue: gh $1 が失敗した（終了コード ${rc} ${status:-HTTP ステータスなし}）"
  return 1
}

# 一時的な失敗に備えて 3 回まで試す（呼ばれる関数の中では set -e が効かないので、各所で明示的に返す）。
# 0: 成功 / 1: 失敗 / 2: 最新の run か Issue が変わった（試し直さず、判定からやり直す）
retry() {
  local delay rc
  for delay in 5 10 ""; do
    rc=0
    "$@" || rc=$?
    [ "${rc}" = 1 ] || return "${rc}"
    [ -z "${delay}" ] || sleep "${delay}"
  done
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
  if [ "${name_state}" != same ]; then
    echo "main-red-issue: workflow-name が API の workflow 名と違う（Issue には API の値を使う）"
  fi
  SNAPSHOT="${RUN_ID} ${attempt} ${RUN_STATUS} ${RUN_CONCLUSION}"
}

must_resolve() {
  retry resolve_latest || die "最新の run を確かめられなかった"
}

# 書き込みの唯一の入口。呼ぶたびに（再試行も）run を取り直し、判定したときと違えば書き込まずに 2 を返す。
# 例外は write-always だけで、ラベルの付かなかった起票の後始末に使う
gh_write() { # write / write-always、メソッド、以降は gh api の引数
  local mode=$1 method=$2 before
  shift 2
  if [ "${mode}" != write-always ]; then
    before=${SNAPSHOT}
    must_resolve
    [ "${SNAPSHOT}" = "${before}" ] || return 2
  fi
  gh_try api -X "${method}" "$@"
}

# この action が作った open な Issue の番号を昇順で OWN に、最小の番号とその種別を KEEP / KEEP_KIND に入れる
# （PR と、他人が同じラベルを付けた Issue は含めない）。
# gh issue list --label は検索の索引を経由し直前の起票を見落としうるので、REST の一覧を全ページ読む
OWN_JQ='.[]
  | select(.pull_request == null and .state == "open"
      and .user.login == "github-actions[bot]" and .user.type == "Bot"
      and (.labels | map(.name | ascii_downcase) | index(env.LABEL)) != null
      and ((.body // "") | contains(env.MARKER)))
  | [.number,
     (if .body | contains("<!-- main-red-kind:failure -->") then "failure"
      elif .body | contains("<!-- main-red-kind:unverified -->") then "unverified"
      else "none" end)]
  | @tsv'
list_own() {
  local number kind
  OWN="" KEEP="" KEEP_KIND=""
  gh_try api -X GET --paginate "repos/${GH_REPO}/issues" -f state=open -f "labels=${LABEL}" -F per_page=100 \
    --jq "${OWN_JQ}" || return 1
  [ -n "${OUT}" ] || return 0
  while IFS=$'\t' read -r number kind; do
    if ! is_number "${number}"; then
      echo "main-red-issue: Issue の番号を読めない"
      return 1
    fi
    OWN="${OWN} ${number}"
    if [ -z "${KEEP}" ]; then KEEP=${number} KEEP_KIND=${kind}; fi
  done <<< "$(printf '%s\n' "${OUT}" | sort -n)"
}

close_issue() { # 番号 理由 [write-always]
  gh_write "${3:-write}" PATCH "repos/${GH_REPO}/issues/$1" -f state=closed -f "state_reason=$2" --jq .state || return $?
  [ "${OUT}" = closed ]
}

# OWN を順に close する（残す番号を渡すと、それ以外）。1 件でも失敗すれば 1、run が変われば残りを close せずに 2
close_own() { # 理由 [残す番号]
  local number rc failed=0
  for number in ${OWN}; do
    [ "${number}" != "${2:-}" ] || continue
    rc=0
    retry close_issue "${number}" "$1" || rc=$?
    [ "${rc}" != 2 ] || return 2
    [ "${rc}" = 0 ] || failed=1
  done
  return "${failed}"
}

# 既存のラベルの色と説明は変えない。並行して作られた場合は作成が失敗するので、存在を確かめ直す
ensure_label() {
  local rc=0
  if gh_try api "${LABEL_PATH}" --jq .name; then return 0; fi
  echo "main-red-issue: ラベルを確認できないので作成する"
  gh_write write POST "repos/${GH_REPO}/labels" -f "name=${LABEL}" -f color=B60205 \
    -f "description=CI の赤の通知（main-red-issue が管理）" --jq .name || rc=$?
  [ "${rc}" = 1 ] || return "${rc}"
  gh_try api "${LABEL_PATH}" --jq .name
}

# 判定した run から KIND（failure / unverified）・TITLE・BODY を作る。conclusion は固定の語彙だけを出す
compose() {
  local summary guide conclusion=${RUN_CONCLUSION} name=${NAME:-名前不明の workflow}
  KIND=unverified
  case "${conclusion}" in
    failure) KIND=failure ;;
    cancelled | timed_out | startup_failure | action_required | stale | neutral | skipped) ;;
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
${summary}

- workflow: \`${name}\`
- conclusion: \`${conclusion}\`
- 実行: https://github.com/${GH_REPO}/actions/runs/${RUN_ID}

${guide}

この内容は通知したときのものです。\`${BRANCH}\` の最新の実行が成功すると、この Issue は自動で close されます。"
}

# 起票を 1 回試す。応答を受け取れなかった起票が成功していた場合や、並行して起票された場合に重複しないよう、
# 毎回一覧してから作る。自作の Issue が現れていれば、起票せずに判定からやり直す
create_issue() {
  local number labeled
  list_own || return 1
  [ -z "${OWN}" ] || return 2
  gh_write write POST "repos/${GH_REPO}/issues" -f "title=${TITLE}" -f "body=${BODY}" -f "labels[]=${LABEL}" \
    --jq '[(.number | tostring), (if (.labels | map(.name | ascii_downcase) | index(env.LABEL)) != null then "labeled" else "unlabeled" end)] | @tsv' ||
    return $?
  IFS=$'\t' read -r number labeled <<< "${OUT}"
  is_number "${number}" || die "起票の応答を読めない"
  if [ "${labeled}" != labeled ]; then
    # ラベルの無い Issue は以後の一覧に現れず、close も重複の判定もできない。最新の run が変わっていても
    # この起票が残ってよい理由は無いので、run を確かめずに close する
    retry close_issue "${number}" not_planned write-always || true
    die "起票した Issue にラベルが付かなかった"
  fi
  CREATED=${number}
}

# 題名と本文を今の内容に置き換える。open のままかどうかを UPDATED に入れる（close 済みでも開き直さない）
update_issue() { # 番号
  gh_write write PATCH "repos/${GH_REPO}/issues/$1" -f "title=${TITLE}" -f "body=${BODY}" \
    --jq '[.state, (if (.body // "") | contains("<!-- main-red-kind:failure -->") then "applied" else "ignored" end)] | @tsv' ||
    return $?
  case "${OUT}" in
    $'open\tapplied') UPDATED=yes ;;
    $'closed\tapplied') UPDATED="" ;;
    *) return 1 ;;
  esac
}

CREATED="" # この起動で起票した番号（判定をやり直しても残す。result は番号の一致だけで決める）
for _ in 1 2 3; do
  rc=0
  must_resolve
  [ "${RUN_STATUS}" = completed ] || finish pending
  retry list_own || die "Issue の一覧を取得できなかった"
  if [ "${RUN_CONCLUSION}" = success ]; then
    [ -n "${OWN}" ] || finish nothing-to-close
    close_own completed || rc=$?
    [ "${rc}" != 2 ] || continue
    [ "${rc}" = 0 ] || die "close できなかった Issue がある"
    finish closed
  fi

  compose
  if [ -z "${OWN}" ]; then
    retry ensure_label || rc=$?
    [ "${rc}" != 2 ] || continue
    [ "${rc}" = 0 ] || die "ラベルを用意できなかった（起票していない）"
    retry create_issue || rc=$?
    [ "${rc}" != 2 ] || continue
    [ "${rc}" = 0 ] || die "Issue を起票できなかった"
    # 並行して起票されていないか確かめる。自分の起票が現れない一覧は古いので、整理は次の起動に任せる
    if ! retry list_own; then
      echo "::warning::main-red-issue: 起票後の重複を確かめられなかった"
      finish opened
    fi
    [[ "${OWN} " == *" ${CREATED} "* ]] || finish opened
  fi
  result=already-open
  if [ "${KEEP}" = "${CREATED}" ]; then result=opened; fi
  # 未検証として知らせた後に失敗したら、1 度だけ内容を失敗に置き換える（失敗から未検証へは戻さない）
  if [ "${KIND}" = failure ] && [ "${KEEP_KIND}" = unverified ]; then
    retry update_issue "${KEEP}" || rc=$?
    [ "${rc}" != 2 ] || continue
    [ "${rc}" = 0 ] || die "Issue の内容を更新できなかった"
    [ -n "${UPDATED}" ] || continue
    result=updated
  fi
  # 番号が最小のものだけを残す（どの実行も同じ結論になるので、並行して起票されても 1 件に揃う）
  close_own not_planned "${KEEP}" || rc=$?
  [ "${rc}" != 2 ] || continue
  [ "${rc}" = 0 ] || echo "::warning::main-red-issue: 重複した Issue を close できなかった"
  finish "${result}"
done
die "判定の間に最新の run か Issue が変わり続けた"
