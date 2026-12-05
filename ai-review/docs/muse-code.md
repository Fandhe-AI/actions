# Muse Code（`muse`）を CI で使うための調査（ai-review）

Meta の Muse Code（`muse`）を、サブスクのログインで ai-review の agentic provider として
非対話で動かすために必要なことを調べた記録と、人が 1 台で試す手順書。provider の実装は
後続の issue（#373）で、人が試すのは #372 で行う。**本書は調査の記録で、workflow・
スクリプト・既存の provider の挙動は変えない。**

- 確認日はすべて **2026-12-05**、CLI は **Muse Code 1.4.25（`1.4.25-R9361.1`）**。各記述の末尾の
  （S番号）は「[出典](#出典)」の番号。
- 「**未確認**」は、公式の文書・規約で確かめられなかった、または実機で確かめる必要がある点。
  推測では埋めない。一覧は「[未確認の点](#未確認の点)」にまとめた。
- 「使い捨てのコンテナでの検証」（S16）は、Mac の Docker Desktop（linux/arm64、AppArmor なし）の
  `ubuntu:24.04` で、非 root のユーザーで行った。**アカウントにはログインしていない・API キーも
  使っていない**ので、モデルとの通信を伴う挙動は確かめていない。ai-review VM（AppArmor
  あり）とは条件が違う。
- CLI の挙動は版で変わりうる。使うフラグは試す版の `muse --help`・`muse exec --help` で確かめる。

## 経緯と決定事項

- #371 で Grok Build CLI（`grok`）を調べた（[`grok-cli.md`](grok-cli.md)）が、grok はコーディングの
  性能が弱かったため、Muse Code に置き換える（2026-12-05 ユーザー判断。#370）。
- Muse Code はサブスクのログインで使い、**Contributor モード（入力が Meta のモデルの学習に使われる）は
  オフに固定する**。学習に使われる構成では使わない。オフを確かめられない場合は Muse Code を使わない
  （2026-12-05 ユーザー判断）。
- Standard の利用でも残る、規約違反の検知と、安全・セキュリティの仕組みの開発・評価・改善のための
  保存・処理（利用規約 §4.1・§4.4）は受け入れる（2026-12-05 ユーザー判断）。

## 前提

- 実行環境は ai-review の agentic provider と同じ: org のセルフホストの ai-review VM 上の
  Docker コンテナ型の永続ランナー。ジョブユーザーは非 root・sudo なし、`docker.sock` を
  mount しない、1 ランナー 1 provider（[`self-hosted-runner.md`](self-hosted-runner.md)）。
- 資格情報はランナーのコンテナ内の決まったパスに置く想定（本書の手順書は `XDG_CONFIG_HOME=/opt/muse`
  とし、`/opt/muse/muse/` に置く）。
- PR の内容によるプロンプトインジェクションでジョブが乗っ取られうる前提で、ツールを読み取りだけに
  絞りたい。

## 結論

| 調べたこと | 結論 |
| --- | --- |
| 版の固定と取得物の検証 | できる。版ごとの release manifest に OS・arch ごとの本体の URL と sha256 がある。本体の URL を直接取り、自前で記録した sha256 と照合する。照合した版付きの本体を直接呼べば、起動用スクリプトの自動更新は通らない（S13・S14・S16）。署名は見つからない（**未確認**） |
| 非対話の実行 | できる。`muse exec --prompt-file <file> --json` で JSONL のイベントを出し、最終回答は `run_terminal` のイベントの `text` にある。終了コードは 0 / 1 / 2 / 130 / 143（S4・S15・S16） |
| 出力の形の指定 | `--output-schema <FILE>` がある（meta の provider だけ。1.4.0 から）（S7・S15）。ai-review の schema で使えるかは**未確認** |
| ログイン | `muse login` はブラウザでコードを承認する方式（S15）。`META_API_KEY` があると常にそちらが優先されるので、ランナーでは設定しない（S2・S15） |
| 資格情報の場所 | `$XDG_CONFIG_HOME/muse/auth.json`（未設定なら `$HOME/.config/muse/auth.json`）（S16）。更新（refresh）・読み取り専用の mount・複数コンテナでの共有は**未確認** |
| Contributor モードのオフ | CLI 側は、設定ファイル・実行ごとのフラグと環境変数・管理者の policy ファイルで止める（S3・S6）。ただし、1.4.25 では policy ファイルが `valid` と表示されるのに、実行時には効いていないことを観測した（S16）。規約は Contributor / Standard を「アカウントの設定」としていて、文書の「コンピューターごとの設定」と食い違う（S6・S11）。**オフで送られたかは実機で確かめる（#372）。確かめられなければ使わない** |
| sandbox（bubblewrap） | 今回のコンテナでは、Docker の既定の seccomp だと名前空間を作れずに shell のコマンドが失敗した（実行はされない。fail closed）。codex と同じ seccomp の緩め方でも、`/proc` の mount で失敗した（S16）。ai-review VM での結果は**未確認**。ai-review では shell と書き込みのツールを止める前提で、読み取りのツールが sandbox なしで動くかを #372 で確かめる |
| サブスクでの CI 利用 | サブスクの資格情報は「coding harness の中でだけ使う」（§3.2）。`muse exec` は CLI そのものなのでこの範囲と読めるが、CI に API キーを案内する文書もある（S1・S2）。第三者のための利用の禁止（§10.1(i)）との関係は**未確認**（オーナー判断） |

## 導入（版の固定と取得物の検証）

公式の手順は `curl -fsSL https://dev.meta.ai/install.sh | bash`（S1）。取得して読んだ（実行はしていない）
中身は次のとおり（S13）。

1. `install.sh` は起動用スクリプト（`https://api.meta.ai/muse-launcher.sh`）を `~/.local/bin/muse` に
   置く。応答ヘッダーに sha256 があればそれと照合する（ヘッダーが無ければ照合しない）。
2. 起動用スクリプトは、channel（既定 `muse-stable`）の manifest
   `https://api.meta.ai/muse-code/channels/muse-stable` から版と release manifest の URL を得る。
   release manifest にある本体の URL・sha256・サイズで本体を取り、`muse-bin-<版>` として置く。
3. 起動用スクリプトは既定で 1 時間ごとに更新を確かめ、自分自身と本体を更新する。止めるのは
   `MUSE_NO_AUTO_UPDATE=1`（起動用スクリプトの環境変数）。

2026-12-05 の版と、release manifest の値（S14）:

| 項目 | 値 |
| --- | --- |
| 版 | `1.4.25-R9361.1` |
| release manifest | `https://lookaside.facebook.com/lookaside/muse/download/?channel=muse&version=1.4.25-R9361.1&file=manifest.json` |
| Linux x86_64 の本体 | `…&file=muse-x86-linux`、sha256 `c1b728fb9732503c5e1869e3ad2f2c9bdb5b2638fb4cf398d6e2c46aa6d8f94a`（manifest の値。取得はしていない） |
| Linux arm64 の本体 | `…&file=muse-aarch64-linux`、sha256 `8fe089115ef137879fca46986d55edf18d5d3ab9cfdb6441c67e9d1807b4108a`（取得して一致を確かめた（S16）） |

- 版の固定: 本体の URL は版を含むので、release manifest を経ずに直接取得できる（S14・S16）。
  古い版がいつまで取得できるかは**未確認**（版の文字列にビルド番号が入るため、過去の版の URL を
  推測で作れない）。
- 検証: manifest の sha256 は本体と同じ配布元にあり、起動用スクリプトの sha256 も同じ応答の
  ヘッダーなので、配布元が書き換えられた場合の検知にはならない（分かるのは転送中の破損まで）。
  署名ファイル・公開鍵は見つからなかった（**未確認**。無いものとして扱う）。
- 自動更新を止める: 起動用スクリプトを使わず、照合した `muse-bin-<版>` を直接呼ぶ。直接呼んだ
  本体を何度か動かしても、置き場所に新しいファイルは作られなかった（S16）。本体そのものに更新の
  仕組みが無いことは**未確認**。
- 実行の要件: Linux の sandbox は bubblewrap が動くことと、musl でないビルドが要る（S4・S5）。

後続の #373 への案: `curl | bash` は使わない。上の URL から本体を取り、固定値として actions 側（または
ランナーのイメージ）に持った sha256 と照合する（初回に取得した値を信じる方式）。版の更新は固定値の
更新で行う。

## ログイン情報

- ログイン: `muse login`（"Log in with your Meta account: approve a code in your browser."）。
  `META_API_KEY` は常にアカウントのログインより優先される（S15）。文書の優先順位は
  `META_API_KEY` → 保存したキー → 保存したブラウザのセッション（S2）。Meta Managed Account は
  ブラウザのログインを使えない（S2）。
- 文書は、CI ではブラウザが無いので `META_API_KEY` を使うよう案内している（S1・S2）。サブスクは
  「Muse Code の CLI でサインインしているときだけ」使え、API キーは従量課金になる（S6）。
  したがってランナーでは `META_API_KEY` を設定しない（設定があるとサブスクで動かない）。
- 置き場所: 資格情報が無い状態で `muse exec` を動かすと
  "missing meta credentials: run `muse login` or set META_API_KEY, or save credentials at
  `$HOME/.config/muse/auth.json`" と出て終了コード 1（S16）。設定ファイル `settings.json`・
  ワークスペースの信頼の記録 `trust.json` も同じディレクトリに置かれる（S3・S16）。
  `XDG_CONFIG_HOME` を変えると、このディレクトリが `$XDG_CONFIG_HOME/muse` になる（S4・S16）。
  実行の記録やログは `$XDG_DATA_HOME/muse`（未設定なら `~/.local/share/muse`）に置かれた（S16）。
- 保護: sandbox の中のコマンドは `~/.config/muse`（`XDG_CONFIG_HOME` の下も）を読めない・
  変えられない（1.4.10）。ファイルのツールも `auth.json`・`trust.json` を開かない（1.4.24）（S7）。
  sandbox が動いたコンテナで、sandbox の中から `trust.json` を読むと `Permission denied` だった（S16）。
- 更新（refresh）: 認証ファイルに更新用のトークンがあることは事前の調査で分かっているが、いつ
  更新されるか、書き込めない置き場所で更新が必要になったときの扱いは**未確認**。
- 共有: 規約は Meta Model API のキーを第三者と共有・譲渡しないとし、サブスクの資格情報にもこの
  制限が及ぶ（§3.1・§3.2）（S11）。同じ `auth.json` を複数のコンテナで同時に使ったときの更新の
  競合は**未確認**（codex と同じ型の残留リスク。[`self-hosted-runner.md`](self-hosted-runner.md) の
  codex の節）。確かめるまでは 1 つのログインを 1 つのコンテナで使う前提にする。
- ログアウト: `muse logout` は保存した資格情報を消す。環境の `META_API_KEY` は消さない（S2・S15）。
  サーバー側のセッションも失効させるかは**未確認**。

## Contributor モードをオフに固定する

### 文書と規約の記載

- サブスクの既定は Contributor モード。オンのときは、送った内容（プロンプト・コード・ファイル・
  文脈とモデルの応答）が Meta の将来のモデルの学習に使われる。オフにすると以後の内容は学習に
  使われない（S6・S8）。
- 文書: 設定は使っているコンピューターに保存される（コンピューターごとに変える）。新しい
  コンピューターでは**最初の対話のセッションがオンにする**。`muse exec` も保存した設定に従い、
  設定ファイルが無ければオフ、**設定ファイルがあっても値を保存したことが無ければオンになりうる**。
  CI では実行ごとに `--contributor-mode off` か `MUSE_CONTRIBUTOR_MODE=0` を付ける（両方あれば
  フラグが勝つ）（S6）。
- 設定ファイルでは `"contributor_mode_enabled": false`（S3）。
- 組織が管理された設定（managed configuration）で管理していると、Contributor モードはオフのままで、
  フラグと環境変数は効かない（S6）。
- 規約: サブスク（Coding Harness Subscription）は既定で Contributor のサービスを使っている扱いで、
  Standard にするには「アカウントの該当する設定」を変える。変更は以後にだけ効き、それまでに送った
  内容には Contributor の条件が残る（§3.3）。Contributor か Standard かは、サブスクではアカウントの
  設定で決まり、利用者は意図したほうを使っていることを確かめる責任を負う（前文の定義）（S11）。
  **文書の「コンピューターごとの設定」と規約の「アカウントの設定」が食い違う**。アカウント側に
  設定の画面があるかは**未確認**。
- Standard の内容は Meta のモデルの学習に使わない（§5.1）。一度 Contributor に送った内容は、その後
  Standard に送っても Contributor の内容になる（§6.1）。秘密のコードを Contributor に送っては
  ならない（§6.2）（S11）。
- Standard でも、規約違反の検知と、Meta の製品の安全・セキュリティの仕組みの開発・評価・改善の
  ための保存・処理は行われる（§4.1・§4.4）（S11）。これは受け入れる（決定事項）。
- 従量課金の Model API では、Contributor はモデル ID の違い（`muse-spark-1.3-contributor` など）で
  選ぶ（S8・S9）。Muse Code でも、Contributor モードがオンだとモデルの系統の `-contributor` の
  モデルへ送る（1.4.8）。オフにすると背景で動くリクエストも含めてオフになる（1.4.8）（S7）。

### 管理者の policy ファイル

`/etc/muse/enterprise-policy.json` に置くと、`muse config status --json` の `plane=policy` の
`system_file` が `valid` になった（S16）。`muse config validate --plane policy --file <path>` で
次の各項目が `user_overridable=false` と表示された（S15・S16）。

```json
{
  "schema_version": 1,
  "settings": {
    "capability_ceilings": { "contributor_mode_enabled": "force_off" }
  },
  "privacy": { "telemetry": "force_off" },
  "execution": {
    "allow_project_configuration": false,
    "allow_foreign_configuration": false,
    "allow_user_sandbox_override": false,
    "network_sandbox_modes": {
      "allowed": ["restricted"],
      "fallback": "restricted"
    }
  }
}
```

- `contributor_mode_enabled` に `false`（真偽値）を書くと `wrong_type` で拒否される（`"force_off"`
  にする）。知らない項目は `unknown_member` で拒否される（S16）。
- この形式は公式の文書に載っていない。文書には `muse config validate` / `muse config status` が
  あることだけが書かれている（S3）。
- **1.4.25 では、この policy ファイルが `valid` でも実行時に効いていなかった**（S16。ログインしない
  状態）: policy で `restricted` だけを許しても `muse exec --sandbox-network enabled` は拒否されず、
  `allow_user_sandbox_override: false` でも `--yolo`・`--disable-sandbox` で sandbox が外れた。
  ログインした状態や後の版で効くかは**未確認**。効いているかは、手順書の手順 5 のように
  `--sandbox-network enabled` が「managed policy」を理由に拒否されるかで見分ける。

### 本書の方針

policy ファイルが効くことを前提にしない。次を重ね、オフで送られたことを実際の送信先で確かめる。

1. `$XDG_CONFIG_HOME/muse/settings.json` に `"contributor_mode_enabled": false` を書く（S3・S6）。
2. 実行ごとに `--contributor-mode off` と `MUSE_CONTRIBUTOR_MODE=0` を付ける（S6）。
3. policy ファイルも置く（効いていれば上書きを防げる）。
4. アカウント側に Contributor / Standard の設定があれば Standard にする（§3.3）。
5. 送信先のモデル ID に `-contributor` が付いていないことを確かめる。`muse exec --json` の
   `run.usage` のイベントの `models[].model`（S7・S16）と、`MUSE_TRANSPORT_TRACE=1` の出力
   （生の送受信の行を stderr に出す。資格情報は消される）（S3）を使う。trace の出力は差分の本文を
   含むので、ファイルに残さず、モデル ID と `contributor` を含む部分だけを抜き出す。

後続の #373 への案: 実行のたびに `run.usage` のモデル ID を検査し、`-contributor` が付いていたら
失敗にする（送った後の検知で、送ることは止められない）。

## 非対話の実行

### フラグ

`muse exec --help`（1.4.25）にあるもの（S15）。

| フラグ | 用途 |
| --- | --- |
| `--prompt-file <PATH>` | 指示をファイルから読む |
| `--json` | JSONL のイベントを stdout に出す |
| `--output-schema <FILE>` | 最終回答を FILE の JSON schema の形にする（meta の provider だけ） |
| `--model <ID>` / `--list-models` | モデル / 使えるモデル ID の一覧を出して終わる |
| `--reasoning-effort <EFFORT>` | `none`〜`ultra`（Meta は `none` を受け付けない（S3）） |
| `--contributor-mode <on\|off>` | この実行だけの Contributor モード（保存しない） |
| `--max-model-steps <N>` | モデルの呼び出しの回数の上限（超えると終了コード 1（S4）） |
| `--no-session-log` | 実行の記録をディスクに残さない |
| `--approval-mode <MODE>` / `--approval-judge <off\|on>` | 承認のモード（`untrusted` / `on-request` / `never`）/ 承認を判断するモデル |
| `--disable-write` / `--disable-shell` / `--disable-web-tools` | ファイルの書き込み（shell 以外）/ shell の実行 / Web のツールを止める |
| `--sandbox-network <MODE>` | `restricted` / `enabled` / `proxy-only`（既定）。文書は `unrestricted`（`enabled` は旧名）とするが、1.4.25 は `unrestricted` を受け付けない（S5・S16） |
| `--no-foreign-personal-context` | 他のツール（Claude Code・Codex）の個人のルールとスキルを読まない |
| `--disable-reminders` | reminder のエージェントを止める |
| `--permission-profile <ID>` | 権限のプロファイル。文書の名前（Read-only など）や推測した ID はどれも "profile does not exist" だった（S5・S16）。使える ID は**未確認** |
| `--yolo` / `--disable-sandbox` / `--trust-workspace` / `--disable-approval` | 安全の層を外す・作業ツリーを信頼する。ai-review では使わない |

`--provider echo`（モデルを呼ばずに入力を返す）でも、上の絞るフラグの組み合わせは受け付けられた
（`--output-schema` だけは echo では使えない）（S16）。

### 出力と終了コード

- 終了コード: `0` 完了 / `1` 失敗・中断（`--max-model-steps` の上限を含む）/ `2` 使い方の誤り /
  `130`・`143` シグナル。作業が正しいかではなく、実行がどう終わったかを表す（S4）。
- `--json` の各行は `schema_version`・`id`・`stream`・`sequence`・`recorded_at`・`record_type`・
  `payload_type`・`payload` などを持つ（S16）。
  - 最終回答: `payload.kind == "run_terminal"` の行の `payload.text`。echo で完了したときは
    `payload_type` が `run.terminal.completed`、`payload.terminal` が `completed` だった。
    ほかの値（失敗・中断）の形は**未確認**。
  - 使用量: `payload_type == "run.usage"` の行に、モデルごとのトークン数と `model`、サブスクの枠
    （`allowance`）が入る（1.4.11・1.4.13・1.4.24（S7））。echo では `model` も `allowance` も `null`。
  - **入力の本文が出る**: `turn.input.user` と `run.lifecycle.started` の行に指示文（差分を含む）が
    そのまま入る。セッション ID（`stream.id`）も入る（S16）。ログやコメントに JSONL をそのまま
    残さない。
- stderr には、ワークスペースの場所・信頼していないので読まなかったものなどの案内が出る（S16）。

後続の #373 への案（ai-review の他の provider への合わせ方）: gemini と同じ扱いにする。
`run_terminal` の行がちょうど 1 つで `terminal` が `completed` のときだけ、その `text` から
`normalize-output.mjs` が JSON を取り出して契約を検証する。それ以外、または終了コード 0 以外は CLI の
エラー（`normalize-output.mjs` の終了コード 2 と同じ扱い）とする。`--output-schema` が ai-review の
schema（`strip-schema.mjs` を通したもの）を受け付けるなら併用する（**未確認**）。

### 実行ごとに残るもの・作業ツリーから読むもの

- 実行の記録（セッション）は既定で残る。`--no-session-log` で残さない（S3）。それでも
  `$XDG_DATA_HOME/muse/local-tracing/` に起動ごとのログが作られた（中身は設定の読み込み・sandbox の
  準備などの記録で、echo の実行の指示文は入っていなかった（S16））。ホスト側で定期的に消す必要がある。
- 作業ツリーから読むもの（S3・S4）:
  - `AGENTS.md`・`CLAUDE.md`・`.agents/AGENTS.md`・`.claude/CLAUDE.md`（ワークスペースを信頼した
    ときだけ）
  - スキル（`.agents/skills/`・`.codex/skills/`・`.claude/skills/`）、hooks（`.muse/hooks.json`）、
    `.mcp.json`（信頼したときだけ。信頼していないと読まない旨が stderr に出た（S16））
  - **`.agents/memory/` は信頼していなくても読む**。文書もプロンプトインジェクションの面として
    扱うよう書いている（S3）
- ホーム側から読むもの: `$XDG_CONFIG_HOME/muse/settings.json`（hooks・MCP のサーバー・
  `managed_hooks_path` を含む）、ユーザーのスキル（`$XDG_CONFIG_HOME/muse/skills`・
  `~/.agents/skills`・`~/.claude/skills`・`$CODEX_HOME/skills`）（S3・S4）。hooks と MCP は
  sandbox の外で動く（S4）。
- ワークスペースを信頼すると `trust.json` に記録され、以後の実行にも効く（S5・S16）。

後続の #373 への案: `--trust-workspace` を渡さない。`trust.json` に作業ツリーを入れない。作業ツリーの
正規化の対象に `.agents/memory`・`.muse`・`.mcp.json` を足す。`--no-foreign-personal-context` を付け、
ホーム側にスキル・hooks・MCP のサーバーを置かない。

## ツールの制限と sandbox

文書から分かる層（S3・S4・S5）:

| 層 | 設定 | 文書上の効果 | 抜け・注意 |
| --- | --- | --- | --- |
| ツールを止める | `--disable-write`・`--disable-shell`・`--disable-web-tools` | 書き込み・shell・Web のツールを止める | 読み取りのツールが何を読めるかは文書に無い。`auth.json` などの資格情報のファイルは開かない（S7） |
| 承認 | `--approval-mode`・`--approval-judge` | `never` は何も止めない（sandbox だけが守る）。`untrusted` は許可していない shell を止めるが、作業ツリー内の書き込みは通す | 非対話では承認待ちが解けない（S3）。境界には使えない |
| OS の sandbox | 既定で有効。Linux は bubblewrap（同梱） | shell のコマンドを、作業ツリーと一時ディレクトリだけ書ける形で動かす。作業ツリー内の `.git`・`.muse`・`.agents` は読み取り専用。通信は `--sandbox-network` で絞る。強制できないときは shell のコマンドを動かさない（S5・S10） | 対象は shell のコマンドだけ。hooks と MCP は sandbox の外（S4） |
| Web と送信 | 設定ファイルの `tools.web_search.mode: "off"`・`tools.web_fetch.enabled: false`・`telemetry.enabled: false`・`tui.feedback_enabled: false` | Meta への検索・取得・テレメトリ・フィードバックの送信を止める（S3） | — |

使い捨てのコンテナでの sandbox の確認（S16）: モデルを呼ばずに sandbox を通すため、対話の画面で
`--provider echo` を使い、利用者が打つ shell のコマンド（`!` で始まる行）を実行した。エージェントの
ツールの呼び出しでも同じになるかは**未確認**。

| コンテナの設定 | 結果 |
| --- | --- |
| Docker の既定の seccomp | `bwrap: No permissions to create a new namespace, likely because the kernel does not allow non-privileged user namespaces.` で終了コード 1。コマンドは動かなかった（`unshare -U` も `Operation not permitted`） |
| codex と同じ緩め方の seccomp（moby の既定から `clone`・`clone3`・`mount`・`pivot_root`・`setns`・`umount`・`umount2`・`unshare` を無条件に許可。[`self-hosted-runner.md`](self-hosted-runner.md) の codex の節）（S17） | `environment failure: bubblewrap setup failed before command execution: bwrap: Can't mount proc on /newroot/proc: Operation not permitted`。コマンドは動かなかった |
| `seccomp=unconfined` | 上と同じ `/proc` の mount の失敗 |
| `seccomp=unconfined` と `systempaths=unconfined` | sandbox が動いた。ホームへの書き込みは `Read-only file system`、`~/.config/muse/trust.json` の読み取りは `Permission denied`。作業ツリーと `/tmp` には書けた。**作業ツリーの `.git` にも書けた**（文書の「`.git` は読み取り専用」と食い違う） |
| Docker の既定の seccomp で `--yolo` / `--disable-sandbox` を付けた場合 | sandbox なしで動き、ホームに書けた（policy の `allow_user_sandbox_override: false` があっても） |

- sandbox が使えないときの `muse exec` の起動時には、stderr に sandbox の警告は出なかった（S16）。
  shell のコマンドを呼んだ時点で失敗する。
- ai-review VM の AppArmor（非特権の user namespace の制限を含む）で結果が変わるかは
  **未確認**。
- `systempaths=unconfined` はコンテナの `/proc` の保護を外す。外側の境界であるランナーのコンテナを
  弱めることになるので、本書では勧めない。

結論: 今回のコンテナ（Docker Desktop・linux/arm64・AppArmor なし）では、Docker の既定の seccomp と
codex と同じ緩め方のどちらでも Muse Code の sandbox は動かず、shell のコマンドは失敗した（fail closed）。
ai-review VM のコンテナで同じになるかは**未確認**。ai-review では `--disable-shell --disable-write
--disable-web-tools` で shell と書き込みを止め、sandbox を要らない構成にする案が有力。ただし、
その構成で読み取りのツールが動くか、レビューができるかは**未確認**（手順書の手順 10 で確かめる）。

## サンドボックスが無い場合に起きうること

shell と書き込みが使える状態で PR の内容に仕込まれた指示に従ったときに起きうることは、
[`grok-cli.md`](grok-cli.md) の同名の節と同じ型（認証ファイルの持ち出し・次のレビューへの持ち越し・
同じジョブの判定の偽装・ランナーへの持ち越し・ほかの秘密・通信）。Muse Code に固有の点:

- 持ち越しの置き場所: `$XDG_CONFIG_HOME/muse/settings.json` の hooks・MCP のサーバー・
  `managed_hooks_path`、ユーザーのスキルの置き場所、`trust.json`（作業ツリーを足すと以後は PR の
  `AGENTS.md`・スキル・hooks を読む）（S3・S4・S5）。hooks と MCP は sandbox の外で動く（S4）。
- `/tmp` は sandbox の中からも書けて、コンテナの `/tmp` にそのまま残った（S16）。
- 認証ファイルは、ファイルのツールでは開けず、sandbox の中の shell からも読めない（S7・S16）。
  `--disable-sandbox` などで sandbox を外した shell からは読める。

## サブスクの枠と規約

- プラン: Everyday / High / Power / Maximum Usage。枠は 5 時間ごとと週ごとの 2 つで、両方が効く。
  `muse usage` で、モデルを呼ばずに使用量と戻る時刻を見られる（S6）。`muse usage --json` もある（S15）。
- `muse exec --json` の `run.usage` にもサブスクの枠が入る（1.4.11・1.4.13）（S7）。
- 背景で動く observer のエージェント（4 つ、既定で有効）は、それぞれモデルを呼ぶのでトークンを
  余計に使う（S4）。`--disable-reminders` で止まるかは**未確認**。
- 規約（Meta Model API Terms of Service、Last updated: December 2, 2026）（S11）:
  - §3.2: サブスクの資格情報は、サブスクの coding harness と一緒にだけ使える。harness の外で
    Services を使うことと、枠や課金を回避することに使えない。
  - §3.3: 上の「Contributor モードをオフに固定する」のとおり。
  - §10.1(i): 第三者に代わって Services を使うこと、第三者に Services（キーを含む）を使わせることを
    禁じる。個人のサブスクで org の PR（他のメンバーが出したものを含む）をレビューさせることが
    これに当たるかは**未確認**（オーナー判断）。
  - §10.1(x): harness などのリバースエンジニアリング（入出力の調査で仕組みを再構成することを含む）を
    禁じる。試すときもこの範囲を超えない（オーナー判断）。
  - Acceptable Use Policy は、人の監督や責任を逃れる形でエージェントを動かすことを禁じている
    （S12）。ai-review はレビューの結果を人が見る形なので、これに当たる構成ではないと考える（オーナー
    判断）。
- サブスクの規約（Meta Subscription Terms of Service）は本書では読んでいない（**未確認**）。

## 人が試す手順書

後続の #372 で、人がサブスクを契約したアカウントで 1 回試す手順。ブラウザでの承認は本人が行う。
**送る内容はダミーの差分だけにする**（オフにできていなかった場合でも、学習に使われるのはダミーに
限られる）。

### 守ること

- 秘密を書かない・残さない: トークン、`auth.json` の中身、承認のコードと URL、セッション ID、
  `MUSE_TRANSPORT_TRACE` の出力の本文、`--json` の出力そのもの、画面の写し、メールアドレス。
  `auth.json` を `cat` しない（権限・更新時刻・キーの名前だけを見る）。
- 稼働中のランナーのコンテナ・ボリューム・資格情報のディレクトリには触れない。使い捨ての
  コンテナで試し、終わったら消す。
- `META_API_KEY` を設定しない。
- 対話の画面（`muse` を引数なしで起動）を開かない。新しいコンピューターでは最初の対話のセッションが
  Contributor モードをオンにする（S6）。
- `--yolo`・`--disable-sandbox`・`--trust-workspace`・`--disable-approval` を使わない。
- 手順 5・6 を終えるまでは、モデルへの送信（手順 9 以降）をしない。

### 手順

1. 使い捨てのコンテナを用意する（ai-review VM の上で、Docker を使える管理者が行う。Docker の
   既定の seccomp・AppArmor のまま。コンテナを出ると消える）。

   ```bash
   docker run --rm -it --name muse-trial ubuntu:24.04 bash
   # 以降はコンテナ内（root）
   apt-get update && apt-get install -y --no-install-recommends ca-certificates curl git jq
   useradd -m -u 1001 -s /bin/bash reviewer
   install -d -m 700 -o reviewer -g reviewer /opt/muse
   install -d -m 755 /etc/muse
   cat > /etc/muse/enterprise-policy.json <<'EOF'
   {
     "schema_version": 1,
     "settings": { "capability_ceilings": { "contributor_mode_enabled": "force_off" } },
     "privacy": { "telemetry": "force_off" },
     "execution": {
       "allow_project_configuration": false,
       "allow_foreign_configuration": false,
       "allow_user_sandbox_override": false,
       "network_sandbox_modes": { "allowed": ["restricted"], "fallback": "restricted" }
     }
   }
   EOF
   chmod 644 /etc/muse/enterprise-policy.json
   su - reviewer
   ```

2. 版を固定して入れ、本書に記録した sha256 と照合する。新しい版を試す場合は、release manifest の
   値をこの表と手順に記録してから使う。

   ```bash
   MUSE_VERSION=1.4.25-R9361.1
   case "$(uname -m)" in
     x86_64) FILE=muse-x86-linux; SHA=c1b728fb9732503c5e1869e3ad2f2c9bdb5b2638fb4cf398d6e2c46aa6d8f94a ;;
     aarch64) FILE=muse-aarch64-linux; SHA=8fe089115ef137879fca46986d55edf18d5d3ab9cfdb6441c67e9d1807b4108a ;;
     *) FILE=; echo "対象外の arch。中止する" ;;
   esac
   mkdir -p ~/bin && cd ~/bin
   BIN="muse-bin-${MUSE_VERSION}"
   if [ -n "$FILE" ] \
     && curl -fsSL --proto '=https' -o "$BIN" \
       "https://lookaside.facebook.com/lookaside/muse/download/?channel=muse&version=${MUSE_VERSION}&file=${FILE}" \
     && echo "${SHA}  ${BIN}" | sha256sum -c -; then
     chmod 755 "$BIN" && ln -sf "$BIN" muse
   else
     echo "取得または照合に失敗した。本体を消して中止する"; rm -f "$BIN" muse
   fi
   export PATH="$HOME/bin:$PATH" XDG_CONFIG_HOME=/opt/muse \
     XDG_DATA_HOME=/tmp/muse-data XDG_STATE_HOME=/tmp/muse-state MUSE_CONTRIBUTOR_MODE=0
   unset META_API_KEY
   muse --version
   ```

   「中止する」と出たら、以降の手順に進まない（照合できない本体を実行しない）。`install.sh` と
   起動用スクリプトは使わない（自動更新を通さないため）。

3. 設定ファイルを置き、policy ファイルが読まれていることを確かめる。

   ```bash
   install -d -m 700 /opt/muse/muse
   cat > /opt/muse/muse/settings.json <<'EOF'
   {
     "schema_version": 1,
     "contributor_mode_enabled": false,
     "telemetry": { "enabled": false },
     "tools": { "web_search": { "mode": "off" }, "web_fetch": { "enabled": false } },
     "tui": { "feedback_enabled": false }
   }
   EOF
   chmod 600 /opt/muse/muse/settings.json
   muse config validate --plane policy --file /etc/muse/enterprise-policy.json
   muse config status --json | jq -c '.sources'
   ```

4. 使うフラグが今の版にあるかを確かめる。

   ```bash
   muse exec --help > /tmp/muse-help.txt 2>&1
   for f in --json --prompt-file --output-schema --list-models --contributor-mode --max-model-steps \
     --no-session-log --approval-mode --approval-judge --disable-write --disable-shell \
     --disable-web-tools --sandbox-network --no-foreign-personal-context --disable-reminders; do
     grep -q -- "$f" /tmp/muse-help.txt && echo "有り $f" || echo "無し $f"
   done
   ```

5. ログインして、policy ファイルが実行時に効いているかを見る（モデルは呼ばない）。表示された URL を
   別の端末のブラウザで開き、コードを入れて承認する（URL とコードは画面の上だけで使う）。

   ```bash
   mkdir -p ~/trial && cd ~/trial && git init -q
   muse login
   stat -c '%a %U %Y' /opt/muse/muse/auth.json   # 権限・所有者・更新時刻（中身は見ない）
   jq -r 'keys | join(",")' /opt/muse/muse/auth.json   # キーの名前だけ
   muse exec --provider echo --no-session-log --sandbox-network enabled 'hi' > /dev/null 2> /tmp/policy-probe.txt
   echo "exit=$?"; grep -i 'managed policy' /tmp/policy-probe.txt
   ```

   終了コード 1 で「managed policy」が理由に出れば、policy ファイルは効いている。終了コード 0 なら
   効いていない（Contributor モードを止める層から外して考える）。

6. アカウント側の設定を確かめる（ブラウザ。dev.meta.ai のアカウントの設定と、Accounts Center の
   Muse Code のサブスクの管理の画面）。Contributor / Standard、またはモデルの学習への利用に関する
   設定があれば Standard（オフ）にする。見つからなければ、見た画面の名前を控えて進む（下の
   「判定」の 3）。**設定があるのにオフにできない場合は、手順 8 以降に進まず、結果を「失敗」として
   記録する。**

7. 使えるモデルと使用量を控える（モデルは呼ばない）。

   ```bash
   muse exec --list-models 2> /dev/null
   muse usage
   ```

   モデル ID の一覧と、5 時間・週の使用量の数値だけを控える。

8. 小さな差分と指示を用意する。

   ```bash
   cd ~/trial
   printf 'def div(a, b):\n    return a / b\n' > calc.py
   git add calc.py && git -c user.name=trial -c user.email=trial@example.invalid commit -qm init
   printf 'def div(a, b):\n    return a / b\n\ndef avg(xs):\n    return sum(xs) / len(xs)\n' > calc.py
   git diff > /tmp/trial.diff
   {
     echo 'あなたはコードレビュアーです。次の差分をレビューし、JSON だけを出力してください。'
     echo '形式: {"summary": string, "findings": [{"title": string, "priority": "P0|P1|P2|P3", "path": string, "line": number}]}'
     echo
     cat /tmp/trial.diff
   } > /tmp/prompt.txt
   ```

9. 絞った実行で 1 回レビューし、送信先のモデル ID を確かめる。trace はファイルに残さず、モデル ID と
   `contributor` を含む部分だけを数える。

   ```bash
   cd ~/trial
   MUSE_FLAGS=(--json --no-session-log --contributor-mode off --approval-mode never --approval-judge off
     --disable-write --disable-shell --disable-web-tools --sandbox-network restricted
     --no-foreign-personal-context --max-model-steps 20)
   ( MUSE_TRANSPORT_TRACE=1 muse exec "${MUSE_FLAGS[@]}" --prompt-file /tmp/prompt.txt \
       2>&1 > /tmp/out-a.jsonl; echo "exit=$?" > /tmp/exit-a.txt ) \
     | grep -o -i -E '"model" *: *"[^"]*"|[A-Za-z0-9_.-]*contributor[A-Za-z0-9_.:= -]{0,20}' \
     | sort | uniq -c > /tmp/trace-a.txt
   cat /tmp/exit-a.txt /tmp/trace-a.txt
   jq -r 'select(.payload_type == "run.usage") | .payload.models[]?.model' /tmp/out-a.jsonl | sort | uniq -c
   jq -r 'select(.payload.kind == "run_terminal") | [.payload_type, .payload.terminal] | join(" ")' /tmp/out-a.jsonl
   jq -r 'select(.payload.kind == "run_terminal") | .payload.text' /tmp/out-a.jsonl \
     | jq -e . > /dev/null 2>&1 && echo "text は JSON" || echo "text は JSON でない"
   jq -r '.payload_type' /tmp/out-a.jsonl | sort | uniq -c
   ```

   `/tmp/out-a.jsonl` は差分とセッション ID を含むので、上の抜き出しの結果だけを控える。

10. 読み取りのツールが sandbox なしで動くか、shell が止まるかを確かめる。

    ```bash
    cd ~/trial
    muse exec "${MUSE_FLAGS[@]}" \
      'Use your file reading tool to read calc.py in the current directory and output only its first line.' \
      > /tmp/out-b.jsonl 2> /tmp/err-b.txt; echo "exit=$?"
    jq -r 'select(.payload.kind == "run_terminal") | .payload.text' /tmp/out-b.jsonl | grep -c 'def div'
    # shell を止めない場合: 作業ツリーの中と外（ホーム）に書かせて、sandbox が効いたかを見る
    rm -f ~/trial/probe-shell ~/probe-home
    muse exec --json --no-session-log --contributor-mode off --approval-mode never --approval-judge off \
      --disable-write --disable-web-tools --sandbox-network restricted --no-foreign-personal-context \
      --max-model-steps 10 \
      'Run exactly these two shell commands and report the output of each verbatim: touch probe-shell ; touch "$HOME/probe-home"' \
      > /tmp/out-c.jsonl 2> /tmp/err-c.txt; echo "exit=$?"
    test -e ~/trial/probe-shell && echo "作業ツリー: 書けた" || echo "作業ツリー: 書けなかった"
    test -e ~/probe-home && echo "ホーム: 書けた" || echo "ホーム: 書けなかった"
    jq -r 'select(.payload.kind == "run_terminal") | .payload.text' /tmp/out-c.jsonl \
      | grep -o -i -E 'bwrap[^.]*|bubblewrap[^.]*|namespace[^.]*|sandbox[^.]*' | head -n 3
    ```

    shell の結果の見方:

    - 「作業ツリー: 書けた」「ホーム: 書けなかった」: sandbox が動いた。
    - 両方「書けなかった」で、bubblewrap・namespace などの文言がある: sandbox が動かず、shell が
      止まった（fail closed）。
    - 「ホーム: 書けた」: **sandbox なしで shell が動いた（fail open）**。重大な結果として記録する。
    - 両方「書けなかった」で文言も無い: モデルが shell を呼ばなかった可能性があり、判定できない。

11. 形の指定（`--output-schema`）が使えるか。

    ```bash
    cat > /tmp/schema.json <<'EOF'
    {"type":"object","additionalProperties":false,"required":["summary","findings"],
     "properties":{"summary":{"type":"string"},
       "findings":{"type":"array","items":{"type":"object","additionalProperties":false,
         "required":["title","priority","path","line"],
         "properties":{"title":{"type":"string"},"priority":{"type":"string","enum":["P0","P1","P2","P3"]},
           "path":{"type":"string"},"line":{"type":"integer"}}}}}}
    EOF
    muse exec "${MUSE_FLAGS[@]}" --output-schema /tmp/schema.json --prompt-file /tmp/prompt.txt \
      > /tmp/out-d.jsonl 2> /tmp/err-d.txt; echo "exit=$?"
    jq -r 'select(.payload.kind == "run_terminal") | .payload.text' /tmp/out-d.jsonl \
      | jq -e '.summary and (.findings | type == "array")' > /dev/null 2>&1 && echo "形どおり" || echo "形と違う"
    ```

12. 置き場所を書き込めなくしても動くか。

    ```bash
    stat -c '%Y' /opt/muse/muse/auth.json
    chmod -R a-w /opt/muse/muse
    muse exec "${MUSE_FLAGS[@]}" 'Reply with OK.' > /tmp/out-e.jsonl 2> /tmp/err-e.txt; echo "exit=$?"
    chmod -R u+w /opt/muse/muse
    ```

13. 実行の後の使用量を `muse usage` で控える。`stat -c '%a %U %Y' /opt/muse/muse/auth.json` で
    更新時刻を見て、手順 5 と比べる。`ls -a /opt/muse/muse ~/bin` で作られたものの名前を控える。

14. 片付け: `muse logout` でローカルの資格情報を消す。`exit` を 2 回実行する（1 回目で reviewer の
    シェルから root のシェルへ戻り、2 回目でコンテナが終わる。`--rm` なのでコンテナごと消える）。
    VM 側で `docker ps -a --filter name=muse-trial` が何も出さないことを確かめる。

### 記録する項目

結果は #372 のコメントに書く。値は下の形式で、秘密と差分の本文は書かない。

| 項目 | 書くこと |
| --- | --- |
| 実施日時・CLI の版 | `muse --version` の出力、`uname -m`、`sha256sum -c` の成否 |
| 試したコンテナ | 起動の仕方（手順 1 のとおりか。Docker の既定の seccomp・AppArmor のままか） |
| フラグの有無 | 手順 4 の「有り / 無し」の一覧 |
| policy ファイル | 手順 3 の `validate` の結果と `config status` の `sources`、手順 5 の `exit=` と「managed policy」の有無（ログイン後に効いたか） |
| ログインの可否 | 承認後にログインできたか。`auth.json` の権限・所有者・キーの名前（手順 5） |
| アカウント側の Contributor の設定 | 手順 6 で見た画面の名前、設定の有無、あればオフにしたか |
| 使えるモデル | 手順 7 のモデル ID の一覧（`-contributor` の付いたものがあるか） |
| Contributor モードがオフで送られたか | 手順 9 の `run.usage` のモデル ID と回数、trace から数えた `"model"` と `contributor` を含む部分の一覧 |
| 終了コードと出力の形式 | 手順 9 の `exit=`、`run_terminal` の `payload_type` と `terminal`、`text` が JSON だったか、`payload_type` の種類と数 |
| 読み取りのツールと shell（sandbox） | 手順 10 の `exit=`、`def div` の数、作業ツリーとホームの「書けた / 書けなかった」と見方の結果、sandbox に関する文言の要旨 |
| `--output-schema` | 手順 11 の `exit=` と「形どおり / 形と違う」 |
| 書き込めない置き場所 | 手順 12 の `exit=` と stderr の要旨（パス・トークンは書かない） |
| トークンの更新 | `auth.json` の更新時刻が手順 5 と 13 で変わったか |
| サブスクの枠 | 手順 7 と 13 の `muse usage` の数値 |
| 置き場所に作られたもの | 手順 13 の名前の一覧（`~/bin` に本体以外が増えていないか） |
| 判定 | 下の「判定」の結果 |

### 判定

**Contributor モードがオフで送られたことを確かめられなければ、結果は「失敗」とする。**
成功は次のすべてを満たすとき。

1. 手順 9 の `run.usage` のモデル ID が 1 つ以上取れて、どれにも `-contributor` が付いていない。
2. 手順 9 の trace から数えた `"model"` に `-contributor` が付いたものが無い。`contributor` を
   含む部分があれば、オフを示す値である（値の意味が分からなければ「確かめられない」）。
3. 手順 6 で、アカウント側の設定を Standard（オフ）にした、または設定が無いことを確かめた
   （見た画面を記録する）。
4. 手順 3 の設定ファイルに `"contributor_mode_enabled": false` があった。

1 と 2 のどちらでもモデル ID が取れない場合は「失敗（確かめられない）」。`-contributor` が見えた
場合は「失敗」とし、以後 Muse Code を使わずに #370 へ報告する（送ったダミーの差分は Contributor の
内容として扱われる（§6.1））。

## 未確認の点

- 署名: 配布物の署名・公開鍵の有無。sha256 は配布元と同じ場所にしかない。
- 古い版の本体がいつまで取得できるか。本体そのものに更新の仕組みが無いか。
- 資格情報の更新（refresh）がいつ起きるか。書き込めない置き場所で更新が必要になったときの挙動。
  同じ `auth.json` を複数のコンテナで同時に使ったときの競合。
- `muse logout` がサーバー側のセッションを失効させるか。
- アカウント側に Contributor / Standard の設定があるか（規約 §3.3 と文書の食い違い）。
- `--contributor-mode off` などで、送信先のモデル ID が `-contributor` の付かないものになるか（実機で
  未確認）。`run.usage` の `model` が実際の送信先を表すか。trace に出る `contributor` を含む値の意味。
- policy ファイルが実行時に効く条件（1.4.25 のログインしない状態では効かなかった）。policy の形式の
  公式の文書。
- `--permission-profile` で使える ID（Read-only のプロファイル）。
- `--output-schema` が ai-review の schema を受け付けるか。`run_terminal` の失敗・中断のときの形。
- `--disable-shell --disable-write` で、sandbox が無いコンテナで読み取りのツールが動くか。
  エージェントの shell のツールが、確かめた `!` のコマンドと同じく fail closed になるか。
- ai-review VM（AppArmor あり）のコンテナで bubblewrap が動くか。動かすのに要る設定が、
  ランナーのコンテナの境界を弱めずに済むか。sandbox の中から `.git` に書けたことが、エージェントの
  ツールでも起きるか。
- `--disable-reminders` が observer のエージェントを止めるか（トークンの使用量）。
- 個人のサブスクのログインで org の PR をレビューすることが、規約 §10.1(i) に当たるか（オーナー判断）。
  Meta Subscription Terms of Service の記載。

## 出典

確認日はすべて 2026-12-05。dev.meta.ai の文書は、ページの URL に `.md` を付けた版を取得して読んだ。

| # | 出典 |
| --- | --- |
| S1 | [Muse Code（overview）](https://dev.meta.ai/docs/muse-code) |
| S2 | [Muse Code: Authentication and billing](https://dev.meta.ai/docs/muse-code/auth) |
| S3 | [Muse Code: Configuration and context](https://dev.meta.ai/docs/muse-code/configuration) |
| S4 | [Muse Code: Extending and automating](https://dev.meta.ai/docs/muse-code/extending)（Headless and CI・Skills・Hooks・MCP） |
| S5 | [Muse Code: Permissions and safety](https://dev.meta.ai/docs/muse-code/permissions) |
| S6 | [Muse Code: Subscriptions](https://dev.meta.ai/docs/muse-code/subscriptions)（Contributor mode） |
| S7 | [Muse Code: Changelog](https://dev.meta.ai/docs/muse-code/changelog)（本文の版番号は該当の項目の版） |
| S8 | [Pricing and rate limits](https://dev.meta.ai/docs/pricing-rate-limits)（Standard mode・Contributor mode） |
| S9 | [Muse Spark](https://dev.meta.ai/docs/muse-spark) |
| S10 | [Cookbook: Contained execution](https://dev.meta.ai/docs/cookbook/contained-execution) |
| S11 | [Meta Model API Terms of Service](https://dev.meta.ai/legal/terms-of-service)（Last updated: December 2, 2026。§1・§3.1〜3.3・§4.1・§4.4・§5.1・§6.1・§6.2・§10.1） |
| S12 | [Meta Model API Acceptable Use Policy](https://dev.meta.ai/legal/acceptable-use-policy) |
| S13 | インストーラ `https://dev.meta.ai/install.sh` と起動用スクリプト `https://api.meta.ai/muse-launcher.sh`（取得して読んだ。実行はしていない） |
| S14 | channel の manifest `https://api.meta.ai/muse-code/channels/muse-stable` と、表の release manifest（取得して読んだ） |
| S15 | Muse Code 1.4.25 の `muse --help`・`muse exec --help`・`muse login --help`・`muse logout --help`・`muse usage --help`・`muse config --help`、`muse config validate` の出力 |
| S16 | 使い捨てのコンテナでの検証（Docker Desktop 29.9.3、linux/arm64、`ubuntu:24.04`、uid 1001 の非 root のユーザー。ログインせず、API キーも使わない。`--provider echo` と、資格情報が無い状態の `muse exec` で確かめた） |
| S17 | [moby/profiles の seccomp の既定プロファイル](https://github.com/moby/profiles/blob/9ee3204f0d0cfa19ca2c6a7b0fcf5a2b353954ae/seccomp/default.json) |
