#!/usr/bin/env python3
"""`latest` へ移す前の検証の本体。候補はデータとして読むだけで、候補のコードは実行しない。

形式の検査は権威ある定義に任せ、ここには定義で表せない検査だけを置く。

1. action manifest と workflow の形式: check-jsonschema の組み込みスキーマ
2. workflow の式・権限など: actionlint（候補の設定ファイルは読まない）
3. composite の step id の重複（GitHub は大文字小文字を区別しない）
4. `Fandhe-AI/actions/<path>@latest` の参照先の存在と workflow_call の宣言
5. 公開インターフェース（入口・inputs・outputs・secrets）の互換性: 公開中の `latest` と比較

6. action manifest の YAML anchor / alias の不使用（runner の manifest reader が読めない）

意図した破壊的変更は `.github/breaking-changes.txt` に `<対象> <理由>` を 1 行ずつ書く。
対象は `<入口>` または `<入口>#inputs.<名前>` / `#outputs.<名前>` / `#secrets.<名前>`。
`#` で始まる行はコメント。有効なのは公開中の `latest` に無い新しい行だけで、その行が
`latest` に載った時点で失効する。契約と復旧手順は docs/latest-tag.md を参照する。

使い方（通常は validate-repo.sh から呼ぶ）:
  check-manifests.py --actionlint <path> [--baseline <公開中の checkout>] <候補の checkout>
"""
import argparse
import os
import re
import secrets
import subprocess
import sys
import tempfile

from ruamel.yaml import YAML
from ruamel.yaml.error import YAMLError
from ruamel.yaml.events import AliasEvent

SKIP_DIRS = {".git", "node_modules"}
REF_RE = re.compile(r"^Fandhe-AI/actions/(?P<path>[^@\s]+)@latest$")
ID_RE = re.compile(r"[A-Za-z_][A-Za-z0-9_-]*")
BREAKING_FILE = ".github/breaking-changes.txt"
# 検証器自身が候補から消えると、次回以降の検証の土台が失われる
REQUIRED_FILES = (
    "scripts/validate-repo.sh",
    "scripts/check-manifests.py",
    "scripts/ensure-actionlint.sh",
    "scripts/requirements-validate.txt",
)
# actionlint 1.7.12 は job.workflow_repository / job.workflow_sha（ai-review.yml が使う）の
# 型定義が未追随で誤検知する。該当する 2 件のメッセージだけを抑える。
ACTIONLINT_IGNORE = r'property "workflow_(repository|sha)" is not defined in object type \{check_run_id'

errors = []


def _escape_data(value):
    return str(value).replace("%", "%25").replace("\r", "%0D").replace("\n", "%0A")


def _escape_property(value):
    return _escape_data(value).replace(":", "%3A").replace(",", "%2C")


def err(path, msg):
    errors.append(f"{path}: {msg}")
    print(f"::error file={_escape_property(path)}::{_escape_data(msg)}", flush=True)


def _raise(exc):
    raise exc


def find_manifests(root):
    """action manifest と workflow を列挙する。読めないディレクトリは失敗にする。

    利用側へ配布する workflow テンプレート（`*/templates/*.yml`）も workflow として扱う。
    """
    actions, templates = [], []
    for dirpath, dirnames, filenames in os.walk(root, onerror=_raise):
        dirnames[:] = sorted(d for d in dirnames if d not in SKIP_DIRS)
        for name in sorted(filenames):
            rel = os.path.relpath(os.path.join(dirpath, name), root)
            if name in ("action.yml", "action.yaml"):
                actions.append(rel)
            elif os.path.basename(dirpath) == "templates" and name.endswith((".yml", ".yaml")):
                templates.append(rel)
    workflow_dir = os.path.join(root, ".github", "workflows")
    workflows = sorted(
        os.path.join(".github", "workflows", name)
        for name in os.listdir(workflow_dir)
        if name.endswith((".yml", ".yaml"))
    )
    return actions, workflows + templates


def warn(path, msg):
    print(f"::warning file={_escape_property(path)}::{_escape_data(msg)}", flush=True)


def load(root, rel, report=err):
    full = os.path.join(root, rel)
    if os.path.islink(full):
        report(rel, "manifest がシンボリックリンクになっている")
        return None
    try:
        with open(full, encoding="utf-8") as f:
            return YAML(typ="safe", pure=True).load(f)
    except (YAMLError, UnicodeDecodeError) as e:
        report(rel, f"YAML として解析できない: {str(e).splitlines()[0] if str(e) else e}")
        return None


