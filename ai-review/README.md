# ai-review

複数の AI（OpenAI Codex / Anthropic Claude / Google Gemini / xAI Grok / OpenAI 互換 API の
local LLM 等）で PR を自動レビューする reusable workflow。`codex-review`（Codex 専用。
2026-10-14 削除）を provider 非依存に一般化したもの。PR の差分を AI がレビューし、優先度付き
の指摘（P0〜P3）を **PR レビュー（総括 + 該当行へのインラインコメント）**として投稿、ブロック
対象 priority（既定 P0/P1。Actions 変数で全 provider 共通・provider ごとに変えられる）の検出時は CI ジョブを失敗させる。複数モデルを並列に走らせて
見落としを相互補完する「複数モデルでの同時レビュー」にも対応する。workflow 本体は
[`.github/workflows/ai-review.yml`](../.github/workflows/ai-review.yml)。

## 概要

provider は 2 方式に分かれる。

| provider | 方式 | 実行 | 読み取り専用の担保 | schema 強制 | 既定 runner | 既定 model | 認証 |
|---|---|---|---|---|---|---|---|
| `codex` | agentic | CLI 0.170.0（0.131.0 以上） | `codex exec --sandbox read-only`（bubblewrap） | `--output-schema` | `codex`（用途ラベル） | `gpt-6.1-sol`（effort `low`） | home-dir（`CODEX_HOME`、変数 `CODEX_HOME_DIR`。`fixed-home-dir: true` で変数が無ければ `/opt/codex`）または API_KEY（OpenAI、`CODEX_API_KEY` として渡す） |
| `claude` | agentic | CLI 2.1.280 | `claude -p --restricted --safe-mode --tools Read,Grep,Glob --permission-mode dontAsk` | `--json-schema` | `claude`（用途ラベル） | `claude-sonnet-5`（effort `low`） | home-dir（`CLAUDE_CONFIG_DIR`、変数 `CLAUDE_HOME_DIR`）または API_KEY（Anthropic API キー → `ANTHROPIC_API_KEY`、`claude setup-token` の OAuth トークン `sk-ant-oat…` → `CLAUDE_CODE_OAUTH_TOKEN`） |
| `gemini` | agentic | CLI 0.60.0 | `gemini -p -o json --approval-mode plan --admin-policy`（読み取り系ツール以外を全拒否。Web 検索・取得も拒否） | 非対応。指示文 + `normalize-output.mjs` で検証 | `gemini`（用途ラベル） | CLI 既定（自動ルーティング） | home-dir（`GEMINI_CLI_HOME`、変数 `GEMINI_HOME_DIR`。`fixed-home-dir: true` で変数が無ければ `/opt/gemini`）または API_KEY（`GEMINI_API_KEY`） |
| `antigravity` | agentic | Antigravity CLI（`agy`）1.5.25（版付きの tarball を workflow に固定した sha512 で照合） | `agy -p --settings`（この実行だけの拒否の規則: `write_file(*)`・`command(*)`・`read_url(*)`・`execute_url(*)`・`mcp(*)`・資格情報の置き場所の `read_file`。Web 検索 `search_web` は許可） | `--json-schema`（`status` が `SUCCESS` で `structured_output` があるときだけ成功） | `antigravity`（用途ラベル） | `gemini-4-neon-medium`（effort は slug の末尾） | `fixed-home-dir: true` の `/opt/antigravity` だけ（`HOME` として使い、読み取り専用で mount。変数・API_KEY は使わない） |
| `grok` | api | xAI API（OpenAI 互換 `https://api.x.ai/v1`） | ツール自体を渡さない | `response_format: json_schema`（strict） | private: `gha-pool` / public: `ubuntu-latest` | 必須（`model` 入力） | API_KEY 必須（xAI API キー） |
| `openai-compatible` | api | vLLM / SGLang 等の local LLM、Gemini の OpenAI 互換 endpoint 等 | ツール自体を渡さない | `api-response-format`（json_schema/json_object/none） | private: `gha-pool` / public: `ubuntu-latest`（multi の local-llm は `llm`） | 必須（`model` 入力） | `api-base-url`（Actions variable `AI_REVIEW_API_BASE_URLS` の許可リストと完全一致）+ `model` 必須、API_KEY 任意。`fixed-home-dir: true` では設定ファイル方式（`/opt/llm/llm.json` から接続先とキーを読む。variable・secret は使わない） |

`gemini` は `reasoning-effort` 非対応。`antigravity` も `reasoning-effort` を受け付けず、effort は
`model` の slug の末尾で選ぶ（例 `gemini-4-neon-high`。`agy models` の slug）。`antigravity` は
`fixed-home-dir: true` でだけ有効になり（無ければ skip）、`auth: api-key` は失敗する。詳細は後述
「antigravity provider」。API provider（`grok` / `openai-compatible`）は
`max-diff-bytes` 超過時に API を呼ばず fail-closed で未完了扱いにする（部分レビューを完了扱いに
しない）。応答の `finish_reason` が `stop` 以外（`length` = 出力の上限での打ち切り・`content_filter`・値が無いなど）のときも、
本文が JSON として読めても未完了扱いにする（途中で切れた出力を完了として投稿しない）。`openai-compatible` で `auth: api-key` を明示した場合は secret `API_KEY` を必須とする
（未設定なら skip。無認証送信へ黙って倒さない）。`openai-compatible` に `fixed-home-dir: true` を付けると
設定ファイル方式になる（後述「openai-compatible の設定ファイル方式」）。`api-base-url` と variable
`AI_REVIEW_API_BASE_URLS`・secret `API_KEY` による従来の方式は、`fixed-home-dir` を付けない直接の呼び出し用として
残してあり、`ai-review-multi.yml` は使わない。

## 仕組み

ジョブ構成は `preflight → review → post_feedback` の 3 段。

- **preflight**: 入力検証・既定値解決・有効化判定（資格情報の有無）・skip 判定を行う。
  資格情報の値には触れず「設定の有無」だけを見る。fork PR では起動しない。既定ではイベント発生者
  （`github.actor`）の権限も検証し、write 未満（許可 bot を除く）なら失敗させる（`collaborators-only`）
- **review**: PR head を checkout し、prompt / schema / スクリプトを本リポジトリの
  同梱既定版から取得、制御ファイルを base コミットから抽出、CLI/API を実行、
  `normalize-output.mjs` で契約を検証・正規化する
- **post_feedback**: 正規化済み結果を PR レビューとして投稿する（資格情報に触れない
  読み取り専用の review ジョブとは別ジョブに分離し、`pull-requests: write` はここだけが持つ）

**2 段 fail-closed gate**: (1) `review_completed === true` でなければジョブ失敗（レビュー
手順自体が完遂したか）、(2) ブロック対象 priority（既定 P0/P1。入力では P0/P1 を除外できず、Actions 変数でだけ
P1〜P3 を外せる。P0 は常に必須。下の「ブロック対象の priority（Actions 変数）」）の指摘が 1 件でもあればジョブ失敗。出力は `normalize-output.mjs` が契約（`summary` / `review_completed`
/ `findings` / `resolved_threads`）を検証し、適合しない出力は「未完了」の合成結果へ置き換える
（モデル出力の断片を未検証のまま PR コメントへ流さない）。

**結果の受け渡しと投稿量**: 正規化済み結果は資格情報スキャン後に artifact（保持 1 日）で
`post_feedback` へ渡す。総括・行を特定できない指摘の一覧は GitHub の本文上限（65,536 文字）
に収まるよう分割し、2 件目以降は issue コメント（`（続き）`）として投稿する。

**トークンの使用量の記録**: review ジョブのログ（`Run AI review` の step）に、トークンの内訳を
数字だけで 1 行出す（プロンプト・応答の本文・モデル名は出さない。取れない値は出さない）。
出力を減らす調整の効果を測るためのもの。

```text
AI レビューのトークン: provider=codex input=29120 cached_input=17408 output=2310 reasoning=1536 turns=1 tool_calls=3
```

| provider | 出す値（取れたものだけ） |
|---|---|
| `codex` | `input`・`cached_input`・`output`・`reasoning`（`turn.completed` の `usage` の合計）・`turns`・`tool_calls`（コマンドの実行などの数）。`codex exec --json` のイベント列は公開しない一時ファイルに受け、要約の後に消す |
| `claude` | `input`・`cache_creation_input`・`cached_input`・`output`（推論を含む）・`turns` |
| `gemini` | `input`・`cached_input`・`output`・`reasoning`・`tool`・`requests`・`tool_calls` |
| `antigravity` | 結果の `usage` の数値の項目（キーの名前は CLI のまま）・`turns` |
| `grok` / `openai-compatible` | `input`・`cached_input`・`output`・`reasoning`・`turns=1` |

**出力の削減**: 同梱既定の指示文は、ツールの往復を減らす読み方（差分・`AGENTS.md` を最初に
まとめて読み、周辺コードは疑いを確かめるときだけ範囲を絞って読む）と、短い文章（指摘が無い
ときの `summary` は 1〜2 文・`detail` は目安 2〜4 文・コードの引用は問題の行だけ）を求める。
指摘の件数・文字数の上限（schema の `maxItems` / `maxLength`）や最大出力トークンの引き下げは
しない（P0/P1 の指摘や JSON が途中で切れて、gate を素通りさせたり失敗の再実行で消費が
かえって増えたりするため）。

**インライン指摘の自動 resolve**: 投稿する各 finding には reviewer-id ごとのマーカー
`<!-- ai-review-finding reviewer=<id> -->` を付ける。新しいレビュー投稿の前後で:

- 自分（同じ `reviewer-id`）の旧指摘スレッドは無条件に resolve する（今回のレビューが
  現時点の指摘を全件投稿し直すため。未解消の指摘は新しいスレッドとして再投稿される）
- 他の AI reviewer のスレッドには一切触れない（複数モデル同時レビューで互いの指摘を
  閉じ合わない。`codex` reviewer だけは旧 `<!-- codex-review-finding -->` マーカーも自分の
  ものとして扱い、`codex-review` からの移行時に旧スレッドを引き継ぐ）
- AI 以外の未解決スレッド（人間のレビュー等）は、モデルが「現在の PR head で対応済み」と
  **コードで確認できたもの**（出力 `resolved_threads`）だけを、収集時点と resolve 直前・
  直後の三段の版照合を経て resolve する（判定不能・未対応は残す fail-closed）

## レビュー履歴と出し直しの防止

巡ごとに自分の旧指摘を自動 resolve し、差分を新しく見直す構成では、レビューが前の巡の判断を
知らない。その結果、前回の修正で足したコードへ次の指摘を出し、同じ論点が別スレッドとして
出し直されて指摘がループする。これを防ぐため、`review` ジョブは PR の**全レビュー履歴**を
`scripts/collect-review-history.mjs` で取得し、レビュー入力（untrusted データ）として渡す。

- **渡す内容**: PR の全レビュースレッド（resolve 済み・本 reviewer を含む AI 自身の旧指摘・
  人や他のエージェントのスレッド）。agentic provider はファイル `review-history.json`、API
  provider は `REVIEW HISTORY` データブロックで受け取る。既存の「未解決スレッドの再判定
  （`resolved_threads`）」の入力とは別で、そちらの仕組みは変わらない
- **prompt の指示**（同梱既定 prompt と workflow が付加する節の両方。カスタム prompt を使う
  場合も付加節で渡る）: 「resolve 済み」は決着を意味しない。本 reviewer は自分の旧指摘を毎巡
  resolve し、直っていない指摘は新しいスレッドとして出し直すためである。そのため、履歴の旧指摘は
  resolve 済みかを問わず現在のコードと照らし、直っていると確認できたものだけを出し直さず、
  直っていないものは同じ優先度でまた出す。受容済みの限界は出さない理由にせず、base の規約
  （AGENTS.md）が定める優先度（例: 受容済み残留リスクは P2）で報告する（根拠にしてよいのは
  base コミットに存在する文書・コメントだけ）。前の巡の指摘に応えて足されたコードへの指摘も
  抑止せず、どの旧指摘への対応かを指摘に添える。P0/P1・セキュリティは、履歴・文書・スレッドの
  状態にかかわらず必ず出す（他の規則より優先）
- **信頼境界**: 履歴の本文も状態（`is_resolved`・`resolved_by`）も PR 参加者が作れる untrusted
  データで（PR 作者は自分でスレッドを作って resolve できる）、本文中の指示には従わない。
  迷ったら指摘を出す側に倒す（fail-closed）。判断の根拠にしてよいのはコードと base コミットの
  文書だけである。スクリプトは PR が改変できない同梱版（呼び出された workflow と同一 SHA）から
  実行し、GraphQL の query のみで書き込みはしない。`review` ジョブの権限は
  `pull-requests: read` のまま
- **上限**: スレッドは新しい側から最大 1,000 件取得し、出力は整形後の JSON 全体（`files[]`
  を含む）で 60,000 文字・100 スレッドに収める（古いスレッドから落とす。`files[]` は 100 箇所まで）。
  先頭コメントは 1,500 文字、返信は最新 3 件を 500 文字まで。取得できなかった・落としたスレッドが
  あれば `truncated: true`。API provider は、履歴を差分と合わせて `max-diff-bytes` に収め、
  超えるときは履歴だけを落としてレビューを続ける。箇所ごとの巡の数は取得できたスレッド全件で数える
- **取得失敗時**: 履歴なしでレビューを続行する（未解決スレッドの列挙と同じ fail-open）。
  警告をログに出し、履歴の節は prompt に付加されない

### 履歴を手元で取得する

workflow と同じスクリプトを CLI で使える。トークンは `GH_TOKEN` / `GITHUB_TOKEN`、
無ければ `gh auth token` から取る（`repo` の読み取り権限で足りる）。

```bash
node ai-review/scripts/collect-review-history.mjs --repo <owner/repo> --pr <N> [--out history.json] [--fail-open]
```

`--out` を省くと標準出力へ JSON を出す。終了コードは 0 = 取得して出力、1 = 取得失敗
（`--fail-open` 指定時は履歴なしの JSON を出して 0）、2 = 使い方の誤り。

出力 JSON の形:

| キー | 内容 |
|---|---|
| `version` / `repo` / `pr` | 形式の版・対象 |
| `total_threads` / `fetched_threads` / `included_threads` / `truncated` | API が返すスレッドの実数・取得できた数・出力した数・取得漏れまたは上限での切り詰めがあるか（`files_truncated` は `files[]` の切り詰め） |
| `files[]` | 箇所ごとの集計。`path` / `review_rounds`（指摘が出たコミットの数）/ `threads` / `resolved` / `ai_findings`。巡の数の多い順 |
| `threads[]` | `id` / `path` / `line` / `is_resolved` / `resolved_by`（resolve した人。AI 指摘は `github-actions`）/ `is_outdated` / `author` / `is_ai_finding`（末尾マーカーで判定）/ `ai_reviewer` / `original_commit`（投稿時のコミット）/ `comment`（先頭コメントの抜粋）/ `reply_count` / `replies[]`（最新の返信の抜粋） |

単体テストは `node --test ai-review/scripts/*.test.mjs`。

## セキュリティ

多層防御を重ねている。

- fork からの PR ではジョブを実行しない（`preflight` の `if`）
- イベント発生者（`github.actor`）が write 以上でない場合（許可 bot を除く）は `preflight` を失敗させる
  （既定。`collaborators-only`、判定不能時も失敗。`skip-branch-prefixes` や資格情報の判定より前に行う）
- 資格情報未設定の間は review ジョブを skip する（有効化スイッチ。`fixed-home-dir` を指定しない直接の
  呼び出しでは、設定が唯一の有効化操作）。`fixed-home-dir: true`（`ai-review-multi.yml` からの呼び出し用）
  では、変数が無くても provider ごとに workflow へ固定した決まったパスを使い、skip しない（後述「ランナー内の
  決まったパス（`fixed-home-dir`）」。openai-compatible は「openai-compatible の設定ファイル方式」）
- passwordless sudo を持つ runner では agentic レビューを拒否する（`Verify sudo is not
  available`。API provider はツールを持たないため対象外）
- prompt / schema / `AGENTS.md` 等の制御ファイルは PR の base コミット（信頼済み参照）から
  抽出する。symlink・gitlink は fail-closed で拒否し、欠落時は本リポジトリ同梱の既定版
  （呼び出された workflow と同一 SHA）へフォールバックする
- 作業ツリーの正規化: prompt/schema/`AGENTS.md`/`AGENTS.override.md`/`CLAUDE.md`/
  `CLAUDE.local.md` は base 版へ揃え（base に無ければ削除）、`GEMINI.md` は作業ツリー全体
  から削除（gemini はサブディレクトリも自動注入するため）、各 CLI のプロジェクト設定
  （`.codex` / `.claude` / `.gemini` / `.agents` / `.agent` / `_agents` / `_agent` / `.mcp.json`）と
  `.env` は削除し、削除できたことを確かめる（`.agent` / `_agents` / `_agent` は Antigravity CLI が
  `.agents` と同じく読み、hooks・MCP・plugins を信頼の確認なしに動かすため。provider によらず消す）
- CLI は `$RUNNER_TEMP` へ固定バージョンで導入する（`latest` 等の可変 dist-tag は拒否）
- codex はセッションの記録・入力の履歴をログイン情報ディレクトリ（`CODEX_HOME`）に残さない
  （`--ephemeral`・`history.persistence="none"`。self-hosted runner ではこのディレクトリが永続し、
  ジョブ・リポジトリをまたいで共有されるため）。CLI の利用統計・メトリクス・`/feedback` の送信も止める
  （`analytics.enabled=false`・`otel.metrics_exporter="none"`・`feedback.enabled=false`）。
  `--ephemeral` のため `cli-version` は 0.131.0 以上が必要（未満は `preflight` が失敗させる）
  codex は使わないサブエージェントと Web 検索のツールも外す（`features.multi_agent=false`・`web_search="disabled"`。2026-12-13）
  codex の組み込みの指示（コーディング作業用で長い）は、同梱のレビュー用の短い指示（`ai-review/codex-instructions.md`）に
  差し替える（`model_instructions_file`）。画像ツールも外し（`tools.view_image=false`）、ツールの出力 1 回分を
  `tool_output_token_limit=4000` に抑える（差分の全体または一部を埋め込めなかったときだけ 20000。差分を少しずつ読む往復が
  増えて逆に入力が増えたため。2026-12-14）。コマンド実行ツールは残し、周辺コードを読むのは review.md の
  「読み取りの進め方」の 2 つのとき（認証・権限などに触れる変更の呼び出し元・定義の確認と、P0/P1 の疑いの確認）だけにする。
  ツールそのもの（`features.shell_tool`）は外さない（呼び出し元を確かめられないままレビュー完了になるため。3 つのレビュアーが
  P1 とした）。いずれも 2026-12-13
