# main-protection の必須チェックの置き換え

本リポジトリ（`Fandhe-AI/actions`）の ruleset `main-protection`（id 20587676）の必須チェックを、
9 件から 4 件へ置き換える手順と、戻す手順、記入用の確認票をまとめる。

- ruleset を変更するのは組織のオーナー（人）。自動化やエージェントは、この文書の書き込み系コマンド（PUT）を実行しない
- 状態: 2026-12-07 に置き換え済み（#445）。strict は true のまま。以降の節は手順の記録と、戻し・他の作業の参照用
- 同じ 2026-12-07 に Cursor Bugbot の契約を終了し、必須チェックから外した（現在の必須は 3 件）。以降の節の「4 件」と `Cursor Bugbot` を含む配列は当時の記録で、手順を再利用するときは `Cursor Bugbot` を除く
- 置き換えの実施と結果の記録は #445。他 repo への一般化は `ci-complete-rollout.md` 6 節
- 関連: `ci-complete/README.md`「必須チェックの置き換えの順序」、`docs/manifest-validation.md`「必須化の設定」、
  `ai-review/README.md`（`ai-review-multi.yml` の節）

## 1. 必須チェックの対応表

2026-12-06 に GET で確認した値。作業の前に 4 節の手順 1 で取り直し、食い違えば作業を止めて表を直す。

| context | integration_id | 発行元 | 置き換え後 |
|---|---|---|---|
| `Cursor Bugbot` | 1210556 | Cursor（App） | 残す |
| `validate manifests` | 15368 | `validate-manifests.yml` | 残す |
| `ai-review / ai-review-gate` | 15368 | `ai-review-self.yml`（呼び先は `ai-review-multi.yml`） | 残す |
| `ai-review / antigravity / preflight` | 15368 | `ai-review-self.yml` | 外す |
| `ai-review / antigravity / review` | 15368 | `ai-review-self.yml` | 外す |
| `ai-review / antigravity / post_feedback` | 15368 | `ai-review-self.yml` | 外す |
| `ai-review / codex / preflight` | 15368 | `ai-review-self.yml` | 外す |
| `ai-review / codex / review` | 15368 | `ai-review-self.yml` | 外す |
| `ai-review / codex / post_feedback` | 15368 | `ai-review-self.yml` | 外す |
| `ci-complete` | 15368 | `ci.yml` | 足す |

- 置き換え後は 4 件（`ci-complete`・`validate manifests`・`ai-review / ai-review-gate`・`Cursor Bugbot`）
- integration_id は GitHub Actions（15368）に固定する。Any source にしない（同名の check での偽装を防ぐ）
- 外す 6 件は `ai-review / ai-review-gate` が `if: always()` で判定に含めているので、外しても判定は弱くならない
- 置き換えの前も後も、ruleset に秘密情報の混入検査の check は含まれない。本リポジトリには `secret-scan.yml` を PR で呼ぶ workflow が無く、`secret-scan-test.yml` は部品のテストで `ci-complete` 経由で判定に入る。README.md・AGENTS.md には #446 で注記した
- `strict_required_status_checks_policy` は置き換えの前も後も true（6 節）

## 2. 前提の確認

人が次をすべて確かめてから、4 節へ進む。結果は 7 節の確認票へ書く。

1. `ci-complete` が GitHub Actions の発行で報告されている。crates-release に触れる PR と触れない PR の両方で確かめる。

   ```bash
   gh api repos/Fandhe-AI/actions/commits/<head sha>/check-runs \
     --jq '.check_runs[]|select(.name=="ci-complete")|{app:.app.id,conclusion}'
   ```

   `app` が 15368、`conclusion` が `success` であること。

2. agent-cli-skills の aggregateChecks 対応（Issue #1120、PR #1124）が skills-update で本リポジトリへ届いている。

   ```bash
   git fetch origin
   git grep -c aggregateChecks origin/main -- .agents/skills/implement-issue-tree/references/args-reference.md
   ```

   結果が 1 以上であること。0 件や失敗なら届いていない。届くまで implement-issue-tree の autoMerge では
   G0 が `client-only` で止まりうるので、置き換えを待つか、手動マージで運用する。

3. open PR の head に `ci-complete` があるか確かめる。

   ```bash
   gh pr list --state open --json number,headRefOid \
     --jq '.[]|"\(.number) \(.headRefOid)"'
   ```

   各 head について手順 1 のコマンドを実行する。無い PR は、置き換え後は base の取り込みか push で
   `ci-complete` を報告させるまでマージできない。

