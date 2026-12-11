# shellcheck shell=bash disable=SC2034,SC2163,SC2030,SC2031,SC2154,SC2155,SC2016,SC2153
# 呼び出し側の雛形（templates/）の静的な不変条件（設計 §9.1）。uses は @latest（2026-12-11 に SHA 固定の例外を撤回。設計 §7.2）

TPL_DIR="${HERE}/../templates"
TPL_SINGLE="${TPL_DIR}/release.yml"
TPL_MULTI="${TPL_DIR}/release.multi-workspace.yml"

# 雛形の検査。成功は 0、失敗は 1 と理由を ${c}/why に書く
check_tpl() { # <file> <multi: 0|1>
  local f="$1" multi="$2" bad n
  : > "${c}/why"
  bad="$(grep -E '^[[:space:]]*uses:' "${f}" | grep -v -E 'crates-release\.yml@latest([[:space:]]|$)' || true)"
  [ -z "${bad}" ] || echo "uses が @latest でない: ${bad}" >> "${c}/why"
  if grep -q -E '^[[:space:]]*secrets:[[:space:]]*inherit' "${f}"; then echo "secrets: inherit がある" >> "${c}/why"; fi
  grep -q -E '^permissions: \{\}$' "${f}" || echo "トップレベルの permissions: {} が無い" >> "${c}/why"
  grep -q -E '^  cancel-in-progress: false$' "${f}" || echo "cancel-in-progress: false が無い" >> "${c}/why"
  if [ "${multi}" = 1 ]; then
    n="$(grep -c -E '^[[:space:]]*uses:[[:space:]]+Fandhe-AI/actions/\.github/workflows/crates-release\.yml@' "${f}" || true)"
    [ "${n}" -eq 2 ] || echo "uses が ${n} 件（2 件のはず）" >> "${c}/why"
    # actions: read は guard ジョブの中だけ
    awk '
      /^  [A-Za-z0-9_-]+:/ { job = $1 }
      /^[[:space:]]+actions: read/ { if (job != "guard:") bad = 1; n++ }
      END { exit (bad || n != 1) }' "${f}" || echo "actions: read が guard 以外にある（または 1 件でない）" >> "${c}/why"
    # guard 以外のジョブの permissions は contents: read と id-token: write だけ
    awk '
      /^  [A-Za-z0-9_-]+:/ { job = $1; inperm = 0 }
      /^    permissions:/ { inperm = 1; next }
      inperm && /^      [a-z-]+:/ { if (job != "guard:" && $1 != "contents:" && $1 != "id-token:") bad = 1; next }
      inperm { inperm = 0 }
      END { exit bad }' "${f}" || echo "uses のジョブに余分な権限がある" >> "${c}/why"
    awk '/^  release-b:/ { j = 1; next } /^  [A-Za-z0-9_-]+:/ { j = 0 } j && /needs: \[guard, release\]/ { ok = 1 } END { exit !ok }' "${f}" \
      || echo "2 つ目の呼び出しの needs に guard と 1 つ目が無い" >> "${c}/why"
    grep -q -F '!cancelled()' "${f}" || echo "!cancelled() が無い" >> "${c}/why"
    grep -q -F "needs.release.result == 'success'" "${f}" || echo "上流の結果の明示が無い" >> "${c}/why"
    for s in "custom_branch_policies == true" "protected_branches == false" '($p | length) == 1'; do
      grep -q -F -- "${s}" "${f}" || echo "guard の判定が無い: ${s}" >> "${c}/why"
    done
  fi
  [ ! -s "${c}/why" ]
}

(
  new_case
  OUT="${c}/out"
  : > "${OUT}"
  if [ -f "${TPL_SINGLE}" ] && [ -f "${TPL_MULTI}" ]; then t_ok "template: 雛形がある"; else t_ng "template: 雛形が無い"; fi
  if check_tpl "${TPL_SINGLE}" 0; then t_ok "template: release.yml の不変条件"; else t_ng "template: release.yml" "$(cat "${c}/why")"; fi
  if check_tpl "${TPL_MULTI}" 1; then t_ok "template: release.multi-workspace.yml の不変条件"; else t_ng "template: multi" "$(cat "${c}/why")"; fi
  # 負の確認: 改変した複製を検査が拒否する
  sed 's/crates-release\.yml@latest/crates-release.yml@0123456789abcdef0123456789abcdef01234567/' "${TPL_MULTI}" > "${c}/m1.yml"
  if check_tpl "${c}/m1.yml" 1; then t_ng "template: @latest 以外（SHA 固定）を検出できない"; else t_ok "template: @latest 以外（SHA 固定）を検出する"; fi
  sed 's/crates-release\.yml@latest/crates-release.yml@main/' "${TPL_MULTI}" > "${c}/m3.yml"
  if check_tpl "${c}/m3.yml" 1; then t_ng "template: @main を検出できない"; else t_ok "template: @main を検出する"; fi
  sed 's/^      id-token: write$/      id-token: write\n      actions: read/' "${TPL_MULTI}" > "${c}/m2.yml"
  if check_tpl "${c}/m2.yml" 1; then t_ng "template: 余分な権限を検出できない"; else t_ok "template: uses のジョブの余分な権限を検出する"; fi
)
