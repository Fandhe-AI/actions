# shellcheck shell=bash disable=SC2034,SC2154 # test.sh から読み込み、変数と関数を test.sh と共有する
# 環境変数 GIT_* に判定を左右されないこと
env_case() { # 名前 期待 run 期待 reason [一覧] -- 環境変数...
  local name=$1 want_run=$2 want_reason=$3 want_list=$4
  shift 4
  local wrap=$ROOT/env-bash.$n.$((pass + fail)) save=$SUT_BASH
  {
    printf '#!/bin/sh\n'
    for kv in "$@"; do printf 'export %q\n' "$kv"; done
    printf 'exec "%s" "$@"\n' "$save"
  } > "$wrap"
  chmod +x "$wrap"
  SUT_BASH=$wrap
  check "$name" "$want_run" "$want_reason" "$want_list"
  SUT_BASH=$save
}

new_repo; echo x >> src/a.rs; echo x >> .claude/a.md; commit_merge
env_case "GIT_DIR" true non-skip-path "src/a.rs" GIT_DIR=/nonexistent
env_case "GIT_WORK_TREE" true non-skip-path "src/a.rs" GIT_WORK_TREE=/nonexistent
env_case "GIT_OBJECT_DIRECTORY" true non-skip-path "src/a.rs" GIT_OBJECT_DIRECTORY=/nonexistent
env_case "GIT_CONFIG_COUNT で diff.relative" true non-skip-path "src/a.rs" GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=diff.relative GIT_CONFIG_VALUE_0=true GIT_PREFIX=.claude
env_case "GIT_DIFF_OPTS" true non-skip-path "src/a.rs" GIT_DIFF_OPTS=--unified=0
env_case "GIT_EXTERNAL_DIFF" true non-skip-path "src/a.rs" GIT_EXTERNAL_DIFF=/bin/false
env_case "GIT_REPLACE_REF_BASE" true non-skip-path "src/a.rs" GIT_REPLACE_REF_BASE=refs/x/
SHALLOW=$ROOT/shallow.$n; printf '%s\n' "$MERGE" > "$SHALLOW"
env_case "GIT_SHALLOW_FILE で親を消せない" true non-skip-path "src/a.rs" "GIT_SHALLOW_FILE=$SHALLOW"
new_repo; echo x >> .claude/a.md; commit_merge
env_case "GIT_DIR があっても skip の判定は同じ" false all-skip "" GIT_DIR=/nonexistent
env_case "GITHUB_* は消さない" false all-skip "" GITHUB_REPOSITORY=o/r
# GIT_* の初期化を外した検査対象では、テスト用の git ラッパーが残った GIT_*（test.sh が export する
# GIT_CONFIG_NOSYSTEM など）を検出して失敗にする（検出の対照）
MUTANT=$ROOT/mutant-no-git-env-reset.sh
sed 's/GIT_\*) unset "\${name}" ;;/GIT_*) : ;;/' "$SUT" > "$MUTANT" || exit 2
grep -q 'GIT_\*) : ;;' "$MUTANT" || exit 2
SAVE_SUT=$SUT SUT=$MUTANT
run_sut
case "$RUN" in
  git-env-leak:*GIT_CONFIG_NOSYSTEM*) pass=$((pass + 1)) ;;
  *) fail=$((fail + 1)); printf 'FAIL GIT_* の初期化を外すと検出される: run=%s\n' "$RUN" ;;
esac
SUT=$SAVE_SUT

# --- PR 以外のイベントは入力の検証より先に not-pull-request（codex P2）
new_repo; echo x >> .claude/a.md; commit_merge
EVENT=push; SAVED_SKIP=$SKIP; SKIP=; check "push で skip-globs が空" true not-pull-request; SKIP=$SAVED_SKIP
SKIP='**'; check "push で glob が不正" true not-pull-request; SKIP=$SAVED_SKIP
RT_OVERRIDE=; check "push で RUNNER_TEMP が無い" true not-pull-request; unset RT_OVERRIDE
EVENT=pull_request; RT_OVERRIDE=; check "PR で RUNNER_TEMP が無い" true list-write-failed; unset RT_OVERRIDE

