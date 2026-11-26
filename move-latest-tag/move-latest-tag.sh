#!/usr/bin/env bash
# 可変タグ `latest` をブランチ先端へ付け替え、付け替えを読み直して検証する。
# .github/workflows/move-latest-tag.yml から呼ぶ（テストは tests/test.sh が gh と sleep を差し替えて行う）。
#
# 環境変数（必須）: REPO（owner/name）, BRANCH
# 環境変数（任意）:
#   READBACK_MAX_READS  読み直しの上限回数（既定 20）
#   READBACK_INTERVAL   読み直しの間隔の秒数（既定 3）
#
# 読み直しを繰り返す理由: PATCH / POST の応答は新しい SHA を返すのに、直後（0.3 秒後）の
# GET が 1 つ前の先端を返すことがある（反映より読み取りが先に届く。数十秒後と再実行では
# 一致した）。1 回きりの照合だとこれで run が失敗するため、有限回だけ間隔を置いて読み直す。
# 待ちは 3 秒 x 19 回 = 約 1 分が上限（20 回目の読み取りまでに 57 秒）。反映の遅れは数秒〜
# 数十秒を見込み、それを超える遅れは本物の異常として失敗させる。
#
# 読み直しの判定（読み直した値を resolved、付け替え先を SHA とする。付け替え前の値は使わない）:
#   - 40 桁の 16 進で SHA と一致                      -> 成功
#   - 40 桁の 16 進で、compare API が resolved は SHA の真の祖先（ahead）と答える
#                                                    -> 反映待ち（間隔を置いて再読み、上限で失敗）
#   - 40 桁の 16 進で、compare が identical            -> 一致として成功
#   - 40 桁の 16 進で、compare が behind / diverged    -> 待たずに失敗（別の何かが動かした）
#   - GET の失敗・空・16 進でない応答、compare の失敗・想定外の値
#                                                    -> 読めなかった回として数え、再読み（上限で失敗）。
#                                                       エラー応答を「別の値」と取り違えて即失敗にもしない
# 「付け替え前の値」ではなく「先端の祖先か」で判定する理由: 古い読み取りは付け替え前の読み取り
# 自体でも起こり、それを基準にすると本当の旧値が返ったときに「別の値」と誤判定する。祖先なら、
# 古い読み取りがどの世代を返しても反映待ちと見なせる。そのため付け替え前の読み取りはしない
# （一時的な GET の失敗で付け替え自体が止まることも無くなる）。
# 制約: 誰かが latest を先端の祖先（古いコミット）へ動かした場合も反映待ちと区別できず、
# 約 1 分待ってから失敗になる（即失敗にはならない）。
# タグが無い（POST で新規作成する）ときの最初の GET が 404 などで読めないのは「読めなかった回」。
set -euo pipefail

REPO=${REPO:?REPO が要る}
BRANCH=${BRANCH:?BRANCH が要る}
MAX_READS=${READBACK_MAX_READS:-20}
INTERVAL=${READBACK_INTERVAL:-3}
# 先頭 0 の数（08 など）は bash の算術で 8 進と解釈されて落ちるので、10 進の正規形だけ通す
if ! [[ ${MAX_READS} =~ ^[1-9][0-9]*$ ]]; then
  echo "::error::READBACK_MAX_READS は 1 以上の 10 進整数（先頭 0 なし）にする"
  exit 2
fi
if ! [[ ${INTERVAL} =~ ^(0|[1-9][0-9]*)$ ]]; then
  echo "::error::READBACK_INTERVAL は 0 以上の 10 進整数（先頭 0 なし）にする"
  exit 2
fi

is_sha() { [[ $1 =~ ^[0-9a-f]{40}$ ]]; }

# 付け替え先はイベント時点の github.sha ではなく、実行時点のブランチ先端を解決して
# 使う（収束性）。github.sha 決め打ちだと、短時間に複数 push が並んだとき
# concurrency group 内の実行順がコミット順と一致せず、古い SHA の run が後から
# 完走して latest が巻き戻り得る（PR #90 codex P1）。実行時解決なら、どの run が
# 最後に走っても latest は必ずその時点のブランチ先端に一致する。巻き戻りの余地が
# あるのは同 group が run を直列化しない場合だけで、それは構成上排除している。
SHA=$(gh api "repos/${REPO}/git/ref/heads/${BRANCH}" --jq '.object.sha')
if ! is_sha "${SHA}"; then
  echo "::error::ブランチ先端の SHA を解決できない（40 桁の 16 進でない値）"
  exit 1
fi

# gh api はエラーも stdout に出すため、存在判定は終了コードではなく HTTP status で
# 行う（403 と 404 を取り違えると、既存タグがあるのに新規作成しに行って失敗する）。
# `|| true` が必須: set -e / pipefail 下では 404 応答（gh api の非ゼロ終了）で
# 代入自体がスクリプトを打ち切り、タグ新規作成の分岐へ到達できない。
code=$(gh api -i "repos/${REPO}/git/ref/tags/latest" 2> /dev/null | awk 'NR==1{print $2}' || true)
case "${code}" in
  200)
    gh api --method PATCH "repos/${REPO}/git/refs/tags/latest" \
      -f "sha=${SHA}" -F force=true --jq '.object.sha'
    ;;
  404)
    gh api --method POST "repos/${REPO}/git/refs" \
      -f 'ref=refs/tags/latest' -f "sha=${SHA}" --jq '.object.sha'
    ;;
  *)
    # 値は応答由来なので、数字 3 桁のときだけ出す
    [[ ${code} =~ ^[0-9]{3}$ ]] || code='?'
    echo "::error::latest タグの存在判定に失敗した (HTTP ${code})"
    exit 1
    ;;
esac

# concurrency group が run を直列化するため、この検証の間に別 run が tag を
# 動かすことはない（期待値はこの run が解決したブランチ先端）。
last=
for ((i = 1; i <= MAX_READS; i++)); do
  resolved=$(gh api "repos/${REPO}/git/ref/tags/latest" --jq '.object.sha' 2> /dev/null || true)
  last=読めず
  if is_sha "${resolved}"; then
    last=${resolved}
    if [ "${resolved}" = "${SHA}" ]; then
      echo "latest -> ${resolved}"
      exit 0
    fi
    rel=$(gh api "repos/${REPO}/compare/${resolved}...${SHA}" --jq '.status' 2> /dev/null || true)
    case "${rel}" in
      identical)
        echo "latest -> ${resolved}"
        exit 0
        ;;
      ahead) ;; # resolved は SHA の真の祖先。反映待ち
      behind | diverged)
        echo "::error::付け替え後の latest が ${resolved} で、期待値 ${SHA} の祖先ではない（${rel}。別の何かが動かした）"
        exit 1
        ;;
      *) last=読めず ;; # compare の失敗・想定外の値は読めなかった回
    esac
  fi
  if ((i < MAX_READS)); then
    sleep "${INTERVAL}"
  fi
done
echo "::error::付け替え後の latest を ${MAX_READS} 回（間隔 ${INTERVAL} 秒）読み直しても期待値 ${SHA} に一致しない (最後の読み取り: ${last})"
exit 1
