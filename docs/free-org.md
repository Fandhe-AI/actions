# Free の org で使うための設定一覧

GitHub Free の org（Fandhe-AI 自身を Free にした場合と、別の Free の org から本リポジトリを使う場合の両方）で、本リポジトリの部品を動かすために呼び出し側で設定するものの一覧。

> **検証用の Free の org での実測はしていない（机上の確認）。** 各行の根拠は「公式」（docs.github.com の記述を確認した）と「推測」（公式の記述を確認できていない）で示す。導入時は、部品ごとに 1 回は実際の run でジョブ単位の結果を確かめる。

## 1. Free の制約

| 制約 | 影響 | 根拠 |
|---|---|---|
| private リポジトリは org の secrets / variables を読めない | private リポジトリでは、下の表の secrets / variables を **repo 単位**で登録する。呼び出し側の `vars.*` / `secrets.*` は呼び出し側の文脈で解決されるので、org にだけ置くと空になる | 公式（[Use variables](https://docs.github.com/en/actions/how-tos/write-workflows/choose-what-workflows-do/use-variables) の「Organization-level secrets and variables are not accessible by private repositories for GitHub Free.」） |
| ランナーグループは Default だけ | ランナーをリポジトリ単位・用途単位のグループで分けられない。org に登録したランナーは Default グループに入り、グループで使える全リポジトリから使われる | 推測（公式は「GitHub Team plan can create additional organization-level runner groups」と書くだけ） |
| ランナーグループは既定で private リポジトリだけに開く | public リポジトリから org の self-hosted を使うには Default グループで public リポジトリを許可する必要がある。public の通常の CI は GitHub ホステッドなので不要。例外は ai-review の agentic reviewer と local LLM の review ジョブ（[runner-policy.md](runner-policy.md) §3）で、public で使うときは §3 の ai-review の表の登録先に従う | 公式（[Managing access to self-hosted runners](https://docs.github.com/en/actions/how-tos/manage-runners/self-hosted-runners/manage-access) の「By default, only private repositories can access runners in a runner group」） |
| org のルールセットが無い | 必須チェックは repo のルールセット（または branch protection）で設定する | 公式（[About rulesets](https://docs.github.com/en/repositories/configuring-branches-and-merges-in-your-repository/managing-rulesets/about-rulesets): org のルールセットは Team / Enterprise） |
| private リポジトリのルールセットが効かない | private リポジトリでは必須チェックを強制できない。下の表で「required にする」と書くチェックも、private では結果を見て判断するだけになる | 推測（公式の該当文を確認できていない） |
| ランナーグループで drain できない | 本リポジトリの部品は、private の既定で汎用のセルフホストランナーをプール用ラベル `gha-pool` で選ぶ（drain はこのラベルの付け外しで行う。[runner-policy.md](runner-policy.md) §1）。セルフホストランナーに `gha-pool` を付けるか、input で別のラベルを渡す。既定のまま、`gha-pool` の付いたランナーが 1 台も無い org で使うと、ジョブは割り当て先がなく待ち続ける（すぐには失敗にならず、24 時間を超えると失敗する） | 公式（[Choosing the runner for a job](https://docs.github.com/en/actions/how-tos/write-workflows/choose-where-workflows-run/choose-the-runner-for-a-job) の「jobs will be queued on runners that have all the labels that you specify」）。待ち続ける点は [Self-hosted runners reference](https://docs.github.com/en/actions/reference/runners/self-hosted-runners) の「the job will remain queued until the 24 hour timeout period expires」「If the job remains queued for more than 24 hours, the job will fail.」 |
| GitHub Pages は public リポジトリだけ | `pages-deploy` は public リポジトリでだけ使える | 公式（[Creating a GitHub Pages site](https://docs.github.com/en/pages/getting-started-with-github-pages/creating-a-github-pages-site) の「If the account that owns the repository uses GitHub Free or GitHub Free for organizations, the repository must be public.」） |

## 2. Actions の許可ポリシー（全部品に共通）

本リポジトリは public。reusable workflow は `Fandhe-AI/actions/.github/workflows/<name>.yml@latest`、composite action は `Fandhe-AI/actions/<name>@latest` で参照する（内部の参照も `@latest` を書き込んである）。

| org の設定 | Fandhe-AI 自身 | 別の org |
|---|---|---|
| Allow all actions and reusable workflows | 動く | 動く |
| Allow (org) actions and reusable workflows | 自 org なので動く。ただし各部品が使う GitHub 製・第三者の action（下の表）が弾かれる | 動かない |
| Allow select actions and reusable workflows | 「Allow actions created by GitHub」を有効にし、第三者の action を一覧に足す | 上に加えて `Fandhe-AI/*` を一覧に足す（より狭い書き方は未確認） |
| Require actions to be pinned to a full-length commit SHA | **使えない**。公式は「Reusable workflows can still be referenced by tag.」とするが、action は自 org のものも SHA 固定が要る。reusable workflow の中の `Fandhe-AI/actions/<name>@latest` が該当するかは公式に記述が無い（推測: 弾かれる） | 同左 |

- 呼び出された reusable workflow の中の action に許可ポリシーが及ぶかは、公式に記述が無い。及ぶ前提で、部品ごとの表の「Actions の許可ポリシー」の列をすべて許可する（推測）。
- 外部の fork PR は、org の「Approval for running fork pull request workflows from contributors」を **All external contributors**（`all_external_contributors`）にすることを推奨する。メンバーが承認するまで workflow が動かない。承認者は workflow と `exclude` などの入力の変更を確かめる。AI レビューは fork PR ではレビューを実行せず（各 provider の `preflight` の `if`）、必須の `ai-review / ai-review-gate` も fork PR を対象外として通すので、fork PR を止める手段にはならない。

## 3. 部品ごとの設定

列の意味:

- **repo variables / secrets**: 呼び出し側で登録するもの。private リポジトリでは repo 単位で登録する（§1）。
- **`runs-on` の inputs**: ランナーを決める input と既定値。
- **Actions の許可ポリシー**: §2 の Fandhe-AI/actions のほかに許可が要る action。
- **セルフホストランナーの登録先**: self-hosted を使う場合の登録先と要件。既定値が `gha-pool` の input を既定のまま使うなら、ランナーに `gha-pool` を付ける（§1）。

### lint-docs

| repo variables / secrets | `runs-on` の inputs | Actions の許可ポリシー | セルフホストランナーの登録先 |
|---|---|---|---|
| 不要（`GITHUB_TOKEN` だけ） | `runner-label`（既定 `ubuntu-latest`） | GitHub 製（`actions/checkout`・`actions/setup-node`・`actions/setup-python`）、`editorconfig-checker/action-editorconfig-checker`、`reviewdog/action-setup` | 既定は GitHub ホステッドで不要。private で self-hosted を使う場合は org（Default グループ）またはリポジトリに登録し、`runner-label` にそのラベル（汎用プールなら `gha-pool`）を渡す |

### ai-review

| provider | repo variables / secrets | `runs-on` の inputs | Actions の許可ポリシー | セルフホストランナーの登録先 |
|---|---|---|---|---|
| `codex` / `claude` / `gemini`（agentic） | variable `CODEX_HOME_DIR` / `CLAUDE_HOME_DIR` / `GEMINI_HOME_DIR`（home-dir 方式）、または secret（雛形では `OPENAI_API_KEY` / `ANTHROPIC_API_KEY` / `GEMINI_API_KEY` を `API_KEY` へ渡す） | `runner`（既定は provider 名のラベル `codex` / `claude` / `gemini`）、`post-feedback-runner`（既定: private は `gha-light`、public は `ubuntu-latest`）、multi では `gate-runner`（既定は同じ） | GitHub 製（`actions/checkout`・`actions/setup-node`・`actions/github-script`・`actions/upload-artifact`・`actions/download-artifact`） | 必須。sudo なし・provider 名のラベル付き（codex は unprivileged user namespace も要る。[`ai-review/docs/self-hosted-runner.md`](../ai-review/docs/self-hosted-runner.md)）。Default グループしか無いので、org に登録するとグループで使える全リポジトリから使われ、public リポジトリを許可すると org の他の self-hosted も public から使えるようになる（§1）。public リポジトリ（[runner-policy.md](runner-policy.md) §3 の例外）と、使えるリポジトリを絞りたい private リポジトリでは、**リポジトリに登録する**（推測: リポジトリのランナーはグループの設定を受けない）。例外の条件は [`ai-review/docs/runner-exception.md`](../ai-review/docs/runner-exception.md) |
| `grok` | variable `GROK_MODEL`（雛形の例）、secret `XAI_API_KEY`（雛形では `API_KEY` へ渡す） | `runner`（既定: private は `gha-pool`、public は `ubuntu-latest`）・`post-feedback-runner`（既定: private は `gha-light`、public は `ubuntu-latest`） | 同上 | private で既定のままなら必要（review は `gha-pool`、preflight / post_feedback は `gha-light` の付いた runner）。GitHub ホステッドで動かすなら両方の input に `ubuntu-latest` を渡す |
| `openai-compatible`（直接の呼び出し） | variable `AI_REVIEW_API_BASE_URLS`（許可リスト。必須）、雛形の例では `LOCAL_LLM_BASE_URL`・`LOCAL_LLM_MODEL`、secret は任意（`ai-review-multi.yml` の local-llm は variable・secret を使わず、ランナー内の設定ファイルから読む） | 同上 | 同上 | local LLM なら LLM サーバーに届くネットワークの self-hosted（public での登録先は agentic の行と同じ） |

- **資格情報の variable / secret が無いと review ジョブは skip になり、workflow 全体は success に見える**（`preflight` は成功、`review` と `post_feedback` は skipped）。private リポジトリで org の variable が読めないと、設定したつもりでも skip になる。導入時はジョブ単位の結果と `preflight` の `::notice::` を確かめる。複数 provider の雛形（`ai-review.multi.yml`）の `ai-review-gate` は、実行された reviewer が `MIN_REVIEWERS` 未満なら失敗する。
- `preflight` は `post-feedback-runner` のランナーで、multi の `ai-review-gate` は `gate-runner` のランナーで動く（どちらも private の既定は `gha-light`）。private リポジトリで `gha-light` の付いたランナーが 1 台も無いと、skip する場合も `preflight`（と gate）が待ち続ける。self-hosted を用意しない private リポジトリでは `post-feedback-runner: ubuntu-latest` を渡し、multi（`ai-review-multi.yml`）を呼ぶ場合は加えて `gate-runner: ubuntu-latest` を渡す（`gate-runner` は multi だけの input で、単一 provider の `ai-review.yml` に渡すと未定義の input で workflow が失敗する）。self-hosted に `gha-light` を付けない場合は、そのランナーのラベルを渡す。provider ごとのジョブを並べる雛形（`ai-review.per-provider.yml`）は gate を呼び出し側で定義し、その `runs-on` は雛形側の式（private は `gha-pool`）なので、その雛形を使う場合は gate の `runs-on` も書き換える。
- fork PR では `preflight` が起動しないので、全ジョブが動かない（§2）。

### update-external

| repo variables / secrets | `runs-on` の inputs | Actions の許可ポリシー | セルフホストランナーの登録先 |
|---|---|---|---|
| secret `SUBMODULE_PAT`（`.gitmodules` を持つリポジトリでは必須）、`SKILLS_PAT`（未設定なら `SUBMODULE_PAT` を使う）。雛形が読む variable `SUBMODULE_AUTO_MERGE`・`SUBMODULE_AUTO_MERGE_ALLOWLIST`・`SKILLS_AUTO_MERGE`・`SKILLS_AUTO_MERGE_ALLOWLIST`（読めないと auto-merge は `'false'` に倒れる） | `runner-json`（既定 `'"ubuntu-latest"'`。JSON 文字列） | GitHub 製（`actions/checkout`・`actions/setup-node`） | 既定は GitHub ホステッドで不要。self-hosted を使うなら `'["self-hosted","gha-pool"]'` などを渡す |

- `UPDATE_EXTERNAL_RUNNER` は workflow 本体が読む variable ではない（呼び出し側で解決して `runner-json` に渡す慣習）。使うなら呼び出し側で repo 単位に登録する。

### rust-base-ci

| repo variables / secrets | `runs-on` の inputs | Actions の許可ポリシー | セルフホストランナーの登録先 |
|---|---|---|---|
| 不要 | `runner-label`（既定 `gha-pool`。可視性による切り替えは無い） | GitHub 製（`actions/checkout`・`actions/cache/restore`・`actions/cache/save`） | 既定のままなら必要（rustup を持ち、`gha-pool` の付いた runner。[`rust-base-ci/README.md`](../rust-base-ci/README.md)）。public リポジトリと、self-hosted を用意しない private リポジトリでは `runner-label: ubuntu-latest` を渡す |

### pages-deploy

| repo variables / secrets | `runs-on` の inputs | Actions の許可ポリシー | セルフホストランナーの登録先 |
|---|---|---|---|
| 不要（Settings → Pages → Source を「GitHub Actions」にする） | `runner-label`（既定 `gha-pool`。可視性による切り替えは無い） | GitHub 製（`actions/download-artifact`・`actions/upload-pages-artifact`・`actions/deploy-pages`） | Free では public リポジトリだけで使える（§1）ので、`runner-label: ubuntu-latest` を渡せば不要 |

### secret-scan

| repo variables / secrets | `runs-on` の inputs | Actions の許可ポリシー | セルフホストランナーの登録先 |
|---|---|---|---|
| 不要（`GITHUB_TOKEN` だけ） | `runner-label`（既定 `''`: private は `gha-pool`、public は `ubuntu-latest`） | 追加なし（GitHub 製・第三者の action を使わない） | private で既定のままなら必要（`gha-pool` 付き）。self-hosted を用意しない private リポジトリでは `runner-label: ubuntu-latest` を渡す |

### その他（composite action）

| 部品 | repo variables / secrets | Actions の許可ポリシー |
|---|---|---|
| `submodule-update` / `skills-update` | `token`（・`source-token`）に書き込み PAT を渡す（`update-external` 経由なら上の secret） | 追加なし |
| `project-sync` | secret `PROJECT_TOKEN`（project スコープ付き PAT または GitHub App トークン）を `token` に渡す | 追加なし |
| `post-comment` / `idempotent-issue` | 不要（`token` に `GITHUB_TOKEN` を渡す。`idempotent-issue` は既定で `github.token`） | 追加なし |

`runs-on` は呼び出し側のジョブで決まる。

## 関連

- [runner-policy.md](runner-policy.md): 可視性による runner の選び方
- [ai-review/README.md](../ai-review/README.md): ai-review の資格情報・skip・actor 判定
- [update-external/README.md](../update-external/README.md): PAT の権限