# --- 他のファイルの取り出し方を変える git の設定ファイルは常時実行（codex 3 回目 P1）
new_repo; echo '* text eol=lf' > .gitattributes; commit_merge
SKIP=$'.gitattributes\n.claude/**'; check "ルートの .gitattributes は skip-globs に書いても常時実行" true always-run-path
new_repo; mkdir -p .claude/x; echo '* text' > .claude/x/.gitattributes; commit_merge
check "skip 対象の下の .gitattributes も常時実行" true always-run-path
new_repo; mkdir -p .claude; echo '* text' > .claude/.GitAttributes; commit_merge
check "大文字小文字違いの .gitattributes も常時実行" true always-run-path
new_repo; echo '[lfs]' > .lfsconfig; commit_merge
SKIP=$'.lfsconfig\n.claude/**'; check ".lfsconfig は常時実行" true always-run-path
new_repo; mkdir -p .claude; echo x > .claude/.gitattributes.md; commit_merge
check ".gitattributes で始まる別名は通常どおり" false all-skip

# --- 後片付けの失敗で output を欠かさない（codex 3 回目 P1）
RMFAIL=$ROOT/rmfail; mkdir -p "$RMFAIL"; printf '#!/bin/sh\nexit 1\n' > "$RMFAIL/rm"; chmod +x "$RMFAIL/rm"
check_output_only() { # name run reason（rm が失敗するので一時ファイルの残留は見ない）
  run_sut
  if [ "$RC" = 0 ] && [ "$RUN" = "$2" ] && [ "$REASON" = "$3" ]; then pass=$((pass + 1)); else
    fail=$((fail + 1)); printf 'FAIL %s: rc=%s run=%s reason=%s\n%s\n' "$1" "$RC" "$RUN" "$REASON" "$LOG"; fi
}
new_repo; mkdir -p docs zz; echo x > docs/a.md; echo '* text' > zz/.gitattributes; commit_merge
TEST_PATH=$RMFAIL:$PATH; check_output_only "一覧を作った後の rm 失敗でも run=true を書く" true always-run-path; TEST_PATH=$PATH
new_repo; echo x >> .claude/a.md; commit_merge
TEST_PATH=$RMFAIL:$PATH; check_output_only "差分ファイルの rm 失敗でも all-skip を書いて成功" false all-skip; TEST_PATH=$PATH

# --- 終端マーカーまで読めたときだけ読み切ったとみなす（codex 4 回目 P1）
FAKE=$ROOT/fake; mkdir -p "$FAKE"
O1=1111111111111111111111111111111111111111; O2=2222222222222222222222222222222222222222
new_repo; echo x >> .claude/a.md; commit_merge
fake_diff "printf ':100644 100644 $O1 $O2 M\\0.claude/a.md\\0'; exit 0"; check "偽の git でも正しい 1 件は all-skip（対照）" false all-skip ""
fake_diff "printf ':100644 100644 $O1 $O2 M\\0.claude/a.md\\0changed-paths:end\\0:100644 100644 $O1 $O2 M\\0src/x.rs\\0'; exit 0"
check "マーカーの後ろに残りがあれば全体実行" true diff-failed
fake_diff "printf 'changed-paths:end\\0'; exit 0"; check "git がマーカーだけを出しても読み切りは 1 回だけ" true diff-failed
TEST_PATH=$PATH

