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

here=$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
target=$(CDPATH= cd -- "$1" && pwd)

# 外部ツールは別の cwd で起動するので、相対パスの一時ディレクトリも絶対パスにする
temp_base=$(CDPATH= cd -- "${RUNNER_TEMP:-${TMPDIR:-/tmp}}" && pwd)
work=$(mktemp -d "${temp_base%/}/validate-repo.XXXXXX")
trap 'rm -rf "${work}"' EXIT

actionlint_bin=$(bash "${here}/ensure-actionlint.sh" "${work}")

# 依存の lock は Python 3.12 用なので、PATH の python3 の版に左右されないよう明示する
python3.12 -I -m venv "${work}/venv"
"${work}/venv/bin/python" -I -m pip install --quiet --disable-pip-version-check \
  --require-hashes --only-binary :all: -r "${here}/requirements-validate.txt"

"${work}/venv/bin/python" -I "${here}/check-manifests.py" \
  --actionlint "${actionlint_bin}" "${target}"
