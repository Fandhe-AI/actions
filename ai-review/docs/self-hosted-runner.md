# self-hosted runner 構築（ai-review）

`ai-review` の agentic provider（`codex` / `claude` / `gemini` / `antigravity`）と、`openai-compatible`
provider を local LLM に向ける構成で使う self-hosted runner の構築手順。全体像・provider 別
の要点・local LLM への接続（multi 用はランナー内の設定ファイル方式、直接の呼び出しは variable 方式）を
扱う。**IP アドレス・実ホスト名・トークン・メールアドレスは
記載しない**（ホスト名は `<llm-node>` 等のプレースホルダで表す）。

## 全体像

Proxmox VM 上の Docker コンテナ型永続 runner（`myoung34/github-runner:ubuntu-noble` ベース）
を前提とする。ホストへ直接インストールする構成でも要件（sudo なし・home-dir 等）は同じ。

- **汎用プール**: root・sudo あり、ラベル例 `fandhe-server/self-hosted`。通常の CI ジョブ用。
  private リポジトリの API provider の review の既定 runner はプール用ラベル `gha-pool` で選ぶので、
  汎用プールのランナーに `gha-pool` を付ける（付いたランナーが 1 台も無いと、そのジョブは割り当て先が
  なく待ち続ける）
- **軽量ランナー**: 資格情報を持たない・非 root・sudo なし・`docker.sock` を mount しない、ラベル
  `gha-light`。private リポジトリの `preflight` / `post_feedback` と multi の `ai-review-gate` の既定
  runner（これらは資格情報に触れず、PR のコードを checkout・実行しない）。付いたランナーが 1 台も無いと、
  これらのジョブは割り当て先がなく待ち続ける。ワークフロー制限付きのグループに置くなら、`ai-review.yml` と
  `ai-review-multi.yml` の行が要る（[README](../README.md)「ランナーグループのワークフロー制限との照合」）
- **AI レビュー専用プール**: 非 root（uid 1001 等）・sudo 完全剥奪、`NO_DEFAULT_LABELS=true`
  で `self-hosted` ラベルを付けない、ラベル例 `fandhe-server,no-sudo,codex`。**この専用プール
  に他ジョブを混ぜない**（ai-review が読み取り専用を前提にしているため、他ジョブの副作用で
  作業ツリー・環境が汚染される経路を避ける）

## 共通要件

- ジョブ実行ユーザーは非 root・sudo 無し。Dockerfile で `deluser runner sudo` +
  sudoers 該当行の削除を行い、ビルド時に `sudo -n true` が失敗することを検証する
- `docker.sock` をコンテナへ mount しない
- runner group は信頼できるリポジトリに限定する
- ラベル: ai-review の `runner` 既定値は provider 名と同名ラベル（`codex` / `claude` /
  `gemini` / `antigravity`）なので、専用プールの `RUNNER_LABELS` に `claude` / `gemini` を追加するか、
  wrapper 側で `runner: no-sudo` のように共通ラベルを明示的に渡す

## 決まったパス（multi 用）

`ai-review-multi.yml`（利用側が 1 つ呼ぶだけで複数 provider がレビューする構成）は、各 provider を
`fixed-home-dir: true` で呼ぶ。このとき資格情報は Actions variable ではなく、ランナーのコンテナ内の
**決まったパス**から読む（パスは `ai-review.yml` に固定で書かれ、呼び出し側からは変えられない）。

| provider | ランナーのラベル | コンテナ内の決まったパス | 中身 |
| --- | --- | --- | --- |
| `codex` | `codex` | `/opt/codex` | ログイン済みの `CODEX_HOME`（`auth.json` 等） |
| `gemini` | `gemini` | `/opt/gemini` | ログイン済みの `GEMINI_CLI_HOME`（配下に `.gemini/`） |
| `antigravity` | `antigravity` | `/opt/antigravity` | `agy` の `HOME` として使うログイン済みディレクトリ（`.gemini/antigravity-cli/antigravity-oauth-token` 等）。**読み取り専用**で mount する |
| `openai-compatible`（multi の local-llm） | `llm` | `/opt/llm` | 接続先とキーの設定ファイル `llm.json`。**読み取り専用**で mount する（下の「local LLM（設定ファイル方式。multi 用）」） |