# --- ツリー全体の前提: 安全なパスだけで、大文字小文字の畳み込みで重複しない（codex 6 回目 P1）
# APFS では作業ツリーに両方を作れないので index だけで組む
new_repo; BLOB=$(printf x | git hash-object -w --stdin)
git update-index --add --cacheinfo "100644,$BLOB,src/Claude.md"; git commit -qm base2; BASE=$(git rev-parse HEAD)
git update-index --add --cacheinfo "100644,$BLOB,src/claude.md"; SKIP=$'src/claude.md\n.claude/**'; commit_merge index
check "skip 対象の追加が既存のコードと大文字小文字だけ違う" true unsafe-tree
new_repo; BLOB=$(printf x | git hash-object -w --stdin)
git update-index --add --cacheinfo "100644,$BLOB,lib/A.rs"; git update-index --add --cacheinfo "100644,$BLOB,lib/a.rs"; git commit -qm base2; BASE=$(git rev-parse HEAD)
echo x >> .claude/a.md; git add .claude/a.md; commit_merge index
check "差分と無関係な場所の重複でも全体実行" true unsafe-tree
new_repo; BLOB=$(printf x | git hash-object -w --stdin)
git update-index --add --cacheinfo "100644,$BLOB,Docs/x.rs"; git commit -qm base2; BASE=$(git rev-parse HEAD)
git update-index --add --cacheinfo "100644,$BLOB,docs/y.md"; SKIP=$'docs/**\n.claude/**'; commit_merge index
check "ディレクトリ名の大文字小文字違い" true unsafe-tree
new_repo; BLOB=$(printf x | git hash-object -w --stdin)
git update-index --add --cacheinfo "100644,$BLOB,logs/"$'\xe3\x81\x82'".log"; git commit -qm base2; BASE=$(git rev-parse HEAD)
echo x >> .claude/a.md; git add .claude/a.md; commit_merge index
check "差分外に日本語名があれば全体実行" true unsafe-tree
new_repo; BLOB=$(printf x | git hash-object -w --stdin)
git update-index --add --cacheinfo "100644,$BLOB,lib/A.rs"; git update-index --add --cacheinfo "100644,$BLOB,lib/a.rs"; git commit -qm base2; BASE=$(git rev-parse HEAD)
echo x >> src/a.rs; git add src/a.rs; commit_merge index
check "重複があればコード変更でも一覧は出さない" true unsafe-tree
new_repo; mkdir -p .claude/Sub; echo x > .claude/Sub/a.md; echo y > .claude/other.md; commit_merge
check "重複の無い大文字入りのツリーは all-skip（対照）" false all-skip ""

# --- base 側の衝突も検査する（codex 7 回目 P1）
new_repo; B1=$(printf x | git hash-object -w --stdin); B2=$(printf y | git hash-object -w --stdin)
git update-index --add --cacheinfo "100644,$B1,.claude/guide.md"; git update-index --add --cacheinfo "100644,$B2,.claude/GUIDE.md"
git commit -qm base2; BASE=$(git rev-parse HEAD)
git update-index --force-remove .claude/guide.md; commit_merge index
check "削除で衝突が消えても base の衝突で全体実行" true unsafe-tree
new_repo; B1=$(printf x | git hash-object -w --stdin)
git update-index --add --cacheinfo "100644,$B1,logs/"$'\xe3\x81\x82'".log"; git commit -qm base2; BASE=$(git rev-parse HEAD)
git update-index --force-remove "logs/"$'\xe3\x81\x82'".log"; echo x >> .claude/a.md; git add .claude/a.md; commit_merge index
check "base にだけ日本語名があっても全体実行" true unsafe-path

# --- 作業ツリーとインデックスが head と一致しないときは全体実行（codex 8 回目 P1）
new_repo; echo x >> .claude/a.md; commit_merge; echo dirty >> src/a.rs
check "未 commit の変更が残る" true dirty-worktree ""
new_repo; echo x >> .claude/a.md; commit_merge; echo new > src/new.rs; git add src/new.rs
check "staged の追加が残る" true dirty-worktree ""
new_repo; echo x >> .claude/a.md; commit_merge; echo new > src/left.rs
check "ignore されていない未追跡が残る" true dirty-worktree ""
new_repo; echo x >> .claude/a.md; commit_merge; rm src/a.rs
check "作業ツリーから消えたファイル" true dirty-worktree ""
new_repo; echo x >> .claude/a.md; commit_merge; git update-index --assume-unchanged src/a.rs; echo dirty >> src/a.rs
check "assume-unchanged で隠した変更" true dirty-worktree ""
new_repo; echo x >> .claude/a.md; commit_merge; git update-index --skip-worktree src/a.rs
check "skip-worktree の印" true dirty-worktree ""
new_repo; echo x >> .claude/a.md; commit_merge; echo x >> src/a.rs; git -c core.fsmonitor=false config status.showUntrackedFiles no; echo n > src/hid.rs; git checkout -q -- src/a.rs
check "showUntrackedFiles=no の設定でも未追跡を見る" true dirty-worktree ""
new_repo; echo x >> .claude/a.md; commit_merge; echo 'target/' >> .git/info/exclude; mkdir -p target; echo o > target/out.bin
check "ignore されたビルド成果物は対象外（対照）" false all-skip ""
new_repo; echo x >> src/a.rs; commit_merge; echo dirty >> docs/x.md 2>/dev/null || echo dirty >> .claude/a.md
check "コード変更でも dirty なら一覧を出さない" true dirty-worktree ""

