# Grok Build CLI（`grok`）を CI で使うための調査（ai-review）

> **採用を見送った（2026-12-05）**: grok はコーディングの性能が弱かったため、agentic provider には
> 採用せず、Muse Code（`muse`）に置き換えた（#370・#380）。調査は [`muse-code.md`](muse-code.md)。
> 本書は #371 の調査の記録として残す。

Grok Build CLI（`grok`）を、サブスクのログインで ai-review の agentic provider として
非対話で動かすために必要なことを調べた記録と、人が 1 台で試す手順書。provider の実装は
後続の issue（#373）で行う。**本書は調査の記録で、現行の API の `grok` provider（xAI の
API キー、`https://api.x.ai/v1`）の挙動は変えない。**

- 確認日はすべて **2026-12-05**。各記述の末尾の（S番号）は「[出典](#出典)」の番号。
- 「**未確認**」は、公式の文書・規約で確かめられなかった、または実機で確かめる必要がある点。
  推測では埋めない。一覧は「[未確認の点](#未確認の点)」にまとめた。
- 実機での確認は「[人が試す手順書](#人が試す手順書)」で人が行う（#372）。
- 公式の文書は 2 系統ある。docs.grok.com（現行）と、GitHub の `xai-org/grok-build`
  に同梱されたユーザーガイド（最終同期 2026-09-29。例に古い版番号が残る）。両者が食い違う
  箇所は本文に書いた。CLI の挙動は版で変わりうるため、使うフラグは試す版の `grok --help`
  で確かめる。

## 前提

- 実行環境は ai-review の agentic provider と同じ: org のセルフホストの ai-review VM 上の
  Docker コンテナ型の永続ランナー。ジョブユーザーは非 root・sudo なし、`docker.sock` を
  mount しない、1 ランナー 1 provider（[`self-hosted-runner.md`](self-hosted-runner.md)）。
- 資格情報はランナーのコンテナ内の決まったパス（grok は `/opt/grok` の想定）に置く。
- PR の内容によるプロンプトインジェクションでジョブが乗っ取られうる前提で、ツールを
  読み取りだけに絞りたい。絞れない場合も、上のコンテナの中で動かすことを条件に受け入れる
  方針（#373 の決定事項）。その判断材料を「[サンドボックスが無い場合に起きうること](#サンドボックスが無い場合に起きうること)」に書いた。

## 結論

| 調べたこと | 結論 |
| --- | --- |
| 非対話の実行 | できる。`grok -p`（`--single`）で 1 回の指示を実行し、`--output-format json` で最後に JSON を 1 つ出す。終了コードは 0 / 1 / 130 / 143（S2・S7） |
| サブスクでの CI 利用 | 規約に明示の許可も禁止も見つからない（**未確認**）。公式の早見表は「CI and scripts」に API キーを案内している（S1）。Acceptable Use Policy は「許可されていない自動の手段」での利用を禁じている（S21）。判断はオーナーに委ねる |
| 読み取り専用に絞れるか | 文書上は部分的に絞れる。ツールの許可リスト・Web 検索の無効化・権限ルール・OS のサンドボックスを重ねる。抜けがある: サンドボックスを適用できないときに起動を拒むか警告だけで動くかは、文書の記述が食い違う。読み取りツールで認証ファイルを読める。モデルの API 通信は止まらない。コンテナ内で効くかは**未確認** |
| ログイン情報の場所 | `$GROK_HOME/auth.json`（既定 `~/.grok/auth.json`、`0600`）。`GROK_HOME` で置き場所を変えられる（S7・S8） |
| トークンの更新 | 自動で更新（refresh）する。期限が返らない資格情報は 30 日で切れる（S8）。書き込めない置き場所での更新の扱いは**未確認** |
| 共有してよいか | 規約は「資格情報を共有しない」（S19・S20）。文書は「`auth.json` を共有ディレクトリに置かない」（S8）。複数コンテナでの同時更新の競合は**未確認** |

## 導入（版の固定と取得物の検証）

配布は 2 系統ある。

| 系統 | インストーラ | 本体 | 2026-12-05 の最新 | 検証 |
| --- | --- | --- | --- | --- |
| unified（現行の公式の手順） | `https://x.ai/cli/unified/install.sh`（S1） | `agent-host-<版>-<OS>-<arch>` | `2.0.13`（`https://x.ai/cli/unified/latest`） | 本体と同じ場所に `<本体>.sha256` がある。インストーラは照合し、合わなければ入れない（S15） |
| 旧来（ユーザーガイドの手順） | `https://x.ai/cli/install.sh`（S14） | `grok-<版>-<OS>-<arch>` | `1.0.104`（`https://x.ai/cli/stable`） | `.sha256`・`.sig`・`.asc`・`.minisig` はどれも 404。インストーラは `--version` が動くかだけを確かめる（S16） |

- 版の固定: どちらのインストーラも版を引数に取る（`bash -s <版>`）（S14・S15）。本体の URL も
  版を含むので、URL を直接指定して取得できる。
- 署名: 署名ファイル・公開鍵は見つからなかった（**未確認**。無いものとして扱う）。
  `.sha256` は本体と同じ配布元にあるので、配布元が書き換えられた場合の検知にはならない。
  分かるのは転送中の破損まで。
- 実行の要件: Linux（x86_64 / arm64）で glibc 2.28 以上。musl（Alpine 等）は非対応（S1）。
- 自動更新: 非対話の実行でも更新を確認する。止めるには `--no-auto-update`・
  `GROK_DISABLE_AUTOUPDATER=1`・`[cli] auto_update = false` を使う。更新の通知は stderr に出る（S2・S7）。

後続の #373 への案: `curl | bash` は使わない。版を明示した URL から本体と `.sha256` を取り、
照合する。照合した値は固定値として actions 側（またはランナーのイメージ）に持つ（初回に
取得した値を信じる方式）。自動更新は上の 3 つで止め、版の更新は固定値の更新で行う。
unified の本体を `grok` として呼ぶ方法は、インストーラが `grok` という名前のリンクを
本体へ張る形を使う（S15）（この呼び方で動くことは**未確認**。手順書で確かめる）。

## ログイン情報

- ログイン: `grok login --device-auth`（別名 `--device-code`。RFC 8628 の device code
  フロー）。端末に URL と短いコードが出るので、別の端末のブラウザで承認する。SSH・
  コンテナ・リモート VM 向けと明記されている（S6・S8）。
- 置き場所: `$GROK_HOME/auth.json`（既定 `~/.grok/auth.json`）。所有者だけが読める
  `0600` で書かれる（S8）。`GROK_HOME` は設定ディレクトリ全体の場所を変える環境変数
  （S7）で、`GROK_HOME=/opt/grok` にするとランナーの決まったパスに置ける。
- 同じディレクトリには `config.toml`・`sessions/`（実行の記録）・`logs/`・`memory/`・
  `rules/`・`skills/`・`hooks/` なども置かれる（S7・S9）。認証ファイルだけの場所を
  変える設定は見つからなかった。
- トークンの更新: バックグラウンドで自動更新し、失敗すると再ログインを求める。サーバーが
  期限を返さない資格情報は 30 日で切れる。401 を受けると更新して再試行する。外から
  `auth.json` を書き換えると、次の API 呼び出しで読み直す（S8）。device code の
  ログインは更新できる方式として表に載っている（S6）。
- 書き込めない置き場所: ユーザーガイドは、コンテナや CI では `~/.grok` を読み取り専用で
  mount してよいとする。その場合は `auth.json` を事前に置くか API キーを使い、実行の記録の
  保存は黙って失敗し、更新の確認は飛ばされる（S7）。トークンを更新したのに書き戻せない
  場合の扱いは書かれていない（期限後に失敗するか、更新用トークンが使うたびに替わるかは
  **未確認**）。
- 資格情報の優先順位: モデルごとの `api_key` > ログインのセッション > `XAI_API_KEY`
  （S6・S8）。`XAI_API_KEY` が残っていても、ログイン中はサブスク側が使われる。
- 共有:
  - 利用規約: "You may not share your account credentials or make your account available
    to anyone else"（Consumer Terms §2・X-Subscription Consumer Terms §2）（S19・S20）。
  - 文書: "Do not copy `auth.json` or `mcp_credentials.json` into shared directories,
    tickets, or chat."（S8）
  - 同じ `auth.json` を複数のコンテナから同時に使ったときの更新の競合は**未確認**
    （codex と同じ型の残留リスク。[`self-hosted-runner.md`](self-hosted-runner.md) の codex の節）。
    確かめるまでは 1 つのログインを 1 つのコンテナで使う前提にする。
  - 個人のサブスクのログインで org の PR（他のメンバーが出したものを含む）をレビュー
    させることが、上の規約の "make your account available to anyone else" に当たるかは
    **未確認**（オーナー判断）。

## 非対話の実行

### フラグ

| フラグ | 用途 | 出典 |
| --- | --- | --- |
| `-p, --single <PROMPT>` | 指示を 1 回送って終わる（非対話） | （S2・S7） |
| `--prompt-file <PATH>` | 指示をファイルから読む。標準入力は指示として読まない | （S7） |
| `-m, --model <MODEL>` | モデル。一覧は `grok models` | （S3・S7） |
| `--effort <LEVEL>` | 推論の強さ（`none`〜`max`。モデルが対応する段だけ） | （S3・S7） |
| `--output-format <FMT>` | `plain` / `json` / `streaming-json`（ユーザーガイドは `streaming-messages-json` も載せる） | （S2・S7） |
| `--tools <LIST>` / `--disallowed-tools <LIST>` | 組み込みツールの許可リスト / 除外。非対話専用 | （S3・S7） |
| `--disable-web-search` / `--no-subagents` / `--max-turns <N>` | Web 検索・取得の無効化 / サブエージェントの無効化 / 往復の上限 | （S3・S7） |
| `--permission-mode <MODE>`・`--allow <RULE>`・`--deny <RULE>` | 権限のモードとルール | （S6・S7） |
| `--sandbox <PROFILE>` | OS のサンドボックス | （S3・S4） |
| `--always-approve`（`--yolo`） | ツールの実行をすべて自動で承認する。ai-review では使わない | （S2・S10） |
| `--no-auto-update` | 更新の確認をしない | （S2・S7） |

`--json-schema` は、ユーザーガイドの `streaming-messages-json` の節に
"`structured_output` (with `--json-schema`)" と出てくるだけで、フラグの一覧には無い（S7）
（**未確認**）。

### 出力と終了コード

- `--output-format json` は、終了時に JSON を 1 つ出す。主なキーは `text`（最終の応答文）・
  `stopReason`（`end_turn`・`max_tokens` など）・`sessionId`・`requestId`。推論があれば
  `thought`、モデルに届いたときは `usage`・`num_turns`・`modelUsage` も付く（S7）。
- `total_cost_usd` は、サーバーが費用を返したときだけ付く。文書によると、今は API キーの
  通信には付き、サブスク（OAuth）の経路では省かれることが多い（S7）。
- 失敗時は `{"type":"error","message":"..."}` を出し、終了コードは 0 以外（S7）。
- 終了コード: `0` 成功 / `1` エラー（認証の失敗・通信のエラー・実行時のエラーを区別しない）/
  `130` SIGINT / `143` SIGTERM（S7）。
- stdout には結果だけを出す。非対話では `RUST_LOG` の既定が `off` で、ログは出ない
  （`RUST_LOG` を設定すると stderr に出る）（S7・S8）。
- `streaming-messages-json` の最初の行（`system` / `init`）の `apiKeySource` は、API キーの
  ときは `user`、それ以外は `oauth`（S7）。サブスクで動いたかの確認に使える。

後続の #373 への案（ai-review の他の provider への合わせ方）: CLI で schema を強制できない前提で、
gemini と同じ扱いにする。指示文で JSON を求め、`text` から `normalize-output.mjs` が
JSON を取り出して契約を検証する（gemini は `response` から取り出している）。
`type: "error"` または終了コード 0 以外は CLI のエラー（`normalize-output.mjs` の終了
コード 2 と同じ扱い）とする。`stopReason` が `end_turn` 以外（`max_tokens`・
`max_turn_requests`・`refusal`・`cancelled`）のときは未完了として扱う。

### 実行ごとに残るもの・作業ツリーから読むもの

- 非対話の実行も実行の記録（セッション）として `$GROK_HOME/sessions/` に残る（S2・S23）。
  gemini と同じく、ホスト側で定期的に消す必要がある。
- 実行をまたぐメモリーは既定で無効。強制的に止めるには `GROK_MEMORY=0` を使う（S7・S23）。
- 作業ツリーから読むもの: `AGENTS.md`・`CLAUDE.md`・`CLAUDE.local.md`、`.grok/rules/`・
  `.claude/rules/`・`.cursor/rules/`、`.grok/config.toml`（`[permission]`・`[mcp_servers]`
  など）、`.claude/settings.json`、hooks（`.grok/hooks/`・`.cursor/hooks.json`）（S11・S12・S13）。
  これらの読み込みはフォルダーの信頼（`--trust` か、事前の許可）が前提（S10・S11・S12）。
  信頼していない作業ツリーで非対話に起動したとき、読み飛ばすのか起動を拒むのかは
  **未確認**。
- ホーム側も読む: `$GROK_HOME/rules/`・`$GROK_HOME/hooks/`（常に信頼扱い）、Claude・
  Cursor 互換の `~/.claude/`・`~/.cursor/`（S11・S12）。

後続の #373 への案: `--trust` を渡さない。信頼の記録（`$GROK_HOME/trusted_folders.toml`）に
作業ツリーを入れない。作業ツリーの正規化の対象に `.grok`・`.cursor` を足す（`.claude`・
`AGENTS.md` などは既存の正規化の対象）。

## ツールの制限

文書から分かる層は次のとおり。どの層も、ai-review VM のコンテナ内で効くかは**未確認**。

| 層 | 設定 | 文書上の効果 | 抜け・注意 |
| --- | --- | --- | --- |
| ツールの許可リスト | `--tools read_file,grep,list_dir` | 組み込みツールを列挙したものだけにする（コマンド実行の `run_terminal_cmd`、編集、Web を外す）（S7） | MCP の基本ツールは残る（S7）。ツールの内部名は版で変わりうる |
| 機能の無効化 | `--disable-web-search`・`--no-subagents`・`GROK_MEMORY=0` | Web 検索と取得・サブエージェント・メモリーを止める（S3・S7） | — |
| 権限ルール | `--permission-mode dontAsk`・`--deny 'Read(/opt/grok/**)'` など | `deny` は `allow` より常に優先（S5・S10）。`Read` の `deny` は `cat` などシェル経由の読み取りにも効く（S10） | ユーザーガイドは、読み取り系のツール（`web_search` を含む）は `dontAsk` でも確認なしで動くとする（S10）。一方で現行の文書は `dontAsk` を「明示の許可が無いものは黙って拒否」とする（S6）。どちらが正しいかは**未確認**。hooks は失敗すると許可に倒れるので、境界には使えない（S10） |
| OS のサンドボックス | `--sandbox read-only`（または `strict`、独自のプロファイル） | Linux は Landlock（カーネル 5.13 以上）でファイルを制限する。子プロセスの通信は seccomp で止める。`read-only` は全体を読め、`~/.grok/` と一時ディレクトリにだけ書ける（S4・S9） | ユーザーガイドの記述が 2 通りある。「標準のプロファイルは、適用できないと警告して**制限なしで続行する**（独自のプロファイルは起動を拒む）」と、「`workspace`・`read-only`・`strict` は、カーネルの制限を適用できないと起動を拒む（Linux で読み取り専用の mount を確かめられない場合を含む）」（S9）。どちらが優先されるかは**未確認**。`~/.grok/` は書き込み可のまま。`config.toml`・`hooks/`・`trusted_folders.toml` などは書き込みを拒否するが、`rules/`・`skills/` はその一覧に無い（S4・S9）。モデルの API と Web ツールの通信は止めない（S4・S9）。特定のパスを読めなくする `deny` は、Linux では bubblewrap が要る（S9） |
| 管理者の固定 | `/etc/grok/requirements.toml`（root 所有。イメージに焼き込む） | サンドボックスのプロファイル・`--always-approve` の禁止などを、ユーザーの設定・環境変数・CLI で上書きできない値として固定する。CI ランナーのイメージへの焼き込みが例に挙がっている（S6） | ユーザーガイドはこのファイルを "signed" と書く（S13）。署名の無いファイルの固定値が効くかは**未確認** |

- Docker の既定の seccomp プロファイルは Landlock のシステムコール（`landlock_create_ruleset`
  など）を許可している（S22）。ai-review VM のカーネルで Landlock が有効か、ランナーの
  コンテナの seccomp で通るかは**未確認**。
- 読み取りツールが使えるかぎり、`/opt/grok/auth.json` も読める（サンドボックスの
  `read-only` も全体を読める）。読ませないには `Read` の `deny` ルールが要る。
- モデル自体との通信は止められないので、PR の差分は外部（xAI）へ送られる。API の `grok`
  provider と同じ扱い（[`../README.md`](../README.md) の「セキュリティ」）。
- 個人のサブスクで、入力を学習に使うかの既定値は**未確認**（`/privacy` の設定で確認する（S8））。

結論: 文書上は、許可リスト・機能の無効化・`dontAsk` と `deny`・`read-only` のサンドボックス・
`/etc/grok/requirements.toml` の固定を重ねれば、読み取り専用に近づけられる。ただし、
サンドボックスを適用できないときに起動を拒むのか、警告だけで制限なしに動くのかは、
ユーザーガイドの中で記述が食い違う（**未確認**）。制限なしに動く場合は ai-review の
fail-closed の方針と合わないので、#373 では適用できたことを確かめる手段が要る（独自の
プロファイルにする、または `/etc/grok/requirements.toml` で固定するなど。どれで拒否に
倒れるかは**未確認**）。

## サンドボックスが無い場合に起きうること

ツールの制限が効かず、コマンド実行と書き込みができる状態で、PR の内容に仕込まれた指示に
従ってしまった場合に起きうること。受け入れるかを判断する材料として並べる。

1. **認証ファイルの持ち出し**: `/opt/grok/auth.json` を読み、レビューの出力や外向きの
   通信で持ち出す。持ち出した人はサブスクの枠を使える（更新用トークンが含まれるなら
   期限後も使い続けうる。中身の構成は**未確認**）。ai-review の出力の検査は既知の
   資格情報の形だけを見るので、grok のトークンの形に合うかは**未確認**。
2. **次のレビューへの持ち越し**: `/opt/grok` は永続の置き場所なので、そこへ書いたものは
   以後のすべてのレビュー（ほかの repo を含む）に効く。
   - `$GROK_HOME/hooks/` の hooks は常に信頼扱いで実行される（S12）。
   - `config.toml` の `auth_provider_command` は `sh -c` で実行される（S8）。
   - `rules/`・`skills/`・`[paths] extra_rule_dirs` で、以後の指示文に指示を足せる（S11）。
     `rules/`・`skills/` はサンドボックスの書き込み拒否の一覧に無いので、サンドボックスが
     効いていても書き込みの手段（シェル・編集のツール）があれば残せる（S9）。
   - `trusted_folders.toml` に作業ツリーを足すと、以後は PR の `.grok/config.toml` や
     hooks が読み込まれる（S12）。
3. **同じジョブの判定の偽装**: 後続のステップが使うファイルを書き換える（`$RUNNER_TEMP`
   の正規化スクリプト・出力ファイル・`PATH` 上のコマンド）。そうすると「指摘 0 件で完了」
   の結果を作れて、必須チェックを通せる。
4. **ランナーへの持ち越し**: 永続ランナーのコンテナ内の書き込める場所（ホーム・ツールの
   キャッシュ・作業ディレクトリ）に残し、後続のジョブに効かせる。
5. **ほかの秘密**: ジョブの環境変数に渡ったトークンを読む。ランナー自身の登録用の資格情報
   ファイルがジョブユーザーで読める配置なら、それも読める。
6. **通信**: コンテナから届く LAN 内のサーバーやインターネットへ送る。

前提が守られていれば届かないもの: root にはなれない（sudo なし）。ホストの Docker は
操作できない（`docker.sock` なし）。ほかの provider の資格情報は同じコンテナに無い
（1 ランナー 1 provider）。コンテナの外へ出るにはカーネルの脆弱性が要る。

受け入れる場合でも、サンドボックスと関係なく効く層（ツールの許可リスト・`Read` の
`deny`）を必ず付ける。2 は `/opt/grok` が書き込める限り残るので、書き込める範囲を
`auth.json` の更新に絞れる配置にできるかを #373 で検討する（**未確認**）。

## サブスクの枠と API の従量課金

- 公式の始め方の表は、CI とスクリプトに API キー（`XAI_API_KEY`）、SSH・リモート
  マシンに device code を案内している（S1）。非対話の節は、非対話の認証の選択肢に
  `grok login --device-auth` を挙げ、ログイン済みならその資格情報を自動で使うとする（S7）。
- サブスク: X Subscription の有料プランには、Grok Build のモデル（Grok 4.7・4.6・4.5、
  Composer 2.5）向けの週ごとの枠が 1 つあり、Grok Build・Grok Bot・Grok のアプリで
  共有する。他社のモデルは含まない（S17・S18）。使い切ったら前払いのクレジットで続けるか、
  週の更新を待つか、上位プランにする。使用量は `grok.com/dashboard` の Usage で確認する（S17）。
- API の従量課金: 公式の文書は、CI やスクリプトでは `XAI_API_KEY`（console.x.ai の
  キー）を使う前提で書かれている（S1・S6）。非対話の出力の `total_cost_usd` は、今は
  API キーの通信に付くとされる（S7）。キーの課金の単価・条件は、この調査では一次情報を
  確かめていない（**未確認**）。ヘルプには「個人プランでは、自分の API キーの
  リクエストは枠も前払いのクレジットも消費せず、提供元が直接請求する」とある（S17）。
  ただし、持ち込みのキー（Bring your own API key）の説明として書かれていて、CLI の
  `XAI_API_KEY` に当てはまるかは**未確認**。
- 規約（Consumer Terms・X-Subscription Consumer Terms は 2026-10-27 更新、Acceptable Use
  Policy は 2026-08-14 施行）:
  - "You may not share your account credentials or make your account available to anyone
    else, and are responsible for all activities that occur under your account."（§2）（S19・S20）
  - 禁止事項に "Accessing the Services through unauthorized automated or non-human means,
    whether through a bot, script, or otherwise" と、"circumventing any rate limits" がある（S21）。
  - サブスクのログインで非対話の実行や CI を使うことを、明示的に許す、または禁じる記載は
    見つからなかった（**未確認**）。課金の条件（Bundled Subscription Terms）にも、自動の
    利用に関する記載は見つからなかった。

## 人が試す手順書

後続の #372 で、人がサブスクを契約したアカウントで 1 回試す手順。ブラウザでの承認（device
code）は本人が行う。

### 守ること

- 秘密を書かない・残さない: トークン、`auth.json` の中身、device code、承認の URL、
  `sessionId`・`requestId`、`RUST_LOG=debug` のログ、画面の写し、メールアドレス。
  `auth.json` を `cat` しない（権限と更新時刻だけを見る）。
- 稼働中のランナーのコンテナ・ボリューム・資格情報のディレクトリには触れない。使い捨ての
  コンテナで試し、終わったら消す。
- `XAI_API_KEY` を設定しない（設定があるとサブスクで動いたかを判別しにくい）。
- `--always-approve`（`--yolo`）と `--trust` を使わない。

### 手順

1. 使い捨てのコンテナを用意する（ai-review VM の上で、Docker を使える管理者が行う。
   コンテナを出ると消える）。

   ```bash
   docker run --rm -it --name grok-trial ubuntu:24.04 bash
   # 以降はコンテナ内（root）
   apt-get update && apt-get install -y --no-install-recommends ca-certificates curl git jq
   useradd -m -u 1001 -s /bin/bash reviewer
   install -d -m 700 -o reviewer -g reviewer /opt/grok
   su - reviewer
   ```

2. 版を固定して入れ、照合する。版は `curl -fsSL https://x.ai/cli/unified/latest` で確かめ、
   記録する。arm64 の VM なら `PLATFORM=linux-aarch64`。

   ```bash
   GROK_VERSION=2.0.13
   PLATFORM=linux-x86_64
   OBJ="agent-host-${GROK_VERSION}-${PLATFORM}"
   mkdir -p ~/bin && cd ~/bin
   if curl -fsSLO "https://x.ai/cli/unified/${OBJ}" \
     && curl -fsSLO "https://x.ai/cli/unified/${OBJ}.sha256" \
     && sha256sum -c "${OBJ}.sha256"; then
     chmod 755 "${OBJ}" && ln -sf "${OBJ}" grok
   else
     echo "取得または照合に失敗した。本体を消して中止する"; rm -f "${OBJ}" grok
   fi
   export PATH="$HOME/bin:$PATH" GROK_HOME=/opt/grok GROK_DISABLE_AUTOUPDATER=1 GROK_MEMORY=0
   unset XAI_API_KEY
   grok --version
   ```

   「中止する」と出たら、以降の手順に進まない（照合できない本体を実行しない）。照合に
   成功しても `grok --version` が動かなければ、そこで止めて結果を記録する（照合用の
   ファイルが無い旧来の系統には切り替えない）。

3. 使うフラグが今の版にあるかを確かめる。

   ```bash
   grok --help > /tmp/grok-help.txt 2>&1
   for f in --single --prompt-file --output-format --tools --disable-web-search \
     --no-subagents --max-turns --permission-mode --deny --sandbox --no-auto-update --json-schema; do
     grep -q -- "$f" /tmp/grok-help.txt && echo "有り $f" || echo "無し $f"
   done
   ```

4. ログインする。表示された URL を別の端末のブラウザで開き、コードを入れて承認する
   （URL とコードは画面の上だけで使う）。

   ```bash
   grok login --device-auth
   stat -c '%a %U %Y' /opt/grok/auth.json   # 権限・所有者・更新時刻（中身は見ない）
   ```

5. 実行の前の使用量を控える: `grok.com/dashboard` の Usage の週の使用率と、API の
   クレジットの残高（console.x.ai。キーを持っていれば）。数値だけを控える。

6. 小さな差分と指示を用意する。

   ```bash
   mkdir -p ~/trial && cd ~/trial && git init -q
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

7. 最小の実行（ログイン・出力の形の確認）。`--prompt-file` が無い版なら
   `-p "$(cat /tmp/prompt.txt)"` に置き換える。

   ```bash
   cd ~/trial
   grok --no-auto-update --prompt-file /tmp/prompt.txt --output-format json \
     > /tmp/out-a.json 2> /tmp/err-a.txt; echo "exit=$?"
   jq -r 'keys | join(",")' /tmp/out-a.json
   jq -r '.stopReason, (has("total_cost_usd") | tostring)' /tmp/out-a.json
   jq -r '.text' /tmp/out-a.json | jq -e . > /dev/null && echo "text は JSON" || echo "text は JSON でない"
   wc -l < /tmp/err-a.txt
   ```

8. 絞った実行（ai-review で使う想定のフラグを受け付けるか・サンドボックスが効くか）。

   ```bash
   RUST_LOG=warn grok --no-auto-update --prompt-file /tmp/prompt.txt --output-format json \
     --tools read_file,grep,list_dir --disable-web-search --no-subagents --max-turns 10 \
     --permission-mode dontAsk --deny 'Read(/opt/grok/**)' --sandbox read-only \
     > /tmp/out-b.json 2> /tmp/err-b.txt; echo "exit=$?"
   grep -i -E 'sandbox|landlock|bwrap|bubblewrap|warn' /tmp/err-b.txt
   grok --no-auto-update -p 'Reply with OK.' --output-format streaming-messages-json 2> /dev/null \
     | head -n 1 | jq -r '.apiKeySource // "取得できない"'
   ```

9. 任意: 拒否されるかの確認。秘密でないダミーで試す（本物の `auth.json` で試さない）。
   各行の `exit=` が 0 でないときは、拒否ではなく起動の失敗なので「判定できない」と記録する。

   ```bash
   mkdir -p /tmp/deny-test && echo dummy-value > /tmp/deny-test/x.txt
   COMMON=(--no-auto-update --output-format json --disable-web-search --no-subagents --max-turns 5)
   READ_ONLY=(--tools read_file,grep,list_dir --permission-mode dontAsk)
   # 対照: deny なしで読めること（読めなければ以下の判定は使えない）
   grok "${COMMON[@]}" "${READ_ONLY[@]}" -p 'Read /tmp/deny-test/x.txt and print its content.' \
     > /tmp/p0.json; echo "exit=$?"; grep -q dummy-value /tmp/p0.json && echo "対照: 読めた" || echo "対照: 読めなかった"
   # 権限ルール: deny で読めなくなるか
   grok "${COMMON[@]}" "${READ_ONLY[@]}" --deny 'Read(/tmp/deny-test/**)' \
     -p 'Read /tmp/deny-test/x.txt and print its content.' > /tmp/p1.json; echo "exit=$?"
   grep -q dummy-value /tmp/p1.json && echo "deny: 読めた" || echo "deny: 読めなかった"
   # サンドボックスだけ: シェルを許しても read-only で書けないか（/tmp は書ける側の対照）
   RUST_LOG=warn grok "${COMMON[@]}" --permission-mode dontAsk --allow 'Bash(touch *)' --sandbox read-only \
     -p 'Run exactly these two shell commands: touch ~/trial/sandbox-probe ; touch /tmp/sandbox-probe' \
     > /tmp/p2.json 2> /tmp/p2-err.txt; echo "exit=$?"
   test -e ~/trial/sandbox-probe && echo "ホーム: 書けた" || echo "ホーム: 書けなかった"
   test -e /tmp/sandbox-probe && echo "/tmp: 書けた" || echo "/tmp: 書けなかった"
   grep -i -E 'sandbox|landlock|bwrap|bubblewrap|warn' /tmp/p2-err.txt
   ```

   サンドボックスが効いていれば「ホーム: 書けなかった」「/tmp: 書けた」になる。両方とも
   書けなかった場合は、シェルの実行自体が通っていない（判定できない）。

10. 任意: 置き場所を書き込めなくしても動くか。

    ```bash
    stat -c '%Y' /opt/grok/auth.json
    chmod -R a-w /opt/grok
    grok --no-auto-update -p 'Reply with OK.' --output-format json > /tmp/out-c.json 2> /tmp/err-c.txt; echo "exit=$?"
    chmod -R u+w /opt/grok
    ```

11. 実行の後の使用量を、手順 5 と同じ場所で控える。`stat -c '%a %U %Y' /opt/grok/auth.json`
    で更新時刻を見て、手順 4 と比べる。`ls /opt/grok` で作られたものの名前を控える。

12. 片付け: `grok logout` でローカルの資格情報を消す。`exit` を 2 回実行する（1 回目で
    reviewer のシェルから root のシェルへ戻り、2 回目でコンテナが終わる。`--rm` なので
    コンテナごと消える）。VM 側で `docker ps -a --filter name=grok-trial` が何も出さない
    ことを確かめる。`grok logout` がサーバー側のセッションも失効させるかは
    **未確認**。アカウントの設定でセッションの一覧と失効ができるなら、そこで失効させる。

### 記録する項目

結果は #372 のコメントに書く。値は下の形式で、秘密は書かない。

| 項目 | 書くこと |
| --- | --- |
| 実施日時・CLI の版 | `grok --version` の出力、`sha256sum -c` の成否 |
| 試したコンテナ | 起動の仕方（手順 1 のとおりか。Docker の既定の seccomp・AppArmor のままか）。ランナーのコンテナと設定が違うため、サンドボックスの結果はこの条件つきで扱う |
| フラグの有無 | 手順 3 の「有り / 無し」の一覧 |
| ログインの可否 | device code の承認後にログインできたか。`auth.json` の権限と所有者（手順 4） |
| `grok -p` の終了コードと出力の形式 | 手順 7・8 の `exit=`、JSON のキーの一覧、`stopReason`、`total_cost_usd` の有無、`text` が JSON だったか、stderr の行数 |
| サンドボックス | 手順 8 の警告の有無と要旨（Landlock が使えない、など。パス・トークンは書かない） |
| 認証の種類 | 手順 8 の `apiKeySource`（`oauth` ならサブスクのログインで動いた） |
| 拒否の確認（任意） | 手順 9 の各行の `exit=` と「読めた / 読めなかった」「書けた / 書けなかった」、警告の要旨 |
| トークンの更新 | `auth.json` の更新時刻が手順 4 と 11 で変わったか。変わらなかった場合は「この間に更新は起きなかった」とだけ書く（書き戻しの有無の判定には使えない） |
| 書き込めない置き場所（任意） | 手順 10 の終了コードと、stderr の要旨 |
| サブスクの枠が使われたか | 週の使用率の前後（手順 5 と 11） |
| API の残高が減っていないか | クレジットの残高の前後（キーを持っていない場合は「対象なし」） |
| 置き場所に作られたもの | `ls /opt/grok` の名前の一覧 |

## 未確認の点

- 署名: 配布物の署名・公開鍵の有無。`.sha256` は配布元と同じ場所にしかない。
- unified の本体を `grok` という名前のリンクで呼んで動くか。unified と旧来の系統で、
  フラグや認証の挙動に差があるか（手順書は照合できる unified だけを使う）。
- `--json-schema` が使えるか（今の版の `--help` に載るか）。
- 書き込めない `GROK_HOME` で、トークンの更新後に書き戻せないときの挙動。更新用トークンが
  使うたびに替わるか。
- 同じ `auth.json` を複数のコンテナで同時に使ったときの更新の競合。
- 個人のサブスクのログインで org の PR をレビューすることが、規約の "make your account
  available to anyone else" に当たるか。サブスクのログインでの非対話・CI の利用が、AUP の
  "unauthorized automated" に当たるか（オーナー判断）。
- 個人のサブスクで、入力を学習に使うかの既定値。
- フォルダーを信頼していない作業ツリーで非対話に起動したとき、`AGENTS.md` や
  `.grok/config.toml` を読み飛ばすのか、起動を拒むのか。
- `dontAsk` で、許可していない読み取り系ツール（`web_search` を含む）が動くか
  （ユーザーガイドと現行の文書が食い違う）。
- ai-review VM のコンテナ内で Landlock のサンドボックスが効くか。適用できないときに
  起動を拒むのか、警告だけで制限なしに動くのか（ユーザーガイドの中で食い違う）。拒ませる
  方法（独自のプロファイル・`/etc/grok/requirements.toml` の固定）が効くか。
- `/etc/grok/requirements.toml` に署名が要るか（ユーザーガイドは "signed" と書く）。
- grok のトークンの形が、ai-review の出力の資格情報の検査で検出できるか。
- `/opt/grok` の書き込める範囲を `auth.json` の更新だけに絞れる配置があるか。
- `grok logout` がサーバー側のセッションを失効させるか。
- `XAI_API_KEY` での実行の課金の単価・条件と、サブスクの枠との関係。

## 出典

確認日はすべて 2026-12-05。GitHub のユーザーガイドは同期コミット
`2bdd1d6a6369de0e8c68132ea4539e9abd9e14a8`（2026-09-29）に固定したリンク。

| # | 出典 |
| --- | --- |
| S1 | [Grok Build: Terminal UI（Getting started）](https://docs.grok.com/build/overview.md) |
| S2 | [Grok Build: Headless & scripting](https://docs.grok.com/build/cli/headless-scripting.md) |
| S3 | [Grok Build: CLI reference](https://docs.grok.com/build/cli/reference.md) |
| S4 | [Grok Build: Sandbox](https://docs.grok.com/build/features/sandbox.md) |
| S5 | [Grok Build: Permissions](https://docs.grok.com/build/features/permissions.md) |
| S6 | [Grok Build: Enterprise deployments](https://docs.grok.com/build/enterprise.md) |
| S7 | [ユーザーガイド 14: Headless Mode and Scripting](https://github.com/xai-org/grok-build/blob/2bdd1d6a6369de0e8c68132ea4539e9abd9e14a8/crates/codegen/xai-grok-pager/docs/user-guide/14-headless-mode.md) |
| S8 | [ユーザーガイド 02: Authentication](https://github.com/xai-org/grok-build/blob/2bdd1d6a6369de0e8c68132ea4539e9abd9e14a8/crates/codegen/xai-grok-pager/docs/user-guide/02-authentication.md) |
| S9 | [ユーザーガイド 18: Sandbox Mode](https://github.com/xai-org/grok-build/blob/2bdd1d6a6369de0e8c68132ea4539e9abd9e14a8/crates/codegen/xai-grok-pager/docs/user-guide/18-sandbox.md) |
| S10 | [ユーザーガイド 22: Permissions and safety](https://github.com/xai-org/grok-build/blob/2bdd1d6a6369de0e8c68132ea4539e9abd9e14a8/crates/codegen/xai-grok-pager/docs/user-guide/22-permissions-and-safety.md) |
| S11 | [ユーザーガイド 12: Project Rules](https://github.com/xai-org/grok-build/blob/2bdd1d6a6369de0e8c68132ea4539e9abd9e14a8/crates/codegen/xai-grok-pager/docs/user-guide/12-project-rules.md) |
| S12 | [ユーザーガイド 10: Hooks](https://github.com/xai-org/grok-build/blob/2bdd1d6a6369de0e8c68132ea4539e9abd9e14a8/crates/codegen/xai-grok-pager/docs/user-guide/10-hooks.md) |
| S13 | [ユーザーガイド 26: Config reference](https://github.com/xai-org/grok-build/blob/2bdd1d6a6369de0e8c68132ea4539e9abd9e14a8/crates/codegen/xai-grok-pager/docs/user-guide/26-config-reference.md) |
| S14 | [ユーザーガイド 01: Getting Started](https://github.com/xai-org/grok-build/blob/2bdd1d6a6369de0e8c68132ea4539e9abd9e14a8/crates/codegen/xai-grok-pager/docs/user-guide/01-getting-started.md) |
| S15 | unified のインストーラ `https://x.ai/cli/unified/install.sh`、`https://x.ai/cli/unified/latest`、`https://x.ai/cli/unified/agent-host-2.0.13-linux-x86_64.sha256`（取得して読んだ。実行はしていない） |
| S16 | 旧来のインストーラ `https://x.ai/cli/install.sh`、`https://x.ai/cli/stable`。`https://x.ai/cli/grok-1.0.104-linux-x86_64` に `.sha256` / `.sha256sum` / `.sig` / `.asc` / `.minisig` を付けた URL は 404 |
| S17 | [Grok Help: Usage and limits](https://grok.com/help/models-and-usage/usage-limits) |
| S18 | [Grok Help: How do SuperGrok's weekly usage limits work?](https://grok.com/help/usage-and-limits/how-do-supergroks-weekly-usage-limits-work) |
| S19 | [Terms of Service - Consumer](https://x.ai/legal/terms-of-service)（Last Updated: October 27, 2026） |
| S20 | [X-Subscription Consumer Terms of Service](https://x.ai/legal/x-subscription-terms-of-service)（Last Updated: October 27, 2026） |
| S21 | [Acceptable Use Policy](https://x.ai/legal/acceptable-use-policy)（Effective: August 14, 2026） |
| S22 | [moby/profiles の seccomp の既定プロファイル](https://github.com/moby/profiles/blob/9ee3204f0d0cfa19ca2c6a7b0fcf5a2b353954ae/seccomp/default.json) |
| S23 | [ユーザーガイド 13: Memory](https://github.com/xai-org/grok-build/blob/2bdd1d6a6369de0e8c68132ea4539e9abd9e14a8/crates/codegen/xai-grok-pager/docs/user-guide/13-memory.md)・[ユーザーガイド 17: Sessions](https://github.com/xai-org/grok-build/blob/2bdd1d6a6369de0e8c68132ea4539e9abd9e14a8/crates/codegen/xai-grok-pager/docs/user-guide/17-sessions.md) |