def check_no_anchors(root, rel):
    """runner の action manifest reader は anchor / alias を受け付けない。"""
    with open(os.path.join(root, rel), encoding="utf-8") as f:
        for event in YAML(typ="safe", pure=True).parse(f):
            if isinstance(event, AliasEvent) or getattr(event, "anchor", None):
                err(rel, "action manifest に YAML の anchor / alias は使えない")
                return


def triggers(doc):
    if not isinstance(doc, dict):
        return None
    return doc.get("on", doc.get(True))


def declares_workflow_call(doc):
    on = triggers(doc)
    if isinstance(on, str):
        return on == "workflow_call"
    return isinstance(on, (list, dict)) and "workflow_call" in on


def iter_uses(node):
    if isinstance(node, dict):
        for key, value in node.items():
            if key == "uses" and isinstance(value, str):
                yield value
            else:
                yield from iter_uses(value)
    elif isinstance(node, list):
        for value in node:
            yield from iter_uses(value)


def check_step_ids(rel, doc):
    runs = doc.get("runs") if isinstance(doc, dict) else None
    steps = runs.get("steps") if isinstance(runs, dict) else None
    if not isinstance(steps, list):
        return
    seen = {}
    for index, step in enumerate(steps, 1):
        if not isinstance(step, dict) or "id" not in step:
            continue
        sid = step["id"]
        if not isinstance(sid, str) or not ID_RE.fullmatch(sid):
            err(rel, f"steps[{index}]: id {sid!r} の形式が不正")
            continue
        key = sid.lower()
        if key in seen:
            err(rel, f"steps[{index}]: id {sid!r} が steps[{seen[key]}] と重複している")
        else:
            seen[key] = index


def check_refs(root, docs):
    real_root = os.path.realpath(root)
    count = 0
    for rel, doc in docs.items():
        for use in iter_uses(doc):
            match = REF_RE.match(use)
            if not match:
                continue
            count += 1
            target = os.path.normpath(match.group("path"))
            full = os.path.join(root, target)
            if not os.path.realpath(full).startswith(real_root + os.sep):
                err(rel, f"参照先がリポジトリの外: {use}")
            elif target.startswith(os.path.join(".github", "workflows") + os.sep):
                if target not in docs:
                    err(rel, f"参照先が無い: {use}")
                elif not declares_workflow_call(docs[target]):
                    err(rel, f"参照先が workflow_call を宣言していない: {use}")
            elif not any(os.path.join(target, n) in docs for n in ("action.yml", "action.yaml")):
                err(rel, f"参照先が無い: {use}")
    return count


def _section(node, name):
    value = node.get(name) if isinstance(node, dict) else None
    return value if isinstance(value, dict) else {}


def _required(spec):
    return isinstance(spec, dict) and spec.get("required") is True


def _required_composite(spec):
    # composite は required: true でも default があれば省略できる
    return _required(spec) and "default" not in spec


def public_interface(docs):
    """入口ごとの inputs / outputs / secrets を返す。"""
    result = {}
    for rel, doc in docs.items():
        if os.path.basename(rel) in ("action.yml", "action.yaml"):
            entry, node, input_required = os.path.dirname(rel) or ".", doc, _required_composite
        elif rel.startswith(os.path.join(".github", "workflows") + os.sep) and declares_workflow_call(doc):
            on = triggers(doc)
            # workflow_call は required: true なら default があっても省略できない
            entry, node, input_required = rel, on.get("workflow_call") if isinstance(on, dict) else {}, _required
        else:
            continue
        result[entry] = {
            "inputs": {k: input_required(v) for k, v in _section(node, "inputs").items()},
            "outputs": {k: False for k in _section(node, "outputs")},
            "secrets": {k: _required(v) for k, v in _section(node, "secrets").items()},
        }
    return result


def _breaking_lines(root):
    path = os.path.join(root, BREAKING_FILE)
    if not os.path.isfile(path):
        return set()
    with open(path, encoding="utf-8") as f:
        return {s for s in (line.strip() for line in f) if s and not s.startswith("#")}


def allowed_breaking(candidate_root, baseline_root):
    """公開中の latest に無い新しい行だけを、今回の破壊的変更の許可として扱う。"""
    allowed = set()
    for line in _breaking_lines(candidate_root) - _breaking_lines(baseline_root):
        parts = line.split(None, 1)
        if len(parts) != 2:
            err(BREAKING_FILE, f"理由が書かれていない: {line}")
            continue
        allowed.add(parts[0])
    return allowed


