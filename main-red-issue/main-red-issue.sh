#!/usr/bin/env bash
# 監視する workflow の main の最新の push run を調べ、成功以外なら Issue を起票し、成功なら close する。
# 判定に使うのは最新の run だけで、起動元の run は取得した値が古くないことの確認にだけ使う。
# 確かめられないとき（空・不一致・取得の失敗）は何も変更せず失敗する。
# bash 3.2 互換。外部コマンドは gh と基本コマンドだけ。gh の出力はログに出さない
# （workflow 名などの外部由来の値が workflow command として解釈されないようにする）。
#
# 入力（環境変数）: GH_TOKEN / GH_REPO / WORKFLOW_ID / WORKFLOW_NAME / TRIGGER_*
# 出力（$GITHUB_OUTPUT）: result
# shellcheck disable=SC2329 # retry 経由で呼ぶ関数がある
set -euo pipefail
export LC_ALL=C

: "${GITHUB_OUTPUT:?GITHUB_OUTPUT is required}"
: "${GITHUB_SERVER_URL:?GITHUB_SERVER_URL is required}"
: "${GH_REPO:?GH_REPO is required}"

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

is_number "${WORKFLOW_ID:-}" || die "workflow-id は先頭が 0 でない 15 桁以内の数字だけにする"
[[ "${GH_REPO}" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] || die "GH_REPO の形式が OWNER/REPO ではない"
[[ "${GITHUB_SERVER_URL}" =~ ^https://[A-Za-z0-9.-]+(:[0-9]+)?$ ]] || die "GITHUB_SERVER_URL の形式が不正"
command -v gh > /dev/null || die "gh CLI が見つからない"

# jq の式からは env で参照する
export LABEL="main-red:${WORKFLOW_ID}"
export MARKER="<!-- main-red-issue:${WORKFLOW_ID} -->"
export WORKFLOW_ID WORKFLOW_NAME="${WORKFLOW_NAME:-}"
LABEL_PATH="repos/${GH_REPO}/labels/main-red%3A${WORKFLOW_ID}"

ERR=$(mktemp "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/main-red-issue.XXXXXX")
trap 'rm -f "${ERR}"' EXIT

# gh の標準出力を OUT に入れる。失敗したときは HTTP ステータスだけをログに出す
gh_try() {
  local rc=0 status
  OUT=$(gh "$@" 2> "${ERR}") || rc=$?
  [ "${rc}" != 0 ] || return 0
  OUT=""
  status=$(grep -oE 'HTTP [0-9]{3}' "${ERR}" | tail -n 1) || status=""
  echo "main-red-issue: gh $1 が失敗した（終了コード ${rc} ${status:-HTTP ステータスなし}）"
  return 1
}

# 一時的な失敗に備えて 3 回まで試す（呼ばれる関数の中では set -e が効かないので、各所で明示的に返す）
retry() {
  local delay
  for delay in 5 10 ""; do
    if "$@"; then return 0; fi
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
     (if .event == "push" and .head_branch == "main" and (.workflow_id | tostring) == env.WORKFLOW_ID
         and .repository.id != null and .head_repository.id == .repository.id
      then "main-push" else "other" end)]
  | @tsv'

# 最新の run を RUN_ID / RUN_STATUS / RUN_CONCLUSION / NAME / SNAPSHOT に入れる。確かめられなければ 1
resolve_latest() {
  local id number attempt origin name_state
  gh_try run list --workflow "${WORKFLOW_ID}" --branch main --event push --limit 1 \
    --json databaseId,workflowName --jq "${LIST_JQ}" || return 1
  if [ -z "${OUT}" ]; then
    echo "main-red-issue: main の push の run が見つからない"
    return 1
  fi
  IFS=$'\t' read -r RUN_ID name_state NAME <<< "${OUT}"
  if ! is_number "${RUN_ID}"; then
    echo "main-red-issue: 一覧の run の ID を読めない"
    return 1
  fi
  gh_try api "repos/${GH_REPO}/actions/runs/${RUN_ID}" --jq "${RUN_JQ}" || return 1
  IFS=$'\t' read -r id number attempt RUN_STATUS RUN_CONCLUSION origin <<< "${OUT}"
  if [ "${id}" != "${RUN_ID}" ] || ! is_number "${number}" || ! is_number "${attempt}" || [ "${origin}" != main-push ]; then
    echo "main-red-issue: 最新の run が、監視する workflow の main への push の run だと確かめられない"
    return 1
  fi
  case "${RUN_STATUS}" in
    completed | queued | in_progress | waiting | requested | pending) ;;
    *)
      echo "main-red-issue: run の状態が想定外"
      return 1
      ;;
  esac
  # 起動元が監視対象の run のとき、取得した値がそれより古ければ使わない
  if [ "${TRIGGER_WORKFLOW_ID:-}" = "${WORKFLOW_ID}" ] && [ "${TRIGGER_EVENT:-}" = push ] &&
    [ "${TRIGGER_HEAD_BRANCH:-}" = main ] && [ "${TRIGGER_HEAD_REPO:-}" = "${GH_REPO}" ]; then
    if ! is_number "${TRIGGER_RUN_ID:-}" || ! is_number "${TRIGGER_RUN_NUMBER:-}" || ! is_number "${TRIGGER_RUN_ATTEMPT:-}"; then
      echo "main-red-issue: 起動元の run の番号を読めない"
      return 1
    fi
    if [ "${number}" -lt "${TRIGGER_RUN_NUMBER}" ]; then
      echo "main-red-issue: 一覧の最新の run が起動元の run より古い"
      return 1
    fi
    if [ "${RUN_ID}" = "${TRIGGER_RUN_ID}" ]; then
      if [ "${attempt}" -lt "${TRIGGER_RUN_ATTEMPT}" ] ||
        { [ "${attempt}" = "${TRIGGER_RUN_ATTEMPT}" ] && [ "${RUN_STATUS}" != completed ]; }; then
        echo "main-red-issue: 取得した run の状態が起動元の完了より古い"
        return 1
      fi
    fi
  fi
  if [ "${name_state}" != same ]; then
    echo "main-red-issue: workflow-name が API の workflow 名と違う（Issue には API の値を使う）"
  fi
  SNAPSHOT="${RUN_ID} ${attempt} ${RUN_STATUS} ${RUN_CONCLUSION}"
}

must_resolve() {
  retry resolve_latest || die "最新の run を確かめられなかった（Issue は変更していない）"
}

# 書き込みの直前に run を取り直し、判定したときと同じなら 0
unchanged() {
  local before=${SNAPSHOT}
  must_resolve
  [ "${SNAPSHOT}" = "${before}" ]
}

# この action が作った open な Issue の番号を昇順で OWN に入れる（PR と、他人が同じラベルを付けた Issue は含めない）。
# gh issue list --label は検索の索引を経由し直前の起票を見落としうるので、REST の一覧を全ページ読む
OWN_JQ='.[]
  | select(.pull_request == null and .state == "open"
      and .user.login == "github-actions[bot]" and .user.type == "Bot"
      and (.labels | map(.name | ascii_downcase) | index(env.LABEL)) != null
      and ((.body // "") | contains(env.MARKER)))
  | .number'
list_own() {
  local number
  OWN=""
  gh_try api -X GET --paginate "repos/${GH_REPO}/issues" -f state=open -f "labels=${LABEL}" -F per_page=100 \
    --jq "${OWN_JQ}" || return 1
  for number in ${OUT}; do
    is_number "${number}" || return 1
  done
  [ -z "${OUT}" ] || OWN=$(printf '%s\n' "${OUT}" | sort -n)
}

close_issue() { # 番号 理由
  gh_try api -X PATCH "repos/${GH_REPO}/issues/$1" -f state=closed -f "state_reason=$2" --jq .state || return 1
  [ "${OUT}" = closed ]
}

# 既存のラベルの色と説明は変えない。並行して作られた場合は作成が失敗するので、存在を確かめ直す
ensure_label() {
  if gh_try api "${LABEL_PATH}" --jq .name; then return 0; fi
  echo "main-red-issue: ラベルを確認できないので作成する"
  if gh_try api -X POST "repos/${GH_REPO}/labels" -f "name=${LABEL}" -f color=B60205 \
    -f "description=main の CI の赤の通知（main-red-issue が管理）" --jq .name; then return 0; fi
  gh_try api "${LABEL_PATH}" --jq .name
}

# conclusion を KIND（failure / unverified）と、本文に出す固定の語彙に変換する
classify() {
  KIND=unverified
  case "${RUN_CONCLUSION}" in
    failure) KIND=failure ;;
    cancelled | timed_out | startup_failure | action_required | stale | neutral | skipped) ;;
    *) RUN_CONCLUSION=unknown ;;
  esac
}

compose() {
  local summary guide name=${NAME:-名前不明の workflow}
  if [ "${KIND}" = failure ]; then
    TITLE="main の CI が失敗: ${name}"
    summary="main の最新の実行が**失敗**しました。"
    guide="原因を直すか、一時的な失敗なら再実行してください。"
  else
    TITLE="main の CI が検証されないまま終了: ${name}"
    summary="main の最新の実行が、**検証されないまま終わりました**（検証に失敗したとは限りません）。"
    guide="再実行するか、次の push で main を検証してください。"
  fi
  BODY="${MARKER}
${summary}

- workflow: \`${name}\`
- conclusion: \`${RUN_CONCLUSION}\`
- 実行: ${GITHUB_SERVER_URL}/${GH_REPO}/actions/runs/${RUN_ID}

${guide}

この内容は起票したときのものです。main の最新の実行が成功すると、この Issue は自動で close されます。"
}

# 起票を 1 回試す。応答を受け取れなかった起票が成功していた場合に重複しないよう、毎回一覧してから作る
create_issue() {
  local number labeled
  list_own || return 1
  if [ -n "${OWN}" ]; then return 0; fi
  gh_try api -X POST "repos/${GH_REPO}/issues" -f "title=${TITLE}" -f "body=${BODY}" -f "labels[]=${LABEL}" \
    --jq '[(.number | tostring), (if (.labels | map(.name | ascii_downcase) | index(env.LABEL)) != null then "labeled" else "unlabeled" end)] | @tsv' ||
    return 1
  IFS=$'\t' read -r number labeled <<< "${OUT}"
  is_number "${number}" || die "起票の応答を読めない"
  if [ "${labeled}" != labeled ]; then
    # ラベルの無い Issue は重複の判定に使えず、起動のたびに増えるので残さない
    close_issue "${number}" not_planned || true
    die "起票した Issue にラベルが付かなかった"
  fi
  CREATED=${number}
}

# 並行して起票された場合に 1 件へ揃える（番号が最小のものを残すので、どの実行も同じ結論になる）
dedupe() {
  local number keep=""
  if ! list_own; then
    echo "::warning::main-red-issue: 起票後の重複を確かめられなかった"
    return 0
  fi
  for number in ${OWN}; do
    if [ -z "${keep}" ]; then
      keep=${number}
    elif ! close_issue "${number}" not_planned; then
      echo "::warning::main-red-issue: 重複した Issue を close できなかった"
    fi
  done
  [ -z "${keep}" ] || [ "${keep}" = "${CREATED}" ] || finish already-open
}

for _ in 1 2 3; do
  must_resolve
  [ "${RUN_STATUS}" = completed ] || finish pending
  retry list_own || die "Issue の一覧を取得できなかった（Issue は変更していない）"
  if [ "${RUN_CONCLUSION}" = success ]; then
    [ -n "${OWN}" ] || finish nothing-to-close
    unchanged || continue
    failed=0
    for issue in ${OWN}; do
      retry close_issue "${issue}" completed || failed=1
    done
    [ "${failed}" = 0 ] || die "close できなかった Issue がある"
    finish closed
  fi
  [ -z "${OWN}" ] || finish already-open
  retry ensure_label || die "ラベルを用意できなかった（起票していない）"
  unchanged || continue
  classify
  compose
  CREATED=""
  retry create_issue || die "Issue を起票できなかった"
  [ -n "${CREATED}" ] || finish already-open
  dedupe
  finish opened
done
die "判定の間に最新の run が変わり続けた（Issue は変更していない）"