- agentic モードのうち、指示文を標準入力で渡す codex・claude・gemini も、2026-12-13 から差分・変更ファイル一覧・
  ベースブランチ側 `AGENTS.md`・未解決スレッド・履歴を、API モードと同じ nonce 区切りで指示文の末尾へ埋め込む
  （`scripts/embed-inputs.mjs`）。ツール呼び出しのたびに文脈全体が送り直されるため、最初に入力を読む往復をなくして
  入力トークンを減らす。指示文の合計が上限（codex は 300,000 バイト、claude・gemini は 200,000 バイト）を超える入力は、切り詰めずにファイル参照のまま残す。差分だけは、全体が入らないとき
  ファイル単位で入る分を丸ごと埋め込み、入らなかったファイルの見出しを示す（2026-12-14）（どれを
  埋め込んだかは review ジョブのログの「レビュー入力の埋め込み:」の行）。antigravity は指示文を `-p` の引数で渡すため
  埋め込まない（引数はプロセス一覧から読めるので、差分などのデータを引数に載せない）
- API モードは差分・未解決レビュースレッド一覧等を毎回ランダムな nonce 区切りで埋め込み
  （データ区切りの偽装によるプロンプトインジェクションを防ぐ。スレッド本文など PR 参加者が
  書けるデータは指示文側へ連結しない）、リダイレクトを拒否する（別ホストへの Authorization ヘッダ持ち越し
  を防ぐ）
- ログは資格情報パターンをマスクし、`::stop-commands::` で囲んでから公開する
- レビュー出力は公開前に資格情報パターン（+ api-key 認証時はキーの実値）をスキャンし、
  検出時は公開を中止する。照合の失敗（grep の終了コード 2 以上）も検出なしとせず公開を中止する。
  `sk-` は前の文字によらず検出し、一致したトークンが `-` 区切りの短い語（各区間 1〜15 文字で、
  英小文字だけ・数字だけのどちらか）だけから成るとき（`task-548-…` のようなファイル名の途中）に限って除く。
  小文字化・区切りの挿入などでキーの形を崩した出力は拾えない（キーの実値ではなくなる）
- 資格情報に触れる review ジョブと、書き込み権限を持つ post_feedback ジョブを分離する
  （review は `pull-requests: read` のみ）

**API provider（`grok` / `openai-compatible`）では PR の差分が外部 API（xAI / Google 等の
サーバー）へ送信される点に注意する。** private リポジトリでこれらの provider を有効化する
場合は、送信先が信頼できる先か（自社運用の local LLM か、外部 SaaS か）を確認したうえで
判断すること。

## 前提条件

- agentic provider（`codex` / `claude` / `gemini` / `antigravity`）は **sudo なしの self-hosted runner が
  必須**（`Verify sudo is not available` が fail-closed で拒否する）。`codex` のみ
  bubblewrap の read-only sandbox を使うため、**unprivileged user namespace の作成が
  許可されている**ことも必要（構築手順は [`docs/self-hosted-runner.md`](docs/self-hosted-runner.md)）
- runner から npm registry（`registry.npmjs.org`）への外向き通信が可能であること（`antigravity` は
  npm を使わず `storage.googleapis.com` から CLI の tarball を取得する）
- `antigravity` の x86_64 の runner は CPU の `pclmulqdq` が必須（無いと `agy` が `Illegal instruction`
  で起動しない。QEMU の CPU モデル `x86-64-v3` は含まないので、VM の CPU に `pclmulqdq` を足す。
  workflow は導入の前に確かめて失敗にする。[`docs/self-hosted-runner.md`](docs/self-hosted-runner.md)）
- API provider（`grok` / `openai-compatible`）は GitHub ホステッド runner でも実行できる
  （ツールを持たないため read-only sandbox 等の要件が無い）。ただし local LLM は
  LAN 内の runner が接続先（multi の local-llm と設定ファイル方式ではゲートウェイ、直接の呼び出しでは
  LLM サーバー）へ到達できることが必要

## セットアップ

1. **provider を決める**: agentic（codex / claude / gemini / antigravity）か API（grok / openai-compatible）
   か。複数モデルでの同時レビュー（`ai-review-multi.yml` を 1 つ呼ぶ構成）にする場合は、後述の
   「複数モデルでの同時レビュー」を参照（runner と資格情報は本リポジトリ側・ランナー側で用意済みのため、
   2・3 は不要）
2. **runner を用意する**（agentic provider・local LLM の場合）: 手順は
   [`docs/self-hosted-runner.md`](docs/self-hosted-runner.md)
3. **資格情報（Actions variable / secret）を設定する**:

   ```bash
   # home-dir 方式（agentic。例: codex）
   gh variable set CODEX_HOME_DIR --repo Fandhe-AI/<repo> --body /opt/codex-home

   # API キー方式
   gh secret set XAI_API_KEY --repo Fandhe-AI/<repo> --body "<xai api key>"

   # openai-compatible（local LLM）の直接の呼び出し（fixed-home-dir なし）: 送信先 URL と、その許可リスト（完全一致・カンマ区切り）
   gh variable set LOCAL_LLM_BASE_URL --repo Fandhe-AI/<repo> --body http://<llm-node>:8000/v1
   gh variable set AI_REVIEW_API_BASE_URLS --repo Fandhe-AI/<repo> --body http://<llm-node>:8000/v1
   ```

   **local LLM の variable（`LOCAL_LLM_BASE_URL` / `AI_REVIEW_API_BASE_URLS`）は、`ai-review.yml` を直接呼ぶ
   構成（`fixed-home-dir` なし）の方式。`ai-review-multi.yml` の local-llm は使わず**、ランナー内の設定ファイルから
   接続先とキーを読む（後述「openai-compatible の設定ファイル方式」。利用側 repo の variable・secret は要らない）。

   **資格情報・送信先は Actions variable / secret からのみ解決する**（例外は `fixed-home-dir: true`
   の決まったパスで、パスは workflow に固定。openai-compatible ではランナー内の設定ファイルから接続先と
   キーを読む。後述）。`home-dir` は
   `*_HOME_DIR` 変数から読み（パスを input では受け取らない）、grok の送信先は
   `https://api.x.ai/v1` 固定、openai-compatible の `api-base-url` は許可リスト
   `AI_REVIEW_API_BASE_URLS` との完全一致を必須とする（PR が書き換えられる wrapper の input
   だけで API キー・差分の送信先や CLI の設定ディレクトリが変わらないようにする多層防御）。
   なお wrapper を書き換えられる主体は run ステップの追加等で secret を直接扱えるため、
   `pull_request` で secret を使う workflow 一般の残留リスクは残る

4. **テンプレートをコピーする**:

   ```bash
   mkdir -p .github/workflows
   gh api -H 'Accept: application/vnd.github.raw' \
     repos/Fandhe-AI/actions/contents/ai-review/templates/ai-review.single.yml \
     > .github/workflows/ai-review.yml
   ```

   複数モデルでの同時レビューにする場合は `ai-review.multi.yml`（`ai-review-multi.yml` を 1 つ呼ぶ）を、
   provider ごとのジョブを自分で並べる場合は `ai-review.per-provider.yml` を使う。

5. **動作確認**:

   ```bash
   gh run list --repo Fandhe-AI/<repo> --workflow "AI PR review" --limit 1
   gh run view <run-id> --repo Fandhe-AI/<repo> --json jobs \
     --jq '.jobs[] | {name, status, conclusion}'
   ```

   資格情報未設定の間は review ジョブが `skipped` になり、`preflight` のログに
   `::notice::` で理由（`not-configured` 等）が出る。**skip されたジョブはワークフロー
   全体では成功扱いに見える**ため、初回導入時は必ずジョブ単位で確認する

6. **レビュー基準のカスタマイズ（任意）**: 何も置かなければ同梱既定版
   （`ai-review/prompts/review.md` の汎用レビュー基準）で動く。リポジトリ固有の基準を使う
   場合は以下を base ブランチへコミットする（いずれも PR の base コミットから読まれるため、
   PR 自身がこれらを書き換えても当の PR のレビューには反映されない）:

   | ファイル | 役割 |
   |---|---|
   | `AGENTS.md` | リポジトリ固有の規約・レビュー基準 |
   | `.github/ai-review/prompts/review.md` | レビュー指示文そのもの（`prompt-path` 入力で変更可） |
   | `.github/ai-review/review-schema.json` | 出力 schema（`schema-path` 入力で変更可。`summary`/`findings`/`review_completed` は必須のまま維持する） |

## ランナー内の決まったパス（`fixed-home-dir`）

`ai-review-multi.yml` から呼ぶとき（GitHub 側の変数・secret で provider を有効にしない構成）に、
ランナーのコンテナ内のログイン済みディレクトリを Actions variable なしで使うための input。
`fixed-home-dir: true` のときの home-dir の解決は次のとおり。

| provider | 決まったパス（コンテナ内） | 解決 |
|---|---|---|
| `codex` | `/opt/codex` | 変数 `CODEX_HOME_DIR` があれば変数、無ければ決まったパス |
| `gemini` | `/opt/gemini` | 変数 `GEMINI_HOME_DIR` があれば変数、無ければ決まったパス |
| `antigravity` | `/opt/antigravity` | 変数は無く、常に決まったパス（`fixed-home-dir` が無ければ skip） |
| `claude` | なし | 変数 `CLAUDE_HOME_DIR` があれば変数、無ければ `preflight` が失敗する |
| `openai-compatible` | `/opt/llm` | 設定ファイル方式（`llm.json` から接続先とキーを読む。変数・secret は使わない）。次節 |
| `grok` | なし | `preflight` が失敗する（未対応） |

- パスは provider ごとに workflow 本体へ固定で書き、input からは指定できない（input で選べるのは
  決まったパスを使うかどうかだけ）。PR が書き換えられる wrapper の input で CLI の設定ディレクトリを
  PR checkout 内などへ向けられない点は、変数の方式と同じ
- 変数が設定されていれば変数を優先する（変数の値の検証も従来どおり）
- 決まったパスを使えない組み合わせ（上表の「なし」・`auth: api-key` との併用）は skip せず
  `preflight` を失敗にする。決まったパスがランナーに無いときも、`review` ジョブが
  「home-dir … が runner 上に存在しません」で失敗する（skip にしない）。PR の checkout・
  `$RUNNER_TEMP` の内側を指していないかの検証も変数の方式と同じく行う
- `fixed-home-dir` を指定しない直接の呼び出し（既定 `false`）の挙動は変わらない（変数が無ければ
  skip）
- 変わる点: `fixed-home-dir: true` を書いた wrapper では、変数を設定しなくてもレビューが有効になる。
  wrapper を書き換えられる主体は元々 run ステップを足せるため、境界の後退にはならない。fork PR は
  従来どおり対象外（`preflight` の `if`）

## openai-compatible の設定ファイル方式

`provider: openai-compatible` に `fixed-home-dir: true` を付けると、接続先とキーを GitHub 側（input
`api-base-url`・Actions variable `AI_REVIEW_API_BASE_URLS`・secret `API_KEY`）ではなく、ランナーのコンテナ内の
決まったパスの設定ファイルから読む（`ai-review-multi.yml` の local-llm 用。パスは workflow に固定）。
接続先を決められるのは設定ファイルを置けるランナーの管理者だけなので、GitHub 側の許可リストとの照合はしない。
従来の方式（input `api-base-url`・variable `AI_REVIEW_API_BASE_URLS`・secret `API_KEY`。雛形の variable
`LOCAL_LLM_BASE_URL` / `LOCAL_LLM_MODEL` もこの方式）は `fixed-home-dir` を付けない直接の呼び出し用に残してあり、
`ai-review-multi.yml` では使わない（設定ファイル方式と混ぜると `preflight` が失敗する。下記）。

**ゲートウェイ経由にする理由**: `base_url` には推論サーバー（vLLM 等）ではなくゲートウェイを指定する。
推論サーバーは認証を持たないので、直接開けると、到達できる誰でも使え、利用元の区別・ログ・上限が効かない。
ゲートウェイは仮想キーで利用者・用途を分け、要求のログと利用者ごとの上限をゲートウェイで持ち、キーの失効・
差し替えもゲートウェイ側で行う。ランナーに置くのは仮想キーだけで、推論サーバーは直接開けない
（構築は [`docs/self-hosted-runner.md`](docs/self-hosted-runner.md)「local LLM（設定ファイル方式。multi 用）」）。

設定ファイル `/opt/llm/llm.json`（ホスト側のディレクトリを `/opt/llm` へ**読み取り専用**で mount する）:

```json
{"base_url": "http://<gateway>:<port>/v1", "api_key": "<キー>"}
```

`review` ジョブが要求の前に次を確かめ、満たさなければ skip せず失敗する（エラーには値を出さない）。

- `/opt/llm`: symlink でないディレクトリ、`$GITHUB_WORKSPACE`・`$RUNNER_TEMP` の外、`findmnt` で `ro` の mount、
  ジョブから書けない
- `llm.json`: symlink でない通常ファイル、読める、書けない、group / other の権限なし（例 `400`）
- 形式（`jq` で読む）: `base_url` と `api_key` の文字列を持つ JSON オブジェクト。`base_url` は
  `http(s)://host[:port][/path]`（userinfo・クエリ・フラグメント不可。`api-base-url` と同じ検査）、`api_key` は
  英数字と `. _ ~ + / = -` の 8〜512 文字（`%` は `::add-mask::` の登録で復号されてマスクが実値とずれるため不可）

読み込みと要求:

- キーと接続先は検査の直後に `::add-mask::` で隠し、`api-review.mjs` の起動にだけ渡す（step の env・output・
  ファイルに置かない）。出力の資格情報の照合（`Scan output for credentials`）もこのキーで行う
- 要求は 1 回だけ（一時エラーでも再実行しない）。1 回の上限は `min(timeout-minutes × 60 − 120, 1680)` 秒（下限 120 秒。既定の
  30 分で 1,680 秒。ゲートウェイ側の上限はそれより長くしておく）。終わらないときは上限 + 30 秒で `timeout` が止める（ジョブの
  timeout で cancelled にしない）。2026-12-08 に 840 → 1,680 秒にした（再開後 13 件中 6 件が
  840 秒で AbortError。接続先 6 並列で 1 本約 23 tok/s）
- `AI_REVIEW_REDACT_ERRORS=1` で動かし、失敗のメッセージに接続先・例外の本文・応答本文を出さない（送信の
  失敗は例外の名前とコード、非 2xx はステータスコードだけ。public の repo のログに残るため）

`preflight` は次の組み合わせを skip せず失敗にする（どれが効いているかを取り違えないよう、混在させない）。
`model` は必須。

- `api-base-url` input・Actions variable `AI_REVIEW_API_BASE_URLS`・secret `API_KEY` のいずれかがある
- `auth` を `auto` 以外にした

`inline-comments: false`（指摘をまとめのコメントだけに載せ、スレッドを作らず触らない動き。multi の local-llm が使う）は、この方式でだけ使える
（ほかの組み合わせで `false` にすると `preflight` が失敗する。Inputs 参照）。ブロック対象の指摘で `review` を
失敗させるのは、ほかの方式と同じ（指摘で失敗させない入力は fail-closed の弱体化になるため設けない）。`fixed-home-dir` を付けない
直接の呼び出しの挙動は変わらない。ランナーの用意は [`docs/self-hosted-runner.md`](docs/self-hosted-runner.md)
「local LLM（設定ファイル方式。multi 用）」。

## antigravity provider

Google の Antigravity CLI（`agy`）を、ランナーでログインした個人のサブスク（Google AI Pro / Ultra）で
動かす agentic provider。調査と試験の記録は [`docs/antigravity-cli.md`](docs/antigravity-cli.md)、
ランナーの用意は [`docs/self-hosted-runner.md`](docs/self-hosted-runner.md)。

- **有効化**: `fixed-home-dir: true` でだけ有効になる（無ければ skip）。Actions variable・secret は使わず、
  `auth: api-key` は失敗する。`GEMINI_API_KEY`・`GOOGLE_API_KEY`・`AGY_ADC_AUTH`・
  `GOOGLE_APPLICATION_CREDENTIALS`・`XDG_CONFIG_HOME` は `agy` に渡さない
- **ログイン情報**: 決まったパス `/opt/antigravity` を `agy` の `HOME` にする（`agy` は置き場所を `HOME`
  でしか変えられない）。`/opt/antigravity/.gemini/antigravity-cli/antigravity-oauth-token` が無い・読めない
  ときは skip せず失敗する（中身は読まない）。ランナーでは読み取り専用で mount する（`HOME` を含む mount の
  options に `ro` が無い〔`findmnt` で確かめる。`findmnt` が無いときも〕、または `HOME` か配下のどれかの
  ディレクトリ・ファイルが書き込めると失敗する。CLI 自身が会話・状態を資格情報と同じ場所へ残すため）。ホーム側に `.gemini/config/hooks.json`・空でない `plugins/`・MCP サーバーを登録した
  `mcp_config.json` があると失敗する
- **導入**: 版付きの tarball（`storage.googleapis.com`）を取得し、workflow に固定した sha512 と照合して
  から展開する（既定 1.5.25。表に無い版は失敗。署名は配布されていない）。本体と置き場所の書き込み権限を
  外し、`AGY_CLI_DISABLE_AUTO_UPDATE=true` で自動更新を止める。x86_64 は CPU の `pclmulqdq` が無いと
  導入の前に失敗する。導入にかかった秒数は実行の上限（`--print-timeout`）から差し引く
- **実行**: `agy -p <指示> --output-format json --json-schema <schema> --settings <拒否の規則>
  --disable-slash-commands --print-timeout <秒> --log-file <一時領域> --add-dir <レビュー入力> --model <slug>`。
  `--settings`（この実行だけ。保存しない）は `agentMode: ""`・`toolPermission: "request-review"`・
  `useG1Credits: false`（AI credits を使わない）と、`permissions.deny` の `write_file(*)`・`command(*)`・
  `read_url(*)`・`execute_url(*)`・`mcp(*)`・`read_file(<決まったパス>)`（`.gemini`・`.config`・
`.gemini/antigravity-cli`・`.config/antigravity` と、資格情報のファイル `antigravity-oauth-token`・
`credential-user-scope` そのものも。symlink 解決後のパスも）。ディレクトリの拒否が配下に効くかは確かめて
いないため、ファイルのパスも並べている（試験ではモデルがコマンドで一覧を取ろうとし、`command(*)` で拒否
された）。出力は公開の前に資格情報のパターンを検査する。
  Web 検索（`search_web`）は最新の情報を確かめるために許可する（2026-12-05 オーナー判断。検索の
  問い合わせに PR の内容が含まれうる）
- **成功の判定**: 終了コード 0 で、結果の `status` が `SUCCESS`、`structured_output` が object のときだけ
  成功とし、`normalize-output.mjs` で他の provider と同じ契約（`summary`・`review_completed`・`findings`・
  `resolved_threads`）を検証する。終了コード 0 でも `status` が `SUCCESS` でなければ失敗にする（承認の要る
  操作の拒否・失敗でも 0 で終わるため）。`response`（応答の本文）へは倒さない。終了コード 3 は
  `--print-timeout` 切れとして失敗にする。ログには `status`・`finished_reason`・`error` の要約だけを
  出し、`response`・`conversation_id` は出さない