# --- 反証で見つかった経路（作業ツリーの比較を緩める条件）
new_repo; echo x >> .claude/a.md; commit_merge; mkdir -p src/locked; echo n > src/locked/a.rs; chmod 000 src/locked
check "読めない未追跡ディレクトリ（警告）は確かめられない" true diff-failed ""
chmod 755 src/locked
new_repo; echo x >> .claude/a.md; commit_merge; git config core.fileMode false; chmod +x src/a.rs
check "core.fileMode=false でも実行ビットの変更を見る" true dirty-worktree ""
new_repo; echo x >> .claude/a.md; commit_merge; git update-index --skip-worktree src/a.rs; cd .claude/hooks || exit 2
check "サブディレクトリで実行しても印はリポジトリ全体で見る" true dirty-worktree ""
cd "$R" || exit 2
new_repo; echo x >> .claude/a.md; commit_merge; cd .claude/hooks || exit 2
check "サブディレクトリで実行しても正常系は all-skip（対照）" false all-skip ""
cd "$R" || exit 2

# --- 一時ファイルを読み取りで開けないときも output を出して全体実行（codex 9 回目 P1）
fake_cmd() { # sub-command shell-snippet
  # 先頭の大域オプション（-C dir・-c k=v・--xxx）を飛ばしてサブコマンドを比べる
  { printf '#!/bin/sh\nsub=; skip=0\nfor a; do if [ $skip = 1 ]; then skip=0; continue; fi; case $a in -C|-c) skip=1 ;; -*) ;; *) sub=$a; break ;; esac; done\nif [ "$sub" = %s ]; then "%s" "$@"; rc=$?; %s; exit $rc; fi\nexec "%s" "$@"\n' "$1" "$REAL_GIT" "$2" "$REAL_GIT"; } > "$FAKE/git"
  chmod +x "$FAKE/git"
  TEST_PATH=$FAKE:$PATH
}
new_repo; echo x >> .claude/a.md; commit_merge
fake_cmd diff 'chmod 200 "$RUNNER_TEMP"/changed-paths-diff.*'
check "差分の一時ファイルを読めない" true diff-failed ""
fake_cmd ls-tree 'chmod 200 "$RUNNER_TEMP"/changed-paths-tree.*'
check "ツリーの一時ファイルを読めない" true diff-failed ""
TEST_PATH=$PATH

# --- stat キャッシュに頼らず内容で照合する（codex 9 回目 P1）
new_repo; echo x >> .claude/a.md; commit_merge; git config core.trustctime false; git status -s > /dev/null
cp -p src/a.rs "$ROOT/stamp.$n"; printf 'CODE\n' > src/a.rs; touch -r "$ROOT/stamp.$n" src/a.rs
check "同じサイズと時刻の別内容に差し替えたファイル" true dirty-worktree ""

