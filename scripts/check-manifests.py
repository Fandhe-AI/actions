#!/usr/bin/env python3
"""latest へ移す前の manifest 検査。

1. 全 YAML（*.yml / *.yaml）の解析。キーの重複も失敗にする（GitHub は読み込めない）。
2. composite action（action.yml / action.yaml）の検査:
   runs.using が composite / 各 step が run か uses のどちらか一方だけで値が文字列 /
   run step には shell / step の id の形式が正しく、大文字小文字を無視して重複しない。
3. `Fandhe-AI/actions/<path>@latest` の参照先が、この checkout に存在する。
   reusable workflow への参照は、参照先が workflow_call を宣言している。

使い方: python3 check-manifests.py [ルート]
標準ライブラリ以外では PyYAML だけを使う。
"""
import os
import re
import sys

try:
    import yaml
except ImportError:
    print("::error::PyYAML が無い（python3 -m pip install pyyaml）", file=sys.stderr)
    sys.exit(2)

SKIP_DIRS = {".git", "node_modules"}
REF_RE = re.compile(r"^Fandhe-AI/actions/(?P<path>[^@\s]+)@latest$")
ID_RE = re.compile(r"[A-Za-z_][A-Za-z0-9_-]*")


class UniqueKeyLoader(yaml.SafeLoader):
    pass


def _construct_mapping(loader, node, deep=False):
    seen = set()
    for key_node, _ in node.value:
        key = loader.construct_object(key_node, deep=deep)
        if key in seen:
            raise yaml.constructor.ConstructorError(
                None, None, f"キー {key!r} が重複している", key_node.start_mark
            )
        seen.add(key)
    return yaml.SafeLoader.construct_mapping(loader, node, deep)


UniqueKeyLoader.add_constructor(
    yaml.resolver.BaseResolver.DEFAULT_MAPPING_TAG, _construct_mapping
)

errors = []


def _escape_data(value):
    return str(value).replace("%", "%25").replace("\r", "%0D").replace("\n", "%0A")


def _escape_property(value):
    return _escape_data(value).replace(":", "%3A").replace(",", "%2C")


def err(path, msg):
    errors.append(f"{path}: {msg}")
    # ファイル名や step 名はリポジトリ由来なので、workflow command として解釈されないようにする
    print(f"::error file={_escape_property(path)}::{_escape_data(msg)}")


def is_text(value):
    return isinstance(value, str) and bool(value.strip())


def declares_workflow_call(doc):
    if not isinstance(doc, dict):
        return False
    # YAML 1.1 では `on` キーが真偽値の True になる
    trigger = doc.get(True, doc.get("on"))
    if isinstance(trigger, str):
        return trigger == "workflow_call"
    if isinstance(trigger, (list, dict)):
        return "workflow_call" in trigger
    return False


def iter_uses(node):
    """構造中の `uses: <文字列>` をすべて返す。"""
    if isinstance(node, dict):
        for k, v in node.items():
            if k == "uses" and isinstance(v, str):
                yield v
            else:
                yield from iter_uses(v)
    elif isinstance(node, list):
        for v in node:
            yield from iter_uses(v)


def check_composite(rel, doc):
    if not isinstance(doc, dict) or not isinstance(doc.get("runs"), dict):
        err(rel, "runs が無い")
        return
    runs = doc["runs"]
    if runs.get("using") != "composite":
        err(rel, f"runs.using が composite でない ({runs.get('using')!r})")
        return
    steps = runs.get("steps")
    if not isinstance(steps, list) or not steps:
        err(rel, "runs.steps が空、または配列でない")
        return
    ids = {}
    for i, step in enumerate(steps, 1):
        label = f"steps[{i}]"
        if not isinstance(step, dict):
            err(rel, f"{label} がマッピングでない")
            continue
        label = f"{label} ({step.get('name') or step.get('id') or 'unnamed'})"
        has_run, has_uses = "run" in step, "uses" in step
        if has_run and has_uses:
            err(rel, f"{label}: run と uses が併記されている")
        elif not has_run and not has_uses:
            err(rel, f"{label}: run も uses も無い")
        if has_run and not is_text(step["run"]):
            err(rel, f"{label}: run が空、または文字列でない")
        if has_uses and not is_text(step["uses"]):
            err(rel, f"{label}: uses が空、または文字列でない")
        if has_run and not has_uses and not is_text(step.get("shell")):
            err(rel, f"{label}: run step に shell が無い、または文字列でない")
        if "id" in step:
            sid = step["id"]
            if not isinstance(sid, str) or not ID_RE.fullmatch(sid):
                err(rel, f"{label}: id {sid!r} の形式が不正")
                continue
            # GitHub Actions の step id は大文字小文字を区別しない
            key = sid.lower()
            if key in ids:
                err(rel, f"{label}: id {sid!r} が steps[{ids[key]}] と重複している")
            else:
                ids[key] = i


def main():
    root = os.path.abspath(sys.argv[1] if len(sys.argv) > 1 else ".")
    docs = {}
    for dirpath, dirnames, filenames in os.walk(root):
        dirnames[:] = sorted(d for d in dirnames if d not in SKIP_DIRS)
        for fn in sorted(filenames):
            if not fn.endswith((".yml", ".yaml")):
                continue
            full = os.path.join(dirpath, fn)
            rel = os.path.relpath(full, root)
            try:
                with open(full, encoding="utf-8") as f:
                    docs[rel] = yaml.load(f, Loader=UniqueKeyLoader)
            except (yaml.YAMLError, UnicodeDecodeError) as e:
                err(rel, f"YAML として解析できない: {str(e).splitlines()[0] if str(e) else e}")

    print(f"YAML 解析: {len(docs)} ファイル")

    composites = [r for r in docs if os.path.basename(r) in ("action.yml", "action.yaml")]
    for rel in composites:
        check_composite(rel, docs[rel])
    print(f"composite 検査: {len(composites)} ファイル")

    refs = 0
    for rel, doc in docs.items():
        for use in iter_uses(doc):
            m = REF_RE.match(use)
            if not m:
                continue
            refs += 1
            target = m.group("path")
            real_root = os.path.realpath(root)
            if not os.path.realpath(os.path.join(root, target)).startswith(real_root + os.sep):
                err(rel, f"参照先がリポジトリの外: {use}")
                continue
            if target.startswith(".github/workflows/"):
                ok = os.path.isfile(os.path.join(root, target))
                if ok and not declares_workflow_call(docs.get(os.path.normpath(target))):
                    err(rel, f"参照先が workflow_call を宣言していない: {use}")
                    continue
            else:
                ok = any(
                    os.path.isfile(os.path.join(root, target, n))
                    for n in ("action.yml", "action.yaml")
                )
            if not ok:
                err(rel, f"参照先が無い: {use}")
    print(f"@latest 参照: {refs} 件")

    if errors:
        print(f"{len(errors)} 件の問題", file=sys.stderr)
        sys.exit(1)


if __name__ == "__main__":
    main()
