#!/usr/bin/env bash
# 可変タグ `latest` をブランチ先端へ付け替え、付け替えを読み直して検証する。
# .github/workflows/move-latest-tag.yml から呼ぶ（テストは tests/test.sh が gh と sleep を差し替えて行う）。
#
# 環境変数（必須）: REPO（owner/name）, BRANCH
# 環境変数（任意。付け替え前に検証し、範囲外は exit 2）:
#   READBACK_MAX_READS  読み直しの上限回数。1〜100（既定 20）
#   READBACK_INTERVAL   読み直しの間隔の秒数。0〜30（既定 3）
#   待ちの合計 (MAX_READS - 1) x INTERVAL は 120 秒以下。job の timeout-minutes: 5（300 秒）に、
#   API 呼び出しの時間と付け替えの時間を足しても収まる余裕を残す値で、既定は 19 x 3 = 57 秒。
#   桁数の上限は、64 bit を超える数が bash の算術で負に回るのを防ぐ意味もある。
#
# 読み直しを繰り返す理由: PATCH / POST の応答は新しい SHA を返すのに、直後（0.3 秒後）の
# GET が 1 つ前の先端を返すことがある（反映より読み取りが先に届く。数十秒後と再実行では
# 一致した）。1 回きりの照合だとこれで run が失敗するため、有限回だけ間隔を置いて読み直す。
# 待ちは既定で 3 秒 x 19 回 = 約 1 分が上限。反映の遅れは数秒〜数十秒を見込み、それを超える
# 遅れは本物の異常として失敗させる。
#
# 読み直しの判定（読み直した値を resolved、付け替え先を SHA とする。付け替え前の値は使わない）:
#   - 40 桁の 16 進で SHA と完全一致（成功はこれだけ）   -> 成功
#   - 40 桁の 16 進で、compare API が ahead（resolved は SHA の真の祖先）
#                                                       -> 反映待ち（間隔を置いて再読み、上限で失敗）
#   - 40 桁の 16 進で、compare が behind / diverged（祖先でない）
#                                                       -> 連続 3 回続いたら失敗（下記）
#   - GET の失敗・空・16 進でない応答、compare の失敗・想定外の値、
#     SHA と違うのに compare が identical（矛盾した応答）-> 読めなかった回として数え、再読み
#   gh の呼び出しは終了ステータスを見る。失敗した呼び出しが stdout に何か残しても（エラー本文、
#   SHA や behind に見える文字列）出力は捨てて「読めなかった回」にする。
# 「付け替え前の値」ではなく「先端の祖先か」で判定する理由: 古い読み取りは付け替え前の読み取り
# 自体でも起こり、それを基準にすると本当の旧値が返ったときに「別の値」と誤判定する。祖先なら、
# 古い読み取りがどの世代を返しても反映待ちと見なせる。そのため付け替え前の読み取りはしない
# （一時的な GET の失敗で付け替え自体が止まることも無くなる）。
# 祖先でない値を即失敗にしない理由: main の履歴が書き換わった（force push）後は、正しく付け替えても
# 反映前の GET が返す旧 SHA が新しい先端に対して behind / diverged になる。1 回で失敗にすると
# 正常な付け替えを落とすため、祖先でない値が連続 3 回（間隔 2 回分 = 既定で 6 秒）続いたら失敗にする
# （祖先の値が間に入ると数え直す。読めなかった回は数えも数え直しもしない）。別の何かが動かした
# 場合は数秒で失敗する。
# 制約: 誰かが latest を先端の祖先（古いコミット）へ動かした場合は反映待ちと区別できず、
# 約 1 分待ってから失敗になる（即失敗にはならない）。
# タグが無い（POST で新規作成する）ときの最初の GET が 404 などで読めないのは「読めなかった回」。
set -euo pipefail

REPO=${REPO:?REPO が要る}
BRANCH=${BRANCH:?BRANCH が要る}
MAX_READS=${READBACK_MAX_READS:-20}
INTERVAL=${READBACK_INTERVAL:-3}
# 先頭 0 の数（08 など）は bash の算術で 8 進と解釈されて落ちるので、10 進の正規形だけ通す
if ! [[ ${MAX_READS} =~ ^([1-9]|[1-9][0-9]|100)$ ]]; then
  echo "::error::READBACK_MAX_READS は 1〜100 の 10 進整数（先頭 0 なし）にする"
  exit 2