# --- 未初期化の submodule のディレクトリに残ったファイル（codex 11 回目 P1）
gitlink_repo() {
  new_repo; SUBC=$(git rev-parse HEAD)
  git update-index --add --cacheinfo "160000,$SUBC,vendor/sub"; git commit -qm base2; BASE=$(git rev-parse HEAD)
  echo x >> .claude/a.md; git add .claude/a.md; commit_merge index
}
gitlink_repo; rm -rf vendor/sub
check "gitlink のディレクトリが無いのは作業ツリーの欠落" true dirty-worktree ""
gitlink_repo; rm -rf vendor/sub; mkdir -p vendor/sub
check "未初期化の submodule が空のディレクトリ（対照）" false all-skip ""
# 権限の確認は通っても列挙そのものが失敗する（I/O エラーなど）場合は、空とみなさず diff-failed
LSFAIL=$ROOT/lsfail; mkdir -p "$LSFAIL" || exit 2
printf '#!/bin/sh\necho "ls: reading directory: Input/output error" >&2\nexit 2\n' > "$LSFAIL/ls" || exit 2
chmod +x "$LSFAIL/ls" || exit 2
gitlink_repo; rm -rf vendor/sub; mkdir -p vendor/sub
TEST_PATH=$LSFAIL:$PATH; check "未初期化の submodule の列挙に失敗したら全体実行" true diff-failed ""; TEST_PATH=$PATH
gitlink_repo; rm -rf vendor/sub; mkdir -p vendor/sub; echo left > vendor/sub/a.rs
check "未初期化の submodule に残ったファイル" true dirty-worktree ""
gitlink_repo; rm -rf vendor/sub; mkdir -p vendor/sub; echo left > vendor/sub/.hidden
check "未初期化の submodule に残った隠しファイル" true dirty-worktree ""
gitlink_repo; rm -rf vendor/sub; mkdir -p vendor/sub; : > "vendor/sub/"$'\n' || exit 2
check "未初期化の submodule に残った改行だけの名前のファイル" true dirty-worktree ""
gitlink_repo; rm -rf vendor/sub; mkdir -p vendor/sub; : > "vendor/sub/"$'\n\n' || exit 2
check "未初期化の submodule に残った改行 2 つの名前のファイル" true dirty-worktree ""
gitlink_repo; rm -rf vendor/sub; mkdir -p vendor/sub; echo left > vendor/sub/a.rs; cd .claude/hooks || exit 2
check "サブディレクトリから実行しても submodule の残りを見る" true dirty-worktree ""
cd "$R" || exit 2
# gitlink は空のディレクトリ（通常なら通過）。偽のマーカーの後ろに本物のマーカーが続くと diff-failed
gitlink_repo; rm -rf vendor/sub; mkdir -p vendor/sub
fake_cmd ls-files 'case "$*" in *" -s "*) printf "changed-paths:end\\0" ;; esac'
check "submodule の一覧でマーカーの後ろにデータがあれば全体実行" true diff-failed ""
TEST_PATH=$PATH

# --- 初期化済みの submodule にも同じ検査を当てる（codex 12 回目 P1）・一時インデックスは未作成のパス
sub_repo() {
  new_repo; SUBSRC=$ROOT/subsrc$n
  "$REAL_GIT" init -q -b main "$SUBSRC"
  (cd "$SUBSRC" && echo one > lib.rs && echo two > b.rs && { [ "${1:-}" != link ] || ln -s lib.rs alias.rs; } &&
    { [ "${1:-}" != unilink ] || ln -s lib.rs $'\xc3\xa9.rs'; } && { [ "${1:-}" != uni ] || echo s > $'\xe4\xbb\x95.md'; } &&
    git add -A && git commit -qm s) || exit 2
  git -c protocol.file.allow=always submodule add -q "$SUBSRC" vendor/sub > /dev/null 2>&1 || exit 2
  git commit -qm base2; BASE=$(git rev-parse HEAD)
  echo x >> .claude/a.md; commit_merge
  git -c protocol.file.allow=always submodule update -q --init > /dev/null 2>&1 || exit 2
}
sub_repo
check "初期化済みの submodule が一致（対照）" false all-skip ""
sub_repo; git -C vendor/sub update-index --skip-worktree lib.rs; echo changed > vendor/sub/lib.rs
check "submodule 内の skip-worktree で隠した変更" true dirty-worktree ""
sub_repo; git -C vendor/sub update-index --assume-unchanged lib.rs
check "submodule 内の assume-unchanged の印だけ" true dirty-worktree ""
sub_repo; touch -r vendor/sub/b.rs vendor/sub/lib.rs; git -C vendor/sub update-index --refresh > /dev/null 2>&1
printf 'ONE\n' > vendor/sub/lib.rs; touch -r vendor/sub/b.rs vendor/sub/lib.rs
check "submodule 内の同じサイズと時刻の書き換え" true dirty-worktree ""
sub_repo; echo left > vendor/sub/new.rs
check "submodule 内の未追跡ファイル" true dirty-worktree ""
sub_repo; fake_cmd read-tree 'ls -a "${GIT_INDEX_FILE%/*}" > "$RUNNER_TEMP/idx.ls"; case "$GIT_INDEX_FILE" in */index.[0-9]*) ;; *) exit 9 ;; esac'
check "一時インデックスは専用ディレクトリの中に作る" false all-skip ""
TEST_PATH=$PATH

