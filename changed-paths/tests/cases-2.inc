# shellcheck shell=bash disable=SC2034,SC2154 # test.sh から読み込み、変数と関数を test.sh と共有する
# 2 回目の反証レビューの再現手順を固定するテスト
new_repo; echo x >> src/a.rs; echo x >> .claude/a.md; commit_merge
git read-tree "$MERGE"
git update-index --cacheinfo "100644,$(git rev-parse "$BASE:.claude/a.md"),.claude/a.md"
FAKE=$(git commit-tree "$(git write-tree)" -p "$BASE" -m fake)
git read-tree "$MERGE"
GRAFT_DIR=$ROOT/graft.$n; mkdir -p "$GRAFT_DIR"
printf '%s %s %s\n' "$MERGE" "$FAKE" "$PR" > "$GRAFT_DIR/changed-paths-no-grafts"
RT_OVERRIDE=$GRAFT_DIR; check "RUNNER_TEMP の graft ファイルを読まない" true non-skip-path "src/a.rs"
unset RT_OVERRIDE

new_repo; echo x >> .claude/a.md; commit_merge
# 未追跡は dirty-worktree になるので ignore して rev の曖昧さだけを試す
printf '%s\n%s\n' "$BASE" "$MERGE" >> .git/info/exclude
: > "$BASE"
check "base SHA と同名のファイル" false all-skip ""
rm -f "$BASE"; : > "$MERGE"
check "head SHA と同名のファイル" false all-skip ""
rm -f "$MERGE"

. "${HERE}/cases-3.inc"
