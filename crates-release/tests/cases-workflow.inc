# shellcheck shell=bash disable=SC2034,SC2163,SC2030,SC2031,SC2154,SC2155,SC2016,SC2153
# reusable workflow（crates-release.yml）の静的な不変条件。第 3 引数があるときだけ検査する

if [ -n "${WORKFLOW}" ]; then
  (
    new_case
    OUT="${c}/out"
    : > "${OUT}"
    # 外部の action はすべて 40 桁の SHA で固定する（./ のローカル参照を除く）
    bad="$(grep -E '^[[:space:]]*(-[[:space:]]+)?uses:' "${WORKFLOW}" | grep -v -E 'uses:[[:space:]]+\./' \
      | grep -v -E 'uses:[[:space:]]+[^[:space:]@]+@[0-9a-f]{40}([[:space:]]|$)' || true)"
    if [ -z "${bad}" ]; then t_ok "workflow: uses はすべて 40 桁 SHA"; else t_ng "workflow: uses が SHA 固定でない" "${bad}"; fi
    nuses="$(grep -c -E '^[[:space:]]*(-[[:space:]]+)?uses:' "${WORKFLOW}" || true)"
    if [ "${nuses}" -ge 1 ]; then t_ok "workflow: uses を検出できる"; else t_ng "workflow: uses が 0 件"; fi

    guard_n="$(grep -c 'guard-inputs.sh' "${WORKFLOW}" || true)"
    validate_n="$(grep -c -E 'name: Validate inputs' "${WORKFLOW}" || true)"
    tools_n="$(grep -c -F 'job.workflow_sha' "${WORKFLOW}" || true)"
    if [ "${guard_n}" -ge 4 ] && [ "${guard_n}" -eq "${validate_n}" ]; then
      t_ok "workflow: 全ジョブの Validate inputs が guard-inputs.sh を呼ぶ（${guard_n}）"
    else
      t_ng "workflow: Validate inputs と guard-inputs.sh の数" "guard=${guard_n} validate=${validate_n}"
    fi
    if [ "${tools_n}" -ge "${guard_n}" ]; then t_ok "workflow: tools は job.workflow_sha で取得する"; else t_ng "workflow: job.workflow_sha の数" "${tools_n}"; fi

    idn="$(grep -c -E 'id-token:[[:space:]]*write' "${WORKFLOW}" || true)"
    idline="$(grep -n -E 'id-token:[[:space:]]*write' "${WORKFLOW}" | head -1 | cut -d: -f1)"
    publine="$(grep -n -E '^  publish:' "${WORKFLOW}" | head -1 | cut -d: -f1)"
    if [ "${idn}" -eq 1 ] && [ -n "${publine}" ] && [ -n "${idline}" ] && [ "${idline}" -gt "${publine}" ]; then
      t_ok "workflow: id-token: write は publish ジョブだけ"
    else
      t_ng "workflow: id-token: write の位置" "count=${idn} line=${idline} publish=${publine}"
    fi
    if grep -q -E 'secrets:[[:space:]]*inherit' "${WORKFLOW}"; then t_ng "workflow: secrets: inherit を使わない"; else t_ok "workflow: secrets: inherit を使わない"; fi
    if grep -q -E 'pull_request_target' "${WORKFLOW}"; then t_ng "workflow: pull_request_target を使わない"; else t_ok "workflow: pull_request_target を使わない"; fi
  )
fi
