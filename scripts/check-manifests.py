#!/usr/bin/env python3
"""PR のマージ結果の manifest を検証する本体。対象はデータとして読むだけで実行しない。

形式の検査は権威ある定義に任せ、ここには定義で表せない検査だけを置く。

1. action manifest と workflow の形式: check-jsonschema の組み込みスキーマ
2. workflow の式・権限など: actionlint（対象の設定を読まない。shellcheck / pyflakes は使わない）
3. `Fandhe-AI/actions/<path>@latest` の形式、参照先の存在と workflow_call の宣言
4. workflow の job が `./` で参照する workflow の存在と workflow_call の宣言

symlink は運用ディレクトリの中に閉じる相対リンクだけを許し、それ以外は読む前に失敗にする。
対象のファイルは read_regular だけが読む。外部ツールには読み取った内容の写しだけを渡し、対象を開かせない。

対象由来の文字列を workflow command として解釈させないよう、診断はすべて
`::stop-commands::` の内側へ出し、外側には固定の文言だけを出す。
位置づけと運用は docs/manifest-validation.md を参照する。

使い方（通常は validate-repo.sh から呼ぶ）:
  check-manifests.py --actionlint <絶対パス> <検証する checkout>
"""
import argparse
import os
import re
import secrets
import stat
import subprocess
import sys
import tempfile
import traceback

from ruamel.yaml import YAML

# リポジトリ直下の運用ディレクトリ（skill の資料など）は検査しない
OPERATIONAL_DIRS = {".agents", ".claude", ".codex"}
ROOT_SKIP_DIRS = {".git"} | OPERATIONAL_DIRS
MANIFEST_NAMES = ("action.yml", "action.yaml")
WORKFLOW_DIR = os.path.join(".github", "workflows")
# GitHub は owner / repo の大文字小文字を区別しない。パスとタグは表記どおりに評価する
REF_RE = re.compile(r"(?ai:Fandhe-AI/actions)(?:/(?P<path>[^@\s]+))?@latest")
# 自己参照かどうかは緩く判定し、形式は元の文字列を REF_RE で厳密に検査する
SELF_REF_RE = re.compile(r"\s*(?ai:Fandhe-AI/actions(?:/.*)?@latest)\s*", re.DOTALL)
# alias の展開などで外部ツールが終わらない入力は、時間切れを検証失敗として扱う
TOOL_TIMEOUT_SECONDS = 120
# 大きな候補でメモリや一時ディスクが枯渇する前に、理由を出して失敗にする（現状は最大 104 KB、計 500 KB 未満）
MAX_FILE_BYTES = 512 * 1024
MAX_TOTAL_BYTES = 4 * 1024 * 1024
MAX_FILES = 500
# actionlint 1.7.12 が未対応の GitHub-hosted のラベルを、正しいものとして教える
ACTIONLINT_CONFIG = "self-hosted-runner:\n  labels:\n    - ubuntu-26.04\n    - ubuntu-26.04-arm\n"
# actionlint 1.7.12 は job.workflow_repository / job.workflow_sha（ai-review.yml と
# validate-manifests.yml が使う）の型定義が未追随で誤検知する。該当するメッセージだけを抑える。
# 版を上げるときに見直す。
ACTIONLINT_IGNORE = r'^property "workflow_(repository|sha)" is not defined in object type \{check_run_id'

errors = []


def err(path, msg):
    errors.append(f"{path}: {msg}")
    print(f"error: {path}: {msg}", flush=True)


def _raise(exc):
    raise exc


def stays_operational(reldir, link):
    """checkout の場所によらず、リンクが運用ディレクトリの中に閉じるか。

    相対リンクで、`..` は先頭だけに許す（名前の後の `..` は、途中のリンクの先から遡って外へ出られる）。
    名前の部分が別のリンクを通っても、そのリンクも同じ条件で検査している。
    """
    if os.path.isabs(link):
        return False
    base = [] if reldir == "." else reldir.split(os.sep)
    names = [part for part in link.split(os.sep) if part not in ("", ".")]
    while names and names[0] == "..":
        if not base:
            return False
        base.pop()
        names.pop(0)
    target = base + names
    return ".." not in names and bool(target) and target[0] in OPERATIONAL_DIRS


