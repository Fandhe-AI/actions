#!/usr/bin/env bash
# `latest` を動かす前の検証の入口（move-latest-tag.yml の validate job が実行する）。
#
# 利用側は `Fandhe-AI/actions/<dir>@latest` を `if` に関係なく解決するため、読み込めない
# manifest や互換性のない変更が `latest` に載ると組織内の全 CI に波及する。ここで止める。
# 候補はデータとして読むだけで、候補のコードは実行しない。ローカルでも同じコマンドで動く。
#
#   scripts/validate-repo.sh [候補の checkout] [公開中の latest の checkout]
#
# 検証ツールは版と checksum を固定して取得する（actionlint は ensure-actionlint.sh、
# check-jsonschema は requirements-validate.txt）。依存を上げるときは次で作り直す:
#   uv pip compile scripts/requirements-validate.in --universal --generate-hashes \
#     -o scripts/requirements-validate.txt
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
candidate=$(cd "${1:-${here}/..}" && pwd)

args=()
if [ -n "${2:-}" ]; then
  args+=(--baseline "$(cd "$2" && pwd)")
fi

temp_base="${RUNNER_TEMP:-${TMPDIR:-/tmp}}"
work=$(mktemp -d "${temp_base%/}/validate-repo.XXXXXX")
trap 'rm -rf "${work}"' EXIT

actionlint_bin=$(bash "${here}/ensure-actionlint.sh" "${work}")

python3 -m venv "${work}/venv"
"${work}/venv/bin/python" -I -m pip install --quiet --disable-pip-version-check \
  --require-hashes --only-binary :all: -r "${here}/requirements-validate.txt"

if ! "${work}/venv/bin/python" -I "${here}/check-manifests.py" \
  --actionlint "${actionlint_bin}" "${args[@]+"${args[@]}"}" "${candidate}"; then
  echo "::error::検証に失敗した。latest は移動しない" >&2
  exit 1
fi