fi
if ! [[ ${INTERVAL} =~ ^(0|[1-9]|[12][0-9]|30)$ ]]; then
  echo "::error::READBACK_INTERVAL は 0〜30 の 10 進整数（先頭 0 なし）にする"
  exit 2
fi
if (((MAX_READS - 1) * INTERVAL > 120)); then
  echo "::error::待ちの合計 (READBACK_MAX_READS - 1) x READBACK_INTERVAL は 120 秒以下にする"
  exit 2
fi
NOT_ANCESTOR_LIMIT=3

is_sha() { [[ $1 =~ ^[0-9a-f]{40}$ ]]; }

# capture <変数名> <コマンド...>: 成功（終了ステータス 0）のときだけ stdout を変数へ入れる。
# 失敗したら変数は空にする（失敗した呼び出しの stdout を値として拾わない）。
capture() {
  local __name=$1 __out
  shift
  if __out=$("$@" 2> /dev/null); then
    printf -v "${__name}" '%s' "${__out}"
  else
    printf -v "${__name}" '%s' ''
  fi
}

# 付け替え先はイベント時点の github.sha ではなく、実行時点のブランチ先端を解決して
# 使う（収束性）。github.sha 決め打ちだと、短時間に複数 push が並んだとき
# concurrency group 内の実行順がコミット順と一致せず、古い SHA の run が後から
# 完走して latest が巻き戻り得る（PR #90 codex P1）。実行時解決なら、どの run が
# 最後に走っても latest は必ずその時点のブランチ先端に一致する。巻き戻りの余地が
# あるのは同 group が run を直列化しない場合だけで、それは構成上排除している。
capture SHA gh api "repos/${REPO}/git/ref/heads/${BRANCH}" --jq '.object.sha'
if ! is_sha "${SHA}"; then
  echo "::error::ブランチ先端の SHA を解決できない（40 桁の 16 進でない値）"
  exit 1
fi

# gh api はエラーも stdout に出すため、存在判定は終了コードではなく HTTP status で
# 行う（403 と 404 を取り違えると、既存タグがあるのに新規作成しに行って失敗する）。
# この呼び出しだけは終了ステータスでなく HTTP status を見る（理由は上記）。status が
# 200 / 404 以外なら付け替えずに失敗するので、失敗した呼び出しの出力を値として拾う余地はない。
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
resolved=
rel=
not_ancestor=0
for ((i = 1; i <= MAX_READS; i++)); do
  capture resolved gh api "repos/${REPO}/git/ref/tags/latest" --jq '.object.sha'
  last=読めず
  if is_sha "${resolved}"; then
    last=${resolved}
    if [ "${resolved}" = "${SHA}" ]; then
      echo "latest -> ${resolved}"
      exit 0
    fi
    capture rel gh api "repos/${REPO}/compare/${resolved}...${SHA}" --jq '.status'
    case "${rel}" in
      ahead) not_ancestor=0 ;; # resolved は SHA の真の祖先。反映待ち
      behind | diverged)
        not_ancestor=$((not_ancestor + 1))
        if ((not_ancestor >= NOT_ANCESTOR_LIMIT)); then
          echo "::error::付け替え後の latest が ${resolved} で、期待値 ${SHA} の祖先ではない状態が ${not_ancestor} 回続いた（${rel}。別の何かが動かした）"
          exit 1
        fi
        ;;
      # 失敗・想定外の値、および SHA と違うのに identical（矛盾した応答）は読めなかった回
      *) last=読めず ;;
    esac
  fi
  if ((i < MAX_READS)); then
    sleep "${INTERVAL}"
  fi
done
echo "::error::付け替え後の latest を ${MAX_READS} 回（間隔 ${INTERVAL} 秒）読み直しても期待値 ${SHA} に一致しない (最後の読み取り: ${last})"
exit 1
