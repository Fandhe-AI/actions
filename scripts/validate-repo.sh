#!/usr/bin/env bash
# manifest の検証の入口（validate-manifests.yml が実行する。ローカルでも同じコマンドで動く）。
#
# 利用側は `Fandhe-AI/actions/<dir>@latest` を解決するため、読み込めない manifest が main に
# 入ると組織内の全 CI に波及する。対象はデータとして読むだけで、対象のコードは実行しない。
#
#   scripts/validate-repo.sh <検証する checkout>
#
# 検証ツールは版と checksum を固定して取得する（actionlint は ensure-actionlint.sh、
# check-jsonschema は requirements-validate.txt）。依存を上げるときは次で作り直す:
#   uv pip compile scripts/requirements-validate.in --universal --generate-hashes \
#     --python-version 3.12 -q -o scripts/requirements-validate.txt
set -euo pipefail

if [ "$#" -ne 1 ]; then
  echo "usage: validate-repo.sh <検証する checkout>" >&2
  exit 2
fi

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
target=$(cd "$1" && pwd)

temp_base="${RUNNER_TEMP:-${TMPDIR:-/tmp}}"
work=$(mktemp -d "${temp_base%/}/validate-repo.XXXXXX")
trap 'rm -rf "${work}"' EXIT

actionlint_bin=$(bash "${here}/ensure-actionlint.sh" "${work}")

python3 -m venv "${work}/venv"
"${work}/venv/bin/python" -I -m pip install --quiet --disable-pip-version-check \
  --require-hashes --only-binary :all: -r "${here}/requirements-validate.txt"

if ! "${work}/venv/bin/python" -I "${here}/check-manifests.py" \
  --actionlint "${actionlint_bin}" "${target}"; then
  echo "::error::manifest の検証に失敗した" >&2
  exit 1
fi
