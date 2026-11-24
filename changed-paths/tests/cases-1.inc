# shellcheck shell=bash disable=SC2034,SC2154 # test.sh から読み込み、変数と関数を test.sh と共有する
# 反証レビューの再現手順を固定するテスト
index_path() {
  new_repo
  BLOB=$(printf x | git hash-object -w --stdin)
  git update-index --add --cacheinfo "100644,$BLOB,$1"
  commit_merge index
}

# --- symlink
new_repo; ln -s ../.agents/s .claude/link; commit_merge
check "symlink の追加" true symlink-change
new_repo; git rm -rq .claude/hooks; git commit -qm rm; BASE=$(git rev-parse HEAD); ln -s ../.agents/s .claude/hooks; commit_merge
check "symlink で always-run を回避できない" true symlink-change
new_repo; ln -s a.md .claude/l; git add -A; git commit -qm l; BASE=$(git rev-parse HEAD); rm .claude/l; ln -s ../CLAUDE.md .claude/l; commit_merge
check "symlink の向き先の変更" true symlink-change
new_repo; ln -s a.md .claude/l; git add -A; git commit -qm l; BASE=$(git rev-parse HEAD); git rm -q .claude/l; commit_merge
check "symlink の削除" true symlink-change

# --- 大文字小文字・別名
index_path .claude/HOOKS/x.sh; check "always-run は大文字小文字を区別しない" true always-run-path
index_path .claude/Settings.JSON; check "always-run の settings の大文字" true always-run-path
index_path .GITHUB/workflows/x.yml; check "組み込みの大文字" true always-run-path
index_path .GitModules; check ".gitmodules の大文字" true always-run-path
index_path .CLAUDE/a.md; check "既存の .claude と大文字小文字だけ違うディレクトリ" true unsafe-tree
index_path notes.md; SKIP=$'NOTES.md\n.claude/**'; check "skip-globs は大文字小文字を区別する" true non-skip-path "notes.md"
SKIP=$'notes.md\n.claude/**'; check "同じ綴りなら skip（対照）" false all-skip ""
for p in $'.claude/hoo\xe2\x84\xaas/h.sh' $'.claude/hook\xc5\xbf/h.sh' $'.claude/a\xe2\x80\xa8b.md' $'.claude/a\xc2\x85b.md' \
  '.claude/a~1/x.md' '.claude/a\b.md' '.claude/a:b.md' '.claude/hooks./x.sh' '.claude/hooks /x.sh' '.claude/a.md.' '.claude/a.md ' \
  '.claude/a[1].md' '.claude/a(1).md' '.claude/a#b.md'; do
  index_path "$p"; check "別名になりうるパス: $(printf %q "$p")" true unsafe-path
done
index_path '.claude/a b.md'; check "途中の空白は skip できる" false all-skip ""

# --- 広すぎる glob
for bad in '*.*' '**/*.*' '.*' '**/.?' '*.?*' '**/*.?*' '-' '**/+' '@'; do
  new_repo; echo x >> .claude/a.md; commit_merge
  SKIP=$'.claude/**\n'"$bad"; check "広すぎる glob: $bad" true invalid-glob
done
for good in '*.md' '**/*.md' '**/CLAUDE.md' 'LICENSE*' 'packages/*/CHANGELOG.md' 'a/**/*.*' 'scripts/lib*.sh' 'Cargo.*'; do
  new_repo; echo x >> .claude/a.md; commit_merge
  SKIP=$'.claude/**\n'"$good"; check "計画で使う glob: $good" false all-skip ""
done

# --- 実行環境・git の状態に左右されない
new_repo; echo x >> src/a.rs; echo x >> .claude/a.md; commit_merge
git read-tree "$MERGE"
git update-index --cacheinfo "100644,$(git rev-parse "$BASE:.claude/a.md"),.claude/a.md"
FAKE=$(git commit-tree "$(git write-tree)" -m fake)
git read-tree "$MERGE"
git replace "$BASE" "$FAKE"
check "refs/replace で base を偽装できない" true non-skip-path "src/a.rs"
new_repo; echo x >> src/a.rs; echo x >> .claude/a.md; commit_merge
git config diff.relative true; cd .claude || exit 2
check "diff.relative とサブディレクトリ" true non-skip-path "src/a.rs"
new_repo; echo x >> src/a.rs; commit_merge
printf '%s\n' "$MERGE $BASE" > .git/info/grafts
check "grafts で親を偽装できない" true non-skip-path "src/a.rs"
new_repo; printf x > .claude/n.md; git add -A; git commit -qm c; PR=$(git rev-parse HEAD); git checkout -q --detach "$BASE"; git merge -q --no-ff --no-edit "$PR"; EXP=$(git rev-parse HEAD) PRH=$PR
WRAP=$ROOT/nocase-bash; printf '#!/bin/sh\nBASHOPTS=nocasematch exec "%s" "$@"\n' "$SUT_BASH" > "$WRAP"; chmod +x "$WRAP"
SAVE_BASH=$SUT_BASH; SUT_BASH=$WRAP
SKIP=$'.CLAUDE/**'; ALWAYS=""; check "BASHOPTS=nocasematch でも skip は区別する" true non-skip-path ".claude/n.md"
SUT_BASH=$SAVE_BASH

. "${HERE}/cases-2.inc"