- ホスト側のログイン済みディレクトリを、コンテナ内の上記のパスへ mount する。codex・gemini は **rw**、
  antigravity は **ro**（権限・ログイン手順は下の provider 別の節と同じ。ディレクトリ `700`、認証ファイル
  `600`、所有者はジョブユーザー）
- **1 ランナー 1 provider**: 1 つのランナー（コンテナ）には 1 つの provider の資格情報だけを mount し、
  ラベルもその provider 名にする（資格情報が漏れたときの範囲をその provider に限るため）
- antigravity は Actions variable を持たず、`fixed-home-dir: true` のときだけ決まったパスで動く
- openai-compatible は `fixed-home-dir: true` のとき設定ファイル方式になり、Actions variable・secret を使わない
  （与えられていると `preflight` が失敗する）
- `fixed-home-dir: true` で呼ぶとき、Actions variable（`CODEX_HOME_DIR` / `GEMINI_HOME_DIR`）が設定されて
  いれば variable のパスが優先される（multi が呼ぶ codex も同じ。multi は gemini を呼ばない）。決まったパスで運用する場合は、variable の値も決まったパスと同じにするか、
  未設定にする
- 決まったパスがランナーに無いと、その provider の `review` ジョブは skip せず失敗する。multi に provider を
  足す前に、その provider のランナーを揃える（順番は [`../README.md`](../README.md)「複数モデルでの同時
  レビュー」）
- ランナーグループのワークフロー制限を使う場合、`review` ジョブを直接定義している `ai-review.yml` の行が
  照合の対象になる（入れ子の呼び出しでの ref の扱いは [`../README.md`](../README.md)「ランナーグループの
  ワークフロー制限との照合」）

## provider 別

### codex

bubblewrap による read-only sandbox のため **unprivileged user namespace** が必要。
`--privileged` は使わず、以下を同時に適用する:

- **カスタム seccomp プロファイル**: moby の既定プロファイルから `clone` / `clone3` /
  `mount` / `pivot_root` / `setns` / `umount` / `umount2` / `unshare` を、`CAP_SYS_ADMIN`
  条件付き許可から無条件 allow へ変更する
- **named AppArmor プロファイル**: `/etc/apparmor.d/` へ配置し、
  `systemctl reload apparmor.service` で反映する

**CODEX_HOME**: ホスト側ディレクトリ（例 `/opt/codex-home`、パーミッション `700`、所有者
runner のジョブユーザー uid）をコンテナへ **rw** mount する（refresh token 更新のため）。
workflow は `codex exec --ephemeral`・`history.persistence="none"` で実行するため、新しいレビューの
セッションの記録（`sessions/`・`thread_history_*.sqlite`）と入力の履歴（`history.jsonl`）はここに
増えない。これより前の実行で残った分は消えないため、必要ならランナーを止めた状態で消す
（`auth.json` は消さない）。

```bash
CODEX_HOME=<dir> codex login --device-auth
chmod 600 <dir>/auth.json
```

Actions variable `CODEX_HOME_DIR` にはコンテナ内のパスを設定する（multi から呼ぶ構成では、コンテナ内の
決まったパス `/opt/codex` へ mount すれば variable は不要。「決まったパス（multi 用）」）。

アカウント切替はスクリプト化する（Runner.Worker が実行中でないことを確認 → 旧 `auth.json`
退避 → `--device-auth` で再認証 → 検証 → 失敗時ロールバック、の順）。**同一 `auth.json` を
複数コンテナで rw 共有すると refresh 競合の残留リスクがある**点に留意する。

### claude

userns 不要（Bash ツールを使わないため sandbox 自体が不要）。

- **home-dir 方式**: `CLAUDE_CONFIG_DIR` 用ディレクトリ（例 `/opt/claude-home`、`700`）を
  用意し、`CLAUDE_CONFIG_DIR=/opt/claude-home claude` を対話起動して `/login` で認証する。
  `.credentials.json` は `600` にする。Actions variable `CLAUDE_HOME_DIR` にコンテナ内パスを
  設定する