4. aggregateChecks の宣言の値を取る。宣言は 2 件要る。ai-review の provider ごとの check は `ai-review-self.yml`
   の suite に属し、`ci.yml` の宣言だけでは必須から外れた扱いにならないため。

   - 各 workflow を読み、集約ジョブが needs に全ジョブを並べ、`if: always()` で判定していることを確かめる
     （`ai-review-self.yml` は呼び先の `ai-review-multi.yml` と `ai-review.yml` まで読む。呼び先は宣言した sha では固定されない）
   - blob sha を取る:

     ```bash
     git rev-parse origin/main:.github/workflows/ci.yml
     git rev-parse origin/main:.github/workflows/ai-review-self.yml
     ```

   - args の形（sha は読んで確かめた版の値で置く。文書へ固定で書かない）:

     ```json
     [
       {"name":"ci-complete","path":".github/workflows/ci.yml","sha":"<blob sha>"},
       {"name":"ai-review / ai-review-gate","path":".github/workflows/ai-review-self.yml","sha":"<blob sha>"}
     ]
     ```

   - workflow を変えたら読み直して sha を書き直す
   - 残るリスク: needs の網羅は機械では検証されない（人が読んだことが根拠）。
     `.github/workflows` 配下を変える PR では除外が効かない。詳細は upstream の args-reference の aggregateChecks 節

## 3. 作業用の準備

```bash
umask 077
work=$(mktemp -d)
echo "$work"
```

リポジトリの中には作らない。以降の手順は同じシェルで続ける（`work` を保つため）。終わったら `rm -rf "$work"`。
`set -x` は使わない。

## 4. 置き換えの手順

1. **保存**。id を確かめ、変更前の ruleset を保存して sha256 を控える。

   ```bash
   gh api repos/Fandhe-AI/actions/rulesets --jq '.[]|select(.name=="main-protection")|.id'
   gh api repos/Fandhe-AI/actions/rulesets/20587676 > "$work/before.json"
   jq -e 'has("bypass_actors")' "$work/before.json"
   shasum -a 256 "$work/before.json"
   ```

   id が 20587676 でない、または `jq -e` が失敗（admin 権限のない認証で bypass_actors が取れていない）なら中止する。
   PUT で bypass_actors を消さないため。表（1 節）と GET の内容が食い違うときも中止する。

2. **本文を作る**。PUT が受け付けるフィールドだけを取り出し、`required_status_checks` の配列だけを 4 件にする。
   `strict` は明示する（6 節の決定どおり `true`）。

   ```bash
   strict=true   # 6 節の決定どおり true
   jq --argjson strict "$strict" '
     {name, target, enforcement, conditions, bypass_actors,
      rules: [ .rules[] | del(.id) ]}
     | .rules |= map(if .parameters == null then del(.parameters) else . end)
     | .rules |= map(
         if .type == "required_status_checks" then
           .parameters.strict_required_status_checks_policy = $strict
           | .parameters.required_status_checks = [
               {context:"ci-complete", integration_id:15368},
               {context:"validate manifests", integration_id:15368},
               {context:"ai-review / ai-review-gate", integration_id:15368},
               {context:"Cursor Bugbot", integration_id:1210556}
             ]
         else . end)
   ' "$work/before.json" > "$work/after-body.json"
   ```

3. **差分を確かめる**。変わるのが `required_status_checks` の配列（と、選んだ場合の strict）だけであること。

   ```bash
   jq 'del(.rules[]|select(.type=="required_status_checks"))' "$work/after-body.json" | jq -S . > "$work/a.json"
   jq '{name, target, enforcement, conditions, bypass_actors, rules: [.rules[]|del(.id)]}
       | .rules |= map(if .parameters == null then del(.parameters) else . end)
       | del(.rules[]|select(.type=="required_status_checks"))' "$work/before.json" | jq -S . > "$work/b.json"
   diff "$work/b.json" "$work/a.json" && echo "他の rule・条件に差なし"
   jq -S '.rules[]|select(.type=="required_status_checks")' "$work/after-body.json"
   ```

4. **1 回の PUT で差し替える**。追加と削除を分けない（分けると、必須が欠ける窓か、全 PR が止まる窓ができる）。

   ```bash
   gh api -X PUT repos/Fandhe-AI/actions/rulesets/20587676 --input "$work/after-body.json"
   ```

5. **反映を確かめる**。

   ```bash
   gh api repos/Fandhe-AI/actions/rulesets/20587676 \
     --jq '.rules[]|select(.type=="required_status_checks")|.parameters'
   gh api repos/Fandhe-AI/actions/rules/branches/main \
     --jq '.[]|select(.type=="required_status_checks")|.parameters'
   ```

   4 件と strict の値が意図どおりで、どちらの出力も同じであること。

