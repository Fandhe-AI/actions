#!/usr/bin/env python3
"""PR のマージ結果の manifest を検証する本体。対象はデータとして読むだけで実行しない。

形式の検査は権威ある定義に任せ、ここには定義で表せない検査だけを置く。

1. action manifest と workflow の形式: check-jsonschema の組み込みスキーマ
2. workflow の式・権限など: actionlint（対象の設定を読まない。shellcheck / pyflakes は使わない）
3. action manifest の YAML: anchor / alias / マージキー / 明示タグ / 非スカラーのキーの不使用、
   大文字小文字を無視したキーの重複
4. composite の step id の形式と重複（GitHub は大文字小文字を区別しない）
5. 配布物（`git archive`）の中身が commit の blob と一致すること（export-ignore / eol などで変わらない）
6. `Fandhe-AI/actions/<path>@latest` の参照先の存在と workflow_call の宣言
7. 検査から外れる経路が無いこと（action の入口は `<直下のディレクトリ>/action.y(a)ml` だけ。symlink も拒否）

対象由来の文字列を workflow command として解釈させないよう、診断はすべて
`::stop-commands::` の内側へ出し、外側には固定の文言だけを出す。
位置づけと運用は docs/manifest-validation.md を参照する。

使い方（通常は validate-repo.sh から呼ぶ）:
  check-manifests.py --actionlint <path> <検証する checkout>
"""
import argparse
import hashlib
import os
import re
import secrets
import subprocess
import sys
import tarfile
import tempfile
import traceback

from ruamel.yaml import YAML
from ruamel.yaml.events import AliasEvent
from ruamel.yaml.nodes import MappingNode, ScalarNode, SequenceNode

# リポジトリ直下の運用ディレクトリ（skill の資料など）は検査しない。ここに入口を置けないことは
# check_tree が保証する
OPERATIONAL_DIRS = {".agents", ".claude", ".codex"}
ROOT_SKIP_DIRS = {".git"} | OPERATIONAL_DIRS
MANIFEST_NAMES = ("action.yml", "action.yaml")
# runner が action の入口として解決する名前。大文字小文字を区別しないファイルシステムの分も見る
ENTRY_NAMES = {"action.yml", "action.yaml", "dockerfile"}
WORKFLOW_DIR = os.path.join(".github", "workflows")
# GitHub は owner / repo の大文字小文字を区別しない。パスとタグは表記どおりに評価する
REF_RE = re.compile(r"(?i:Fandhe-AI/actions)(?:/(?P<path>[^@\s]+))?@latest")
ID_RE = re.compile(r"[A-Za-z_][A-Za-z0-9_-]*")
ID_MAX_LENGTH = 100
# alias の展開などで外部ツールが終わらない入力は、時間切れを検証失敗として扱う
TOOL_TIMEOUT_SECONDS = 120
# actionlint 1.7.12 が未対応の GitHub-hosted のラベルを、正しいものとして教える
ACTIONLINT_CONFIG = "self-hosted-runner:\n  labels:\n    - ubuntu-26.04\n    - ubuntu-26.04-arm\n"
# actionlint 1.7.12 は job.workflow_repository / job.workflow_sha（ai-review.yml が使う）の
# 型定義が未追随で誤検知する。該当する 2 件のメッセージだけを抑える。版を上げるときに見直す。
ACTIONLINT_IGNORE = r'^property "workflow_(repository|sha)" is not defined in object type \{check_run_id'

errors = []


def err(path, msg):
    errors.append(f"{path}: {msg}")
    print(f"error: {path}: {msg}", flush=True)


def _raise(exc):
    raise exc


def _is_action_root(name):
    """action を置ける直下のディレクトリか。入口の許可と配布物の照合で同じ定義を使う。"""
    return not name.startswith(".") and name != "docs"