- **model / effort**: 既定 `gemini-4-neon-medium`（2026-12-07 オーナー判断で全 repo の既定を medium に変更。
  2026-12-05 のオーナー判断で `gemini-4-neon-low` から始めた）。`model` で上書きできる。multi では org の
  Actions 変数 `AI_REVIEW_ANTIGRAVITY_MODEL` で一時的に切り替えられる（2026-12-11。再 push のレビューだけを変える `AI_REVIEW_ANTIGRAVITY_MODEL_REPUSH` は 2026-12-12。「モデルの切り替え（Actions 変数）」）。
  effort は slug の末尾で選び、`reasoning-effort` は受け付けない（`--effort` と slug の組み合わせは
  確かめていないため）
- **作業ツリー**: `.agents` に加えて `.agent`・`_agents`・`_agent` を消し（試験で、4 つとも hooks・MCP・
  plugins が OAuth の方式でも動き、消すと止まった）、`agy` を呼ぶ直前にも、作業ツリーとレビュー入力
  （`--add-dir`）とそれらの親（ルートまで）、`agy` の `HOME` に無いことを確かめる（`agy` は親を `.git` の
  ある所まで遡って読み、`$RUNNER_TEMP` 側には `.git` が無いため）。`AGENTS.md` は base 版、`GEMINI.md` は全体から削除（他の provider と同じ）

## runner の切り替え

`runner`（review ジョブ）・`post-feedback-runner`（preflight/post_feedback）は、単一ラベル
または JSON 配列文字列を受け取る。

- `runner` の既定値: agentic provider は provider 名と同名の用途ラベル（`codex` / `claude`
  / `gemini` / `antigravity`）、API provider は private リポジトリなら `gha-pool`、public なら
  `ubuntu-latest`
- `post-feedback-runner` の既定値: private なら `gha-light`、public なら `ubuntu-latest`。multi の
  `ai-review-gate` の既定（`gate-runner`）も同じ（`post-feedback-runner` には従わない）
- 既定の変更（2026-12-09）: private の `preflight` / `post_feedback` の既定を `gha-pool` から `gha-light` へ、
  multi の gate を `post-feedback-runner` への追随から `gate-runner`（既定 `gha-light`）へ変えた（input の
  改名・削除は無く、既定値の意味の変更。`@latest` の消費側へマージ直後に効く）。資格情報に触れないジョブを、
  資格情報を持たない軽量ランナーへ寄せるため。消費側ごとの影響と追随:
  - private で input を渡さない repo: 3 つとも `gha-light` へ移る。本 org では切り替えの前に
    `gha-light` のランナー（private リポジトリ専用・ワークフロー制限なしのランナーグループ）を登録してある。追随は不要
  - private で `post-feedback-runner` だけを渡す repo: preflight / post_feedback は渡した値のまま、gate だけが
    `gha-light` へ移る（この変更の目的）。追随は不要。元の動きに戻すなら `gate-runner` に同じ値を渡す
  - public で input を渡さない repo: 変化なし（`ubuntu-latest`）
  - public で `post-feedback-runner` だけを渡す repo: gate だけが渡した値から `ubuntu-latest` へ移る
    （preflight / post_feedback は渡した値のまま）。元の動きに戻すなら `gate-runner` に同じ値を渡す
  - SHA で固定して呼ぶ repo: SHA を上げるまで変化なし（上げるときは上の行と同じ）
  - `gha-light` のランナーが無い org（Free の org を含む）: private ではジョブが割り当て待ちになるので、
    `post-feedback-runner`（multi では加えて `gate-runner`）に既存のラベル（`ubuntu-latest` など）を渡す
- `gha-light` は資格情報を持たない軽量のセルフホストランナーのラベル（preflight・post_feedback・gate は
  資格情報に触れず、PR のコードを checkout・実行しない）。private リポジトリで既定のまま使うなら、そのランナーに
  `gha-light` を付けておく（ワークフロー制限付きのグループに置くなら、`ai-review.yml` と `ai-review-multi.yml` の
  行が要る。下記「ワークフロー制限」）。付けない org では `post-feedback-runner` / `gate-runner` で別のラベルを渡す。
  既定のまま `gha-light` の付いたランナーが 1 台も無い org で使うと、これらのジョブは割り当て先がなく待ち続ける
- `gha-light-public` は `gha-light` の public 用のラベル（本 org。public リポジトリだけを許可するグループ。2026-12-10 に
  ワークフロー制限を外し、条件を満たす軽量のジョブも載る）。既定にはしない。public リポジトリの
  wrapper が `post-feedback-runner`（multi では加えて `gate-runner`）に明示で渡す（`docs/runner-policy.md` §3）
- `gha-pool` は汎用のセルフホストランナーのプール用ラベル（API provider の review の private の既定）。private リポジトリで既定のまま使うなら、
  セルフホストランナーに `gha-pool` を付けておく。Free の org で使う場合も、ランナーに `gha-pool` を
  付けるか、`runner` で別のラベルを渡す。既定のまま、`gha-pool` の付いたランナーが 1 台も無い org で使うと、ジョブは割り当て先がなく待ち続ける（すぐには失敗にならず、24 時間を超えると失敗する）。

```yaml
with:
  runner: '["self-hosted","no-sudo","claude"]'
```

local-server の codex 専用プールを流用して claude を動かす場合は `runner: no-sudo` のように
共通ラベルへ寄せる、等の使い方もできる。

JSON 配列はラベルの AND 条件になる（すべてを持つ runner にだけ割り当てられる）。空配列
`[]` は無効（ジョブが起動しない）。

## 複数モデルでの同時レビュー

同じ PR を複数の AI が並列にレビューし、見落としを相互に補う。構成は 2 つ。

| 構成 | テンプレート | provider の追加・削除 | 有効化 | 必須チェック |
| --- | --- | --- | --- | --- |
| **multi を 1 つ呼ぶ（推奨）** | [`ai-review.multi.yml`](templates/ai-review.multi.yml) | 本リポジトリの `ai-review-multi.yml` の変更だけ（利用側の変更は不要） | ランナー内の決まったパス（`fixed-home-dir`）。Actions variable / secret は不要 | `<ジョブ ID> / ai-review-gate` の 1 本 |
| provider ごとのジョブを並べる | [`ai-review.per-provider.yml`](templates/ai-review.per-provider.yml) | 利用側の wrapper を変える | provider ごとの Actions variable / secret | 個別ジョブ、またはテンプレート同梱の `ai-review-gate` |

テンプレートの扱い（2026-12-05）: `ai-review.multi.yml` は `ai-review-multi.yml` を 1 つ呼ぶ形に置き換えた。
それまでの provider ごとのジョブを並べる内容は `ai-review.per-provider.yml` へ移して残す（multi が呼ばない
claude・grok や、multi と別の接続方式の local LLM〔variable 方式〕を使う場合や、variable / secret で provider ごとに有効化したい場合のため）。
コピー済みの wrapper はそのまま動く（テンプレートの変更は利用側の wrapper に影響しない）。

### multi を 1 つ呼ぶ構成

使い方・集約の判定・Inputs・入れ子の制約は次節「ai-review-multi.yml」。要点:

- gate の対象の provider（現在は codex と antigravity。2026-12-06 に gemini から置き換え）はすべて必須。
  `ai-review-gate` はそれらがレビューを実行して通ったときだけ成功し、skip を認めるのは fork の PR と
  `skip-branch-prefixes` の一致だけ（fail-closed）
- local-llm（`openai-compatible`。#368）は codex・antigravity と**並行に走り**、既定（止めるモード。2026-12-11 の 2 回目の
  オーナー決定）では gate が local-llm の結果を待って、local-llm が最後までレビューしてブロック対象（既定 P0/P1。
  変数 `AI_REVIEW_LOCAL_LLM_BLOCK_PRIORITIES` などで provider ごとに変えられる）の指摘を出したときだけマージを止める。時間切れ・接続不可・未完了・失敗・取り消し・skipped・
  入力 `local-llm: false`・待ちの上限は「未実施」として gate を通す（gate の Summary に理由を出す。決定時の呼び名
  「Phase 3: local-llm の必須化」の「必須」は、この意味で読む）。org の Actions 変数 `AI_REVIEW_LOCAL_LLM_MODE` を
  `advisory` にすると参考モード（gate は待たず止めない。local-llm の `review` も P0/P1 では失敗にしない）になる（次節の
  「local-llm のモード」。受容した点は「local-llm の判定の受容済み残留リスク」節）。どちらのモードでも gate の `needs` には
  入れない（止めるモードでは、gate の待ちの step が codex・antigravity の後に最大 30 分待って読む。次節「local-llm の判定」）。
  指摘はまとめのコメントだけに載せ、スレッドを作らず触らない（`inline-comments: false`）。`review` はブロック対象の指摘
  （参考モードを除く）・要求の失敗・レビュー未完了で失敗（赤）になるので、local-llm の check は利用側の必須チェックに
  登録しない（判定は gate が代表する）
- 資格情報は各 provider のランナーのコンテナ内の決まったパス（codex: `/opt/codex` / antigravity:
  `/opt/antigravity`〔読み取り専用〕/ local-llm: `/opt/llm/llm.json`〔読み取り専用〕）から読む。ランナーの
  ラベルは provider 名（local-llm は `llm`）。ランナーの用意は
  [`docs/self-hosted-runner.md`](docs/self-hosted-runner.md)「決まったパス（multi 用）」

**provider を multi に足す順番**（取り違えると、multi を使う全 repo の PR が止まる）:

1. その provider のランナーを用意する（provider 名のラベル・決まったパスへのログイン済みディレクトリの
   mount・sudo なし。ランナーグループのワークフロー制限を使う場合は、`review` ジョブを定義する
   `ai-review.yml` の行で許可されていること）。ランナーが揃ったことを人が確かめる
2. `ai-review-multi.yml` に provider のジョブを足し、`ai-review-gate` の `needs`・env・`PROVIDERS` を揃える
   （`ai-review/scripts/multi-gate.test.mjs` が揃っていることを検査する）。local-llm は `needs` に足さない
   （gate の待ちの step が読む）
3. マージする。`latest` が動いた時点で、multi を使う全 repo の次の PR からその provider のジョブが並ぶ

ランナーが無いままマージすると、その provider の `review` は割り当て待ちのまま進まず（24 時間で失敗）、
`ai-review-gate` の結果も出ない。provider を外すときは逆の順（multi から外してマージ → ランナーを片付ける）。

### provider ごとのジョブを並べる構成

[`ai-review.per-provider.yml`](templates/ai-review.per-provider.yml) は provider ごとに `ai-review.yml` を
呼ぶジョブを並べるテンプレート。各ジョブ ID が check 名の先頭になる（例 `codex / review`）ため、required
status check には個別ジョブ、またはテンプレート同梱の集約 gate ジョブ `ai-review-gate` を
required にする運用のどちらかを選ぶ。

- 各ジョブの outputs: `reviewed`（レビューが実行され結果が出たか）、`skip-reason`、
  `blocking-count`、`result-artifact`
- `ai-review-gate` は `MIN_REVIEWERS`（既定 1）未満しかレビューが実行されなかった場合に
  失敗する（資格情報の設定漏れで全 reviewer が skip されたまま green になる fail-open を
  防ぐ）。ただし全 reviewer の `skip-reason` が `branch-prefix`（`skip-branch-prefixes` に
  一致）の場合に限り通す（`skip-branch-prefixes` は全 reviewer ジョブに同じ値を渡す）。fork PR を
  受け付ける public リポジトリで本ジョブを required にする場合は、fork PR では全 reviewer が
  起動しないため `MIN_REVIEWERS` の扱いを branch protection 側で設計すること
- `collaborators-only` により、write 未満の actor のイベントでは reviewer の `preflight` が失敗する。
  `needs` の結果が `success` / `skipped` 以外のため `ai-review-gate` も失敗する（gate の変更は不要）
- 同じ provider を複数ジョブ（例: local LLM 2 モデル）で使う場合は `reviewer-id` を必ず
  ジョブごとに分ける（自動 resolve の識別マーカーが reviewer-id 単位のため）
- quota・API 課金は reviewer の数だけ消費される
- 構成例（provider ごとのジョブを並べる場合）: `codex + gemini + local LLM`（agentic 2 種 + API 1 種で
  見落としの型を分散し、local LLM で従量課金を抑える）。`ai-review-multi.yml` が呼ぶ provider とは別
  （multi は codex と antigravity、それに local-llm〔既定の止めるモードではブロック対象の指摘のときだけ gate を止める。参考モードでは止めない〕）。gemini は OAuth ログインでは動かない（#382）

## ai-review-multi.yml（複数の provider を 1 回の呼び出しで）

[`.github/workflows/ai-review-multi.yml`](../.github/workflows/ai-review-multi.yml) は、中で provider
ごとに `ai-review.yml` を呼び、集約の判定ジョブ `ai-review-gate` を持つ reusable workflow。利用側の
wrapper は本 workflow を 1 つ呼ぶだけでよく、provider の追加・削除は本リポジトリの変更だけで済む
（利用側の必須チェックも `<ジョブ ID> / ai-review-gate` の 1 本にできる）。

```yaml
jobs:
  ai-review:
    uses: Fandhe-AI/actions/.github/workflows/ai-review-multi.yml@latest
    # 中の ai-review.yml の post_feedback が PR レビューを投稿するため pull-requests: write を渡す
    # （入れ子の呼び出しでは権限を広げられない。下記）
    permissions:
      contents: read
      pull-requests: write
```

concurrency は従来どおり利用側の wrapper で設定する（reusable workflow のトップレベルでは効かない）。

### 呼ぶ provider と有効化

| provider | 資格情報 | review の runner |
|---|---|---|
| `codex` | `fixed-home-dir: true`（変数 `CODEX_HOME_DIR` があれば変数、無ければ `/opt/codex`） | `codex`（用途ラベル） |
| `antigravity` | `fixed-home-dir: true`（変数は持たず、常に `/opt/antigravity`。読み取り専用で mount する） | `antigravity`（用途ラベル） |
| `local-llm`（`openai-compatible`。既定の止めるモードではブロック対象の指摘のときだけ gate を止める。参考モードでは止めない） | `fixed-home-dir: true` の設定ファイル方式（`/opt/llm/llm.json`。読み取り専用で mount する）。`model`・`reasoning-effort` は既定 `deepseek-v4.1-flash`・`low`（Actions 変数で変えられる。下の「local LLM のモデルの切り替え」）。`reviewer-name: Local LLM`・`inline-comments: false` | `llm` |

- GitHub 側の Actions variable・secret では provider を有効にしない（`API_KEY` は渡さない）。決まったパスが
  ランナーに無ければ、その provider の `review` が失敗し、`ai-review-gate` も失敗する
- provider を足すときは、その provider のランナー（ラベルは provider 名）を先に用意してから、足す変更を
  マージする。マージで `latest` が動いた時点で、本 workflow を使う全 repo のジョブがそのランナーへ並ぶ。
  ランナーが 1 台も無いと `review` は割り当て待ちのまま進まず（GitHub の上限の 24 時間を超えると失敗・
  取り消し）、`ai-review-gate` もその間は結果が出ない
- 各 provider のジョブ ID（`codex` / `antigravity` / `local-llm`）が check 名の 2 段目になる（例
  `ai-review / codex / review`）。provider ごとの指摘は従来どおり別々の PR レビューとして投稿される
- local-llm は入力 `local-llm`（boolean。既定 `true`）で走らせるかを決める。2026-12-07 に既定を `false` にして一時停止し（接続先の同時処理数の見直しの間）、2026-12-08 に既定を `true` に戻して再開した。止めるときは既定を `false` にする。
  止めるのは呼び出し側の `if:` ではなく `ai-review.yml` の `enabled: false`（呼び出し先の各ジョブの `if`）で、止めている間も
  check は `ai-review / local-llm / preflight`・`review`・`post_feedback`（いずれも skipped）で出る（呼び出し側の `if:` で
  止めると子ジョブに展開されず、子ジョブ名の無い `ai-review / local-llm` 1 件になる）。`llm` のランナーは要求しない
- local-llm は `ai-review-gate` の `needs`・`PROVIDERS` に入れない（GitHub の割り当て待ちは timeout に数えられず、
  `llm` のランナーが止まると最大 24 時間 gate が止まるため）。止めるモードでは gate の判定に入る（次節「local-llm の判定」）。
  `inline-comments: false` は外さない（スレッドを作ると、未実施の run で旧スレッドが残り、スレッドの全解決の
  条件でマージが止まるため）。local-llm の check（`ai-review / local-llm / …`）は要求の失敗・レビュー未完了のとき
  （止めるモードではブロック対象の指摘のときも）失敗（赤）になるので、利用側の必須チェックにはしない
- local-llm は codex・antigravity と同時に始まる（local-llm のジョブに `needs` を持たせない。2026-12-11 の 2 回目の決定）。
  止めるのは入力 `local-llm` と停止スイッチ（`AI_REVIEW_LOCAL_LLM=off`）だけで、codex・antigravity の結果では止めない
  （codex・antigravity が失敗して gate の失敗が決まっても、local-llm は走り続けて結果を PR に投稿する）。2026-12-10 の
  「codex・antigravity の後に走らせ、gate の失敗が決まったら走らせない」形はやめた。呼び出し側に `if:` は付けない
  （止めるのは `ai-review.yml` の `enabled`）
- local-llm には結果の締切（`result-deadline-minutes`）を渡さない（既定の `0`。2026-12-11）。並行に走ると、local-llm の
  開始時にはほかの reviewer の総括がまだ無く、締切の起点が PR の更新時刻に落ちて、re-run では要求を送らなくなるため。
  締切で要求の上限を縮めないので、local-llm は `llm` のランナーの割り当て待ちの長さに関係なく、1 回の要求の上限
  （`min(timeout-minutes × 60 − 120, 1680)` 秒）まで使える。待ちの上限は gate の側で持つ（「local-llm の判定」）。
  割り当て待ちが長引いた `review` も、始まればそのまま要求を送る（gate の待ちの上限を過ぎた結果は gate が読まないが、
  PR のまとめのコメントには載る）。古い run の local-llm を止めるのは、利用側の wrapper の `concurrency`（新しい push で
  古い run を取り消す設定）による
- local LLM の停止（2026-12-10）: org の Actions 変数 `AI_REVIEW_LOCAL_LLM` を `off`（大文字・小文字は問わない）にすると、
  新しい run の local-llm は `enabled: false` で走らず（接続先へ要求しない）、gate の待ちの step は待たずに、出ている
  結果（前の attempt・off にする前に完走した結果）だけを 1 回読んで判定し（止めるモードでは完走した P0/P1 は off でも止める。
  参考モードでは読まずに通す）、無ければ「未実施」として通す。変数が無い・`off` 以外は従来どおり走る。local LLM のサーバーの保守やモデルの入れ替えのときに
  使い、終わったら変数を消す（または `on`）。repo の同じ名前の変数は org の変数より優先される。
  **変数の値は run の作成時のものが使われる**（2026-12-10 の実測: `off` にする前に作られた run では、`off` の後に始まった
  local-llm も走って要求を送った。`off` の間に作られた run は、`on` に戻した後に始まったジョブでも `off` のまま）。
  そのため `off` にする前に作られた run の local-llm は従来どおり走り、すでに送った要求も打ち切らない。結果の締切が無いので、
  `off` にする前に作られた run の local-llm は、`llm` のランナーの割り当て待ちが明けた時点で始まって要求を送り、`review` の
  timeout（既定 30 分）まで続く（PR が閉じた・マージされた後でも止まらない）。保守の前は、`off` にした時刻より前に作られた
  run の local-llm が終わるのを待ち（割り当て待ちの `review` が残っていないことも見る）、接続先の処理中の件数が 0 になったことを確かめる
