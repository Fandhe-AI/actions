#!/usr/bin/env bash
# `latest` を動かす前の検証（move-latest-tag.yml の validate job が実行する）。
#
# 利用側は `Fandhe-AI/actions/<dir>@latest` を `if` に関係なく解決するため、読み込めない
# manifest が `latest` に載ると組織内の全 CI が起動失敗になる。ここで検出できる破損を、
# `latest` へ移す前に止める。ローカルでも同じコマンドで実行できる。
#
#   scripts/validate-repo.sh [リポジトリのルート]
#
# ACTIONLINT に actionlint のパスを入れると、それを使う（版は ensure-actionlint.sh の
# VERSION と一致している必要がある）。未指定なら ensure-actionlint.sh で取得する。
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
root=$(cd "${1:-${here}/..}" && pwd)

expected=$(sed -n 's/^VERSION="\(.*\)"$/\1/p' "${here}/ensure-actionlint.sh")
actionlint_bin="${ACTIONLINT:-}"
if [ -z "${actionlint_bin}" ]; then
  actionlint_bin=$("${here}/ensure-actionlint.sh")
fi
actual=$("${actionlint_bin}" -version | head -n 1)
if [ "${actual}" != "${expected}" ]; then
  echo "::error::actionlint の版が ${actual} で、固定した ${expected} と一致しない" >&2
  exit 1
fi

status=0

echo "== manifest 検査（YAML 解析・composite・@latest の参照先）"
python3 "${here}/check-manifests.py" "${root}" || status=1

echo "== actionlint ${expected}"
# actionlint 1.7.12 は job.workflow_repository / job.workflow_sha（ai-review.yml が
# 呼び出された workflow 自身の checkout に使う）の型定義が未追随で誤検知する。
# 該当する 2 件のメッセージだけを抑え、他の job.* の誤りや式の誤りは検出する。
workflows=()
while IFS= read -r f; do
  workflows+=("${f}")
done < <(find "${root}/.github/workflows" -maxdepth 1 -type f \( -name '*.yml' -o -name '*.yaml' \) | sort)
(
  cd "${root}"
  "${actionlint_bin}" -color=false \
    -ignore 'property "workflow_(repository|sha)" is not defined in object type \{check_run_id' \
    "${workflows[@]#"${root}"/}"
) || status=1

if [ "${status}" -ne 0 ]; then
  echo "::error::検証に失敗した。latest は移動しない" >&2
fi
exit "${status}"