- **代替（API_KEY 方式）**: `claude setup-token` で発行した長期 OAuth トークン
  （`sk-ant-oat…`、Pro/Max 等のサブスクリプション枠で動作）を secret `API_KEY` に渡す、
  または通常の Anthropic API キーを渡す。この場合、runner 側でホームディレクトリの用意は
  不要

### gemini

userns 不要。

- **home-dir 方式**: `GEMINI_CLI_HOME`（例 `/opt/gemini-home`。配下に `.gemini/` が作られる）
  を用意し、`GEMINI_CLI_HOME=/opt/gemini-home gemini` を対話起動して Google ログインする
  （`oauth_creds.json` が生成される。`settings.json` に認証種別も保存される）。
  `history/` `tmp/` を書き込むため rw mount する。Actions variable `GEMINI_HOME_DIR` に
  コンテナ内パスを設定する（`fixed-home-dir: true` で直接呼ぶ構成では、コンテナ内の決まったパス
  `/opt/gemini` へ mount すれば variable は不要。`ai-review-multi.yml` は 2026-12-06 から gemini を呼ばず、
  antigravity を呼ぶ）
- **`/etc/gemini-cli/policies/` に `.toml` を置かない**。置くと workflow の
  `--admin-policy`（読み取り系以外を全拒否する補助ポリシー）が無視される（gemini-cli の
  仕様）。workflow は実行前に同ディレクトリを検査し、`.toml` が存在する・内容を確認できない
  （読み取り不可等）場合はレビューを中止する（fail-closed）
- ホーム側 `.gemini/GEMINI.md`（グローバルメモリ）を置かない
- gemini CLI にはセッション履歴を残さないオプションが無く、home-dir 方式では実行のたびに
  `.gemini/history/`・`.gemini/tmp/`・`projects.json` が蓄積する（ディスク消費に加え、将来
  CLI が履歴を次回実行のコンテキストへ使う変更が入った場合の PR 間汚染の芽になる）。
  ホスト側で定期的に削除する（例: systemd timer / cron で
  `find /opt/gemini-home/.gemini/history /opt/gemini-home/.gemini/tmp -mindepth 1 -mtime +1 -delete`）。
  `oauth_creds.json`・`settings.json` は消さないこと
- **API_KEY 方式**なら runner 側の準備は不要

### antigravity

Antigravity CLI（`agy`）を個人のサブスク（Google AI Pro / Ultra）のログインで動かす。userns 不要
（`command(*)` を拒否してシェルを使わせないため、sandbox を要らない構成にしている）。調査・試験の記録は
[`antigravity-cli.md`](antigravity-cli.md)。

- **CPU（x86_64）**: x86_64 版の `agy`（1.5.25）は CPU の **`pclmulqdq`** を必須とし、無いと
  `Illegal instruction` で起動しない。QEMU の CPU モデル `x86-64-v3` は `pclmulqdq` を含まないので、
  ランナーの VM の CPU モデルに `pclmulqdq` を足す（例: Proxmox VE のカスタム CPU モデルで `x86-64-v3` と
  同じ命令に `+pclmulqdq` を足す。CPU type `host` でも出るが、ライブマイグレーションできなくなる）。
  変えたら VM をコールドブートし、コンテナ内で `grep -qw pclmulqdq /proc/cpuinfo` が成功することを確かめる。
  workflow も導入の前に同じ確認をして、無ければ失敗にする。arm64 版には要件の記載が無い
- **CLI**: ランナーに入れる必要は無い（workflow がジョブごとに版付きの tarball を
  `storage.googleapis.com` から取得し、sha512 を照合して `$RUNNER_TEMP` に置く）。ログインのためだけに
  ホスト側・使い捨てのコンテナで `agy` を使う場合も、[`antigravity-cli.md`](antigravity-cli.md) の手順書の
  手順 2（版の固定と sha512 の照合）で入れる（`install.sh`・`agy install` は使わない）
