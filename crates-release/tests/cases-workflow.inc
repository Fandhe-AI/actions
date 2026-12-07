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
    # ref の検査用の env が全ジョブに渡り、publish では認証より前に guard が走る（#480）
    ref_n="$(grep -c -F 'CR_EVENT_REF: ${{ github.ref }}' "${WORKFLOW}" || true)"
    db_n="$(grep -c -F 'CR_DEFAULT_BRANCH: ${{ github.event.repository.default_branch }}' "${WORKFLOW}" || true)"
    if [ "${ref_n}" -eq "${guard_n}" ] && [ "${db_n}" -eq "${guard_n}" ]; then
      t_ok "workflow: 全ジョブに CR_EVENT_REF・CR_DEFAULT_BRANCH を渡す"
    else
      t_ng "workflow: CR_EVENT_REF・CR_DEFAULT_BRANCH の数" "ref=${ref_n} default_branch=${db_n} guard=${guard_n}"
    fi
    order="$(awk '
      /^  publish:/ { inpub = 1; next }
      inpub && /^  [A-Za-z0-9_-]+:/ { inpub = 0 }
      inpub && /guard-inputs\.sh/ && !g { g = NR }
      inpub && /crates-io-auth-action/ && !a { a = NR }
      END { if (g && a && g < a) print "ok"; else print "ng g=" g " a=" a }' "${WORKFLOW}")"
    if [ "${order}" = ok ]; then t_ok "workflow: publish は認証より前に guard-inputs.sh を走らせる"; else t_ng "workflow: publish のステップの順" "${order}"; fi

    # crates-io-owners（設計 §7.7）。全ジョブの Validate inputs と、認証より前の precheck に渡す
    if grep -q -E '^      crates-io-owners:' "${WORKFLOW}"; then t_ok "workflow: crates-io-owners の input がある"; else t_ng "workflow: crates-io-owners の input が無い"; fi
    owners_env_n="$(grep -c -E '^[[:space:]]+CR_CRATES_IO_OWNERS: \$\{\{ inputs\.crates-io-owners \}\}$' "${WORKFLOW}" || true)"
    if [ "${owners_env_n}" -eq $((validate_n + 1)) ]; then
      t_ok "workflow: CR_CRATES_IO_OWNERS は Validate inputs の数 + precheck"
    else
      t_ng "workflow: CR_CRATES_IO_OWNERS の数" "env=${owners_env_n} validate=${validate_n}"
    fi
    pre_line="$(grep -n -F 'name: Check digest and published' "${WORKFLOW}" | head -1 | cut -d: -f1)"
    auth_line="$(grep -n -F 'name: Authenticate' "${WORKFLOW}" | head -1 | cut -d: -f1)"
    pre_env="$(sed -n "${pre_line:-1},$((${pre_line:-1} + 10))p" "${WORKFLOW}")"
    if [ -n "${pre_line}" ] && [ -n "${auth_line}" ] && [ "${pre_line}" -lt "${auth_line}" ] \
      && printf '%s\n' "${pre_env}" | grep -q 'CR_CRATES_IO_OWNERS:' && printf '%s\n' "${pre_env}" | grep -q 'CR_AUTH:'; then
      t_ok "workflow: precheck は Authenticate より前で owners と auth を受け取る"
    else
      t_ng "workflow: precheck の owners / auth / 順序"
    fi

    # 権限（docs/crates-release.md §7.5）。トップレベルに permissions を置かない（置くと宣言を持たない
    # publish がそれを引き継ぐ）。publish は宣言を持たず呼び出し側の権限を使い、他のジョブは contents: read だけ
    if grep -q -E '^permissions[[:space:]]*:' "${WORKFLOW}"; then
      t_ng "workflow: トップレベルに permissions を置かない"
    else
      t_ok "workflow: トップレベルに permissions を置かない"
    fi
    idn="$(grep -c -E '^[[:space:]]*id-token[[:space:]]*:' "${WORKFLOW}" || true)"
    if [ "${idn}" -eq 0 ]; then t_ok "workflow: id-token を宣言するジョブが無い"; else t_ng "workflow: id-token の宣言" "count=${idn}"; fi
    # ジョブごとの permissions を「<job> <宣言>」の行に要約する（宣言なしは -、ブロックの中身は ; 区切り）
    perms="$(awk '
      function flush() { if (job != "") { print job " " (seen ? (body == "" ? "{}" : body) : "-") } }
      /^jobs:[[:space:]]*$/ { injobs = 1; next }
      injobs && /^[^[:space:]#]/ { flush(); job = ""; injobs = 0; next }
      !injobs { next }
      /^  [A-Za-z0-9_-]+:[[:space:]]*$/ { flush(); job = $1; sub(/:$/, "", job); seen = 0; body = ""; inperm = 0; next }
      /^    permissions[[:space:]]*:/ {
        seen = 1; rest = $0; sub(/^    permissions[[:space:]]*:[[:space:]]*/, "", rest)
        if (rest != "") { body = rest; inperm = 0 } else { inperm = 1 }
        next
      }
      inperm && /^      [^[:space:]]/ { line = $0; sub(/^ +/, "", line); sub(/[[:space:]]+#.*$/, "", line); body = (body == "" ? line : body ";" line); next }
      inperm && /^    [^[:space:]]/ { inperm = 0 }
      END { flush() }
    ' "${WORKFLOW}")"
    njobs="$(printf '%s\n' "${perms}" | grep -c . || true)"
    if printf '%s\n' "${perms}" | grep -qx 'publish -'; then
      t_ok "workflow: publish は permissions を宣言しない（呼び出し側の権限を使う）"
    else
      t_ng "workflow: publish の permissions" "${perms}"
    fi
    others="$(printf '%s\n' "${perms}" | grep -v -E '^publish ' || true)"
    bad_jobs="$(printf '%s\n' "${others}" | grep -v -x -E '[A-Za-z0-9_-]+ contents: read' || true)"
    if [ "${njobs}" -ge 4 ] && [ -n "${others}" ] && [ -z "${bad_jobs}" ]; then
      t_ok "workflow: publish 以外のジョブは contents: read だけ（$((njobs - 1)) 件）"
    else
      t_ng "workflow: publish 以外のジョブの permissions" "${perms}"
    fi
    if grep -q -F 'id-token-guard.sh' "${WORKFLOW}"; then t_ok "workflow: publish で id-token の有無を確かめる"; else t_ng "workflow: id-token-guard.sh を呼ばない"; fi
    if grep -q -E 'secrets:[[:space:]]*inherit' "${WORKFLOW}"; then t_ng "workflow: secrets: inherit を使わない"; else t_ok "workflow: secrets: inherit を使わない"; fi
    if grep -q -E 'pull_request_target' "${WORKFLOW}"; then t_ng "workflow: pull_request_target を使わない"; else t_ok "workflow: pull_request_target を使わない"; fi
  )
fi