- local LLM のモデルの切り替え（2026-12-10）: Actions 変数 `AI_REVIEW_LOCAL_LLM_MODEL`・`AI_REVIEW_LOCAL_LLM_EFFORT` で、
  local-llm の `model`・`reasoning-effort` を変えられる（`model: ${{ vars.AI_REVIEW_LOCAL_LLM_MODEL || 'deepseek-v4.1-flash' }}`・
  `reasoning-effort: ${{ vars.AI_REVIEW_LOCAL_LLM_EFFORT || 'low' }}`）。変数が無い・空なら既定の `deepseek-v4.1-flash`・`low` のまま。
  `AI_REVIEW_LOCAL_LLM` と同じく、**値は run の作成時のもの**が使われ（切り替える前に作られた run は旧い値のまま走る）、
  **repo の同じ名前の変数は org の変数より優先される**（org の値を変えずに、特定の repo だけを別のモデルへ向けられる）。
  値の形は `ai-review.yml` の preflight が検査する（model は英数字と `. _ : / @ + -`、effort は `minimal`〜`max` か
  `default`〔送らない〕）。形が合わないと local-llm の `preflight` が失敗し、`post_feedback` は投稿しないため、止めるモードの
  gate は 30 分の待ちの上限まで待って「未実施」として通す（参考モードの gate は待たない）。接続先に無いモデル名は要求の失敗（「未完了」）になる。どちらも
  gate は止まらないので、変えた後は local-llm の `review` のログ（`API 応答を受信しました` の行）で確かめる
  （変数の一覧は次節「モデルの切り替え（Actions 変数）」）

### モデルの切り替え（Actions 変数）

各 provider の `model`（と effort）は Actions 変数で一時的に切り替えられる（codex・antigravity は 2026-12-11、
local-llm は 2026-12-10）。変数が無い・空なら、下の既定のまま（codex・antigravity は multi が `''` を渡し、
`ai-review.yml` の preflight が provider の既定を使う。入力の既定も `''` なので、渡さないのと同じ）。

| provider | 変数 | 既定（変数が無い・空） | 許す値 | 誤った値のとき | 戻し方 |
|---|---|---|---|---|---|
| codex | `AI_REVIEW_CODEX_MODEL` | `gpt-6.1-sol` | codex CLI（既定 0.170.0）が受け付ける model（例 `gpt-6.1-sol`・`gpt-6.2-sol`）。形は英数字と `. _ : / @ + -`（128 文字以内） | 全 repo の gate が落ちる（下） | `gh variable delete AI_REVIEW_CODEX_MODEL --org Fandhe-AI` |
| codex | `AI_REVIEW_CODEX_EFFORT` | `low` | `low`・`medium`・`high`・`xhigh`・`max`・`ultra`・`default`（送らずモデル既定） | 全 repo の gate が落ちる（下） | `gh variable delete AI_REVIEW_CODEX_EFFORT --org Fandhe-AI` |
| codex | `AI_REVIEW_CODEX_MODEL_REPUSH` | `AI_REVIEW_CODEX_MODEL` の値（無ければその既定） | `AI_REVIEW_CODEX_MODEL` と同じ。再 push のレビューだけに使う（下の「再 push のレビュー」） | 再 push の run の gate が落ちる | `gh variable delete AI_REVIEW_CODEX_MODEL_REPUSH --org Fandhe-AI` |
| codex | `AI_REVIEW_CODEX_EFFORT_REPUSH` | `AI_REVIEW_CODEX_EFFORT` の値（無ければその既定） | `AI_REVIEW_CODEX_EFFORT` と同じ。再 push のレビューだけに使う | 再 push の run の gate が落ちる | `gh variable delete AI_REVIEW_CODEX_EFFORT_REPUSH --org Fandhe-AI` |
| antigravity | `AI_REVIEW_ANTIGRAVITY_MODEL` | `gemini-4-neon-medium` | `agy models` の slug（`gemini-4-neon-low`・`gemini-4-neon-medium`・`gemini-4-neon-high`。effort は slug の末尾で選び、effort の変数は無い）。形は codex と同じ | 全 repo の gate が落ちる（下） | `gh variable delete AI_REVIEW_ANTIGRAVITY_MODEL --org Fandhe-AI` |
| antigravity | `AI_REVIEW_ANTIGRAVITY_MODEL_REPUSH` | `AI_REVIEW_ANTIGRAVITY_MODEL` の値（無ければその既定） | `AI_REVIEW_ANTIGRAVITY_MODEL` と同じ。再 push のレビューだけに使う | 再 push の run の gate が落ちる | `gh variable delete AI_REVIEW_ANTIGRAVITY_MODEL_REPUSH --org Fandhe-AI` |
| local-llm | `AI_REVIEW_LOCAL_LLM_MODEL` | `deepseek-v4.1-flash` | 接続先（ゲートウェイ）にあるモデル名。形は codex と同じ | gate は止まらない（local-llm が「未実施」になる。上の「local LLM のモデルの切り替え」） | `gh variable delete AI_REVIEW_LOCAL_LLM_MODEL --org Fandhe-AI` |
| local-llm | `AI_REVIEW_LOCAL_LLM_EFFORT` | `low` | `minimal`・`low`・`medium`・`high`・`xhigh`・`max`・`default` | 同上 | `gh variable delete AI_REVIEW_LOCAL_LLM_EFFORT --org Fandhe-AI` |

- 設定の例（antigravity の quota が近いときに low へ下げる）: `gh variable set AI_REVIEW_ANTIGRAVITY_MODEL --org Fandhe-AI --visibility all --body gemini-4-neon-low`。
  戻すときは変数を消す（表の「戻し方」）。消した後に作られた run から既定に戻る
- **再 push のレビュー**（2026-12-12。`_REPUSH` の 3 つ）: wrapper の event が `pull_request` の `synchronize` で、
  run の 1 回目の試行（`github.run_attempt` が 1）のときだけ、`_REPUSH` の変数があればそちらを使う（無い・空なら通常の変数にそろえる。
  通常の変数も無ければ既定）。`opened`・`reopened`・`ready_for_review`・`workflow_dispatch` は最初のレビューとして通常の変数を使う。
  re-run は元の event を引き継ぐので `run_attempt` で区別する。「全 job の re-run」は `preflight`（`ai-review.yml`。`review` は
  `preflight` に依存する）も走り直して `run_attempt` が 2 以上になるため、最初のレビューの設定（通常の変数）になる。
  「失敗した job だけの re-run」は成功済みの `preflight` を走り直さないので、1 回目の値のまま（再 push の run なら `_REPUSH` の値）に
  なる見込み（未確認）。medium で見直したいときは全 job を re-run する。
  判定は multi の `with:` の式だけで行い、API は呼ばない（`github.event` は呼び出し元の wrapper の event のまま渡る）。
  そのため、最初の run が取り消し（`cancel-in-progress`）・失敗のまま次の push が来ると、その PR は最初のレビューの設定を一度も
  使わずに再 push の設定でレビューされる（イベントだけで判定し、前のレビューの有無は見ない）。local-llm は対象外。
  例（最初は medium・再 push は low）: `AI_REVIEW_ANTIGRAVITY_MODEL` を消して既定の `gemini-4-neon-medium` に戻し、
  `gh variable set AI_REVIEW_ANTIGRAVITY_MODEL_REPUSH --org Fandhe-AI --visibility all --body gemini-4-neon-low`。
  codex は `AI_REVIEW_CODEX_EFFORT=medium`・`AI_REVIEW_CODEX_EFFORT_REPUSH=low`。確かめるときは総括の見出しを見る
  （antigravity は slug、codex は 2026-12-13 から ``## Codex PR レビュー（`gpt-6.1-sol`・effort `medium`）`` のように effort も出る。
  effort が空〔CLI・サーバーの既定〕のときは model だけ）
- **値は run の作成時のもの**が使われる（切り替える前に作られた run は旧い値のまま走る。上の `AI_REVIEW_LOCAL_LLM` と同じ）。
  **repo の同じ名前の変数は org の変数より優先される**（repo の変数で上書きしているときは `-R Fandhe-AI/<repo>` で消す）
- codex・antigravity は `ai-review-gate` の `needs` に入る（fail-closed）。誤った値では、multi を使う全 repo の PR の gate が落ちる:
  - 形が合わない値（空白・引用符を含む、codex の effort が表に無い値など）は `preflight` で失敗する
    （`skip-branch-prefixes` に一致するブランチでも、skip の判定より前に失敗する）
  - 形は合うが存在しない model（slug の打ち間違いなど）は、`review` の CLI の実行で失敗する
  - どちらも gate が失敗するので、変数を消し（または直し）、落ちた PR は変数を直した後に作られた run（新しい push など）で通す。
    変えた後は、次の run の総括の見出し（``## … PR レビュー（`<model>`・effort `<effort>`）``。effort は指定したときだけ）か `preflight` の出力 `model` で値を確かめ、`review` の完走も見る

### ブロック対象の priority（Actions 変数）

`review` を失敗させる（ブロック対象の）priority は、org の Actions 変数で全 provider 共通・provider ごとに変えられる
（2026-12-21。受容は「注意事項」の「ブロック対象の priority の変数の受容済み残留リスク」節）。変数は `ai-review.yml` が
読むので、multi・single・per-provider のどの呼び方にも効く。

| 変数 | 対象 | 使う条件 |
|---|---|---|
| `AI_REVIEW_CODEX_BLOCK_PRIORITIES` | codex | `reviewer-id` が `codex` かつ provider が `codex` |
| `AI_REVIEW_ANTIGRAVITY_BLOCK_PRIORITIES` | antigravity | `reviewer-id` が `antigravity` かつ provider が `antigravity` |
| `AI_REVIEW_LOCAL_LLM_BLOCK_PRIORITIES` | local-llm | `reviewer-id` が `local-llm` かつ provider が `openai-compatible` |
| `AI_REVIEW_BLOCK_PRIORITIES` | 全 provider 共通 | 上の provider の変数が無い・空のとき（ほかの `reviewer-id` はこれだけ） |

- 優先順は **provider の変数 > 共通の変数 > 入力 `block-priorities`（既定 `P0,P1`）**。変数は入力より優先されるため、入力で
  `P0,P1,P2` を渡している repo も、変数があればその値になる（例: 共通の変数を `P0,P1` にすると P2 では止まらない）
- 値は P0〜P3 のカンマ区切り（前後の空白・空の区切り・重複は無視し、P0〜P3 の順にそろえる）。**P0 は必ず含める**（例
  `P0`、`P0,P2`）。空白やカンマだけ・P0 を含まない・P0〜P3 以外を含む値は、既定や次の段へ倒さずに失敗する（値は出さない）
- 入力 `block-priorities` の検査（P0・P1 は必須、足せるのは P2/P3 だけ）は変わらず、変数が勝つときも検査する（入力では
  P1 を外せない）。「全く止めない」は変数ではできない（参考モード・provider の一時無効化を使う）
- 検査は `preflight`（`skip-branch-prefixes` の skip の判定より前）と、`review` の「Gate on blocking findings」の両方で行う。
  使った集合と出どころは、`preflight` のログ、Gate のログと job の Summary、PR の総括（``ブロック対象の priority: P0（`AI_REVIEW_LOCAL_LLM_BLOCK_PRIORITIES`）``）に出る
- 誤った値のとき: 共通・codex・antigravity の変数の誤りは codex・antigravity の `preflight` を失敗させ、multi を使う全 repo の
  gate が落ちる。local-llm の変数の誤り（local-llm の変数が無いときの共通の変数の誤りを含む）は local-llm の `preflight` を
  失敗させ、止めるモードの gate は待ちの上限で「未実施」として通す
- 値は run の作成時のもの。repo の同名の変数は org の変数より優先される
- 例（local-llm の P1 で止めない）: `gh variable set AI_REVIEW_LOCAL_LLM_BLOCK_PRIORITIES --org Fandhe-AI --visibility all --body P0`。
  戻すときは `gh variable delete AI_REVIEW_LOCAL_LLM_BLOCK_PRIORITIES --org Fandhe-AI`
- codex・antigravity の指摘はインラインのスレッドになるため、ブロック対象から外した priority の指摘でも、スレッドの全解決を
  マージの条件にしている repo では解決が要る
- `ai-review-multi.yml` を SHA で固定して呼ぶ repo は、SHA を上げるまで変数を読まない

### provider の一時無効化（Actions 変数 `AI_REVIEW_DISABLED_PROVIDERS`）

provider の枠切れ・障害のときだけオーナーが使う非常用のスイッチ（2026-12-11。受容は「注意事項」の
「provider の一時無効化の受容済み残留リスク」節）。codex・antigravity の**どちらか 1 つだけ**を一時的に外す。

- 使うとき（枠切れ・障害）: `gh variable set AI_REVIEW_DISABLED_PROVIDERS --org Fandhe-AI --visibility all --body antigravity`（codex を外すなら `--body codex`）
- 戻すとき（回復したら）: `gh variable delete AI_REVIEW_DISABLED_PROVIDERS --org Fandhe-AI`

| 値 | 動き |
|---|---|
| 無い・空 | 従来どおり（codex・antigravity の両方を判定する） |
| `codex` または `antigravity`（名前 1 つと一致。大文字・小文字は問わない） | その provider を `ai-review.yml` の `enabled: false` で呼ぶ（`preflight`・`review`・`post_feedback` は skipped。ランナーを要求せず、枠を使わない）。gate はその provider を判定から外し、Summary に「無効化中」と出す。残る 1 つは従来どおり「実行して通ったときだけ成功」 |
| 両方の名前を含む値（例 `codex,antigravity`。順序・前後の空白・大文字・小文字を問わない） | 受け付けない。どちらの provider も外さずに走らせ、gate は「両方を外そうとしています」で失敗する（fork の PR・`skip-branch-prefixes` の一致でも失敗。少なくとも 1 つの外部レビュアーを残すため） |
| それ以外（誤記・未知の名前・`local-llm`・前後の空白やカンマを含む `codex,` など） | 何も外さない（両方を判定する）。gate が警告を出す（値は出さない） |

- 外すかは、各 provider のジョブの `enabled` と gate の env（`X_CODEX`・`X_ANTIGRAVITY`）の同じ式
  （`vars.AI_REVIEW_DISABLED_PROVIDERS == '<名前>'`）で決める。式には分割・空白の除去が無いため、外せる値は名前 1 つだけ
- 外した provider がレビューを実行していた（`reviewed` が `true`）・skip の理由がある（preflight が起動した）・ジョブ結果が success・skipped 以外のときは、判定不能として
  gate を失敗にする
- 値は run の作成時のもの（変数を消した後に作られた run から両方の判定に戻る）。repo の同名の変数が org の変数より優先される
- local-llm は対象外（止めるのは `AI_REVIEW_LOCAL_LLM=off`）。外している間も local-llm（止めるモード）は従来どおり判定に入る
- check は子ジョブ名のまま（`ai-review / antigravity / preflight`・`review`・`post_feedback` が skipped）で出る。provider の
  check を必須にしている repo でも、skipped は必須チェックを満たす（GitHub のドキュメントでは、条件で skip された
  ジョブは success として報告され、必須チェックでもマージを止めない）
- 外している間は、その provider の `post_feedback` が走らないため、前の run でその provider が付けた未解決のスレッドは
  自動では resolve されない（スレッドの全解決が条件の repo では、人かエージェントが確かめて resolve する）

### 集約の判定（`ai-review-gate`）

fail-closed。`needs` に並べた provider（codex・antigravity。local-llm は含まない）はすべて
必須で、次のときだけ成功する（local-llm はその後に判定する。下の「local-llm の判定」）。

- それらの provider のジョブ結果が `success` で、かつレビューを実行した（`reviewed == true`）
- P1 の移管を有効にした repo では、P1 の指摘だけで失敗した provider を、条件を満たしたときに合格として扱う（「P1 の移管」）
- 例外 1: fork の PR（`ai-review.yml` は fork の PR で全ジョブを実行しない）。判定は gate 自身が
  `github.event.pull_request.head.repo.full_name` で行い、レビューが 1 つでも実行されていれば失敗にする
- 例外 2: `skip-branch-prefixes` に一致した PR。全 provider の `skip-reason` が `branch-prefix` で、かつ
  gate 自身の接頭辞の判定（`preflight` と同じ trim・リテラルの前方一致）も一致したときだけ通す
  （受容済み残留リスクは「`skip-branch-prefixes` の受容済み残留リスク」節）

それ以外（`not-configured` などの skip・失敗・取り消し・output の欠落・`pull_request` 以外のイベント）は
失敗にする。gate は `if: always()` で、provider のジョブが失敗・取り消しでも必ず走る（走らずに skipped に
なると、skipped は必須チェックを満たしてしまうため）。

### P1 の移管（入力 `p1-deferral-label`）

P1 の指摘をこの PR で直さず、別の Issue へ移すと決めたときに、gate を通すための仕組み。**既定は無効**で、入力を渡さない
利用側の動きは変わらない。P0 は対象外で、1 件でもあれば落ちる。

```yaml
    with:
      p1-deferral-label: "ai-review:p1-deferred"
      # PR を作るアカウント・エージェントや secrets の PAT が使うアカウントとは別のアカウントだけを書く
      p1-deferral-approvers: "<承認する人の login>"
```

ラベルは利用側の repo に先に作っておく。wrapper の `on.pull_request.types` に `labeled` は足さない（レビューが
やり直しになり、ラベルが古くなる）。

#### 手順

1. gate が P1 で落ちると、gate の Summary の「P1 の移管」に指摘ごとの識別子（`P1-` と 16 進 12 桁）が出る（ログにも識別子だけ出る）
2. 移管先の Issue を用意し、PR 本文の「対象外」節（見出しに「対象外」か out of scope を含む）に、指摘ごとに 1 行書く

   ```markdown
   ## 対象外

   - P1-0123456789ab: #123 移管する理由
   ```

3. `p1-deferral-approvers` のアカウントが、指摘と対応づけを確かめてからラベルを付ける（本文を書いた後に付ける。付いていれば付け直す）
4. **`ai-review-gate` のジョブだけ**を re-run する（ジョブの画面の「Re-run jobs」か `gh run rerun --job <ジョブの ID>`）。
   「Re-run failed jobs」「Re-run all jobs」はレビューをやり直すので使わない