- **ログイン**: `agy` は置き場所を `HOME` でしか変えられない（`GEMINI_CLI_HOME`・`XDG_*` は効かない）。
  ホスト側のディレクトリ（例 `/opt/antigravity-home`、`700`、所有者はジョブユーザーの uid）を
  使い捨てのコンテナの `HOME` に mount し、ジョブユーザーと同じ uid で `agy` を起動して **Google OAuth** を
  選ぶ。表示された URL を別の端末のブラウザで開き、表示されたコードを貼り付ける。**最初のプロンプトを
  送る前に** `/config` で **Enable Telemetry をオフ**にする（オフを確かめられなければ使わない）。
  `GEMINI_API_KEY`・`GOOGLE_API_KEY`・`AGY_ADC_AUTH` は設定しない
- **できるファイル**: `.gemini/antigravity-cli/antigravity-oauth-token` と
  `.config/antigravity/credential-user-scope`（どちらも `600`）。パスワードと同じ扱いにし、中身を表示
  しない。workflow は `antigravity-oauth-token` が無い・読めないと skip せず失敗する（中身は読まない）
- **mount**: ランナーのコンテナの `/opt/antigravity` へ **読み取り専用（`:ro`）** で mount する（試験で、
  読み取り専用の `HOME` でもレビューが成功し、トークンの更新の失敗も見られなかった）。読み取り専用に
  すると会話・ログ・状態が次のジョブへ残らない。workflow は、`HOME` を含む mount の options に `ro` が無い
  （`findmnt` で確かめる。ランナーのイメージに `util-linux` の `findmnt` が要る）か、`HOME` か配下のどれかの
  ディレクトリ・ファイルが書き込めると失敗する（入れ子の rw の mount も含む）。ログインし直すときは
  ホスト側のディレクトリを書き込める使い捨てのコンテナで行う。1 つのログインを複数のコンテナで同時に
  使ったときの挙動は確かめていない（1 つのログインは 1 つのランナーで使う）
- **ホーム側に置かないもの**: `.gemini/config/hooks.json`・`.gemini/config/plugins/` の中身・
  `.gemini/config/mcp_config.json` の MCP サーバー（workflow はあれば失敗にする）。`.gemini/config/` の
  `skills/`・`rules/`・`agents/`、`.gemini/AGENTS.md`・`.gemini/GEMINI.md`、`.agents/` も置かない
  （指示としてレビューに入る）
- **ラベル**: `antigravity`（1 ランナー 1 provider。codex・gemini の資格情報と同じコンテナに置かない）
- **外向きの通信**: `storage.googleapis.com`（CLI の取得）と、`agy` が使う Google の API。Web 検索
  （`search_web`）は許可している

### API provider（grok / openai-compatible）

sudo 検証・ツール実行のいずれも無いため、汎用プール・GitHub ホステッドでも成立する。
ただし local LLM（`openai-compatible` を LAN 内のサーバーへ向ける場合）は、そのサーバーへ
到達できる LAN 内 runner が必要。local LLM の接続方式は 2 つある（multi の local-llm は設定ファイル方式、
直接の呼び出しは variable 方式）。次の 2 節で説明する。

## local LLM（設定ファイル方式。multi 用）

`ai-review-multi.yml` の local-llm ジョブ（`provider: openai-compatible`・`fixed-home-dir: true`・`runner: llm`）は、
接続先とキーを GitHub 側ではなく、ランナーのコンテナ内の `/opt/llm/llm.json` から読む（仕様は
[`../README.md`](../README.md)「openai-compatible の設定ファイル方式」）。`api-base-url` input・
Actions variable `AI_REVIEW_API_BASE_URLS`・secret `API_KEY` は使わず、与えられていると `preflight` が失敗する
（雛形の variable `LOCAL_LLM_BASE_URL` / `LOCAL_LLM_MODEL` は multi が参照しない）。利用側 repo の設定は要らず、ランナーの管理者が設定ファイルを置く。

### なぜゲートウェイ経由か

`base_url` には推論サーバー（vLLM 等）ではなく、**ゲートウェイ**（OpenAI 互換の入口）を指定する。

- 推論サーバーは認証を持たない。直接開けると、到達できる誰でも使え、誰がいつ使ったかも、使う量の
  上限も分からない。推論サーバーはゲートウェイからだけ届く構成にし、ランナーへ直接開けない