def reject_links(root):
    """symlink を外部ツールや利用側に辿らせない。運用ディレクトリの中の相互リンクだけを許す。"""
    for dirpath, dirnames, filenames in os.walk(root, onerror=_raise):
        reldir = os.path.normpath(os.path.relpath(dirpath, root))
        if reldir == ".":
            dirnames[:] = [d for d in dirnames if d != ".git"]
        for name in dirnames + filenames:
            full = os.path.join(dirpath, name)
            if not os.path.islink(full):
                continue
            rel = os.path.normpath(os.path.join(reldir, name))
            if rel.split(os.sep)[0] not in OPERATIONAL_DIRS:
                err(rel, "シンボリックリンクは使えない")
            elif not stays_operational(reldir, os.readlink(full)):
                err(rel, "シンボリックリンクが、運用ディレクトリの中に閉じる相対リンクではない")


def is_template(parts):
    return (
        len(parts) == 3
        and not parts[0].startswith(".")
        and parts[0] != "docs"
        and parts[1] == "templates"
        and parts[2].endswith((".yml", ".yaml"))
    )


def find_manifests(root):
    """action manifest と workflow を列挙する。読めないディレクトリは失敗にする。

    利用側へ配布する workflow テンプレート（`<action>/templates/*.yml`）も workflow として扱う。
    """
    actions, templates = [], []
    for dirpath, dirnames, filenames in os.walk(root, onerror=_raise):
        reldir = os.path.normpath(os.path.relpath(dirpath, root))
        dirnames[:] = sorted(d for d in dirnames if reldir != "." or d not in ROOT_SKIP_DIRS)
        for name in dirnames:
            rel = os.path.normpath(os.path.join(reldir, name))
            if name in MANIFEST_NAMES or is_template(rel.split(os.sep)):
                err(rel, "manifest またはテンプレートが通常のファイルではない")
        for name in sorted(filenames):
            rel = os.path.normpath(os.path.join(reldir, name))
            if reldir == WORKFLOW_DIR:  # action.yml という名前でも workflow として扱う
                continue
            if name in MANIFEST_NAMES:
                actions.append(rel)
            elif is_template(rel.split(os.sep)):
                templates.append(rel)
    workflows = sorted(
        os.path.join(WORKFLOW_DIR, name)
        for name in os.listdir(os.path.join(root, WORKFLOW_DIR))
        if name.endswith((".yml", ".yaml"))
    )
    return actions, workflows, templates


def read_regular(path):
    """通常ファイルだけを読む。FIFO やデバイスで待ち続けないよう、開いた fd の種類を読む前に確かめる。"""
    fd = os.open(path, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW | os.O_NOCTTY)
    try:
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            raise OSError("通常のファイルではない")
        with open(fd, "rb", closefd=False) as f:
            data = f.read(MAX_FILE_BYTES + 1)
        if len(data) > MAX_FILE_BYTES:
            raise OSError(f"{MAX_FILE_BYTES} バイトを超えている")
        return data
    finally:
        os.close(fd)


def load(root, rel, snapshot):
    """対象を 1 度だけ読み、外部ツールに渡す写しを snapshot の同じ相対パスに置いて解析する。"""
    try:
        data = read_regular(os.path.join(root, rel))
    except OSError as e:
        err(rel, f"読み取れない: {e}")
        return None
    copy = os.path.join(snapshot, rel)
    os.makedirs(os.path.dirname(copy), exist_ok=True)
    try:
        with open(copy, "xb") as f:
            f.write(data)
    except FileExistsError:
        err(rel, "大文字小文字だけが違う名前がある")
        return None
    try:
        return YAML(typ="safe", pure=True).load(data.decode("utf-8"))
    except Exception as e:  # ruamel は不正なタグの値で ValueError なども出す
        err(rel, f"YAML として解析できない: {e}")
        return None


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


