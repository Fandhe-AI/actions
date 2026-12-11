# shellcheck shell=bash disable=SC2034,SC2163,SC2030,SC2031,SC2154,SC2155,SC2016,SC2153
# reusable workflow（crates-release.yml）の静的な不変条件。第 3 引数があるときだけ検査する

if [ -n "${WORKFLOW}" ]; then
  # ---- publish ジョブの構造（#482）。dry-run の run では publish が skipped になるため、静的に固定する ----
  # jobs の各行（コメント除く）を「ジョブ ID<TAB>ステップ番号<TAB>ステップ名<TAB>行」にして照合する。
  # ステップ番号 0 とステップ名 - はジョブ直下の行。YAML は解釈せず、行単位の完全一致（fail-closed）
  pa_annotate() { # <workflow>
    awk '
      /^jobs:[[:space:]]*$/ { inj = 1; next }
      inj && /^[^[:space:]#]/ { inj = 0 }
      !inj { next }
      /^[[:space:]]*#/ { next }
      /^  [A-Za-z0-9_-]+:[[:space:]]*$/ { job = $1; sub(/:$/, "", job); n = 0; step = "-"; print job "\t0\t-\t" $0; next }
      /^    [A-Za-z0-9_-]+:/ { n = 0; step = "-" }
      /^      - / { n++; step = "?"; if ($0 ~ /^      - name:/) { step = $0; sub(/^      - name:[[:space:]]*/, "", step) } }
      { print job "\t" n "\t" step "\t" $0 }
    ' "$1"
  }
  pa_cnt() { # <job|*> <step|*|-> <eq|pre|sub> <text> -> 一致した行数
    PA_T="$4" awk -F'\t' -v J="$1" -v S="$2" -v M="$3" '
      BEGIN { T = ENVIRON["PA_T"]; n = 0 }
      (J == "*" || $1 == J) && (S == "*" || $3 == S) {
        if (M == "eq") { if ($4 == T) n++ }
        else if (M == "pre") { if (index($4, T) == 1) n++ }
        else if (index($4, T) > 0) n++
      }
      END { print n }' "${PA}"
  }
  pa_steps() { # <job> <substr> -> 含むステップの「番号<TAB>名」（重複なし）
    PA_T="$2" awk -F'\t' -v J="$1" 'BEGIN { T = ENVIRON["PA_T"] } $1 == J && $2 > 0 && index($4, T) > 0 && !seen[$2]++ { print $2 "\t" $3 }' "${PA}"
  }
  pa_num() { # <job> <name> -> その名前のステップがちょうど 1 つのときだけ番号
    local r
    r="$(awk -F'\t' -v J="$1" -v S="$2" '$1 == J && $2 > 0 && $3 == S && !seen[$2]++ { print $2 }' "${PA}")"
    if [ "$(printf '%s\n' "${r}" | grep -c .)" -eq 1 ]; then printf '%s' "${r}"; else echo "S1: $1 に ${2} が 1 つでない" >> "${PW}"; fi
  }
  pa_one() { # <job> <substr> <name> -> substr を含むステップが 1 つで名前が一致するときだけ番号
    local r
    r="$(pa_steps "$1" "$2")"
    if [ "$(printf '%s\n' "${r}" | grep -c .)" -eq 1 ] && [ "$(printf '%s' "${r}" | cut -f2)" = "$3" ]; then
      printf '%s' "${r}" | cut -f1
    else
      echo "S1: $1 の ${3}（${2}）が 1 つでない: $(printf '%s' "${r}" | tr '\t\n' ': ')" >> "${PW}"
    fi
  }
  pa_want() { # <理由> <期待> <実際>
    [ "$2" = "$3" ] || echo "$1（期待 $2・実際 $3）" >> "${PW}"
  }

  # publish ジョブの構造の検査。成功は 0、失敗は 1 と理由（先頭にタグ）を ${c}/why に書く
  check_publish_structure() { # <workflow>
    PA="${c}/ann"
    PW="${c}/why"
    : > "${PW}"
    pa_annotate "$1" > "${PA}"
    local N_val N_idt N_co N_pre N_auth N_po N_pt r s
    # publish のジョブ直下: needs・if・environment（行全体の一致。付け足しや別形式は失敗）
    pa_want "P1: publish の needs が [package, build, verify] でない" 1 "$(pa_cnt publish - eq '    needs: [package, build, verify]')"
    pa_want "P1: publish の needs の行が 1 つでない" 1 "$(pa_cnt publish - pre '    needs:')"
    pa_want "P2: publish の if が inputs.mode == 'publish' だけでない" 1 "$(pa_cnt publish - eq "    if: inputs.mode == 'publish'")"
    pa_want "P2: publish の if の行が 1 つでない" 1 "$(pa_cnt publish - pre '    if:')"
    pa_want "P3: publish の environment が inputs.environment でない" 1 "$(pa_cnt publish - eq '    environment: ${{ inputs.environment }}')"
    pa_want "P3: publish の environment の行が 1 つでない" 1 "$(pa_cnt publish - pre '    environment:')"
    # ステップを内容で特定し、出現数を数える
    N_val="$(pa_one publish 'guard-inputs.sh' 'Validate inputs')"
    N_idt="$(pa_one publish 'id-token-guard.sh' 'Check id-token permission')"
    N_co="$(pa_one publish 'actions/checkout@' 'Checkout')"
    N_pre="$(pa_one publish 'publish.sh" precheck' 'Check digest and published')"
    N_auth="$(pa_one publish 'rust-lang/crates-io-auth-action@' 'Authenticate')"
    N_po="$(pa_num publish 'Publish (oidc)')"
    N_pt="$(pa_num publish 'Publish (token)')"
    r="$(pa_steps publish 'publish.sh" publish' | cut -f1 | sort | tr '\n' ' ')"
    pa_want "S1: publish.sh publish を呼ぶステップが Publish (oidc)・Publish (token) の 2 つでない" "$(printf '%s\n%s\n' "${N_po}" "${N_pt}" | sort | tr '\n' ' ')" "${r}"
    pa_want "S1: crates-io-auth-action がファイル全体で 1 回でない" 1 "$(pa_cnt '*' '*' sub 'crates-io-auth-action@')"
    pa_want "S1: id-token-guard.sh がファイル全体で 1 回でない" 1 "$(pa_cnt '*' '*' sub 'id-token-guard.sh')"
    pa_want "S1: Authenticate に id: auth が無い" 1 "$(pa_cnt publish Authenticate eq '        id: auth')"
    # 認証より前の検査の順序
    if [ -n "${N_val}" ] && [ -n "${N_idt}" ] && [ -n "${N_co}" ] && [ -n "${N_pre}" ] && [ -n "${N_auth}" ] && [ -n "${N_po}" ] && [ -n "${N_pt}" ]; then
      [ "${N_val}" -lt "${N_idt}" ] && [ "${N_idt}" -lt "${N_co}" ] && [ "${N_co}" -lt "${N_pre}" ] \
        && [ "${N_pre}" -lt "${N_auth}" ] && [ "${N_auth}" -lt "${N_po}" ] && [ "${N_auth}" -lt "${N_pt}" ] \
        || echo "S2: publish のステップの順が Validate inputs < Check id-token permission < Checkout < precheck < Authenticate < Publish でない" >> "${PW}"
    else
      echo "S2: ステップを特定できず順序を判定できない" >> "${PW}"
    fi
    # 前段の検査が条件や continue-on-error で飛ばされない
    for s in 'Validate inputs' 'Check digest and published'; do
      pa_want "S3: ${s} が if を持つ" 0 "$(pa_cnt publish "${s}" pre '        if:')"
      pa_want "S3: ${s} が continue-on-error を持つ" 0 "$(pa_cnt publish "${s}" pre '        continue-on-error:')"
    done
    pa_want "S3: Check id-token permission の if が inputs.auth == 'oidc' でない" 1 "$(pa_cnt publish 'Check id-token permission' eq "        if: inputs.auth == 'oidc'")"
    pa_want "S3: Check id-token permission が continue-on-error を持つ" 0 "$(pa_cnt publish 'Check id-token permission' pre '        continue-on-error:')"
    # 認証方式ごとの条件
    for s in Authenticate 'Publish (oidc)'; do
      pa_want "C1: ${s} の if が inputs.auth == 'oidc' でない" 1 "$(pa_cnt publish "${s}" eq "        if: inputs.auth == 'oidc'")"
      pa_want "C1: ${s} の if の行が 1 つでない" 1 "$(pa_cnt publish "${s}" pre '        if:')"
    done
    pa_want "C1: Publish (token) の if が inputs.auth == 'token' でない" 1 "$(pa_cnt publish 'Publish (token)' eq "        if: inputs.auth == 'token'")"
    pa_want "C1: Publish (token) の if の行が 1 つでない" 1 "$(pa_cnt publish 'Publish (token)' pre '        if:')"
    # 認証方式ごとのトークンの分離
    pa_want "D1: Publish (oidc) の CARGO_REGISTRY_TOKEN が steps.auth.outputs.token だけでない" 1 "$(pa_cnt publish 'Publish (oidc)' eq '          CARGO_REGISTRY_TOKEN: ${{ steps.auth.outputs.token }}')"
    pa_want "D1: Publish (oidc) の CARGO_REGISTRY_TOKEN の行が 1 つでない" 1 "$(pa_cnt publish 'Publish (oidc)' pre '          CARGO_REGISTRY_TOKEN:')"
    pa_want "D1: Publish (oidc) が secrets を参照する" 0 "$(pa_cnt publish 'Publish (oidc)' sub 'secrets')"
    pa_want "D2: Publish (token) の CARGO_REGISTRY_TOKEN が secrets.CARGO_REGISTRY_TOKEN だけでない" 1 "$(pa_cnt publish 'Publish (token)' eq '          CARGO_REGISTRY_TOKEN: ${{ secrets.CARGO_REGISTRY_TOKEN }}')"
    pa_want "D2: Publish (token) の CARGO_REGISTRY_TOKEN の行が 1 つでない" 1 "$(pa_cnt publish 'Publish (token)' pre '          CARGO_REGISTRY_TOKEN:')"
    pa_want "D2: Publish (token) が steps.auth を参照する" 0 "$(pa_cnt publish 'Publish (token)' sub 'steps.auth')"
    pa_want "D3: secrets の参照が jobs 全体で 1 行でない" 1 "$(pa_cnt '*' '*' sub 'secrets')"
    pa_want "D3: secrets の参照が Publish (token) の外にある" 1 "$(pa_cnt publish 'Publish (token)' sub 'secrets')"
    pa_want "D3: steps.auth.outputs.token が 1 行でない" 1 "$(pa_cnt '*' '*' sub 'steps.auth.outputs.token')"
    pa_want "D3: steps.auth.outputs.token が Publish (oidc) の外にある" 1 "$(pa_cnt publish 'Publish (oidc)' sub 'steps.auth.outputs.token')"
    pa_want "D3: CARGO_REGISTRY_TOKEN の env が 2 行でない" 2 "$(pa_cnt '*' '*' sub 'CARGO_REGISTRY_TOKEN:')"
    pa_want "D3: CARGO_REGISTRY_TOKEN の env が 2 つの Publish の外にある" 2 "$(($(pa_cnt publish 'Publish (oidc)' sub 'CARGO_REGISTRY_TOKEN:') + $(pa_cnt publish 'Publish (token)' sub 'CARGO_REGISTRY_TOKEN:')))"
    # 全ジョブの checkout は github.sha を固定し、認証情報を残さない
    r="$(awk -F'\t' '
      $2 > 0 {
        k = $1 "/" $2
        if (index($4, "actions/checkout@")) co[k] = 1
        if ($4 == "          ref: ${{ github.sha }}") rf[k] = 1
        if ($4 == "          persist-credentials: false") pc[k] = 1
      }
      END { for (k in co) { n++; if (!rf[k] || !pc[k]) bad++ } print n + 0, bad + 0 }' "${PA}")"
    [ "${r% *}" -ge 4 ] || echo "K1: checkout が 4 つ未満（${r% *}）" >> "${PW}"
    [ "${r#* }" -eq 0 ] || echo "K1: ref: github.sha と persist-credentials: false を持たない checkout がある（${r#* }）" >> "${PW}"
    # package → build の needs と crates_json（ダイジェスト）の受け渡し
    pa_want "O1: build の needs が package だけでない" 1 "$(pa_cnt build - eq '    needs: package')"
    pa_want "O1: build の needs の行が 1 つでない" 1 "$(pa_cnt build - pre '    needs:')"
    pa_want "O2: package の outputs の crates_json が steps.digest でない" 1 "$(pa_cnt package - eq '      crates_json: ${{ steps.digest.outputs.crates_json }}')"
    pa_want "O2: package に id: digest のステップが無い" 1 "$(pa_cnt package '*' eq '        id: digest')"
    [ "$(pa_cnt build '*' pre '          CR_CRATES_JSON: ${{ needs.package.outputs.crates_json }}')" -ge 1 ] || echo "O2: build が needs.package の crates_json を受け取らない" >> "${PW}"
    for s in 'Check digest and published' 'Publish (oidc)' 'Publish (token)'; do
      pa_want "O2: ${s} の CR_CRATES_JSON が needs.package.outputs.crates_json だけでない" 1 "$(pa_cnt publish "${s}" eq '          CR_CRATES_JSON: ${{ needs.package.outputs.crates_json }}')"
      pa_want "O2: ${s} の CR_CRATES_JSON の行が 1 つでない" 1 "$(pa_cnt publish "${s}" pre '          CR_CRATES_JSON:')"
    done
    # ---- precheck ジョブ（#541）。mode: dry-run-only のときだけ publish.sh precheck を認証なしで流す ----
    # 公開の経路（environment・secrets・認証・id-token）を持ち込まず、contents: read だけで動く
    local N_pv N_pco N_pcfg N_prs N_prr N_ppre
    pa_want "R1: precheck の needs が package だけでない" 1 "$(pa_cnt precheck - eq '    needs: package')"
    pa_want "R1: precheck の needs の行が 1 つでない" 1 "$(pa_cnt precheck - pre '    needs:')"
    pa_want "R2: precheck の if が inputs.mode == 'dry-run-only' だけでない" 1 "$(pa_cnt precheck - eq "    if: inputs.mode == 'dry-run-only'")"
    pa_want "R2: precheck の if の行が 1 つでない" 1 "$(pa_cnt precheck - pre '    if:')"
    pa_want "R3: precheck が environment を持つ" 0 "$(pa_cnt precheck - pre '    environment:')"
    pa_want "R4: precheck の permissions が contents: read だけでない" 1 "$(pa_cnt precheck - eq '    permissions:')"
    pa_want "R4: precheck の permissions の中身が contents: read の 1 行だけでない" 1 "$(pa_cnt precheck - eq '      contents: read')"
    pa_want "R4: precheck のジョブ直下に permissions 以外の入れ子がある" 1 "$(pa_cnt precheck - pre '      ')"
    for s in 'secrets' 'id-token' 'steps.auth' 'CARGO_REGISTRY_TOKEN' 'crates-io-auth-action' 'id-token-guard.sh' 'ACTIONS_ID_TOKEN' 'publish.sh" publish'; do
      pa_want "R5: precheck が ${s} を参照する" 0 "$(pa_cnt precheck '*' sub "${s}")"
    done
    N_pv="$(pa_one precheck 'guard-inputs.sh' 'Validate inputs')"
    N_pco="$(pa_one precheck 'actions/checkout@' 'Checkout')"
    N_pcfg="$(pa_one precheck 'config-guard.sh' 'Check config')"
    N_prs="$(pa_one precheck 'rustup-setup.sh' 'Set up Rust')"
    N_prr="$(pa_one precheck 'resolve.sh' 'Resolve targets')"
    N_ppre="$(pa_one precheck 'publish.sh" precheck' 'Precheck (dry-run)')"
    if [ -n "${N_pv}" ] && [ -n "${N_pco}" ] && [ -n "${N_pcfg}" ] && [ -n "${N_prs}" ] && [ -n "${N_prr}" ] && [ -n "${N_ppre}" ]; then
      { [ "${N_pv}" -lt "${N_pco}" ] && [ "${N_pco}" -lt "${N_pcfg}" ] && [ "${N_pcfg}" -lt "${N_prs}" ] \
        && [ "${N_prs}" -lt "${N_prr}" ] && [ "${N_prr}" -lt "${N_ppre}" ]; } \
        || echo "R6: precheck のステップの順が Validate inputs < Checkout < Check config < Set up Rust < Resolve targets < Precheck でない" >> "${PW}"
    else
      echo "R6: precheck のステップを特定できず順序を判定できない" >> "${PW}"
    fi
    for s in 'Validate inputs' 'Precheck (dry-run)'; do
      pa_want "R7: precheck の ${s} が if を持つ" 0 "$(pa_cnt precheck "${s}" pre '        if:')"
      pa_want "R7: precheck の ${s} が continue-on-error を持つ" 0 "$(pa_cnt precheck "${s}" pre '        continue-on-error:')"
    done
    pa_want "R8: precheck の CR_CRATES_JSON が needs.package.outputs.crates_json だけでない" 1 "$(pa_cnt precheck 'Precheck (dry-run)' eq '          CR_CRATES_JSON: ${{ needs.package.outputs.crates_json }}')"
    pa_want "R8: precheck の CR_CRATES_JSON の行が 1 つでない" 1 "$(pa_cnt precheck 'Precheck (dry-run)' pre '          CR_CRATES_JSON:')"
    pa_want "R8: precheck の CR_AUTH が inputs.auth でない" 1 "$(pa_cnt precheck 'Precheck (dry-run)' eq '          CR_AUTH: ${{ inputs.auth }}')"
    pa_want "R8: precheck の CR_WORKSPACE_DIR が inputs.workspace-dir でない" 1 "$(pa_cnt precheck 'Precheck (dry-run)' eq '          CR_WORKSPACE_DIR: ${{ inputs.workspace-dir }}')"
    pa_want "R8: precheck の CARGO_TARGET_DIR が絶対パス（runner.temp 配下）でない" 1 "$(pa_cnt precheck 'Precheck (dry-run)' eq '          CARGO_TARGET_DIR: ${{ runner.temp }}/crates-release-precheck-target')"
    pa_want "R8: precheck の CR_PRECHECK_MODE が dry-run でない" 1 "$(pa_cnt precheck 'Precheck (dry-run)' eq '          CR_PRECHECK_MODE: dry-run')"
    pa_want "R10: CR_PRECHECK_MODE がファイル全体で 1 行（precheck ジョブの precheck のステップ）でない" 1 "$(pa_cnt '*' '*' sub 'CR_PRECHECK_MODE')"
    pa_want "R10: publish ジョブが CR_PRECHECK_MODE を持つ" 0 "$(pa_cnt publish '*' sub 'CR_PRECHECK_MODE')"
    pa_want "R9: publish.sh precheck を呼ぶステップが publish と precheck の 2 つでない" 2 "$(pa_cnt '*' '*' sub 'publish.sh" precheck')"
    [ ! -s "${PW}" ]
  }

  # 改変ヘルパー。${WORKFLOW} を読み ${m} に書く。改変が空振りしたら neg が検出する
  mut() { # <sub|del|before|after> <job> <step|*> <old> <new>  old を含む最初の行（job・step の中）に作用する
    MU_OLD="$4" MU_NEW="$5" awk -v M="$1" -v J="$2" -v S="$3" '
      BEGIN { old = ENVIRON["MU_OLD"]; new = ENVIRON["MU_NEW"]; done = 0 }
      /^  [A-Za-z0-9_-]+:[[:space:]]*$/ { job = $1; sub(/:$/, "", job); step = "" }
      /^    [A-Za-z0-9_-]+:/ { step = "" }
      /^      - name:/ { step = $0; sub(/^      - name:[[:space:]]*/, "", step) }
      !done && (J == "*" || job == J) && (S == "*" || step == S) && index($0, old) > 0 {
        done = 1
        if (M == "sub") { i = index($0, old); print substr($0, 1, i - 1) new substr($0, i + length(old)); next }
        if (M == "del") next
        if (M == "before") { print new; print; next }
        if (M == "after") { print; print new; next }
      }
      { print }' "${WORKFLOW}" > "${m}"
  }
  mv_step() { # <job> <移すステップ名> <この後ろへ（元より後ろのステップ）>
    awk -v J="$1" -v X="$2" -v T="$3" '
      function blockend(s,   j) {
        for (j = s + 1; j <= NR; j++) {
          if (L[j] ~ /^      - / || L[j] ~ /^    [A-Za-z0-9_-]+:/ || L[j] ~ /^  [A-Za-z0-9_-]+:/ || L[j] ~ /^[^ ]/) return j - 1
        }
        return NR
      }
      { L[NR] = $0 }
      END {
        for (i = 1; i <= NR; i++) {
          if (L[i] ~ /^  [A-Za-z0-9_-]+:[[:space:]]*$/) { job = L[i]; sub(/^  /, "", job); sub(/:.*$/, "", job) }
          if (job == J && L[i] == "      - name: " X) xs = i
          if (job == J && L[i] == "      - name: " T) ts = i
        }
        if (!xs || !ts || ts < xs) { for (i = 1; i <= NR; i++) print L[i]; exit }
        xe = blockend(xs); te = blockend(ts)
        for (i = 1; i < xs; i++) print L[i]
        for (i = xe + 1; i <= te; i++) print L[i]
        for (i = xs; i <= xe; i++) print L[i]
        for (i = te + 1; i <= NR; i++) print L[i]
      }' "${WORKFLOW}" > "${m}"
  }
  neg() { # <タグ> <説明>。${m} が適用済みで、検査が失敗し、理由にタグがあること
    if cmp -s "${WORKFLOW}" "${m}"; then t_ng "workflow: publish 構造（負）${2}: 改変が適用されていない"; return; fi
    if check_publish_structure "${m}"; then
      t_ng "workflow: publish 構造（負）${2}: 壊しても通る"
    elif grep -q -F -- "$1" "${c}/why"; then
      t_ok "workflow: publish 構造（負）${2}"
    else
      t_ng "workflow: publish 構造（負）${2}: 想定のタグ ${1} が理由に無い" "$(cat "${c}/why")"
    fi
  }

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
    if [ "${owners_env_n}" -eq $((validate_n + 2)) ]; then
      t_ok "workflow: CR_CRATES_IO_OWNERS は Validate inputs の数 + precheck 2 か所（publish・dry-run）"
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

  # publish ジョブの構造: 実物は通り、1 か所ずつ壊した複製は失敗する
  (
    new_case
    OUT="${c}/out"
    : > "${OUT}"
    m="${c}/mutated.yml"
    EA="$(printf '      - name: Early auth\n        uses: rust-lang/crates-io-auth-action@3268eb413133e2960fa4ae0e963ca76380c54cd9 # v1.0.6')"
    if check_publish_structure "${WORKFLOW}"; then t_ok "workflow: publish・precheck ジョブの構造（needs・if・environment・権限・順序・認証方式の分離・checkout・crates_json）"; else t_ng "workflow: publish ジョブの構造" "$(cat "${c}/why")"; fi
    mut sub publish '*' 'needs: [package, build, verify]' 'needs: [package, build]'; neg P1 "needs から verify を外す"
    mut sub publish '*' "if: inputs.mode == 'publish'" "if: inputs.mode == 'publish' || always()"; neg P2 "if に || always() を足す"
    mut del publish '*' "if: inputs.mode == 'publish'" ''; neg P2 "if を消す"
    mut sub publish '*' 'environment: ${{ inputs.environment }}' 'environment: crates-io-release'; neg P3 "environment を固定値にする"
    mut before publish '*' '      - name: Validate inputs' "${EA}"; neg S1 "認証のステップを Validate inputs の前に足す"
    mv_step publish 'Check id-token permission' 'Authenticate'; neg S2 "Check id-token permission を Authenticate の後ろへ"
    mv_step publish 'Check digest and published' 'Authenticate'; neg S2 "precheck を Authenticate の後ろへ"
    mv_step publish 'Authenticate' 'Publish (oidc)'; neg S2 "Authenticate を Publish (oidc) の後ろへ"
    mut after publish 'Check digest and published' 'timeout-minutes: 10' '        continue-on-error: true'; neg S3 "precheck に continue-on-error を足す"
    mut del publish Authenticate "if: inputs.auth == 'oidc'" ''; neg C1 "Authenticate の if を消す"
    mut sub publish 'Publish (token)' "if: inputs.auth == 'token'" "if: inputs.auth == 'oidc'"; neg C1 "Publish (token) の if を oidc にする"
    mut sub publish 'Publish (oidc)' '${{ steps.auth.outputs.token }}' '${{ steps.auth.outputs.token || secrets.CARGO_REGISTRY_TOKEN }}'; neg D1 "oidc に secrets のフォールバックを足す"
    mut sub publish 'Publish (token)' '${{ secrets.CARGO_REGISTRY_TOKEN }}' '${{ secrets.CARGO_REGISTRY_TOKEN || steps.auth.outputs.token }}'; neg D2 "token に steps.auth を足す"
    mut after publish 'Check digest and published' 'CR_AUTH: ${{ inputs.auth }}' '          CARGO_REGISTRY_TOKEN: ${{ secrets.CARGO_REGISTRY_TOKEN }}'; neg D3 "precheck に secret を渡す"
    mut sub build '*' 'persist-credentials: false' 'persist-credentials: true'; neg K1 "build の checkout の persist-credentials を true にする"
    mut del verify '*' 'ref: ${{ github.sha }}' ''; neg K1 "verify の checkout の ref を消す"
    mut del build '*' 'needs: package' ''; neg O1 "build の needs を消す"
    mut del package '*' 'crates_json: ${{ steps.digest.outputs.crates_json }}' ''; neg O2 "package の crates_json の output を消す"
    mut sub publish 'Publish (token)' 'needs.package.outputs.crates_json' 'needs.verify.outputs.crates_json'; neg O2 "Publish (token) の crates_json の参照先を変える"
    # precheck ジョブ（#541）
    mut sub precheck '*' 'needs: package' 'needs: [package, build]'; neg R1 "precheck の needs に build を足す"
    mut del precheck '*' 'needs: package' ''; neg R1 "precheck の needs を消す"
    mut sub precheck '*' "if: inputs.mode == 'dry-run-only'" "if: inputs.mode == 'dry-run-only' || always()"; neg R2 "precheck の if に || always() を足す"
    mut sub precheck '*' "if: inputs.mode == 'dry-run-only'" "if: inputs.mode != 'publish'"; neg R2 "precheck の if を != 'publish' にする"
    mut del precheck '*' "if: inputs.mode == 'dry-run-only'" ''; neg R2 "precheck の if を消す"
    mut after precheck '*' 'needs: package' '    environment: ${{ inputs.environment }}'; neg R3 "precheck に environment を足す"
    mut sub precheck '*' 'contents: read' 'contents: write'; neg R4 "precheck の permissions を contents: write にする"
    mut after precheck '*' 'contents: read' '      id-token: write'; neg R4 "precheck の permissions に id-token を足す"
    mut del precheck '*' 'contents: read' ''; neg R4 "precheck の permissions の中身を消す"
    mut after precheck 'Precheck (dry-run)' 'CR_AUTH: ${{ inputs.auth }}' '          CARGO_REGISTRY_TOKEN: ${{ secrets.CARGO_REGISTRY_TOKEN }}'; neg R5 "precheck のステップに secret を渡す"
    mut before precheck '*' '      - name: Validate inputs' "${EA}"; neg R5 "precheck に認証のステップを足す"
    mv_step precheck 'Checkout' 'Precheck (dry-run)'; neg R6 "precheck の Checkout を precheck の後ろへ"
    mv_step precheck 'Resolve targets' 'Precheck (dry-run)'; neg R6 "precheck の Resolve targets を precheck の後ろへ"
    mut after precheck 'Precheck (dry-run)' 'shell: bash' '        continue-on-error: true'; neg R7 "precheck のステップに continue-on-error を足す"
    mut after precheck 'Validate inputs' 'shell: bash' "        if: inputs.auth == 'oidc'"; neg R7 "precheck の Validate inputs に if を足す"
    mut sub precheck 'Precheck (dry-run)' 'needs.package.outputs.crates_json' 'needs.verify.outputs.crates_json'; neg R8 "precheck の crates_json の参照先を変える"
    mut sub precheck 'Precheck (dry-run)' 'CR_WORKSPACE_DIR: ${{ inputs.workspace-dir }}' 'CR_WORKSPACE_DIR: .'; neg R8 "precheck の workspace-dir を固定値にする"
    mut sub precheck 'Precheck (dry-run)' '${{ runner.temp }}/crates-release-precheck-target' 'crates-release-precheck-target'; neg R8 "precheck の CARGO_TARGET_DIR を相対パスにする"
    mut del precheck 'Precheck (dry-run)' 'CR_PRECHECK_MODE: dry-run' ''; neg R8 "precheck から CR_PRECHECK_MODE を消す"
    mut sub precheck 'Precheck (dry-run)' 'CR_PRECHECK_MODE: dry-run' 'CR_PRECHECK_MODE: ${{ inputs.mode }}'; neg R8 "precheck の CR_PRECHECK_MODE を入力にする"
    mut after publish 'Check digest and published' 'CR_AUTH: ${{ inputs.auth }}' '          CR_PRECHECK_MODE: dry-run'; neg R10 "publish の precheck に CR_PRECHECK_MODE を渡す"
    mut after publish 'Publish (token)' 'CR_AUTH: ${{ inputs.auth }}' '          CR_PRECHECK_MODE: dry-run'; neg R10 "publish の Publish (token) に CR_PRECHECK_MODE を渡す"
    mut after publish 'Publish (oidc)' 'CR_AUTH: ${{ inputs.auth }}' '          CR_PRECHECK_MODE: dry-run'; neg R10 "publish の Publish (oidc) に CR_PRECHECK_MODE を渡す"
    mut after verify 'Dry run' 'CR_WORKSPACE_DIR: ${{ inputs.workspace-dir }}' '          CR_PRECHECK_MODE: dry-run'; neg R10 "verify に CR_PRECHECK_MODE を渡す"
    mut sub precheck 'Precheck (dry-run)' 'publish.sh" precheck' 'publish.sh" publish'; neg R5 "precheck のステップが publish を呼ぶ"
  )
fi