# --- 既存のシンボリックリンクによる別名（codex 14 回目 P1）。指し先は解決せず、skip 対象で常時実行でない
# パス以外のリンクがツリーにあれば全体実行
link_repo() { # リンクのパス 指し先
  new_repo; mkdir -p "$(dirname -- "$1")"; ln -s "$2" "$1"; git add -A; git commit -qm link; BASE=$(git rev-parse HEAD)
}
link_repo src/config.rs ../.claude/a.md; echo x >> .claude/a.md; commit_merge
check "skip 対象を指すコードのパスのリンク" true symlink-in-tree ""
link_repo src/config.rs ../.claude/a.md; echo x >> .claude/a.md; echo x >> src/a.rs; commit_merge
check "リンクがあればコード変更でも一覧は出さない" true symlink-in-tree ""
link_repo src/other.rs a.rs; echo x >> .claude/a.md; commit_merge
check "指し先を問わずコードのパスのリンクは全体実行" true symlink-in-tree ""
link_repo .claude/link.md ../.agents/s/b.md; echo x >> .agents/s/b.md; commit_merge
check "skip 対象のパスのリンク（対照）" false all-skip ""
link_repo .claude/hooks/l.sh ../../.agents/s/b.md; echo x >> .agents/s/b.md; commit_merge
check "常時実行のパスのリンク" true symlink-in-tree ""
link_repo src/config.rs ../.claude/a.md; git rm -q src/config.rs; echo x >> .claude/a.md; commit_merge
check "base にだけあるリンク（PR で削除）" true symlink-change ""
sub_repo link
check "初期化済みの submodule の中のリンク" true symlink-in-tree ""
sub_repo link; SKIP=$DEFAULT_SKIP$'\nvendor/**'
check "submodule ごと skip 対象ならリンクも skip 対象（対照）" false all-skip ""

# --- ディレクトリを指すリンクの配下・submodule の中の常時実行（codex 15 回目 P1）
link_repo .claude/rules ../.agents/s; ALWAYS=$DEFAULT_ALWAYS$'\n.claude/rules/**'; echo x >> .agents/s/b.md; commit_merge
check "配下が常時実行になるディレクトリのリンク" true symlink-in-tree ""
link_repo .claude/skills/s ../../.agents/s; echo x >> .agents/s/b.md; commit_merge
check "配下に常時実行の無いディレクトリのリンク（対照）" false all-skip ""
link_repo .claude/rules ../.agents/s; ALWAYS=$DEFAULT_ALWAYS$'\n.CLAUDE/RULES/x.md'; echo x >> .agents/s/b.md; commit_merge
check "配下の常時実行は大文字小文字を区別しない" true symlink-in-tree ""
bump_repo() { # submodule の参照を進める PR
  new_repo; SUBSRC=$ROOT/subsrc$n
  "$REAL_GIT" init -q -b main "$SUBSRC"
  (cd "$SUBSRC" && echo one > lib.rs && git add -A && git commit -qm s) || exit 2
  git -c protocol.file.allow=always submodule add -q "$SUBSRC" vendor/sub > /dev/null 2>&1 || exit 2
  git commit -qm base2; BASE=$(git rev-parse HEAD)
  (cd vendor/sub && echo two > build.rs && git add -A && git commit -qm bump) || exit 2
  git add vendor/sub; commit_merge
  git -c protocol.file.allow=always submodule update -q --init > /dev/null 2>&1 || exit 2
  SKIP=$DEFAULT_SKIP$'\nvendor/**'
}
bump_repo
check "skip 対象の submodule の参照の更新（対照）" false all-skip ""
bump_repo; ALWAYS=$DEFAULT_ALWAYS$'\nvendor/sub/build.rs'
check "中身に常時実行がありうる submodule の参照の更新" true gitlink-change ""
bump_repo; ALWAYS=$DEFAULT_ALWAYS$'\n**/build.rs'
check "** で始まる常時実行は submodule の中にも及ぶ" true gitlink-change ""