def check_tree(root):
    """検査から外れたまま利用側に解決される経路を拒否する。

    action の入口は `<リポジトリ直下のディレクトリ>/action.y(a)ml` だけを許す。
    symlink は運用ディレクトリの中で運用ディレクトリを指すものだけを許す（.claude/skills など）。
    """
    real_root = os.path.realpath(root)
    for dirpath, dirnames, filenames in os.walk(root, onerror=_raise):
        reldir = os.path.normpath(os.path.relpath(dirpath, root))
        if reldir == ".":
            dirnames[:] = [d for d in dirnames if d != ".git"]
        operational = reldir.split(os.sep)[0] in OPERATIONAL_DIRS
        entry_dir = reldir != "." and os.sep not in reldir and _is_action_root(reldir)
        if set(MANIFEST_NAMES) <= set(filenames):
            err(reldir, "action.yml と action.yaml が同居している")
        for name in dirnames + filenames:
            full = os.path.join(dirpath, name)
            rel = os.path.normpath(os.path.join(reldir, name))
            if os.path.islink(full):
                real = os.path.realpath(full)
                if not operational:
                    err(rel, "シンボリックリンクは使えない")
                elif os.path.relpath(real, real_root).split(os.sep)[0] not in OPERATIONAL_DIRS:
                    # 公開 action を別名で解決させない
                    err(rel, "シンボリックリンクが運用ディレクトリの外を指している")
            if name.rstrip(". ").casefold() in ENTRY_NAMES and not (entry_dir and name in MANIFEST_NAMES):
                err(rel, "action の入口はここに置けない（リポジトリ直下のディレクトリの action.yml だけ）")


def find_manifests(root):
    """action manifest と workflow を列挙する。読めないディレクトリは失敗にする。

    利用側へ配布する workflow テンプレート（`<action>/templates/*.yml`）も workflow として扱う。
    """
    actions, templates = [], []
    for dirpath, dirnames, filenames in os.walk(root, onerror=_raise):
        reldir = os.path.normpath(os.path.relpath(dirpath, root))
        dirnames[:] = sorted(d for d in dirnames if reldir != "." or d not in ROOT_SKIP_DIRS)
        for name in dirnames:
            if name in MANIFEST_NAMES:
                err(os.path.normpath(os.path.join(reldir, name)), "action manifest が通常のファイルではない")
        for name in sorted(filenames):
            rel = os.path.normpath(os.path.join(reldir, name))
            parts = rel.split(os.sep)
            if name in MANIFEST_NAMES:
                actions.append(rel)
            elif (
                len(parts) == 3
                and _is_action_root(parts[0])
                and parts[1] == "templates"
                and name.endswith((".yml", ".yaml"))
            ):
                templates.append(rel)
    workflows = sorted(
        os.path.join(WORKFLOW_DIR, name)
        for name in os.listdir(os.path.join(root, WORKFLOW_DIR))
        if name.endswith((".yml", ".yaml"))
    )
    return actions, workflows, templates


def load(root, rel):
    try:
        with open(os.path.join(root, rel), encoding="utf-8") as f:
            return YAML(typ="safe", pure=True).load(f)
    except Exception as e:  # ruamel は不正なタグの値で ValueError なども出す
        err(rel, f"YAML として解析できない: {e}")
        return None


def _key_problems(node, seen):
    if id(node) in seen:
        return
    seen.add(id(node))
    if isinstance(node, MappingNode):
        keys = set()
        for key, value in node.value:
            if not isinstance(key, ScalarNode):
                yield "スカラー以外のキーは使えない"
                continue
            if key.value == "<<":
                yield "マージキー `<<` は使えない"
            if key.value.lower() in keys:
                yield f"キー {key.value!r} が大文字小文字を無視すると重複している"
            keys.add(key.value.lower())
            yield from _key_problems(value, seen)
    elif isinstance(node, SequenceNode):
        for value in node.value:
            yield from _key_problems(value, seen)


def check_action_yaml(root, rel):
    """runner の action manifest reader が受け付けない YAML を拒否する。"""
    full = os.path.join(root, rel)
    with open(full, encoding="utf-8") as f:
        for event in YAML(typ="safe", pure=True).parse(f):
            if isinstance(event, AliasEvent) or getattr(event, "anchor", None):
                err(rel, "action manifest に YAML の anchor / alias は使えない")
                return
            if getattr(event, "tag", None):
                err(rel, "action manifest に YAML の明示タグは使えない")
                return
    with open(full, encoding="utf-8") as f:
        node = YAML(typ="safe", pure=True).compose(f)
    for problem in _key_problems(node, set()):
        err(rel, problem)


