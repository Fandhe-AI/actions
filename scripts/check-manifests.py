#!/usr/bin/env python3
"""PR のマージ結果の manifest を検証する本体。対象はデータとして読むだけで実行しない。

形式の検査は権威ある定義に任せ、ここには定義で表せない検査だけを置く。

1. action manifest と workflow の形式: check-jsonschema の組み込みスキーマ
2. workflow の式・権限など: actionlint（対象の設定を読まない。shellcheck / pyflakes は使わない）
3. `Fandhe-AI/actions/<path>@latest` の形式、参照先の存在と workflow_call の宣言
4. workflow の job が `./` で参照する workflow の存在と workflow_call の宣言
5. 3 と 4 の workflow の参照の循環（自己参照を含む）と、GitHub の段数・種類数の上限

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
import unicodedata
import warnings

from ruamel.yaml import YAML
from ruamel.yaml.nodes import MappingNode, SequenceNode

# リポジトリ直下の運用ディレクトリ（skill の資料など）は検査しない
OPERATIONAL_DIRS = {".agents", ".claude", ".codex"}
ROOT_SKIP_DIRS = {".git"} | OPERATIONAL_DIRS
MANIFEST_NAMES = ("action.yml", "action.yaml")
WORKFLOW_DIR = os.path.join(".github", "workflows")
# 参照のパスに使える文字。runner が区切りと見なす `\` など、ファイル名の解釈がずれる文字を許さない
PATH_RE = re.compile(r"[A-Za-z0-9._/-]+")
# GitHub は owner / repo の大文字小文字を区別しない。パスとタグは表記どおりに評価する
REF_RE = re.compile(rf"(?ai:Fandhe-AI/actions)(?:/(?P<path>{PATH_RE.pattern}))?@latest")
# alias の展開などで外部ツールが終わらない入力は、時間切れを検証失敗として扱う
TOOL_TIMEOUT_SECONDS = 120
# 大きな候補でメモリや一時ディスクが枯渇する前に、理由を出して失敗にする（現状は最大 104 KB、計 500 KB 未満）
MAX_FILE_BYTES = 512 * 1024
MAX_TOTAL_BYTES = 4 * 1024 * 1024
MAX_FILES = 500
# alias とマージキーを展開した大きさ（ノード数 + スカラーの文字数）。alias の無いファイルは MAX_FILE_BYTES で
# 収まる。展開で時間・メモリ・診断が膨らむ入力を、組み立てる前に失敗にする
MAX_EXPANDED = 2 * MAX_FILE_BYTES
MAX_PRINTED_ERRORS = 200
MAX_ERROR_CHARS = 2000
# GitHub の再利用 workflow の上限（docs.github.com の reusing workflows の limitations）。段数は最上位の
# 呼び出し元を含み、種類数は最上位の呼び出し元を含まない
MAX_WORKFLOW_LEVELS = 10
MAX_UNIQUE_WORKFLOWS = 50
# actionlint 1.7.12 が未対応の GitHub-hosted のラベルと、本 org の public 用の軽量のセルフホストランナーの
# ラベル（gha-light-public。docs/runner-policy.md §3）を、正しいものとして教える
ACTIONLINT_CONFIG = (
    "self-hosted-runner:\n  labels:\n    - ubuntu-26.04\n    - ubuntu-26.04-arm\n    - gha-light-public\n"
)
# actionlint 1.7.12 は job.workflow_repository / job.workflow_sha（ai-review.yml が使う）の
# 型定義が未追随で誤検知する。該当するメッセージだけを抑える。
# 版を上げるときに見直す。
ACTIONLINT_IGNORE = r'^property "workflow_(repository|sha)" is not defined in object type \{check_run_id'

errors = []


def err(path, msg):
    errors.append(None)
    if len(errors) <= MAX_PRINTED_ERRORS:
        line = f"error: {path}: {msg}"
        print(line if len(line) <= MAX_ERROR_CHARS else line[:MAX_ERROR_CHARS] + "…", flush=True)
    elif len(errors) == MAX_PRINTED_ERRORS + 1:
        print("error: 以降の診断は省略する", flush=True)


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
    actions, workflows, templates = [], [], []
    for dirpath, dirnames, filenames in os.walk(root, onerror=_raise):
        reldir = os.path.normpath(os.path.relpath(dirpath, root))
        dirnames[:] = sorted(d for d in dirnames if reldir != "." or d not in ROOT_SKIP_DIRS)
        for name in dirnames:
            rel = os.path.normpath(os.path.join(reldir, name))
            workflow = reldir == WORKFLOW_DIR and name.endswith((".yml", ".yaml"))
            if workflow or name in MANIFEST_NAMES or is_template(rel.split(os.sep)):
                err(rel, "manifest またはテンプレートが通常のファイルではない")
        for name in sorted(filenames):
            rel = os.path.normpath(os.path.join(reldir, name))
            if reldir == WORKFLOW_DIR:  # action.yml という名前でも workflow として扱う
                if name.endswith((".yml", ".yaml")):
                    workflows.append(rel)
            elif name in MANIFEST_NAMES:
                actions.append(rel)
            elif is_template(rel.split(os.sep)):
                templates.append(rel)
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


def expanded_size(node, sizes):
    """共有されたノード（alias）を出現のたびに数える。同じノードは 1 度だけ辿るので、元の大きさで終わる。"""
    if node is None:
        return 0
    key = id(node)
    if key not in sizes:
        sizes[key] = None  # 辿っている途中
        if isinstance(node, MappingNode):
            children = [child for pair in node.value for child in pair]
        elif isinstance(node, SequenceNode):
            children = node.value
        else:
            children = []
        size = 1 if children or not isinstance(node.value, str) else 1 + len(node.value)
        sizes[key] = size + sum(expanded_size(child, sizes) for child in children)
    if sizes[key] is None:
        raise ValueError("自分自身を含む alias がある")
    return sizes[key]


def load(root, rel, snapshot):
    """対象を 1 度だけ読み、外部ツールに渡す写しを snapshot の同じ相対パスに置いて解析する。"""
    try:
        data = read_regular(os.path.join(root, rel))
    except OSError as e:
        err(rel, f"読み取れない: {e}")
        return None
    copy = os.path.join(snapshot, rel)
    os.makedirs(os.path.dirname(copy), exist_ok=True)
    with open(copy, "xb") as f:
        f.write(data)
    try:
        text = data.decode("utf-8")
        with warnings.catch_warnings():
            warnings.simplefilter("ignore")  # anchor の再定義の警告は件数の上限が効かない
            if expanded_size(YAML(typ="safe", pure=True).compose(text), {}) > MAX_EXPANDED:
                raise ValueError("alias を展開した大きさが上限を超えている")
            return YAML(typ="safe", pure=True).load(text)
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


def is_self_ref(use):
    """runner の解釈（`/` と `\\` で区切り、空の要素を除く）に合わせて緩く判定する。形式は REF_RE で厳密に検査する。"""
    name, _, ref = use.rpartition("@")
    parts = [part.strip() for part in re.split(r"[/\\]", name)]
    return ref.strip().casefold() == "latest" and [part.casefold() for part in parts if part][:2] == ["fandhe-ai", "actions"]


def check_workflow_target(rel, use, target, docs, workflows):
    """参照先を検査し、呼び出しのグラフの辺にしてよい（検査を通った）かを返す。"""
    if target is not None and not PATH_RE.fullmatch(target):
        err(rel, f"参照のパスに使えない文字がある: {use!r}")
    elif target not in workflows:
        err(rel, f"参照先が無い: {use}")
    elif not declares_workflow_call(docs[target]):
        err(rel, f"参照先が workflow_call を宣言していない: {use}")
    else:
        return True
    return False


def check_refs(docs, actions, workflows, calls):
    """参照先を、列挙済みのリポジトリ相対パスとの完全一致だけで判定する（ファイルシステムで解決しない）。

    絶対パス、`..`・`.`・`//` を含む表記、末尾の `/` は一覧に無いので失敗になる。
    検査を通った workflow の参照は、参照元から参照先のリポジトリ相対パスへの辺として calls に足す。
    """
    count = 0
    seen = set()
    for rel, doc in docs.items():
        for kind, use in iter_refs(doc):
            if (rel, kind, use) in seen:
                continue
            seen.add((rel, kind, use))
            # job の `./` は同じ commit の workflow を指す。step の `./` は実行時の checkout、テンプレートの
            # `./` は利用側を指すので、どちらも見ない
            if kind == "workflow" and use.startswith("./") and rel in workflows:
                if check_workflow_target(rel, use, use[2:], docs, workflows):
                    calls.setdefault(rel, set()).add(use[2:])
                continue
            if not is_self_ref(use):
                continue
            count += 1
            match = REF_RE.fullmatch(use)
            if not match:
                err(rel, f"参照の形式が不正（余分な @ や、パスに使えない文字）: {use!r}")
            elif kind == "workflow":
                if check_workflow_target(rel, use, match.group("path"), docs, workflows):
                    calls.setdefault(rel, set()).add(match.group("path"))
            else:
                prefix = "" if match.group("path") is None else match.group("path") + "/"
                if not any(prefix + name in actions for name in MANIFEST_NAMES):
                    err(rel, f"参照先が無い: {use}")
    return count


def walk_calls(nodes, calls, keep=MAX_PRINTED_ERRORS + 1):
    """呼び出しのグラフを深さ優先に辿り、循環の数と、診断に使う循環と、呼び出し先が先に来る頂点の順を返す。

    循環は頂点の列（先頭と末尾が同じ）で、見つけた順に keep 件だけ持つ（err() が出力を打ち切る件数を
    1 件超えれば、打ち切りの表示まで同じになる）。数は全件を数える。再帰の深さに左右されないよう、明示した
    スタックで辿る。辿っている途中（灰）の頂点への辺が循環で、辿り終えた（黒）頂点への辺は合流（同じ
    workflow を複数から呼ぶ形）なので循環にしない。
    """
    done = set()
    on_path = {}  # 辿っている途中の頂点と、path の中の位置
    found, cycles, order = 0, [], []
    for start in sorted(nodes):
        if start in done:
            continue
        on_path[start] = 0
        path = [start]
        stack = [iter(sorted(calls.get(start, ())))]
        while stack:
            node = next(stack[-1], None)
            if node is None:
                finished = path.pop()
                del on_path[finished]
                done.add(finished)
                order.append(finished)
                stack.pop()
            elif node in on_path:
                found += 1
                if len(cycles) < keep:
                    cycles.append(path[on_path[node]:] + [node])
            elif node not in done:
                on_path[node] = len(path)
                path.append(node)
                stack.append(iter(sorted(calls.get(node, ()))))
    return found, cycles, order


def check_calls(docs, nodes, calls):
    """再利用 workflow の呼び出しの循環と、GitHub の上限（段数・種類数）を検査する。

    段数は最上位の呼び出し元を 1 段目として数える。workflow_call を宣言する workflow は利用側から
    呼ばれうるので、利用側の呼び出し元を 1 段・自分を種類数の 1 種として足す（利用側の中の入れ子は見えない）。
    """
    edges = sum(len(targets) for targets in calls.values())
    found, cycles, order = walk_calls(nodes, calls)
    # 失敗は最初の循環で決まる。診断は持っている分だけ出し、出力の打ち切りは err() の表示に任せる
    for cycle in cycles:
        err(cycle[0], f"再利用 workflow の呼び出しが循環している: {' → '.join(cycle)}")
    if found:  # 循環があると段数が決まらない。循環のエラーで失敗しているので、上限は見ない
        if not cycles:  # 経路を 1 件も持たなくても、循環を見つけたことで失敗にする
            err(".", "再利用 workflow の呼び出しが循環している")
        return edges, None
    # 呼び出し先から先に決める。chain は最も長い呼び出しの列、reach は呼び出しうる workflow。
    # 呼び出し先が未計算なら（循環を見落としていれば）KeyError で止まり、検証の失敗になる
    chain, reach = {}, {}
    for node in order:
        targets = sorted(calls.get(node, ()))
        chain[node] = [node] + max((chain[t] for t in targets), key=len, default=[])
        reach[node] = set(targets).union(*(reach[t] for t in targets))
    deepest = 0
    for rel in sorted(chain):
        external = declares_workflow_call(docs[rel])
        levels = len(chain[rel]) + external
        deepest = max(deepest, levels)
        shown = ' → '.join((["（利用側）"] if external else []) + chain[rel])
        if levels > MAX_WORKFLOW_LEVELS:
            err(rel, f"再利用 workflow の呼び出しが {levels} 段になる（上限 {MAX_WORKFLOW_LEVELS} 段）: {shown}")
        unique = len(reach[rel] | ({rel} if external else set()))
        if unique > MAX_UNIQUE_WORKFLOWS:
            err(rel, f"呼び出す再利用 workflow が {unique} 種になる（上限 {MAX_UNIQUE_WORKFLOWS} 種）")
    return edges, deepest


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
    # 写しを置く側や利用側のファイルシステムによらず同じ判定にする
    folded = {}
    for rel in candidates:
        key = unicodedata.normalize("NFD", unicodedata.normalize("NFD", rel).casefold())
        if folded.setdefault(key, rel) != rel:
            err(rel, f"大文字小文字や合成文字の表し方だけが {folded[key]} と違う")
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
    schema_tool = [sys.executable, "-I", "-m", "check_jsonschema"]
    for schema, files in (("vendor.github-actions", actions), ("vendor.github-workflows", workflows + templates)):
        copies = [os.path.join(".", f) for f in files]  # 診断に相対パスで出す
        if copies and run_tool([*schema_tool, "--builtin-schema", schema, *copies], snapshot):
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

    calls = {}
    print(f"@latest 参照: {check_refs(docs, set(actions), set(workflows), calls)} 種", flush=True)
    edges, deepest = check_calls(docs, workflows + templates, calls)
    print(f"workflow の呼び出し: {edges} 本 / 最大 {'-' if deepest is None else deepest} 段", flush=True)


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