# --- リンクと submodule の配下がすべて skip 対象か（codex 16 回目 P1）
link_repo docs/link ../.agents/s; SKIP=$DEFAULT_SKIP$'\ndocs/*'; echo x >> .agents/s/b.md; commit_merge
check "配下を覆わない glob に一致するディレクトリのリンク" true symlink-in-tree ""
link_repo docs/link.md ../.agents/s/b.md; SKIP=$DEFAULT_SKIP$'\ndocs/link.md'; echo x >> .agents/s/b.md; commit_merge
check "ファイルを指すリンクは完全一致の glob でよい（対照）" false all-skip ""
link_repo docs/gone ../nowhere; SKIP=$DEFAULT_SKIP$'\ndocs/*'; echo x >> .agents/s/b.md; commit_merge
check "指し先の無いリンクは配下も覆う glob を求める" true symlink-in-tree ""
link_repo .claude/gone ../nowhere; echo x >> .agents/s/b.md; commit_merge
check "指し先の無いリンクでも /** で覆えば skip（対照）" false all-skip ""
bump_repo; SKIP=$DEFAULT_SKIP$'\nvendor/sub'
check "gitlink だけに一致する glob では参照の更新を skip しない" true gitlink-change ""
bump_repo; SKIP=$DEFAULT_SKIP$'\nvendor/sub/**'
check "配下を覆う glob だけでは gitlink のパスが skip 対象外" true gitlink-change ""
bump_repo; SKIP=$DEFAULT_SKIP$'\nvendor/sub\nvendor/sub/**'
check "gitlink のパスと配下を覆えば参照の更新を skip（対照）" false all-skip ""
bump_repo; SKIP=$DEFAULT_SKIP$'\nvendor/sub\nvendor/sub/**/**'
check "連続する ** で配下を覆っても参照の更新を skip" false all-skip ""
bump_repo; SKIP=$DEFAULT_SKIP$'\nvendor/sub\nvendor/**/**/sub/**'
check "途中の連続する ** も 1 つの ** と同じに扱う" false all-skip ""
bump_repo; SKIP=$DEFAULT_SKIP
check "skip 対象外の submodule の参照の更新" true gitlink-change ""