def check_refs(root, docs, actions):
    real_root = os.path.realpath(root)
    count = 0
    for rel, doc in docs.items():
        for kind, use in iter_refs(doc):
            # job の `./` は同じ commit の workflow を指す。step の `./` は実行時の checkout、テンプレートの
            # `./` は利用側を指すので、どちらも見ない
            if kind == "workflow" and use.startswith("./") and os.path.dirname(rel) == WORKFLOW_DIR:
                target = use[2:]
                if os.path.dirname(target) != WORKFLOW_DIR or target not in docs:
                    err(rel, f"参照先が無い: {use}")
                elif not declares_workflow_call(docs[target]):
                    err(rel, f"参照先が workflow_call を宣言していない: {use}")
                continue
            if not SELF_REF_RE.fullmatch(use):
                continue
            count += 1
            match = REF_RE.fullmatch(use)
            if not match:
                err(rel, f"参照の形式が不正（空白や余分な @）: {use!r}")
                continue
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
            elif not any(os.path.normpath(os.path.join(target, n)) in actions for n in MANIFEST_NAMES):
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


def inside_git(path):
    path = os.path.realpath(path)
    while not os.path.lexists(os.path.join(path, ".git")):
        parent = os.path.dirname(path)
        if parent == path:
            return False
        path = parent
    return True


def validate(root, actionlint, snapshot):
    # actionlint は親を辿って .git のある project を探し、`./` の参照先を開く。写しからは見つからないようにする
    # （1.7.12 で確認。版を上げるときに見直す）
    if inside_git(snapshot):
        err(snapshot, "一時ディレクトリが git のリポジトリの中にある（TMPDIR を外へ向ける）")
        return
    reject_links(root)
    if errors:  # リンク先を読まない
        return
    actions, workflows, template_candidates = find_manifests(root)
    if not actions or not workflows:
        err(root, "検査対象の action manifest または workflow が見つからない")
    candidates = actions + workflows + template_candidates
    if len(candidates) > MAX_FILES:
        err(".", f"検査対象が {MAX_FILES} 件を超えている")
    elif sum(os.lstat(os.path.join(root, rel)).st_size for rel in candidates) > MAX_TOTAL_BYTES:
        err(".", f"検査対象の合計が {MAX_TOTAL_BYTES} バイトを超えている")
    if errors:
        return
    docs = {rel: load(root, rel, snapshot) for rel in actions + workflows}
    # templates/ の workflow 以外の YAML（設定の雛形など）は検査しない
    templates = []
    for rel in template_candidates:
        doc = load(root, rel, snapshot)  # YAML として読めないものは load がエラーにする
        if isinstance(doc, dict) and "jobs" in doc:
            docs[rel] = doc
            templates.append(rel)
    print(f"manifest: action {len(actions)} / workflow {len(workflows)} / template {len(templates)}", flush=True)

    if errors:  # 読めないものを外部ツールに渡さない
        return
    schema_tool = os.path.join(os.path.dirname(sys.executable), "check-jsonschema")
    for schema, files in (("vendor.github-actions", actions), ("vendor.github-workflows", workflows + templates)):
        copies = [os.path.join(".", f) for f in files]  # 診断に相対パスで出す
        if copies and run_tool([schema_tool, "--builtin-schema", schema, *copies], snapshot):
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
                snapshot,
            ):
                err("actionlint", "workflow の検査に失敗した")

    print(f"@latest 参照: {check_refs(root, docs, actions)} 件", flush=True)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--actionlint", required=True)
    parser.add_argument("candidate")
    args = parser.parse_args()
    if not os.path.isabs(args.actionlint):  # 別の cwd で起動するので、探索や相対パスに頼らない
        parser.error("--actionlint は絶対パスで指定する")

    # 2 つのパイプの到着順がずれないよう、stderr も stdout へまとめる
    # 対象のファイル名などで出力が失敗し、診断が stop-commands の外へ出ないようにする
    sys.stdout.reconfigure(errors="backslashreplace")
    sys.stderr = sys.stdout
    in_actions = os.environ.get("GITHUB_ACTIONS") == "true"
    token = secrets.token_hex(16)
    if in_actions:
        print(f"::stop-commands::{token}", flush=True)
    crashed = False
    try:
        with tempfile.TemporaryDirectory() as snapshot:
            validate(os.path.abspath(args.candidate), args.actionlint, snapshot)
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