- ゲートウェイは**仮想キー**で利用者・用途を分ける。AI レビュー用の仮想キーを発行し、ランナーの
  `llm.json` に置く。要求のログと利用者ごとの上限はゲートウェイで持ち、キーの失効・差し替えも
  ゲートウェイ側で行う
- ランナーの設定ファイルに置くのは仮想キーだけ（推論サーバーの接続情報や、ゲートウェイが持つ外部サービスの
  キーは置かない）。漏れても使えるのはゲートウェイ経由の推論に限られ、ゲートウェイ側で失効できる

### ランナーの用意

- **ホスト側**: 設定ファイルを置くディレクトリ（例 `/opt/llm-home`、`700`、所有者はジョブユーザーの uid）に
  `llm.json` を置く（例 `400` / `600`、所有者はジョブユーザーの uid。group / other の権限があると失敗する）。
  キーはパスワードと同じ扱いにする。書き込みは、ジョブから切り離した使い捨てのコンテナなど、ランナーの
  管理者の手順で行い、キーをコマンドライン引数・環境変数・画面・ログに出さない

  ```json
  {"base_url": "http://<gateway>:<port>/v1", "api_key": "<キー>"}
  ```

  例の `http` は LAN 内のゲートウェイへの平文の通信で、仮想キーが平文で流れる。ゲートウェイを LAN 内に置き、
  届く範囲（送信元）を絞る前提の例外で、LAN の外のゲートウェイには `https` を使う

  `base_url` は `http(s)://host[:port][/path]`（userinfo・クエリ・フラグメント不可）、`api_key` は英数字と
  `. _ ~ + / = -` の 8〜512 文字
- **mount**: コンテナの `/opt/llm` へ**読み取り専用（`:ro`）**で mount する（workflow が `findmnt` で `ro` を
  確かめ、書けるときは失敗する）。mount するのはディレクトリで、ファイル単体ではない
- **ラベル**: `llm`（1 ランナー 1 provider。codex・antigravity の資格情報と同じコンテナに置かない）
- **有効化**: 設定ファイルの有無を skip の条件にしない（無ければ `review` が失敗する）ので、ランナーを登録することが
  有効化になる。設定ファイルを置いたランナーだけを `llm` ラベルで登録する。設定ファイルが無い・不正な
  ランナーが受けると、local-llm の `review` は失敗（赤）になるが、gate は「未実施」として通る（下の
  「gate との関係」）。つまり、設定ファイルが無くても gate は緑になり、有効になっているかは gate では分からない。
  `review` の結果（`ai-review / local-llm / review`）と上の確認で見る
- **コマンド**: コンテナに `jq` と `findmnt` が要る（無ければ `review` が失敗する）
- **外向きの通信**: `base_url` のゲートウェイへ到達できること。ゲートウェイ側でキーごとに利用者を分け、
  送信元を制限する
- 要求は再実行せず 1 回だけ、上限は既定で 1,680 秒（`min(timeout-minutes × 60 − 120, 1680)`。2026-12-08 に 840 秒から延長）。
  ゲートウェイ側の上限はそれより長くしておく（非ストリーミングの要求で、ヘッダーを受け取るまで待つ）
- **gate との関係**: 既定（止めるモード）では、local-llm の結果は multi の `ai-review-gate` の判定に入る。止めるのは、
  local-llm が最後までレビューして P0/P1 の指摘を出したときだけで、時間切れ・接続不可・未完了・失敗・取り消しなどは
  「未実施」として通る（local-llm は codex・antigravity と同時に始まり、gate は待ちの step の開始から最大 30 分待って読む。
  [`../README.md`](../README.md)「local-llm のモード」「local-llm の判定」）。org の Actions 変数 `AI_REVIEW_LOCAL_LLM_MODE` が
  `advisory`（参考モード）のときは判定に入らない（gate は待たず止めない）。`llm` のランナーが無い・埋まっていると `review` は
  割り当て待ちになるが、gate はそれに付き合わず上限で通る

確認（ランナーのコンテナ内。キーは表示しない）:

```bash
test -r /opt/llm/llm.json && echo ok
test -w /opt/llm || echo read-only            # 読み取り専用で mount されていること
findmnt -n -o OPTIONS --target /opt/llm        # ro を含むこと
jq -e '(.base_url | type) == "string" and (.api_key | type) == "string"' /opt/llm/llm.json >/dev/null && echo format-ok
```