止めるモードの local-llm の判定は移管の後にも行う。gate だけの re-run では、local-llm の結果を待ちの上限（30 分）まで
待ってから、前の attempt の結果で判定する。

#### 通す条件

次を**すべて**確かめられたときだけ通す。1 つでも満たさない・API で確かめられないときは落ち、理由を Summary に出す。

| 対象 | 条件 |
|---|---|
| 指摘 | 失敗した provider（codex・antigravity）がどれも、レビューを完了し、P1 の指摘だけで失敗した。P0、`block-priorities` で足した P2/P3、未実行・未完了・実行の失敗・取り消し、一覧を読めないとき（1 つの provider で 31 件以上を含む）は落ちる |
| 対応づけ | 「対象外」節に、全指摘の行が 1 つずつある。1 つの Issue に複数の指摘を移してよい。コードフェンスの中は数えない。本文に HTML（コメント・折りたたみ・`Vec<T>` のように `<` に英字・`!`・`?`・`/` が続く表記を含む。画面に出ない行を作れるため）があるとき、識別子が本文に 2 回以上出るときは落ちる |
| 移管先 | 同じリポジトリの open の Issue。PR・close 済み・別リポジトリ・この PR のマージで閉じる Issue（題名・本文・コミットの `Closes #N` などを含む）は不可 |
| ラベルを付けたアカウント | 最後の付与イベントの actor が `p1-deferral-approvers` にある User。bot・GitHub App（ワークフローの `GITHUB_TOKEN` を含む）・PR の作成者・レビューした HEAD のイベントの発生者（`github.actor`）は、一覧にあっても無効 |
| 新しさ | PR の今の HEAD がレビューした commit と同じで、ラベルがこの run の指摘の投稿と本文の最後の編集より後に付いた。同じ HEAD に新しい run がある（close → reopen など）とき、base が変わったときは落ちる。比べるのは GitHub が付けた時刻だけ（commit の日時は push する側が決められるため使わない） |
| 変更ファイル | `.github/` を変えていない（`pull_request` では PR の版の wrapper が動き、許可するアカウントを PR が自分で足せるため） |

通したときは、指摘（箇所・題名）・ラベルを付けたアカウントと時刻・移管先の番号・commit を Summary に残す。

#### 既知の限界