6. **確認の PR**。crates-release に触れる PR と触れない PR を 1 件ずつ、それぞれマージできることを確かめる
   （触れない PR は全テストが skipped になり、`ci-complete` が `allow-skipped` で合格する経路）。
   implement-issue-tree を autoMerge と aggregateChecks 付きで回した場合は、G0 の結果
   （通過したか、止まったときの reason と detail）を記録する。

## 5. 戻しの手順

戻す条件の例: `ci-complete` が報告されず全 PR が止まった／G0 で想定外に止まり続ける／誤った配列で保存した。
戻しても `ci.yml` はそのまま動き続ける。

1. 保存した `before.json` の sha256 が控えた値と一致することを確かめる（一致しなければ戻しに使わない）。

   ```bash
   shasum -a 256 "$work/before.json"
   ```

2. 4 節の手順 2 と同じ射影で、4 件への差し替えを除いた本文を作る。

   ```bash
   jq '{name, target, enforcement, conditions, bypass_actors, rules: [.rules[]|del(.id)]}
       | .rules |= map(if .parameters == null then del(.parameters) else . end)' \
     "$work/before.json" > "$work/restore-body.json"
   gh api -X PUT repos/Fandhe-AI/actions/rulesets/20587676 --input "$work/restore-body.json"
   ```

3. GET して 9 件と strict の値が元どおりになったことを、4 節の手順 5 のコマンドで確かめる。

## 6. strict の判断材料

**決定（2026-12-07、#445）**: true のまま。`@latest` で main に追従する利用側へ、古い base で通った変更や壊れた参照が届くのを PR の段階で止めるため。並列ランの再実行が増えることは受け入れる。

以下は判断材料の記録。決定の前は、リポジトリ内の文書の立場が割れていた。
`manifest-validation.md` は「外さない」、`ci-complete` / `changed-paths` の README は skip で合格になるため
strict か merge queue を使う前提、implement-issue-tree の `automerge-design.md` は false を前提にしている。

**false にした場合**

- 利点: implement-issue-tree の並列ランが、1 件マージされるごとの BLOCKED・base の取り込み・全チェックの再実行のループに入らない
- 欠点:
  - 古い base に対して通ったチェックのままマージされうる（意味的なコンフリクト）
  - action を消す PR と参照を足す PR が別々に通り、`@latest` の参照が壊れるのを PR の段階で止められない
  - `ci-complete` の skip の判定が、古い base との差分で出た結果のまま有効になる
- 補い方: main への push で走る `main-full-check.yml` と、赤なら Issue を立てる `main-red-notify.yml`。
  ただしマージ後の検出で、`@latest` は main に追従するため、検出までの間は利用側に壊れた参照が届きうる
- false にした場合、`manifest-validation.md` の「外さない」と、`ci-complete` / `changed-paths` の README の
  strict の前提が実態と食い違う。書き直しは #445・#446 への申し送り（true にしたので書き直しは不要）

**true のままにした場合**

- G0 は strict を読まないので、autoMerge の判定そのものは変わらない
- implement-issue-tree の `automerge-design.md`（upstream）は false を前提にしており、この決定とは食い違ったままになる
- 並列ランは直列化し、再実行が増える。対策は `parallel: 1` か merge queue の検討（別 Issue。本リポジトリの workflow は `merge_group` に未対応）

## 7. 確認票

#445 の結果のコメントへ写して記入する（記入済みの票は #445 の結果のコメント）。非機密の情報だけを書く（トークン・画面の写しは書かない）。

| 項目 | 記入欄 |
|---|---|
| 置き換えた日時（JST） | |
| 変更前の ruleset の sha256 | |
| 置き換え後の必須チェックの一覧（GET の結果の context と integration_id） | |
| strict の値 | |
| strict の判断の理由（短く） | |
| 前提の確認: `ci-complete` が報告された PR の番号 | |
| 前提の確認: aggregateChecks が届いた skills-update の PR の番号 | |
| aggregateChecks に宣言した sha（`ci.yml` と `ai-review-self.yml`）と、確かめた日 | |
| 確認に使った PR の番号（crates-release に触れる） | |
| 確認に使った PR の番号（crates-release に触れない） | |
| implement-issue-tree の autoMerge で G0 を通ったか（通過 / 不通過と reason・detail / 未実施） | |
| 戻しをしたか（日時と理由） | |