## local LLM（直接の呼び出し。variable 方式）

`fixed-home-dir` を付けずに `ai-review.yml` を直接呼ぶ構成（テンプレート `ai-review.single.yml` /
`ai-review.per-provider.yml` の `local-llm`）で使う、従来の方式。接続先とモデルを Actions variable で渡す。
**`ai-review-multi.yml` はこの方式を使わない**（multi の local-llm は上の設定ファイル方式）。

vLLM は OpenAI 互換 `http://<llm-node>:8000/v1` を提供する（`--enable-auto-tool-choice` 等の
既存設定はそのままでよい。ai-review はツールを一切使わず `response_format: json_schema` を
送るだけで、vLLM は structured outputs（xgrammar）で `json_schema` に対応する）。

自作 gateway（local-llm-server）は `127.0.0.1:8080` bind のため runner からは到達できない。
以下のいずれかを選ぶ:

- vLLM を直接叩く（`api-base-url` に vLLM の endpoint を指定）
- gateway の bind を LAN 側へ変更する（この場合は API キー認証を有効化し、secret `API_KEY`
  で渡す）

到達性の確認:

```bash
curl -s http://<llm-node>:8000/v1/models
```

Actions variable `LOCAL_LLM_BASE_URL` / `LOCAL_LLM_MODEL` を設定する（テンプレート
`ai-review.single.yml` / `ai-review.per-provider.yml` の `local-llm` ジョブが参照する）。加えて
送信先の許可リスト `AI_REVIEW_API_BASE_URLS` に同じ URL を登録する（`api-base-url` との
完全一致が必要。未設定の間は skip、不一致は失敗。複数の LLM サーバーを使う場合はカンマ区切り）。

**モデル選定の目安**: コンテキスト長が長いものを推奨する（例: deepseek-v4-flash 系
384K、qwen3.6-35b-a3b 系 262K、minimax-m2.7 系 196K）。`max-diff-bytes` はコンテキスト長の
半分程度までを目安にする（1 トークン ≒ 3〜4 バイト）。推論モデルが出す `<think>` ブロックは
`normalize-output.mjs` が除去してから JSON を抽出する。

**注意**: vLLM 直下が無認証の場合、到達できる LAN 内の誰でも使える状態になる。必要に応じて
vLLM 側またはネットワーク側で制限すること（上のゲートウェイ経由にすると、仮想キーで利用者を分け、
ログと上限をゲートウェイで持てる）。

## 動作確認コマンド

```bash
# コンテナ内のジョブ実行ユーザーで:
sudo -n true                              # → 失敗すること（sudo なし）
bwrap --unshare-all --ro-bind / / true    # → 成功すること（codex のみ。userns 許可）

# 各 CLI の login status（home-dir 方式の場合）
CODEX_HOME=<dir> codex login status
CLAUDE_CONFIG_DIR=<dir> claude /status    # または CLI の対応するステータス確認手段
GEMINI_CLI_HOME=<dir> gemini /auth        # または CLI の対応するステータス確認手段

# antigravity（ランナーのコンテナ内。モデルは呼ばない。資格情報のファイルは中身を表示しない）
grep -qw pclmulqdq /proc/cpuinfo && echo ok    # x86_64 のみ
test -r /opt/antigravity/.gemini/antigravity-cli/antigravity-oauth-token && echo ok
test -w /opt/antigravity || echo read-only     # 読み取り専用で mount されていること
```

## 関連

- [`../README.md`](../README.md) — provider 一覧・セットアップ・Inputs
- [`runner-exception.md`](runner-exception.md) — public リポジトリでの runner 例外
- [`grok-cli.md`](grok-cli.md) — Grok Build CLI（`grok`）を CI で使うための調査と、人が試す手順書
- [`muse-code.md`](muse-code.md) — Muse Code（`muse`）を CI で使うための調査と、人が試す手順書
- [`antigravity-cli.md`](antigravity-cli.md) — Antigravity CLI（`agy`）を CI で使うための調査と、人が試す手順書