def _is_distributed(path):
    """利用側へ届くパスか。action を置ける直下のディレクトリと .github/workflows。"""
    parts = path.split(b"/")
    if len(parts) < 2:
        return False
    if parts[0] == b".github":
        return parts[1] == b"workflows"
    return _is_action_root(os.fsdecode(parts[0]))


def _blob_id(stream, size):
    digest = hashlib.sha1(b"blob %d\0" % size, usedforsecurity=False)
    for chunk in iter(lambda: stream.read(1024 * 1024), b""):
        digest.update(chunk)
    return digest.hexdigest().encode()


def check_distribution(root):
    """利用側は tarball で取得するので、配布物の中身が commit の blob と一致することを確かめる。

    属性の解釈を再現すると、属性ファイル自身の変換などで判定がずれる。実際の `git archive` の
    結果を比べれば、どの属性で変わったかに関係なく検出できる。
    """
    git = ["git", "-c", "core.hooksPath=/dev/null", "-C", root]
    env = {**os.environ, "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": os.devnull}
    listing = subprocess.run(
        [*git, "ls-tree", "-r", "-z", "--full-tree", "HEAD"],
        capture_output=True, env=env, timeout=TOOL_TIMEOUT_SECONDS, check=False,
    )
    if listing.returncode != 0:
        err("distribution", "commit の内容を一覧できない")
        return
    expected = {}
    for entry in listing.stdout.split(b"\0")[:-1]:
        meta, path = entry.split(b"\t", 1)
        if _is_distributed(path):
            expected[path] = meta.split()[2]
    actual = {}
    with tempfile.TemporaryFile() as out:
        archive = subprocess.run(
            [*git, "archive", "--format=tar", "HEAD"],
            stdout=out, stderr=subprocess.DEVNULL, env=env, timeout=TOOL_TIMEOUT_SECONDS, check=False,
        )
        if archive.returncode != 0:
            err("distribution", "配布物を生成できない")
            return
        out.seek(0)
        # 中身は展開せず、ストリームのまま hash を取る
        with tarfile.open(fileobj=out, mode="r:", encoding="utf-8", errors="surrogateescape") as tar:
            for member in tar:
                path = member.name.encode("utf-8", "surrogateescape")
                if member.isreg() and path in expected:
                    actual[path] = _blob_id(tar.extractfile(member), member.size)
    for path, oid in sorted(expected.items()):
        shown = path.decode("utf-8", "backslashreplace")
        if path not in actual:
            err(shown, "配布物に含まれない（export-ignore など）")
        elif actual[path] != oid:
            err(shown, "配布物で内容が変わる（export-subst / eol など）")


def triggers(doc):
    if not isinstance(doc, dict):
        return None
    return doc.get("on", doc.get(True))


def declares_workflow_call(doc):
    on = triggers(doc)
    if isinstance(on, str):
        return on == "workflow_call"
    return isinstance(on, (list, dict)) and "workflow_call" in on


def _steps(container):
    steps = container.get("steps") if isinstance(container, dict) else None
    return [step for step in steps if isinstance(step, dict)] if isinstance(steps, list) else []


def iter_refs(doc):
    """参照を構造どおりに列挙する。job の `uses` は workflow、step の `uses` は action を指す。"""
    if not isinstance(doc, dict):
        return
    for step in _steps(doc.get("runs")):
        if isinstance(step.get("uses"), str):
            yield "action", step["uses"]
    jobs = doc.get("jobs")
    if not isinstance(jobs, dict):
        return
    for job in jobs.values():
        if not isinstance(job, dict):
            continue
        if isinstance(job.get("uses"), str):
            yield "workflow", job["uses"]
        for step in _steps(job):
            if isinstance(step.get("uses"), str):
                yield "action", step["uses"]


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
        if (
            not isinstance(sid, str)
            or not ID_RE.fullmatch(sid)
            or sid.startswith("__")
            or len(sid) >= ID_MAX_LENGTH
        ):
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
        for kind, use in iter_refs(doc):
            match = REF_RE.fullmatch(use.strip())
            if not match:
                continue
            count += 1
            raw = match.group("path") or "."
            target = os.path.normpath(raw)
            real = os.path.realpath(os.path.join(root, target))
            if real != real_root and not real.startswith(real_root + os.sep):
                err(rel, f"参照先がリポジトリの外: {use}")
            elif raw != target:
                err(rel, f"参照先のパスが正規形でない（.. や // など）: {use}")
            elif kind == "workflow":
                if not target.startswith(WORKFLOW_DIR + os.sep) or target not in docs:
                    err(rel, f"参照先が無い: {use}")
                elif not declares_workflow_call(docs[target]):
                    err(rel, f"参照先が workflow_call を宣言していない: {use}")
            elif not any(os.path.normpath(os.path.join(target, n)) in docs for n in MANIFEST_NAMES):
                err(rel, f"参照先が無い: {use}")
    return count