def check_compatibility(baseline, candidate, allowed):
    def breaking(entry, token, message):
        if token not in allowed:
            err(entry, f"{message}（意図した変更なら {BREAKING_FILE} に `{token} <理由>` を書く）")

    for entry, old in baseline.items():
        new = candidate.get(entry)
        if new is None:
            breaking(entry, entry, "公開中の入口が削除・改名されている")
            continue
        for kind in ("inputs", "outputs", "secrets"):
            for name in old[kind]:
                if name not in new[kind]:
                    breaking(entry, f"{entry}#{kind}.{name}", f"公開中の {kind} `{name}` が削除・改名されている")
        for kind in ("inputs", "secrets"):
            for name, required in new[kind].items():
                if required and not old[kind].get(name, False):
                    breaking(entry, f"{entry}#{kind}.{name}", f"{kind} `{name}` が新たに必須になっている")


def _entry_of(rel):
    """公開インターフェースの入口を返す（入口でない manifest は None）。"""
    if os.path.basename(rel) in ("action.yml", "action.yaml"):
        return os.path.dirname(rel) or "."
    return rel if rel.startswith(os.path.join(".github", "workflows") + os.sep) else None


def check_unreadable_baseline(base_docs, candidate_docs, allowed):
    """読めない公開中の manifest は中身を比較できないので、入口が残っていることだけ確認する。"""
    if not any(doc is not None for doc in base_docs.values()):
        err("baseline", "公開中の manifest を 1 件も読めず、互換性を比較できない")
        return
    remaining = {_entry_of(rel) for rel in candidate_docs}
    for rel, doc in base_docs.items():
        entry = _entry_of(rel)
        if doc is not None or entry is None:
            continue
        if entry in remaining:
            warn(rel, "公開中の manifest を読めないので、この入口の inputs などは比較していない")
        elif entry not in allowed:
            err(entry, f"公開中の入口が削除・改名されている（意図した変更なら {BREAKING_FILE} に `{entry} <理由>` を書く）")


def run_tool(argv, cwd):
    """外部ツールの出力に含まれる候補由来の文字列を workflow command として解釈させない。"""
    in_actions = os.environ.get("GITHUB_ACTIONS") == "true"
    token = secrets.token_hex(16)
    if in_actions:
        print(f"::stop-commands::{token}", flush=True)
    try:
        return subprocess.run(argv, cwd=cwd, check=False).returncode
    finally:
        if in_actions:
            print(f"::{token}::", flush=True)


def load_all(root, report=err):
    actions, workflows = find_manifests(root)
    if not actions or not workflows:
        report(root, "検査対象の action manifest または workflow が見つからない")
    docs = {rel: load(root, rel, report) for rel in actions + workflows}
    return actions, workflows, docs


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--actionlint", required=True)
    parser.add_argument("--baseline")
    parser.add_argument("candidate")
    args = parser.parse_args()
    root = os.path.abspath(args.candidate)

    for rel in REQUIRED_FILES:
        if not os.path.isfile(os.path.join(root, rel)):
            err(rel, "検証器の構成ファイルが候補に無い")

    actions, workflows, docs = load_all(root)
    print(f"manifest: action {len(actions)} / workflow {len(workflows)}", flush=True)

    schema_tool = os.path.join(os.path.dirname(sys.executable), "check-jsonschema")
    for schema, files in (("vendor.github-actions", actions), ("vendor.github-workflows", workflows)):
        if files and run_tool([schema_tool, "--builtin-schema", schema, *[os.path.join(root, f) for f in files]], root):
            err(schema, "スキーマ検証に失敗した")

    with tempfile.NamedTemporaryFile("w", suffix=".yaml") as config:
        config.write("{}\n")
        config.flush()
        if run_tool(
            [args.actionlint, "-color=false", "-config-file", config.name, "-ignore", ACTIONLINT_IGNORE, *workflows],
            root,
        ):
            err("actionlint", "workflow の検査に失敗した")

    for rel in actions:
        if docs[rel] is not None:
            check_no_anchors(root, rel)
        check_step_ids(rel, docs[rel])
    print(f"@latest 参照: {check_refs(root, docs)} 件", flush=True)

    if args.baseline:
        baseline_root = os.path.abspath(args.baseline)
        # 公開中の側の一部の破損は候補の失敗にしない（破損を直す候補まで止めてしまうため）。
        # ただし読めない入口の削除は検出し、1 件も読めなければ失敗にする。
        _, _, base_docs = load_all(baseline_root, report=warn)
        allowed = allowed_breaking(root, baseline_root)
        check_unreadable_baseline(base_docs, docs, allowed)
        readable = {rel: doc for rel, doc in base_docs.items() if doc is not None}
        base, current = public_interface(readable), public_interface(docs)
        check_compatibility(base, current, allowed)
        print(f"公開インターフェース: 入口 {len(base)} → {len(current)}", flush=True)

    if errors:
        print(f"{len(errors)} 件の問題", file=sys.stderr)
        sys.exit(1)


if __name__ == "__main__":
    main()