# --- リンクの指し先の種類はツリーごとに見る・.gitignore（codex 17 回目 P1）
new_repo; mkdir -p .agents/d; echo k > .agents/d/k.md; ln -s ../.agents/d docs/l; git add -A; git commit -qm l; BASE=$(git rev-parse HEAD)
git rm -rq .agents/d; echo f > .agents/d; SKIP=$DEFAULT_SKIP$'\ndocs/l'; commit_merge
check "base でディレクトリ・head でファイルを指すリンク" true symlink-in-tree ""
link_repo docs/l.md ./../.agents/s/b.md; SKIP=$DEFAULT_SKIP$'\ndocs/l.md'; echo x >> .agents/s/b.md; commit_merge
check "途中に . を含む指し先は解決しない" true symlink-in-tree ""
new_repo; ln -s s .agents/via; ln -s ../.agents/via/b.md docs/l.md; git add -A; git commit -qm l; BASE=$(git rev-parse HEAD)
SKIP=$DEFAULT_SKIP$'\ndocs/l.md'; echo x >> .agents/s/b.md; commit_merge
check "途中にリンクを含む指し先は通常ファイルと見なさない" true symlink-in-tree ""
link_repo docs/l.md ../../x.md; SKIP=$DEFAULT_SKIP$'\ndocs/l.md'; echo x >> .agents/s/b.md; commit_merge
check "ルートの外を指すリンク" true symlink-in-tree ""
new_repo; echo tmp > .agents/s/.gitignore; commit_merge
check "skip 対象の下の .gitignore も常時実行" true always-run-path
new_repo; echo tmp > .GitIgnore; commit_merge
check "大文字小文字違いの .gitignore も常時実行" true always-run-path
new_repo; git rm -rq .agents; git commit -qm rm; ln -s CLAUDE.md .agents; git add -A; git commit -qm l; BASE=$(git rev-parse HEAD)
echo x >> CLAUDE.md; SKIP=$DEFAULT_SKIP$'\nCLAUDE.md'; commit_merge
check "cover の根にあるファイルを指すリンクは glob の一致を求める" true symlink-in-tree ""
link_repo docs/link ../.agents/s; SKIP=$DEFAULT_SKIP$'\ndocs/link/**'; echo x >> .agents/s/b.md; commit_merge
check "配下を覆ってもリンクのパスが skip 対象外" true symlink-in-tree ""
link_repo docs/link ../.agents/s; SKIP=$DEFAULT_SKIP$'\ndocs/link\ndocs/link/**'; echo x >> .agents/s/b.md; commit_merge
check "リンクのパスと配下を覆えば skip（対照）" false all-skip ""
# リンクの blob の NUL はコマンド置換で消える。git は NUL までを指し先にするので、`../.agents` の後ろに
# NUL と `/s/b.md` を続けると、判定には通常ファイル、作業ツリーではディレクトリへのリンクになりうる（codex 27 回目 P1）
new_repo; LBLOB=$(printf '../.agents\000/s/b.md' | git hash-object -w --stdin) || exit 2
git update-index --add --cacheinfo "120000,$LBLOB,docs/l.md" || exit 2
git commit -qm l || exit 2; BASE=$(git rev-parse HEAD) || exit 2
echo x >> .agents/s/b.md; git add .agents/s/b.md || exit 2; SKIP=$DEFAULT_SKIP$'\ndocs/l.md'; commit_merge index
check_output_only "NUL を含むリンクの指し先は通常ファイルと見なさない" true symlink-in-tree

# --- submodule の中のリンクのパスの安全性（codex 21 回目 P1）
sub_repo unilink; SKIP=$DEFAULT_SKIP$'\nvendor/**'
check "submodule の中の ASCII 以外のパスのリンク" true unsafe-tree ""
sub_repo uni; SKIP=$DEFAULT_SKIP$'\nvendor/**'
check "submodule の中の ASCII 以外のファイル名は許す（対照）" false all-skip ""

# --- 正規表現を評価できないときは不一致と区別する（codex 22 回目 P1）。glob からは評価できない正規表現を作れない
# ので、関数を取り出して直接確かめる
FUNCS=$(sed -n -e '/^matches_any() {/,/^}/p' -e '/^regex_ok() {/,/^}/p' "$SUT")
unit=$("$SUT_BASH" -c 'set -euo pipefail; finish() { printf "finish %s\n" "$*"; exit 0; }; eval "$1"
  regex_ok "(" && echo "regex_ok passed"; matches_any x "^y$" "(" ; echo "no finish"' _ "$FUNCS" 2> /dev/null)
if [ "$unit" = "finish true invalid-glob" ]; then pass=$((pass + 1)); else
  fail=$((fail + 1)); printf 'FAIL 評価できない正規表現は invalid-glob: %s\n' "$unit"; fi
# 連続する ** をまとめても、空のセグメント（先頭・末尾の /、//）は残して glob_to_regex に拒否させる
FUNCS=$(sed -n -e '/^collapse_globstar() {/,/^}/p' "$SUT")
unit=$("$SUT_BASH" -c 'set -euo pipefail; eval "$1"
  for g in "a/**/**" "**/**/a" "a/**/**/**/b" "/a" "a/" "a//b" "a/**/b/**"; do printf "%s|" "$(collapse_globstar "$g")"; done' _ "$FUNCS" 2> /dev/null)
if [ "$unit" = "a/**|**/a|a/**/b|/a|a/|a//b|a/**/b/**|" ]; then pass=$((pass + 1)); else
  fail=$((fail + 1)); printf 'FAIL 連続する ** のまとめ: %s\n' "$unit"; fi