def run_tool(argv, cwd):
    sys.stdout.flush()
    try:
        return subprocess.run(
            argv, cwd=cwd, stderr=subprocess.STDOUT, timeout=TOOL_TIMEOUT_SECONDS, check=False
        ).returncode
    except subprocess.TimeoutExpired:
        print("error: 外部ツールが時間内に終わらなかった", flush=True)
        return 1


def validate(root, actionlint):
    check_tree(root)
    if errors:  # symlink のリンク先を外部ツールに読ませない
        return
    actions, workflows, template_candidates = find_manifests(root)
    if not actions or not workflows:
        err(root, "検査対象の action manifest または workflow が見つからない")
    docs = {rel: load(root, rel) for rel in actions + workflows}
    # templates/ の workflow 以外の YAML（設定の雛形など）は検査しない
    templates = []
    for rel in template_candidates:
        doc = load(root, rel)  # YAML として読めないものは load がエラーにする
        if isinstance(doc, dict) and "jobs" in doc:
            docs[rel] = doc
            templates.append(rel)
    print(f"manifest: action {len(actions)} / workflow {len(workflows)} / template {len(templates)}", flush=True)

    for rel in actions:
        if docs[rel] is not None:
            check_action_yaml(root, rel)
        check_step_ids(rel, docs[rel])
    if errors:  # alias の展開などを外部ツールに負わせない
        return

    schema_tool = os.path.join(os.path.dirname(sys.executable), "check-jsonschema")
    for schema, files in (("vendor.github-actions", actions), ("vendor.github-workflows", workflows + templates)):
        if files and run_tool([schema_tool, "--builtin-schema", schema, *[os.path.join(root, f) for f in files]], root):
            err(schema, "スキーマ検証に失敗した")

    # テンプレートは利用側の runner ラベルやローカル参照を含むので actionlint に渡さない
    if workflows:
        with tempfile.NamedTemporaryFile("w", suffix=".yaml") as config:
            config.write(ACTIONLINT_CONFIG)
            config.flush()
            # 判定が runner image の shellcheck / pyflakes の版に左右されないよう無効にする
            if run_tool(
                [actionlint, "-color=false", "-config-file", config.name, "-shellcheck=", "-pyflakes=",
                 "-ignore", ACTIONLINT_IGNORE, "--", *workflows],
                root,
            ):
                err("actionlint", "workflow の検査に失敗した")

    check_distribution(root)
    print(f"@latest 参照: {check_refs(root, docs)} 件", flush=True)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--actionlint", required=True)
    parser.add_argument("candidate")
    args = parser.parse_args()

    # 2 つのパイプの到着順がずれないよう、stderr も stdout へまとめる
    sys.stderr = sys.stdout
    in_actions = os.environ.get("GITHUB_ACTIONS") == "true"
    token = secrets.token_hex(16)
    if in_actions:
        print(f"::stop-commands::{token}", flush=True)
    crashed = False
    try:
        validate(os.path.abspath(args.candidate), args.actionlint)
    except Exception:  # 対象の内容に関わらず、詳細は stop-commands の内側に留める
        crashed = True
        traceback.print_exc(file=sys.stdout)
    finally:
        sys.stdout.flush()
        if in_actions:
            print(f"::{token}::", flush=True)

    if crashed or errors:
        message = "manifest の検証に失敗した。詳細はこの step のログを確認する"
        print(f"::error::{message}" if in_actions else message, flush=True)
        sys.exit(1)


if __name__ == "__main__":
    main()
