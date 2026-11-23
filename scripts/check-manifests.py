#!/usr/bin/env python3
"""PR のマージ結果の manifest を検証する本体。対象はデータとして読むだけで実行しない。

形式の検査は権威ある定義に任せ、ここには定義で表せない検査だけを置く。

1. action manifest と workflow の形式: check-jsonschema の組み込みスキーマ
2. workflow の式・権限など: actionlint（対象の設定ファイルは読まない）
3. action manifest の YAML anchor / alias の不使用（runner の manifest reader が読めない）
4. composite の step id の形式と重複（GitHub は大文字小文字を区別しない）
5. `Fandhe-AI/actions/<path>@latest` の参照先の存在と workflow_call の宣言

位置づけと運用は docs/manifest-validation.md を参照する。

使い方（通常は validate-repo.sh から呼ぶ）:
  check-manifests.py --actionlint <path> <検証する checkout>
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
# GitHub は owner / repo の大文字小文字を区別しない。パスとタグは表記どおりに評価する
REF_RE = re.compile(r"^(?i:Fandhe-AI/actions)/(?P<path>[^@\s]+)@latest$")
ID_RE = re.compile(r"[A-Za-z_][A-Za-z0-9_-]*")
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
    for path in (os.path.dirname(workflow_dir), workflow_dir):
        if os.path.islink(path):
            err(os.path.relpath(path, root), "シンボリックリンクになっている")
            return actions, templates
    workflows = sorted(
        os.path.join(".github", "workflows", name)
        for name in os.listdir(workflow_dir)
        if name.endswith((".yml", ".yaml"))
    )
    return actions, workflows + templates


def load(root, rel):
    full = os.path.join(root, rel)
    if os.path.islink(full):
        err(rel, "manifest がシンボリックリンクになっている")
        return None
    try:
        with open(full, encoding="utf-8") as f:
            return YAML(typ="safe", pure=True).load(f)
    except (YAMLError, UnicodeDecodeError) as e:
        err(rel, f"YAML として解析できない: {str(e).splitlines()[0] if str(e) else e}")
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


def load_all(root):
    actions, workflows = find_manifests(root)
    if not actions or not workflows:
        err(root, "検査対象の action manifest または workflow が見つからない")
    docs = {rel: load(root, rel) for rel in actions + workflows}
    return actions, workflows, docs


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--actionlint", required=True)
    parser.add_argument("candidate")
    args = parser.parse_args()
    root = os.path.abspath(args.candidate)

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

    if errors:
        print(f"{len(errors)} 件の問題", file=sys.stderr)
        sys.exit(1)


if __name__ == "__main__":
    main()