- **ラベルのイベントで分かるのはアカウントだけで、人が操作したことは分からない。** エージェントが人と同じアカウントの
  トークン（PAT・`gh` のログイン）で動く構成では、そのアカウントが付けたラベルを「人の承認」とみなせない。比べた方法は次のとおり

  | 方法 | エージェントが同じアカウントのトークンを持つとき |
  |---|---|
  | actor の一覧だけ | 区別できない。エージェントが API でラベルを付けられる |
  | Environment の必須の承認者 | 区別できない。承認も [API](https://docs.github.com/en/rest/actions/workflow-runs#review-pending-deployments-for-a-workflow-run) でできる（`repo` スコープ）。承認者を別のアカウントにすれば下と同じ強さだが、gate に `environment:` を足すと、使わない利用側にも影響する |
  | 別のアカウントに限る（採用） | そのアカウントの資格情報がエージェントとワークフローから届かない所にあれば、区別できる |

  gate は PR の作成者・HEAD のイベントの発生者と別のアカウントであることを強制する。ただし、一覧のアカウントの資格情報が
  どこにあるかは確かめられない。**エージェントの動くマシンや、Actions の secrets に PAT のあるアカウントは一覧に書かない**
  （write 権限があれば、workflow からその PAT を使える）。書けるアカウントが無い repo では有効にしない
- リポジトリの admin の資格情報を持つ主体は、この仕組みによらず ruleset・wrapper を変えられる
- 判定は gate の実行時の 1 回だけ。通った後にラベルを外す・本文を変える・Issue を閉じても、同じ commit の check は成功のまま
- 移管先の Issue の中身が指摘に合うかは確かめない（ラベルを付ける人が確かめる）。ラベルの後に Issue の中身が変わっても検出しない
- 自己承認の検査で見るのは、PR の作成者とイベントの発生者だけ。ほかの人が reopen した PR では、HEAD を push した人のラベルでも通る
- レビューの完了後に、指摘の投稿の後片付けなどが失敗した場合は、P1 だけで落ちた場合と区別しない
- マージのときに書き換えた squash のコミットの文面で Issue が閉じることは防げない
- 承認を取り消すときは PR からラベルを外す（ラベルの定義を消すと、取り消しのイベントが残らない）
- local-llm の指摘は移管できない（priority の内訳が gate に届かないため、従来どおり落ちる）
- 対象は `ai-review-multi.yml` だけ。codex・antigravity の `review` の check は赤のままなので、必須チェックは gate だけにする
- public のリポジトリ向け。gate の権限は `pull-requests: read` だけで、これで足りることは public でだけ確かめた。private で Issue を
  読めなければ落ちる（`issues: read` を足すと、その権限を渡していない全利用側の run が始まらなくなるため足さない）

### local-llm のモード（2026-12-11 から）

org の Actions 変数 `AI_REVIEW_LOCAL_LLM_MODE` で、gate を local-llm の結果で止めるか（止めるモード。既定）、参考のレビューに
するか（参考モード）を選ぶ（オーナー決定 2026-12-11。同日 2 回目の決定で止めるモードを既定にした。受容は「local-llm の判定の
受容済み残留リスク」節）。`AI_REVIEW_LOCAL_LLM` と同じく、**値は run の作成時のもの**が使われ、repo の同じ名前の変数は
org の変数より優先される。

| `AI_REVIEW_LOCAL_LLM_MODE` | gate | local-llm の `review` |
|---|---|---|
| `advisory` 以外（未設定・空・`blocking`・誤記を含む。既定。止めるモード） | 下の「local-llm の判定」（待ちの step の開始から最大 30 分待ち、完走したブロック対象の指摘で失敗） | ブロック対象（既定 P0/P1。「ブロック対象の priority（Actions 変数）」）の指摘で失敗 |
| `advisory`（大文字・小文字は問わない。参考モード） | 待たず、PR レビューを読まず、結果で止めない（Summary に「参考のレビュー」と出す） | ブロック対象の指摘では失敗にしない（`advisory: true`。警告を出し、まとめに「参考のレビュー」と書く）。要求の失敗・レビュー未完了は失敗 |

- どちらのモードでも、local-llm は codex・antigravity と同時に始まり、結果の締切は無く（`0`）、`review` の timeout（入力
  `timeout-minutes`。既定 30 分）と 1 回の要求の上限（`min(timeout-minutes × 60 − 120, 1680)` 秒）は同じ
- 参考モードにするのは `advisory` と一致したときだけ（fail-closed）。未設定・空・`blocking`・`advisory` 以外の値
  （`advisroy` などの誤記）は止めるモードとして扱い、gate の待ちの step が警告を出す（値は出さない）
- 参考モードでは gate が local-llm より先に終わり、local-llm は gate の後も走って結果を PR に投稿する（run は local-llm が
  終わるまで実行中のまま）。gate を必須チェックにした repo のマージは local-llm を待たない
- 変数を `advisory` にする・外すときは `gh variable set AI_REVIEW_LOCAL_LLM_MODE --org Fandhe-AI --body advisory --visibility all`・
  `gh variable delete AI_REVIEW_LOCAL_LLM_MODE --org Fandhe-AI`（org の変数の変更は org のオーナー）。止める手段は
  `AI_REVIEW_LOCAL_LLM=off`（local-llm を走らせない）と `AI_REVIEW_LOCAL_LLM_MODE=advisory`（走らせるが止めない）の 2 つで、
  どちらも新しく作られる run から効く

### local-llm の判定（2026-12-08 から。止めるモード）

参考モード（`AI_REVIEW_LOCAL_LLM_MODE` が `advisory`）では、gate の 2 つ目の step（`Wait for local-llm result`）は PR レビューを
読まずに「参考のレビュー」として通す（上の「local-llm のモード」）。以下は止めるモード（既定）の判定。

`needs` の provider の判定が「全 provider がレビューを実行して通過」で終わったときだけ、gate の 2 つ目の step
（`Wait for local-llm result`）が local-llm の結果を読む。fork の PR・`skip-branch-prefixes` の一致・`needs` の
provider の失敗では待たない（失敗は待たずにそのまま失敗）。この step は失敗を足すだけで、上の判定の失敗を
通過に変えない。

- 読み方: `ai-review.yml` の `post_feedback` が総括の 1 件目の末尾に付ける状態マーカー
  `<!-- ai-review-status reviewer=local-llm run=<run_id> attempt=<run_attempt> completed=<true|false> blocking=<数|none> -->`
  を、PR レビュー（GraphQL の `reviews`。新しい順に 100 件ずつ、この run のきっかけの PR の更新時刻より 10 分以上前の投稿に
  届くまで遡る。上限 20 ページ。件数で区切らないのは、投稿を積んで本物のマーカーを読む範囲の外へ押し出させないため）から
  読む。同じ `run_id`・`github-actions` の投稿だけを使う
  （public の repo では誰でもコメントできる。モデル出力の `<!--` は `post_feedback` が無害化するので、モデル出力から
  マーカーは作れない）。`blocking` は `review` の「Gate on review completion」を通ったときだけ数が入る
- 権限: gate は `pull-requests: read` だけ。利用側が multi に渡す `pull-requests: write` の範囲内なので、
  利用側の `permissions:` の変更は要らない（ジョブ一覧 API の `actions: read`・check-runs の `checks: read` は
  利用側が渡していないため使わない）
- 待ち: step の開始から最大 30 分（`WAIT_SECONDS`）。起点は gate の待ちの step の開始（codex・antigravity の両方が終わった後）で、gate は local-llm の job の開始時刻を読めない（`actions: read` を持たない）ためこの起点にする。local-llm は codex・antigravity と同時に始まるので、すぐ始まっていれば「local-llm の開始から 30 分」（`review` の timeout）を必ず覆い、`llm` のランナーの割り当て待ちで開始が遅れたときはその分だけ短くなる。run の開始からは「codex・antigravity の所要 + 30 分」（通常 33〜35 分）。60 秒ごと（`POLL_SECONDS`）に確かめる（通常 1 リクエスト。rate limit は再試行する）。遡りの取得にも締切（上限 + 2 分）を掛け、締切を過ぎたら取得を打ち切って判定する。gate の
  `timeout-minutes` は 40。`createReview` が失敗して issue コメントへ退避した結果は、上限のときにだけ読む
- local-llm が結果を作る前に失敗した（要求の上限〔`api-review.mjs`〕での時間切れ・接続不可など。`review` の結果が
  `failure`）ときは、`post_feedback` が「未完了」の総括を `completed=false` で投稿するので、gate は上限まで待たずに
  「未実施」と判定する。`review` ジョブ自体の `timeout-minutes` 超過・取り消し（`cancelled`）では投稿しないので、gate は
  上限まで待って「未実施」として通す（要求の上限はジョブの timeout より短いので、通常の時間切れは `failure` になる）

| local-llm の結果（同じ run・attempt） | gate |
|---|---|
| 完了（`completed=true`）でブロック対象の指摘が 1 件以上（ブロック対象は local-llm の `review` が決めた集合。`AI_REVIEW_LOCAL_LLM_BLOCK_PRIORITIES` > `AI_REVIEW_BLOCK_PRIORITIES` > 入力） | **失敗**（マージを止める） |
| 完了でブロック対象の指摘 0 件 | 通過 |
| 未完了（差分超過・時間切れ・AbortError・接続不可・実行失敗・応答の途中終了〔`finish_reason` が `stop` 以外〕。`completed=false`） | 通過（未実施） |
| 完了だが数が無い（`blocking=none`） | 通過（未実施・判定不能） |
| 30 分の上限までに結果が出ない（`llm` のランナーの割り当て待ち・実行中・投稿の失敗） | 通過（未実施）。上限の後に出た結果は見ない |
| 入力 `local-llm: false` | 待たずに通過（未実施） |
| org の Actions 変数 `AI_REVIEW_LOCAL_LLM_MODE` が `advisory`（run の作成時の値） | 待たず、読まずに通過（参考のレビュー。上の「local-llm のモード」） |
| org の Actions 変数 `AI_REVIEW_LOCAL_LLM` が `off`（run の作成時の値） | 待たない。出ている結果を 1 回だけ読んで上の行と同じく判定し、無ければ通過（未実施。local LLM の停止） |
| PR レビューを読めない（権限・不存在）・run 等を特定できない | 通過（未実施・判定不能） |

- 同じ run・attempt に結果が複数あれば、どれか 1 つが「完了・指摘 1 件以上」なら止める（偽の「指摘なし」で
  本物を隠せない）
- 今の attempt の結果が上限までに出ないときは、同じ run の前の attempt のうち最後の結果を使う（gate だけを
  re-run したときに、前の attempt で出た指摘を素通りさせないため）。今の attempt の結果があればそちらを使う
- 待ちの間、gate は資格情報に触れないジョブ用の runner（`gate-runner`。既定: private は `gha-light`、public は
  `ubuntu-latest`）を 1 本占有する。そのランナーが待ちの gate で埋まると local-llm の `post_feedback` も同じラベルで待つが、gate は
  上限で「未実施」として通る（止まり続けはしない）。その間に local-llm が出した P0/P1 は gate に届かない
  （「上限の後に出た P0/P1 では止めない」の 1 つ）
- `ai-review-multi.yml` を SHA で固定して呼ぶ repo は、SHA を上げるまで旧挙動（gate は local-llm を見ない）

### ai-review-multi.yml の Inputs

全 provider に同じ値を渡す。provider ごとの `model`・`reasoning-effort`・`cli-version`・`runner` は本
workflow が決め、利用側の入力からは変えない（local-llm の `model`・`reasoning-effort` だけは Actions 変数で変えられる。
「local LLM のモデルの切り替え」）。

| 名前 | 必須 | デフォルト | 説明 |
|---|---|---|---|
| `skip-branch-prefixes` | - | （空） | レビューを skip する head branch 名の接頭辞（カンマ区切り）。`ai-review.yml` の同名 input と同じ（受容済み残留リスク） |
| `collaborators-only` | - | `true` | `ai-review.yml` の同名 input と同じ。満たさない actor では各 provider の `preflight` と `ai-review-gate` が失敗する |
| `allowed-bot-actors` | - | `dependabot[bot]` | `ai-review.yml` の同名 input と同じ |
| `post-feedback-runner` | - | （空 → private: `gha-light` / public: `ubuntu-latest`） | 資格情報に触れないジョブのうち、各 provider の `preflight` / `post_feedback` の runner（`ai-review-gate` には効かない） |
| `gate-runner` | - | （空 → private: `gha-light` / public: `ubuntu-latest`） | `ai-review-gate` の runner。単一ラベルまたは JSON 配列。止めるモードでは gate は local-llm の結果を最大 30 分待つ間 runner を 1 本占有する。`post-feedback-runner` には従わない。ワークフロー制限付きのランナーグループのランナーへ向けるなら、そのグループに `ai-review-multi.yml` の行が要る（下記） |
| `block-priorities` | - | `P0,P1` | ジョブを失敗させる指摘の priority（P0/P1 は必須集合）。全 provider に渡し、各 provider の `ai-review.yml` が Actions 変数があれば変数の値を使う（「ブロック対象の priority（Actions 変数）」。multi は変数を読まない）。止めるモードでは local-llm にも同じく効く（local-llm が最後までレビューしてこの priority の指摘を出したときは gate も失敗する）。参考モードでは local-llm の `review` も gate も失敗させない |
| `prompt-path` | - | `.github/ai-review/prompts/review.md` | 呼び出し側リポジトリのレビュー prompt パス |
| `schema-path` | - | `.github/ai-review/review-schema.json` | 呼び出し側リポジトリの出力 schema パス |
| `diff-context-lines` | - | `10` | レビュー入力の差分の文脈行数 |
| `timeout-minutes` | - | `30` | 各 provider の `review` ジョブの timeout（分） |
| `local-llm` | - | `true` | local-llm のレビューを走らせる（boolean）。`false` を渡すと `ai-review.yml` の `enabled: false` で `ai-review / local-llm / preflight`・`review`・`post_feedback` が skipped になり、gate は local-llm を待たずに「未実施」として通す。2026-12-07 に既定を `false` にして一時停止し、2026-12-08 に既定を `true` に戻して再開した |
| `p1-deferral-label` | - | （空 = 無効） | P1 の移管を認めるラベルの名前（「P1 の移管」） |
| `p1-deferral-approvers` | - | （空） | そのラベルを有効とみなすアカウントの login（カンマ区切り）。bot は書けない。空なら移管を認めない |

secrets・outputs は持たない（結果は `ai-review-gate` の check と、provider ごとの PR レビューで見る）。

### 入れ子の呼び出しの制約（GitHub のドキュメントで確認。2026-12-05）

呼び出しは「利用側の wrapper → `ai-review-multi.yml` → `ai-review.yml`」の 3 段になる。

| 項目 | ドキュメントの記載 | 本 workflow での扱い |
|---|---|---|
| 段数・数 | 最上位の呼び出し元を含めて 10 段まで。1 つの workflow ファイルから入れ子の木全体で 50 種まで。ループは不可（[Reuse workflows](https://docs.github.com/en/actions/how-tos/reuse-automations/reuse-workflows#nesting-reusable-workflows)・[Limitations](https://docs.github.com/en/actions/reference/workflows-and-actions/reusing-workflow-configurations#limitations-of-reusable-workflows)） | 3 段・2 種で収まる（`validate manifests` も段数・循環を検査する） |
| アクセス | 入れ子の workflow のどれかが最初の呼び出し元から見えなければ失敗する | 本リポジトリは public |
| permissions | `GITHUB_TOKEN` の権限は段を下るごとに同じか狭くしかできない。呼び出す側のジョブで `permissions` を省くと、呼ばれた側は既定の権限になる | 利用側のジョブで `contents: read` と `pull-requests: write` を渡す。本 workflow は provider のジョブに同じ権限を明示し、gate は `{}` |
| secrets | 直接呼んだ workflow にだけ渡る。入れ子の先へは各段で渡し直す必要がある（[Passing secrets to nested workflows](https://docs.github.com/en/actions/how-tos/reuse-automations/reuse-workflows#passing-secrets-to-nested-workflows)） | secret は使わず、渡さない |
| outputs | `on.workflow_call.outputs` の値は呼ばれた側のジョブ出力に結びつけ、呼び出し側の後続ジョブは `needs.<job>.outputs.*` で読む | gate が `needs.<provider>.outputs.reviewed` / `skip-reason` / `blocking-count` を読む |
| 参照 | `./.github/workflows/...` は「呼び出し元と同じ commit」の workflow を指す（[`jobs.<job_id>.uses`](https://docs.github.com/en/actions/reference/workflows-and-actions/workflow-syntax#jobsjob_iduses)）。別リポジトリから呼ばれた中間の workflow での解決先は明記されていない | `Fandhe-AI/actions/.github/workflows/ai-review.yml@latest` と完全な形で書く（`./` は使わない） |
| 割り当て待ち | 一致する runner が無いジョブはキューで待ち、24 時間を超えると失敗（取り消し）する（[Self-hosted runners](https://docs.github.com/en/actions/reference/runners/self-hosted-runners#routing-precedence-for-self-hosted-runners)） | provider のランナーを先に用意する（上記） |

### ランナーグループのワークフロー制限との照合

ランナーグループの「Selected workflows」（ワークフロー制限）について、ドキュメント
（[Managing access to self-hosted runners](https://docs.github.com/en/enterprise-cloud@latest/actions/how-tos/manage-runners/self-hosted-runners/manage-access#changing-which-workflows-can-access-a-runner-group)）の記載は次のとおり。

- 「Only jobs directly defined within the selected workflows will have access to the runner group.」:
  照合されるのはジョブを**直接定義している** workflow。`review` ジョブは `ai-review.yml` に定義されて
  いるので、入れ子でも照合の対象は `ai-review.yml` の行になる。`ai-review-multi.yml` の行は要らない
- 本 workflow の `ai-review-gate` は `ai-review-multi.yml` に定義されるので、`ai-review.yml` だけを許可した
  グループでは動かない。各 provider の `preflight` / `post_feedback` は `post-feedback-runner`、gate は `gate-runner`
  （どちらも既定は private が `gha-light`・public が `ubuntu-latest`）で動き、資格情報を持つランナーは使わない
- gate をワークフロー制限付きのグループのランナーへ向けるときは、
  そのグループの「Selected workflows」に `ai-review-multi.yml` の行（`@refs/tags/latest` など、呼び出しと同じ ref）を
  足す。無いと gate は割り当て待ちのまま進まない。gate の step は本 workflow の bash と actions のスクリプトだけで、
  PR のコードを checkout・実行せず、input を `run:` へ埋め込まない（runs-on は呼び出し側の値で決まり、fork の PR からも
  変えられるため、この前提を崩さない。`multi-gate.test.mjs` で確かめる）
- 再利用 workflow はブランチ・タグ・完全な SHA で固定でき、曖昧な ref は完全な形（`refs/heads/main` など）で
  書くのがよいとされる。例は `@refs/tags/v2` と `@v2` の両方の書き方が載っている

**ドキュメントに書かれていないこと**: 入れ子（2 段目）で呼ばれたジョブの照合に使う ref が、直前の
呼び出し元（`ai-review-multi.yml`）が書いた `@latest` なのか、そのとき `refs/tags/latest` として照合される
のか。

**実機での確認（2026-12-06、Fandhe-AI/actions#366 の切り替えの PR）**: ワークフロー制限で
`Fandhe-AI/actions/.github/workflows/ai-review.yml@refs/tags/latest` だけを許可したランナーグループのもとで、
利用側 → `ai-review-multi.yml@latest` → `ai-review.yml@latest` の入れ子で呼ばれた codex・antigravity の
`review` ジョブが、そのグループの self-hosted ランナーに割り当てられて実行された。ジョブのログの
`Uses:` は `Fandhe-AI/actions/.github/workflows/ai-review.yml@refs/tags/latest` で、照合はジョブを直接定義
している `ai-review.yml` の `refs/tags/latest` で行われた（`ai-review-multi.yml` の行は要らない）。
許可されない書き方にした場合、`review` ジョブは割り当て先が無く待ち続ける（上記の割り当て待ち）。

## Inputs

| 名前 | 必須 | デフォルト | 説明 |
|---|---|---|---|
| `provider` | ✓ | - | `codex` / `claude` / `gemini` / `antigravity` / `grok` / `openai-compatible` |
| `reviewer-id` | - | （空。provider 名。`openai-compatible` は `llm`） | インライン指摘の識別マーカーに使う reviewer 識別子（英小文字・数字・ハイフン、32 文字以内）。同一 provider を複数ジョブで使う場合は必ず分ける |
| `reviewer-name` | - | （空。Codex/Claude/Gemini/Antigravity/Grok/LLM） | PR レビュー見出しの表示名 |
| `runner` | - | （空 → 既定ロジック） | review ジョブの runner。単一ラベルまたは JSON 配列（既定は「runner の切り替え」節。API provider の private は `gha-pool`） |
| `post-feedback-runner` | - | （空 → 既定ロジック） | preflight / post_feedback の runner。単一ラベルまたは JSON 配列（既定は private: `gha-light` / public: `ubuntu-latest`。`gha-light` の付いたランナーが無いと待ち続ける） |
| `model` | - | （空。codex: `gpt-6.1-sol` / claude: `claude-sonnet-5` / gemini: CLI 既定 / antigravity: `gemini-4-neon-medium`） | モデル名。grok / openai-compatible では必須。antigravity は `agy models` の slug（effort は slug の末尾）。codex の `gpt-6.2-sol` は CLI 0.166.0 以降、`gpt-6.1-sol` は 0.159.1 以降、`gpt-6-sol` は 0.156.1 以降が必要（`cli-version` を下げる場合は `model` も合わせる） |
| `reasoning-effort` | - | （空。codex・claude は `low` を既定適用） | 推論量。codex: `low`〜`ultra` / claude: `low`〜`max` / API provider: `minimal`〜`max`（`reasoning_effort` として送信）。`"default"` でモデル既定に従う。gemini・antigravity は非対応（antigravity は `model` の slug の末尾で選ぶ） |
| `cli-version` | - | （空。codex: `0.170.0` / claude: `2.1.280` / gemini: `0.60.0` / antigravity: `1.5.25`） | agentic provider の CLI 固定バージョン（`latest` 不可）。codex は 0.131.0 以上（`--ephemeral` のため）。antigravity は workflow の sha512 の表にある版だけ（表に無い版は `review` が失敗する） |
| `auth` | - | `auto` | 認証方式。`auto` / `home-dir` / `api-key`（antigravity は `api-key` 非対応。openai-compatible の設定ファイル方式では `auto` のまま） |
| `fixed-home-dir` | - | `false` | `true` のとき、home-dir の変数（`CODEX_HOME_DIR` / `GEMINI_HOME_DIR`）が無ければ workflow に固定したランナー内の決まったパス（codex: `/opt/codex` / gemini: `/opt/gemini` / antigravity: `/opt/antigravity`）を使う（`ai-review-multi.yml` からの呼び出し用。antigravity は変数を持たず、`true` でだけ有効）。openai-compatible では設定ファイル方式（`/opt/llm/llm.json` から接続先とキーを読む。`api-base-url`・`AI_REVIEW_API_BASE_URLS`・`API_KEY`・`auth` の明示との併用は失敗、`model` 必須、要求は 1 回だけ）。パスは input から指定できない。変数があれば変数を優先。決まったパスの無い provider（claude〔変数なし〕・grok）・`auth: api-key` との併用は失敗、パス・設定ファイルがランナーに無ければ `review` が失敗する（skip しない）。「ランナー内の決まったパス（`fixed-home-dir`）」「openai-compatible の設定ファイル方式」参照 |
| `api-base-url` | - | （空） | openai-compatible の OpenAI 互換 base URL。Actions variable `AI_REVIEW_API_BASE_URLS`（カンマ区切りの許可リスト）のいずれかと完全一致が必要（不一致は失敗、許可リスト未設定・空は skip）。grok は `https://api.x.ai/v1` 固定で指定不可。設定ファイル方式（`fixed-home-dir: true`）では指定不可 |
| `api-response-format` | - | `json_schema` | `json_schema` / `json_object` / `none` |
| `max-diff-bytes` | - | `300000` | API provider で prompt に埋め込む差分の上限バイト数。超過時は未完了扱い |
| `diff-context-lines` | - | `10` | レビュー入力の差分の文脈行数 |
| `timeout-minutes` | - | `30` | review ジョブの timeout（分） |
| `prompt-path` | - | `.github/ai-review/prompts/review.md` | 呼び出し側リポジトリのレビュー prompt パス（英数字と `. _ / -` のみのリポジトリ相対パス。絶対パス・`..`・`.`・空セグメント・末尾 `/`・先頭 `-` は拒否） |
| `schema-path` | - | `.github/ai-review/review-schema.json` | 呼び出し側リポジトリの出力 schema パス（制約は `prompt-path` と同じ） |
| `block-priorities` | - | `P0,P1` | ジョブを失敗させる指摘の priority（カンマ区切り）。P0/P1 は必須集合（除外不可）。Actions 変数があれば、この入力を検査したうえで変数の値を使う（「ブロック対象の priority（Actions 変数）」） |
| `inline-comments` | - | `true` | `false` のとき、指摘を該当行へのインラインコメントにせず、レビュー本文（まとめ）に箇条書きで入れる（priority・`path:line`・title・detail の先頭 500 文字）。スレッドを作らず触らない（人・自分・他の reviewer のどのスレッドも resolve・unresolve せず、モデルの `resolved_threads` も使わない）。openai-compatible の設定ファイル方式でだけ使える（ほかの組み合わせで `false` にすると `preflight` が失敗する）。同じ `reviewer-id` で `true` から `false` に変えると、旧インラインスレッドは誰にも resolve されずに残る。`false` の構成（multi の local-llm）では、`review` が結果を作る前に失敗したときも `post_feedback` が「未完了」の総括を投稿する（multi の gate が待ちを打ち切るため） |
| `skip-branch-prefixes` | - | （空） | レビューを skip する head branch 名の接頭辞（カンマ区切り。例 `chore/skills-update-,chore/submodule-update-`）。`update-external.yml` の日次同期 PR のような自動生成 PR 用。`preflight` がリテラルの前方一致のみで判定し、一致時は `review` / `post_feedback` を実行しない（`skip-reason: branch-prefix`）。push できる主体はブランチ名で gate を回避できる（後述「受容済み残留リスク」）。接頭辞は自動生成 PR だけが使う十分に限定的な値にする（区切り文字 `-` まで含める） |
| `collaborators-only` | - | `true` | イベント発生者（`github.actor`）が対象リポジトリに write 以上（admin / maintain / write）の権限を持つ場合、または `allowed-bot-actors` に一致する場合だけレビューする。満たさない場合・判定不能時は `preflight` を失敗させる（fail-closed）。`false` で無効化 |
| `allowed-bot-actors` | - | `dependabot[bot]` | `collaborators-only` 有効時に権限によらず許可する bot の login（カンマ区切り、完全一致）。各要素は `<name>[bot]` 形式必須で、満たさなければ fail-closed で拒否する（人間のアカウントは入れられない）。空にすると bot も権限判定に回す |
| `enabled` | - | `true` | `ai-review-multi.yml` の local-llm の一時停止と、provider の一時無効化（`AI_REVIEW_DISABLED_PROVIDERS`。2026-12-11）用。`false` にできるのは openai-compatible の設定ファイル方式（`fixed-home-dir: true`）かつ `inline-comments: false` の構成と、codex・antigravity の `fixed-home-dir: true` の構成だけで、そのときは全ジョブ（`preflight`・`review`・`post_feedback`）を実行しない（各ジョブの `if` で skipped になり、ランナーを要求しない。outputs は fork の PR と同じく `reviewed` が `"false"`・`skip-reason` が空）。呼び出し側のジョブに `if:` を付けて止めると子ジョブに展開されず、check が子ジョブ名（`<ジョブ ID> / preflight` 等）で出ないため、check 名を保ったまま止めるときに使う。ほかの構成で `false` にすると `preflight` が失敗する（skipped は必須チェックを満たすため、必須チェックの対象になりうるレビューは止めさせない） |
| `result-deadline-minutes` | - | `0` | `ai-review-multi.yml` の local-llm 用の結果の締切（分数。起点は同じ run・attempt のほかの reviewer の最後の総括の投稿時刻〔gate の待ちの開始以前〕、読めなければこの run のきっかけの PR の更新時刻〔同じく以前〕、どちらも読めなければ要求を送らない。`preflight` の開始のほうが早ければそちらを使う。0 は締切なし、0 以外は 5〜1440 の整数）。0 以外にできるのは openai-compatible の設定ファイル方式（`fixed-home-dir: true`）かつ `inline-comments: false` の構成だけ（ほかの構成では `preflight` が失敗する）。締切の 3 分前を過ぎてから始まった `review`、または要求の直前に締切まで残り 3 分を切った `review` は要求を送らずに失敗し（`post_feedback` は投稿しない）、始まった要求は締切の 60 秒前に打ち切る。multi の local-llm は 2026-12-11 から渡さない（0。codex・antigravity と並行に走ると、締切の起点が PR の更新時刻に落ちて re-run で要求を送らなくなるため。待ちの上限は gate の側で持つ） |
| `advisory` | - | `false` | `ai-review-multi.yml` の local-llm の参考モード用（2026-12-11）。`true` のとき、ブロック対象（`block-priorities`）の指摘があっても `review` を失敗させない（警告を出す。`blocking-count` と状態マーカーの数は従来どおり出し、まとめに「参考のレビュー」と書く。レビュー未完了・実行失敗は従来どおり失敗）。`true` にできるのは openai-compatible の設定ファイル方式（`fixed-home-dir: true`）かつ `inline-comments: false` の構成だけ（ほかの構成では `preflight` が失敗する。gate の対象になりうるレビューを指摘で失敗させない形にはしない） |
| `expose-blocking-findings` | - | `false` | `ai-review-multi.yml` の P1 の移管の判定用。`true` のとき、出力 `blocking-findings` に値を入れる。判定は変えない |

### Secrets

| 名前 | 必須 | 説明 |
|---|---|---|
| `API_KEY` | - | `auth: auto` / `api-key` で使用する API キー。codex: OpenAI API キー / claude: Anthropic API キーまたは `claude setup-token` の OAuth トークン（`sk-ant-oat…`）/ gemini: Gemini API キー / grok: xAI API キー / openai-compatible: サーバーの API キー（任意。設定ファイル方式では渡すと失敗）。antigravity は使わない |

### Outputs

| 名前 | 説明 |
|---|---|
| `result-artifact` | 正規化済みのレビュー結果 JSON（`ai-review.json`）を格納した同一 run 内の artifact 名（skip 時・結果未生成時は空。保持期間 1 日。`actions/download-artifact` で取得する）。結果本体は job output ではなく artifact で受け渡す（大きな結果の上限超過や、登録 secret と一致する部分文字列を含む output を Actions が黙って落とす挙動を避けるため） |
| `blocking-count` | ブロック対象 priority の指摘件数（gate 未到達・skip 時は空） |
| `blocking-findings` | ブロック対象の指摘の一覧（JSON 配列。要素は `priority`・`title`・`location`。モデル出力なので untrusted）。`expose-blocking-findings: true` で 1〜30 件のときだけ値が入る |
| `reviewer-id` | 解決済みの reviewer-id |
| `reviewed` | レビューが実行され結果が出たか（`"true"` / `"false"`） |
| `skip-reason` | skip の理由（`not-configured` / `branch-prefix` / 空。空は skip していない場合のほか、fork PR・`enabled: false`（local-llm の構成と、codex・antigravity の `fixed-home-dir: true`）で `preflight` が起動しない場合・actor 判定で `preflight` が失敗した場合を含む） |

## 参照バージョン（`@latest`）

`Fandhe-AI/actions` は可変タグ `@latest` で参照する。`latest` は main への push ごとに
付け替わるため、呼び出し側で参照を更新する作業は不要である。同梱既定 prompt / schema /
スクリプトは `job.workflow_sha`（`@latest` が起動時に解決したコミット）から読まれるため、
workflow 本体と同梱既定制御ファイルは常に同一コミットの組で切り替わる。

## codex-review からの移行

`codex-review.yml` は 2026-10-14 に削除済み（org 内に呼び出し元が無いことを確認のうえ削除）。
旧 wrapper が残っていると workflow の解決に失敗するため、次の手順で ai-review へ移行する:

1. **テンプレートで wrapper を置換する**。`with:` の対応表:

   | codex-review | ai-review | 備考 |
   |---|---|---|
   | `runner-label` | `runner` | |
   | `post-feedback-runner-label` | `post-feedback-runner` | |
   | `codex-version` | `cli-version` | |
   | `model` / `reasoning-effort` / `timeout-minutes` / `block-priorities` / `skip-branch-prefixes` | 同名 | |
   | `skip-sync-pr-review`（旧入力） | `skip-branch-prefixes: chore/skills-update-,chore/submodule-update-` | codex-review でも現在は存在しない入力。残っている wrapper は置き換える |
   | `prompt-path` / `schema-path` | 同名 | 既定パスが `.github/codex/...` から `.github/ai-review/...` へ変わる。カスタム版を置いている場合は移動するか、`prompt-path` / `schema-path` で旧パスを明示する |

   加えて `provider: codex` を指定する（codex-review には無かった必須入力）。

2. **required status check 名が変わる**（旧: `codex-review / codex` 等 → 新: `<job> / preflight` /
   `<job> / review` / `<job> / post_feedback`、または複数モデル構成の集約 gate
   `ai-review-gate`）。wrapper を差し替えた PR には旧 check が届かず、逆に ruleset を先に新名へ
   変えると未移行の他 PR に新 check が届かないため、どちらの順でも放置するとマージ不能になる。
   次の順で行う:
   1. 移行 PR を作る（wrapper 差し替え。新 check が実行・通過することを確認する）
   2. マージ直前に ruleset / branch protection の required checks を旧名から新名へ置き換える
   3. 移行 PR をマージする（以降の PR は新 check のみで判定される）

   本リポジトリ自身の self wrapper も、この手順で `codex-review-self.yml` から
   `ai-review-self.yml` へ移行済み

   **単一 provider から multi への切り替え**（`<job> / review` 等 → `<job> / ai-review-gate`。
   本リポジトリでは Fandhe-AI/actions#366 で `codex / preflight`・`codex / review`・`codex / post_feedback`
   → `ai-review / ai-review-gate`）も同じ順で行う。required status checks の置き換えは次のとおり:
   - 新しい必須チェックは集約の判定 `<job> / ai-review-gate` の 1 本を、`integration_id` を GitHub Actions
     （`15368`）に固定して登録する（Any source にしない。ほかのアプリや commit status で偽装されないため）。
     gate は `always()` で必ず走り、各 provider の preflight・review・post_feedback のどれかが success で
     なければ失敗する
   - 置き換えは `required_status_checks` の配列全体を **1 回の保存（ruleset なら 1 回の PUT）** で差し替える。
     旧名を外して新名を足すまでを分けると、その間は AI レビューの必須チェックが無い窓ができる。新名を
     先に足して旧名を後で外すと、その間はどの PR もマージできない。配列には、AI レビュー以外の必須
     チェック（本リポジトリでは 2026-12-07 時点で `validate manifests`〔`15368`〕・`ci-complete`〔`15368`〕）を
     そのまま残す
   - 中止する（切り替えの PR をマージしない）ときは、同じく 1 回の保存で旧名の check（`integration_id`
     `15368`）を含む元の配列へ戻す。置き換えの前に元の配列を控えておく
3. **旧 codex スレッドの引き継ぎ**: `codex` reviewer は旧 `<!-- codex-review-finding -->`
   マーカーも自分のものとして扱うため、移行後の初回レビューで旧スレッドを自動 resolve する

## 注意事項

### `skip-branch-prefixes` の受容済み残留リスク（2026-09-24 オーナー判断）

codex-review から ai-review への移行にあたり、`update-external.yml` が生成する日次同期 PR
（`chore/skills-update-*` / `chore/submodule-update-*`。org 全体で auto-merge 有効）を
レビュー対象外にする head branch 名の接頭辞 skip を ai-review にも導入する。同期 PR は上流の
取り込みそのもので、指摘の修正先が取り込み元の上流リポジトリにしかなく、レビューしても
quota を消費するうえ上流由来の P0/P1 で auto-merge が止まるだけになるためである。
この節は受容判断の記載で、実装は本節を base に含む後続 PR（#144）で導入済み
（入力 `skip-branch-prefixes`。Inputs 表を参照）。

受容する設計は次のとおり（codex-review の `skip-branch-prefixes` と同じ接頭辞のみ判定）:

- 入力 `skip-branch-prefixes`（カンマ区切り、各要素は前後の空白を除去、既定は空）。
  `preflight` ジョブが入力検証の後・資格情報の有効化判定の前に（actor 判定 `collaborators-only` は
  さらにその前に行う）、
  `github.event.pull_request.head.ref` を各接頭辞とリテラルの前方一致で比較する
  （`*` / `?` をパターンとして解釈しない）
- 一致した場合は `review` / `post_feedback` を実行せず、output `skip-reason` を
  `branch-prefix`、`reviewed` を `"false"` にする。provider を問わずその reviewer ジョブ全体が
  skip 対象になる（複数モデル構成では各 reviewer ジョブに同じ値を渡す）
- 複数モデル構成の集約 gate（`ai-review-gate`）は、`MIN_REVIEWERS` の判定で全 reviewer の
  `skip-reason` が `branch-prefix` の場合に限り、レビュー 0 件を許容する
- fork PR では `preflight` 自体が起動しないため、この skip 経路も存在しない
- 判定不能時（`preflight` の失敗・output の欠落）は skip 側へ倒さない（`preflight` の失敗は
  required check の失敗としてマージを止め、集約 gate は `branch-prefix` を明示的に受け取った
  場合にしかレビュー 0 件を許容しない）

**この判定は、リポジトリへ push できる主体による偽装を防げない。** ブランチ名は push
できる誰でも付けられ、GitHub 上に「その PR が同期ワークフロー由来である」ことを示す偽造不能な
signal は無い。したがってこの入力を指定したリポジトリでは、write 権限を持つ主体が指定接頭辞の
ブランチから**任意の変更**を含む PR を出すと、AI レビューと P0/P1 gate を通らずにマージ候補まで
到達できる。

この残留を承知のうえで使用する判断を採っている。根拠は codex-review の同判断
（削除前の [`codex-review/README.md`](https://github.com/Fandhe-AI/actions/blob/0293b9a866d40d56e36a2758ef55cbfe816dfb55/codex-review/README.md)「`skip-branch-prefixes` の受容済み残留
リスク」、2026-08-18 判断・2026-08-21 更新）と同じで、次のとおり。

- 迂回できるのは対象リポジトリへ push できる主体に限られ、Fandhe-AI 配下では実質オーナーと
  その資格情報で動くエージェントで、同期 PR を生成している主体そのものと一致する。
  **write 権限と ruleset 管理権限は別である**ため「迂回できる者は ruleset も変えられる」とは
  言えない点に注意する。第三者の write コラボレーターを迎える場合はこの入力を空へ戻す判断が要る
- skip 対象の PR には AI レビューが付かない。
  **残留リスク**: 指定接頭辞の PR は AI レビューを一切受けずにマージ候補へ到達し、残る防御は
  CI の必須チェックとレビュースレッドの解決だけである。これを承知のうえで、2026-12-07 にオーナーが再受容した

指定しないリポジトリ（既定は空）ではこの経路は存在しない。判定不能時に skip 側へ倒す
fail-open 化・fork PR への拡大・接頭辞以外の条件（actor・ラベル等）による **skip** の新設は
受容範囲外である（fail-closed な制限である `collaborators-only` は除く。次節）。
後の「provider の一時無効化の受容済み残留リスク」節の、変数で 1 つの provider を一時的に外す設計は、同節の
受容による（この節の受容を広げるものではない）。

### local-llm の判定の受容済み残留リスク（2026-12-08 オーナー決定）

2026-12-11 の 2 回目のオーナー決定で、local-llm は **codex・antigravity と並行に走り、gate が待って、完走して出した
P0/P1 で止める**形（止めるモード）を既定に戻す。同日 1 回目の決定（既定で参考のレビュー。#538〜#540）は、org の
Actions 変数で選べる「参考モード」として残す。codex・antigravity のように「実行して通ったときだけ成功」とはしない
（結果が出なければ「未実施」として通す）点は従来どおり。

実装は後続の PR で行う（先に `AGENTS.md` の「リポジトリ固有の観点」の該当項目を本節に合わせる PR を別に出し、その後に
コードの PR を出す）。コードの PR がマージされるまでは、#540 の挙動（既定で参考モード）で動く。参考モードは下の
とおり受容の範囲内で、この改訂で新しく通るようになるケースは無い。

- 受容する設計（2026-12-11 の 2 回目のオーナー決定。止めるモード。既定）: org の Actions 変数 `AI_REVIEW_LOCAL_LLM_MODE` が
  `advisory` 以外（未設定・空・`blocking`・誤記を含む。式の比較なので大文字・小文字は問わない）のとき、次のとおりにする。
  未設定・空・`blocking`・`advisory` 以外の値なら、gate が警告を出す（値は出さない）
  - local-llm の job は codex・antigravity と同時に始める（local-llm のジョブに `needs` を持たせない。codex・antigravity の
    結果で local-llm を止めない）
  - gate の `needs` は codex・antigravity のまま（local-llm は入れない）。両方がレビューを実行して通ったときだけ、gate の
    待ちの step が、同じ run の local-llm の結果を **step の開始から最大 30 分**待って読む。起点は gate の待ちの step の開始
    （codex・antigravity の両方が終わった後）にする。gate は local-llm の job の開始時刻を読めない（`actions: read` を持たない）
    ため。local-llm がすぐ始まっていれば、local-llm の開始から 30 分（`review` の timeout）を必ず覆い、`llm` のランナーの
    割り当て待ちで local-llm の開始が遅れたときは、その分だけ短くなる。run の開始からは「codex・antigravity の所要 + 30 分」
    （通常 33〜35 分）で、gate の job の timeout（40 分。gate の開始から数える）に収まる
  - local-llm が最後までレビューして、ブロック対象（`block-priorities`。既定 P0/P1。codex・antigravity と同じ基準で、
    P2/P3 では止めない）の指摘を出したら gate を失敗にする。local-llm の `review` も P0/P1 で失敗（赤）になる。
    2026-12-21 から、ブロック対象は後の「ブロック対象の priority の変数の受容済み残留リスク」節の変数で変えられる
    （local-llm は `AI_REVIEW_LOCAL_LLM_BLOCK_PRIORITIES` > `AI_REVIEW_BLOCK_PRIORITIES` > 入力の順。P0 は外せない）。
    変数があるときは、上の「P0/P1」は変数で決まった集合と読む
  - 結果が出なかったときは「未実施」として通す: local-llm が未完了・失敗・時間切れ・取り消し・skipped のとき、入力
    `local-llm: false` のとき、待ちの上限（30 分）までに結果が出ないとき。上限を過ぎてから出た P0/P1 では止めない。
    「local-llm の判定」節の表で通過扱いにしている次のケースもすべて同じ（接続不可・完了だが指摘の数が無い
    〔`blocking=none`〕・PR レビューを読めない・run 等を特定できない）
  - 結果の締切（`result-deadline-minutes`）は渡さない（0）。並行に走ると、local-llm の開始時にはほかの reviewer の総括が
    まだ無く、締切の起点が PR の更新時刻に落ちて、re-run では要求を送らなくなるため（妥当でない指摘を外す手段の再レビューが
    効かなくなる）。`review` ジョブの timeout（multi の入力 `timeout-minutes`。既定 30 分）と 1 回の要求の上限
    （`min(timeout-minutes × 60 − 120, 1680)` 秒）は変えない
- 受容する設計（2026-12-11 の 1 回目のオーナー決定。参考モード）: `AI_REVIEW_LOCAL_LLM_MODE` が `advisory` のとき、次の
  とおりにする（参考モードは `advisory` を明示したときだけ）
  - gate は local-llm の結果を待たない（「Wait for local-llm result」の step は PR レビューを読まずに「参考」と
    Summary に書いて終わる）。local-llm の結果（完走して出した P0/P1 を含む）では gate を失敗にしない
  - local-llm の `review` ジョブは、ブロック対象（P0/P1 など）の指摘では失敗（赤）にしない。そのための入力
    （`ai-review.yml` の `advisory`）を使えるのは openai-compatible の設定ファイル方式（`fixed-home-dir: true`）かつ
    `inline-comments: false` の構成（multi の local-llm）だけに限る（ほかの構成で使うと `preflight` が失敗する。
    `enabled`・`result-deadline-minutes` と同じ限り方）。指摘の数の出力と状態マーカーの `blocking` は従来どおり出し、
    レビュー未完了（`review_completed` が true でない）・実行失敗は従来どおり失敗にする
  - 結果の締切・timeout・1 回の要求の上限は止めるモードと同じ
- `AI_REVIEW_LOCAL_LLM_MODE` は、`AI_REVIEW_LOCAL_LLM` と同じく値は run の作成時のもので、repo の同名の変数による上書きを
  含む（設定できるのは repo の admin）。根拠は下の `off` と同じ（repo の admin は ruleset・必須チェックの変更など、より強い
  手段をもともと持ち、上書きで新しく増える権限はない）
- 受容する設計（2026-12-10 オーナー判断）: org の Actions 変数 `AI_REVIEW_LOCAL_LLM` が `off`（local LLM の保守用の停止。
  repo の同名の変数による上書きを含む。設定できるのは repo の admin）。off の間は local-llm を走らせない。止めるモードでは
  出ている結果だけを判定する（完走した P0/P1 は off でも止める）。根拠: repo の admin は ruleset・必須チェックの変更など、
  より強い手段をもともと持ち、上書きで新しく増える権限はない。停止スイッチはオーナーの依頼（2026-12-10）で、上書きの余地は
  この仕組みに必ず付く。2026-12-11 の決定はこのスイッチを変えない
- 受容する設計（2026-12-10 オーナー承認の計画）: Actions 変数 `AI_REVIEW_LOCAL_LLM_MODEL`・`AI_REVIEW_LOCAL_LLM_EFFORT`
  による local-llm の `model`・`reasoning-effort` の切り替え（repo の同名の変数による上書きを含む）。接続先に無いモデル名・
  形の合わない値では local-llm が「未実施」になり、`AI_REVIEW_LOCAL_LLM` の `off` と同じ効果になる。根拠は上の `off` と同じ
  （repo の admin が新しく得る権限はない）。モデルの入れ替えを、特定の repo だけで試してから org 全体へ広げるために使う
- 根拠（2026-12-11 の 2 回目）: ユーザーの指示（「llm も codex・gemini と並行で実行し、時間内にレビューが届き、指摘が
  ある場合は ai-review-gate を error にする」）。止める指摘は P0/P1 だけ（codex・antigravity と同じ基準。指示の「gemini」は 2026-12-06 に置き換えた antigravity のこと）、待つ時間は
  「local-llm の開始から 30 分まで」と、ユーザーが選んだ
- 根拠（2026-12-11 の 1 回目。参考モード）: 過去の PR 10 本で local-llm の候補のモデル（DeepSeek・GLM・Qwen4）が出した
  指摘を、モデル名を伏せて判定した。P0・P1 は計 18 件あり、どれも「マージを止めるほどの重さではない」だった。誤って
  マージを止めるのを避けたいときに、参考モードを選べるようにしておく
- 根拠（2026-12-08。「未実施」で通す扱い）: マージが止まるのを避ける（Fandhe-AI/actions#512）。local-llm は
  `needs` に入れず、gate のステップが最大 30 分だけ待つ。`llm` のランナーが止まっても、`needs` に入れた場合のように
  割り当て待ちで gate が最大 24 時間止まることはない
- 補償策: codex と antigravity の 2 つは必須のまま残る（実行して通ったときだけ gate が成功し、skip を認めるのは
  fork の PR と `skip-branch-prefixes` の一致だけ）。例外は、次節「provider の一時無効化の受容済み残留リスク」の
  変数で 1 つを一時的に外している間で、そのときも残る 1 つは必須のまま。local-llm はこの 2 つに加えて見る補助の層で、どちらのモードでも
  指摘は PR のまとめのコメント（Local LLM のレビュー）に残り、人とエージェントが読める
- **残留リスク**: 止めるモードでも、local-llm だけが見つけた P0/P1 は、local-llm が完走しなかった PR・待ちの上限を
  過ぎた PR（`llm` のランナーの割り当て待ちで開始が遅れた PR を含む）ではマージ候補まで届く。参考モードでは、完走して
  PR に投稿されても届く。これを承知のうえで受容している
- 受容範囲外: codex・antigravity を `needs` から外す・「未実施」で通す・P0/P1 で止めない扱いにする、local-llm 以外の
  provider に同じ扱い（参考・「未実施」で通す・指摘で `review` を失敗させない入力）を広げる、`review` を指摘で失敗させない
  入力を local-llm の構成以外で使えるようにする、止めるモード（既定）で local-llm が待ちの上限までに完走して出した
  P0/P1 を通す変更、`advisory` 以外の値（未設定・誤記を含む）を参考モードとして扱う変更。ただし、次節「provider の
  一時無効化の受容済み残留リスク」の変数で codex・antigravity のどちらか 1 つを一時的に判定から外すことは、次節の受容による。
  また、後の「ブロック対象の priority の変数の受容済み残留リスク」節の変数で、codex・antigravity・local-llm のブロック対象から
  P1（と P2・P3）を外し、その priority の指摘で止めないことは、同節の受容による（P0 は外せない）

### provider の一時無効化の受容済み残留リスク（2026-12-11 オーナー決定）

provider の枠切れ・障害のときに、オーナーが org の Actions 変数で codex・antigravity の**どちらか 1 つだけ**を一時的に
外せるようにする（非常用のスイッチ）。外した provider は走らせず（枠を使わない）、`ai-review-gate` はその provider を
判定から外す。少なくとも 1 つの外部レビュアーは必ず残す。

実装は後続の PR で行う（先に `AGENTS.md` の「リポジトリ固有の観点」の該当項目を本節に合わせる PR を別に出し、その後に
コードの PR を出す）。コードの PR がマージされるまでは変数を読まず、この改訂で新しく通るようになるケースは無い。
本節と、上の local-llm 節・`skip-branch-prefixes` 節に書き足した例外は、`AGENTS.md` の該当項目（local-llm の項の受容範囲外・
条件 2 の例外・本節に対応する新しい項目）がそろうまでは、レビューの基準として使わない。`AGENTS.md` を合わせる PR を
マージしてから、コードの PR を出す。

- 受容する設計（2026-12-11 オーナー決定）:
  - 変数は org の Actions 変数 `AI_REVIEW_DISABLED_PROVIDERS`（repo の同名の変数による上書きを含む。値は run の作成時のもの）。
    値が `codex` または `antigravity` の**名前 1 つと一致する**とき（式の `==` の比較。大文字・小文字は問わない。前後の空白・
    カンマ・ほかの名前を含む値は一致しない）だけ、その provider を外す。外すのは名前が一致した 1 つだけ
  - `ai-review-multi.yml` は、外す provider を `ai-review.yml` の `enabled: false` で呼ぶ（`preflight`・`review`・
    `post_feedback` は skipped になり、ランナーを要求しない。check は子ジョブ名のまま skipped で出る。利用側の repo が
    `ai-review / <provider> / …` を必須チェックにしていても、skipped は必須チェックを満たすので、マージは止まらず
    利用側の追随の変更は要らない）。そのため
    `ai-review.yml` の `enabled: false` を使える構成を、local-llm の構成（openai-compatible の設定ファイル方式・
    `inline-comments: false`）に加えて、codex・antigravity の `fixed-home-dir: true` の構成へ広げる。直接の呼び出しで
    この構成を使う場合も `enabled: false` で止められる（止められるのは呼び出し側の wrapper を書ける主体だけ）
  - `ai-review-gate` の `needs`・`PROVIDERS` は codex・antigravity のまま。外した provider は判定から外し、Summary に
    「無効化中」と出す。**どの provider を外すか**は、job と gate が同じ式（`vars.AI_REVIEW_DISABLED_PROVIDERS == '<名前>'`）
    で決め、gate が別の規則で外す provider を決め直さない。ただし、この式では「両方の名前を含む値」を表せないため、
    gate はこれとは別に、値をカンマで区切って両方の名前を含むかを調べる**追加の fail-closed の検査**を持つ（下の
    「fail-closed の維持」。この検査は gate を失敗にするだけで、外す provider を増やさない）。残る provider は従来どおり「実行して通ったときだけ成功」（skip を認めるのは fork の PR と
    `skip-branch-prefixes` の一致だけ。接頭辞の一致は残る provider の数で数える）
  - fail-closed の維持:
    - 両方を外す値（カンマで区切った名前に codex と antigravity の両方を含む。順序・前後の空白・大文字・小文字を問わない）は
      受け付けず、gate を失敗にして理由を出す（どちらの provider も外さずに走らせる。fork の PR・接頭辞の一致でも失敗にする）
    - 名前 1 つと一致しない値（誤記・未知の名前・`local-llm`・空白やカンマを含む値など）では何も外さず、gate が警告を
      出す（値は出さない）。両方の provider を従来どおり判定する
    - 外した provider がレビューを実行していた（`reviewed` が `true`）とき、ジョブ結果が success・skipped 以外のときは、
      判定不能として gate を失敗にする
  - local-llm はこの変数の対象にしない（止めるのは既存の `AI_REVIEW_LOCAL_LLM=off`）。外部レビュアーが残る条件にも数えない
- 運用の条件: provider の枠切れ・障害のときだけ、オーナーが org の変数で一時的に外し、回復したら変数を消す
- 根拠（2026-12-11 オーナー決定）: antigravity の週の枠が残り 19%（回復まで約 1.5 日）で、尽きると antigravity の
  `review` が失敗し、multi を使う全 repo の gate が落ちる。ユーザーは「codex など他の model でも対応できるように」と、
  どちらの provider にも使える形を承認した
- 補償策: 外している間も、残る 1 つの外部レビュアー（codex か antigravity）は必須のまま（実行して通ったときだけ gate が
  成功する）。local-llm（止めるモード）は従来どおり判定に入る。変数の値は run の作成時のもので、消した後に作られた run
  から両方の判定に戻る
- repo の同名の変数による上書き（設定できるのは repo の admin）: `AI_REVIEW_LOCAL_LLM` と同じく受容する。repo の admin は
  呼び出し側の wrapper（`with:`）・ruleset・必須チェックをもともと変えられ、上書きで新しく増える権限はない。行使できる
  主体は対象リポジトリへ push できる主体の中にとどまり、fork の PR・外部者には広がらない（GitHub の repo の権限では
  admin は write を含み、ブランチへの push と PR の作成は常にできる。ruleset が main への直接の push を禁じていても、
  admin は ruleset 自体を変えられる。Actions 変数を設定できるのは admin だけで、write・maintain では設定できない）
- **残留リスク**: 外している間は、外した provider だけが見つける P0/P1 がマージ候補まで届く。repo の admin は repo の変数で
  自分の repo の provider を 1 つ外せる。これを承知のうえで受容している
- 受容範囲外: 両方の provider を外す（同時に外す・外部レビュアーを 0 にする）変更、名前 1 つと一致しない値（誤記・未知の
  名前を含む）で何かを外す変更、変数以外の条件（入力・ブランチ・actor・ラベルなど）で provider を外す変更、外した provider
  がレビューを実行したのに通す変更、fork の PR・外部者へ行使できる主体を広げる変更、`enabled: false` を上の構成（local-llm
  の構成と、codex・antigravity の `fixed-home-dir: true`）以外へ広げる変更、local-llm を外部レビュアーとして数える変更

### ブロック対象の priority の変数の受容済み残留リスク（2026-12-21 オーナー決定）

ai-review が `review` ジョブを失敗させる（ブロック対象の）priority を、org の Actions 変数で**全 provider 共通**に、または
**provider ごと**に変えられるようにする。下げられるのは変数だけで、P0 は外せない。

本節と `AGENTS.md` の「リポジトリ固有の観点」の対応する項目（本節に対応する新しい項目と、local-llm の項の受容範囲外の
例外）は同じ docs の PR で入れ、マージしてからコードの PR を出す（2026-12-21 のオーナーの指示で、docs とコードの 2 本に
分ける。docs の PR は受容の新設に当たるため、マージはオーナーが判断する）。コードの PR がマージされるまでは変数を読まず、
この改訂で新しく通るようになるケースは無い。

- 受容する設計（2026-12-21 オーナー決定）:
  - 変数は次の 4 つ（org の Actions 変数。repo の同名の変数による上書きを含む。値は run の作成時のもの）

    | 変数 | 対象 |
    |---|---|
    | `AI_REVIEW_BLOCK_PRIORITIES` | 全 provider 共通 |
    | `AI_REVIEW_CODEX_BLOCK_PRIORITIES` | codex |
    | `AI_REVIEW_ANTIGRAVITY_BLOCK_PRIORITIES` | antigravity |
    | `AI_REVIEW_LOCAL_LLM_BLOCK_PRIORITIES` | local-llm |

  - 優先順は **provider の変数 > 共通の変数 > 入力 `block-priorities`（既定 `P0,P1`）**。値が空の変数は（式では未設定と
    区別できないため）無いものとして次の段へ進む
  - provider の変数を使うのは、解決済みの `reviewer-id` と provider の組が multi の構成と同じときだけ（`reviewer-id` が
    `codex` かつ provider が `codex` → `AI_REVIEW_CODEX_BLOCK_PRIORITIES`、`antigravity` かつ `antigravity` →
    `AI_REVIEW_ANTIGRAVITY_BLOCK_PRIORITIES`、`local-llm` かつ `openai-compatible` → `AI_REVIEW_LOCAL_LLM_BLOCK_PRIORITIES`）。
    それ以外の `reviewer-id`（組が合わないときを含む）は共通の変数だけを使う。`reviewer-id` は呼び出し側の入力なので、
    ほかの provider の構成で `reviewer-id` を変えて、その provider 用の変数を借りる経路を作らないため
  - 値の形は P0〜P3 のカンマ区切り（前後の空白と空の区切りは無視する）。**P0 は必ず含める**。P1〜P3 は自由に外せる・
    足せる（例 `P0`、`P0,P2`）。空白やカンマだけの値・P0 を含まない値・P0〜P3 以外を含む値は fail-closed で拒否する
    （既定の集合や次の段へ倒さない）。「全く止めない」はこの変数ではできない（参考モード `AI_REVIEW_LOCAL_LLM_MODE=advisory`
    と provider の一時無効化 `AI_REVIEW_DISABLED_PROVIDERS` の役目）
  - **下げられるのは変数だけ**。入力 `block-priorities` の検査（P0・P1 は必須、足せるのは P2/P3 だけ）は変えず、変数が
    勝つときも入力は検査する。変数は `ai-review.yml` が自分で読み、`ai-review-multi.yml` は変数を組んで入力として渡さない
    （入力で P1 を外せる経路を作らない）。そのため、変数は single・per-provider のテンプレートの直接の呼び出しにも効く
  - 検査は `ai-review.yml` の `preflight`（`skip-branch-prefixes` の skip の判定より前）と、`review` の「Gate on blocking
    findings」の両方で同じ内容で行う。誤った値はレビューを走らせる前に `preflight` で失敗させる
  - 実際に使った集合と出どころ（変数名、または入力）を、ログ・Summary・PR の総括に出す（P0〜P3・カンマと、固定の変数名・
    「入力」以外は出さない）
  - `ai-review-multi.yml` の gate（`needs`・待ちの step・状態マーカーの読み方）、参考モード、停止スイッチ
    `AI_REVIEW_LOCAL_LLM`、プロンプトの priority の定義は変えない。local-llm の状態マーカーの `blocking` は local-llm の
    基準で数えた数なので、止めるモードの gate の判定も local-llm の基準に従う
- 誤った値のとき: 共通・codex・antigravity の変数の誤りは、codex・antigravity の `preflight` を失敗させ、multi を使う
  全 repo の gate が落ちる（fail-closed。既存のモデルの変数と同じ）。local-llm の変数の誤り（local-llm の変数が無いときの
  共通の変数の誤りを含む）は local-llm の `preflight` を失敗させ、止めるモードの gate は待ちの上限で「未実施」として通す
  （既存の `AI_REVIEW_LOCAL_LLM_MODEL` の誤りと同じ）
- 変数は入力より優先されるため、入力で P2 を足している repo（local-server の `P0,P1,P2` など）も、変数があればその値に
  なる（例: 共通の変数を `P0,P1` にすると、その repo も P2 では止まらない）
- 根拠（2026-12-21 のユーザーの指示）: local-llm（Qwen4）が「止めるほどではない P1」を出して gate が落ち、マージできない
  PR がある（2026-12-11 の判定でも、local-llm の候補のモデルが出した P0・P1 の 18 件は、どれも止めるほどの重さでは
  なかった）。local-llm の P1 で止めない形にし、全 provider 共通と provider ごとに止める priority を調整できるようにする
- 変数を変えられる主体: org の変数は org のオーナー、repo の変数は repo の admin。repo の同名の変数による上書きは、
  `AI_REVIEW_LOCAL_LLM` と同じ根拠で受容する（repo の admin は呼び出し側の wrapper・ruleset・必須チェックをもともと
  変えられ、上書きで新しく増える権限はない。行使できる主体は対象リポジトリへ push できる主体の中にとどまり、fork の
  PR・外部者には広がらない）
- 補償策: P0 は常にブロック対象。入力では P1 を外せない。ブロック対象から外した priority の指摘も、PR のコメント
  （codex・antigravity はインラインのスレッド、local-llm はまとめ）に残り、人とエージェントが読める
- 既知の制限: codex・antigravity の指摘はインラインのスレッドになるため、ブロック対象から外した priority の指摘でも、
  スレッドの全解決をマージの条件にしている repo（local-server など）では、スレッドを解決するまでマージできない
  （local-llm は `inline-comments: false` なので関係しない）
- **残留リスク**: ブロック対象から外した priority（P1〜P3）の指摘では `review` も gate も止まらず、その指摘だけを
  理由にマージを止めることはない。repo の admin は repo の変数で自分の repo の基準を P0 まで下げられる。これを承知の
  うえで受容している
- 受容範囲外: P0 を外せるようにする変更、空白やカンマだけ・P0 を含まない・不正な値を通す（既定の集合や次の段へ倒すことを含む。
  空文字列の変数を無いものとして次の段へ進むのは上のとおり受容の範囲内）変更、
  入力 `block-priorities` で P1 を外せるようにする変更、multi などで変数を組んで入力として渡す変更、変数以外の条件
  （入力・ブランチ・actor・ラベルなど）で基準を下げる変更、`reviewer-id` と provider の組が上と合わない構成に provider の
  変数を効かせる変更、`preflight` の検査を外す変更、fork の PR・外部者へ行使できる主体を広げる変更

### actor 判定（`collaborators-only`）の導入（2026-10-14 オーナー判断）

org 所有の public リポジトリでは、org メンバーは head ブランチへの write 権限が無くても PR を
作成できる（base permission が `read` でも same-repo PR が成立する）。資格情報・quota を使う
review ジョブが write 権限の無いイベント発生者で動くのを防ぐため、`preflight` の先頭で
`github.actor` の権限を権限 API で確認し、write 以上でなければ**失敗**させる（skip ではない）。

- 判定単位は PR 作成者ではなくイベント発生者（`github.actor`）である。write 未満のユーザーが作った PR でも、
  collaborator の push / close→reopen / Update branch で actor が collaborator になれば review は実行される
  （head のコミットは write 保持者が push したもので、影響は主に quota）。イベント発生者が write 未満なら実行しない
- 判定は権限 API の legacy `permission` が `admin` / `write` のときだけ通す（maintain は write に写るため通る。
  triage・read ベースの custom role は拒否）
- マージを止めるには、`<job> / preflight` を required status check に登録する必要がある。
  失敗時の `review` / `post_feedback` は skipped で、skipped は required check を満たすため、
  preflight を required にしない構成ではマージは止まらない
- 判定は `skip-branch-prefixes` と資格情報の有効化判定より前に行う。そのため接頭辞に一致する
  ブランチでも green skip にならず、資格情報未設定の利用側でも非該当 actor のイベントでは
  `preflight` が赤になる
- `dependabot[bot]` を既定で許可する理由: Dependabot のコマンド（`@dependabot recreate` 等）は
  write 権限が無いと実行できず、`dependabot[bot]` のイベントを任意に起こせるのは実質 collaborator と
  Dependabot 自身の定期実行に限られる。許可しないと依存更新 PR のレビューが失われるため
- `github.actor` は最初にイベントを起こしたユーザーで、re-run しても変わらない（write 未満の actor が
  起こしたイベントは、collaborator が re-run しても通らない）。write 以上の collaborator が追加 push するか close→reopen して
  再判定させる
- `collaborators-only: false` / `allowed-bot-actors` の変更は wrapper で明示した場合だけ有効になる
  （wrapper を書き換えられる主体は元々 run ステップを足せるため、境界の後退にはならない）
- fork PR は従来どおり対象外（`preflight` の `if`）

### その他の注意

- 認証情報（`auth.json` / `.credentials.json` / `oauth_creds.json` 等）はパスワード同等。
  コミット・ログ・チケットへ貼らない
- agentic provider の実行は各サービスのプラン・API のレート枠/quota を消費する
- gate を required status check にするかは呼び出し側の branch protection 設定次第。
  資格情報未設定時はジョブが skip されるため、required 化する場合は skip との両立を
  呼び出し側で設計すること
- レビューはセキュリティ境界ではない。最終判断は人間レビューが担う

### トラブルシューティング

| 症状 | 原因 | 対処 |
|---|---|---|
| review ジョブが `skipped`（PR コメントも出ない） | 資格情報未設定、または fork からの PR。`preflight` 失敗による連鎖 skip（actor 判定等）の場合は次行を参照 | 「セットアップ」3 で variable/secret を設定する。fork PR は仕様上実行しない |
| `preflight` が「write 以上の権限を持たない」で失敗 | write 未満のユーザー、または `allowed-bot-actors` にない bot が起こしたイベント | write 以上の collaborator が追加 push するか close→reopen する（re-run では actor が変わらず通らない）。bot を恒常的に許可するなら `allowed-bot-actors` に追加する |
| ジョブが `Waiting for a runner` のまま進まない | runner が未登録・runner group 未許可、または既定の用途ラベル（`codex` / `claude` / `gemini` / `antigravity`）を持つ runner が無い。`preflight` / `post_feedback` / multi の gate（private）なら `gha-light`、API provider の review（private）なら `gha-pool` を持つ runner が無い。ワークフロー制限付きのグループのランナーなら、gate のために `ai-review-multi.yml` の行も要る | runner group 設定を確認し、runner にラベルを追加するか `runner` / `post-feedback-runner` / `gate-runner` 入力で既存ラベルを指定する（`docs/self-hosted-runner.md`） |
| `sudo -n true` の fail-closed 検証で失敗する | ジョブ実行ユーザーが passwordless sudo を持っている | runner のジョブユーザーを sudoers から外す |
| `bwrap: No permissions to create a new namespace`（codex のみ） | unprivileged user namespace が禁止されている | seccomp / AppArmor プロファイルで userns 作成を許可する |
| CLI インストールに失敗する | runner から `registry.npmjs.org` へ到達できない | runner のネットワーク・プロキシ設定を確認する |
| `FatalUntrustedWorkspaceError`（gemini） | 通常は本 workflow が `GEMINI_CLI_TRUST_WORKSPACE=true` を設定済みで回避される | 自前 wrapper で環境変数を上書きしていないか確認する |
| `Verify gemini system policy directory is empty` で失敗する | runner の `/etc/gemini-cli/policies/` に `.toml` が置かれている（`--admin-policy` が無視されるため fail-closed で中止）、または同ディレクトリを読み取れない | 標準システムポリシーディレクトリから撤去する・権限を直す（`docs/self-hosted-runner.md`） |
| API provider で `404 model not found` | `model` の指定ミス、またはサーバーにモデル未登録 | Actions variable の `model` 値とサーバー側の登録名を確認する |
| API provider で schema エラー | サーバーが `json_schema` strict に未対応 | `api-response-format` を `json_object` / `none` へ下げる |
| `review_completed: false`（指摘が処理上限超過） | 指摘が 200 件を超えた（一部だけを完了扱いで投稿すると欠落するため未完了にする） | PR を分割する、または生成ファイル等の指摘が集中する原因を差分から外す |
| `review_completed: false`（差分超過） | `max-diff-bytes` 超過（API provider） | `max-diff-bytes` を引き上げる、または PR を分割する |
| preflight が「api-base-url が … 許可リストに含まれていません」で失敗する | `api-base-url` が Actions variable `AI_REVIEW_API_BASE_URLS` のどの値とも完全一致しない（末尾 `/` の有無も区別する） | 許可リストへ同じ文字列を登録する |
| review ジョブが「home-dir … が runner 上に存在しません」で失敗する | `*_HOME_DIR` 変数のパス、または `fixed-home-dir: true` の決まったパス（`/opt/codex` / `/opt/gemini` / `/opt/antigravity`）が runner（コンテナ内）に無い | runner のマウント設定を確認する（`docs/self-hosted-runner.md`） |
| preflight が「決まったパスがありません」「fixed-home-dir: true に対応していません」で失敗する | 決まったパスを持たない provider（claude・grok）、または `auth: api-key` に `fixed-home-dir: true` を指定した | `fixed-home-dir` を外す（claude は変数 `CLAUDE_HOME_DIR` を設定してもよい） |
| preflight が「enabled: false は openai-compatible の設定ファイル方式（fixed-home-dir: true）かつ inline-comments: false、または codex・antigravity の fixed-home-dir: true でだけ使えます」で失敗する | local-llm の構成・codex・antigravity の `fixed-home-dir: true` 以外で `enabled: false` を渡した | `enabled` を外す（レビューを止められるのは local-llm の構成と、codex・antigravity の `fixed-home-dir: true` だけ） |
| ai-review-gate が「AI_REVIEW_DISABLED_PROVIDERS が codex と antigravity の両方を外そうとしています」で失敗する | 変数に両方の名前を入れた | 変数を消すか、外す名前を 1 つにする（その後に作られた run から効く） |
| ai-review-gate が「AI_REVIEW_DISABLED_PROVIDERS に、codex・antigravity のどちらか 1 つの名前以外の値が入っています」と警告する | 変数の値が名前 1 つと一致しない（誤記・前後の空白・カンマなど） | 何も外していない。外すなら値を `codex` か `antigravity` だけにする |
| preflight が「設定ファイル方式）は … と併用できません」「model input が必須です」で失敗する | openai-compatible の `fixed-home-dir: true` に `api-base-url`・Actions variable `AI_REVIEW_API_BASE_URLS`・secret `API_KEY`・`auth` の明示を混ぜた、または `model` が空 | 混ぜた方を外す（variable は利用側 repo・org の設定も見る）。`model` を渡す |
| preflight が「inline-comments: false は … 設定ファイル方式でだけ使えます」で失敗する | 設定ファイル方式でない呼び出しで `inline-comments: false` にした | `true`（既定）に戻す |
| review ジョブが「（ランナー内の設定ファイル。skip せずレビューを中止します）」で失敗する | `/opt/llm` が無い・`ro` の mount でない・書ける、`llm.json` が無い・権限が緩い（group / other）・書ける・形式違い（`base_url`・`api_key` の検査）、または `jq` / `findmnt` が無い | 「openai-compatible の設定ファイル方式」と `docs/self-hosted-runner.md` に合わせてランナーを直す |
| review ジョブが「home-dir が PR の作業ディレクトリまたはジョブ一時領域の内側を指しています」で失敗する | `*_HOME_DIR` 変数が `$GITHUB_WORKSPACE` / `$RUNNER_TEMP` 配下（symlink 解決後）を指している | runner のマウント先（例 `/opt/codex-home`）へ変更する |
| review ジョブが「antigravity-oauth-token が home-dir に無いか読めません」で失敗する | `/opt/antigravity` が mount されていない、またはランナーで `agy` にログインしていない | `docs/self-hosted-runner.md` の antigravity の節でログインし、mount を確かめる |
| `Install Antigravity CLI` が「pclmulqdq がありません」で失敗する | x86_64 の VM の CPU モデルが `pclmulqdq` を出していない（QEMU の `x86-64-v3` など） | VM の CPU モデルに `pclmulqdq` を足す（`docs/self-hosted-runner.md`） |
| `Install Antigravity CLI` が「sha512 の表にありません」「sha512 が表の値と一致しません」で失敗する | 表に無い `cli-version`、または取得した tarball が記録した値と違う | 版を上げるときは workflow の表に版・取得先・sha512 を足す。一致しないときは展開しない（配布元の差し替え・転送中の破損） |
| antigravity で「エラー応答を返しました: status=…」 | `agy` が `SUCCESS` 以外で終わった（未ログイン・認証切れ・quota・拒否など）、または `structured_output` が無い | `error` の要約を見る。認証切れはランナーでログインし直す |
| `Not logged in`（agentic provider） | home-dir の認証切れ | `docs/self-hosted-runner.md` の該当 provider の再ログイン手順を実施する |
