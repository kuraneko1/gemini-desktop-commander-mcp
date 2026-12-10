# ARCHITECTURE.md — 設計詳細

## コンポーネント

| 層 | 実体 | 待ち受け | 役割 |
|---|---|---|---|
| MCP サーバー | Desktop Commander（`~/services/mcp-bridge` に固定導入、`node <entry>` で起動、stdio） | — | ファイル操作・ターミナル等のツール25件を提供。supergateway がセッションごとに子プロセスとして起動する |
| ブリッジ | supergateway（同じ `~/services/mcp-bridge`、streamable HTTP・stateful） | 127.0.0.1:8010 のみ | stdio ⇄ HTTP 変換 |
| 認証プロキシ | `proxy/server.py`（Python 標準ライブラリのみ、依存ゼロ） | 127.0.0.1:8020 | OAuth 2.0 認可サーバー + Bearer 検証 + `/mcp` のリバースプロキシ |
| 公開 | Tailscale Funnel / Cloudflare Tunnel 等 | 公開ホストのポートルート | HTTPS 終端。プロキシだけを公開する |

## 常駐構成（OS 別）とアップデート

| | Linux | macOS | Windows |
|---|---|---|---|
| インストーラ | `systemd/install.sh <host>` | `launchd/install.sh <host>` | `windows/install-tasks.ps1 -PublicHost <host>` |
| 常駐の仕組み | systemd ユーザーサービス（`Restart=always`） | LaunchAgent（`KeepAlive`） | タスクスケジューラ（ログオン時。`wscript.exe` + `run-hidden.vbs` で非表示起動） |
| ログ | journald | `~/Library/Logs/*.log`（起動時に 10MB 超なら `.old` へ） | `~/.config/mcp-auth-proxy/{bridge,proxy}.log`（UTF-8、起動時に 10MB 超なら `.old` へ） |

- **固定導入（issue #8）**: supergateway と Desktop Commander は `bridge/package.json`（semver 範囲）を `~/services/mcp-bridge/` にコピーして `npm update` で導入し、各パッケージの `package.json` の `bin` から解決したエントリポイントを `node` の絶対パスで直接起動する（npx も `.bin` のシムも使わない）。`npx -y` 構成では、長期稼働中に `~/.npm/_npx/<hash>/` が消えると、メモリ上の supergateway がセッションのたびに自分の `package.json` を読もうとして ENOENT のスタックトレースを出し続けていた。範囲指定にしているのは、supergateway の CLI（`--host` など安全に関わるフラグを含む）のメジャー変更を勝手に取り込まず、同じ範囲を CI で検証するため。範囲内の更新はインストーラの再実行で入る
- **`--stdio` の引用**: supergateway は `--stdio` の文字列を shell 経由（POSIX は `/bin/sh -c`、Windows は `cmd.exe /d /s /c`）で起動する。Linux / macOS は node と Desktop Commander のパスをそれぞれシングルクォートで囲む。Windows は二重の引用（外側の cmd.exe と node の引数解析）を避けるため、作業ディレクトリを `%USERPROFILE%`、`PATH` の先頭をインストール時の node のディレクトリにしたうえで、引用符も空白も含まない相対パス（`node.exe services\mcp-bridge\node_modules\...`）を渡す
- **node の絶対パス**: launchd / systemd の `PATH` は最小限なので、インストーラが node / python3 の絶対パスを plist / ユニットに書き込む（Windows は `~/services/mcp-bridge/node-path.txt`）。fnm の一時パスだけは実体に解決し、Homebrew や nvm のパスはそのまま使う
- **冪等なアップデート**: Linux / macOS のインストーラは「ポート使用者の確認 → ブリッジの `npm update` → ファイルと常駐設定の更新 → 旧プロセスの停止 → 起動 → 127.0.0.1:8010 の待ち受けと `/healthz` の確認」の順に行う（更新中も旧サービスは動いている）。Windows は実行中のファイル（ネイティブモジュール等）がロックされるため、先に旧プロセスを止めてから更新し、更新に失敗したら元のタスクを起動し直してエラーにする。ポートがこのリポジトリ以外のプロセス（Linux は cgroup のユニット名、macOS は launchd ジョブのプロセスツリー、Windows はコマンドラインとプロセスツリーで判定）に使われていれば何も変更せずに止まる。Linux は `enable --now` ではなく明示的に `restart` する（稼働中のプロセスは `enable --now` では置き換わらない）。macOS は `bootout` の完了とポート解放を待ってから `bootstrap` する
- **Windows のプロセス掃除（issue #6）**: `Stop-ScheduledTask` はタスクの最上位プロセス（`wscript.exe`）しか終了しないため、`powershell` / `cmd` / `node` / `python` の子プロセスが 8010 / 8020 を握ったまま残り、既定の `MultipleInstances = IgnoreNew` と相まって旧 `server.py` が動き続けていた。install / uninstall はタスク停止後、コマンドラインがサービスディレクトリ（`start-*.ps1`・`run-hidden.vbs`・`server.py`）、ブリッジディレクトリ、または旧構成の「supergateway + desktop-commander + 同じポート」に一致する自分のユーザーのプロセスと、その子孫（PID 再利用を作成時刻で除外）だけを終了し、ポートが空くまで待つ。名前だけでは判定しないので、Claude Desktop などが起動した Desktop Commander は対象外
- **ログ**: macOS は `launchd/run-with-log.sh` が起動のたびにローテーションしてから `exec` する（launchd が監視する PID は変わらない）。Windows は起動スクリプトがローテーションし、出力の追記は `cmd.exe` の `>>` で行う（Windows PowerShell 5.1 の `>>` は UTF-16LE で書き、stderr をエラーレコードで包むため使わない）。supergateway の既定のログレベル（info）は MCP メッセージ本文をそのまま記録する

## なぜポートルートが必要か

Gemini に限らず RFC 9728 準拠のクライアントは、MCP サーバーの URL から **オリジン（ポートルート）の `/.well-known/oauth-protected-resource`** を取得して認可サーバーの場所を発見する。`https://host/some/path/mcp` のようにパス配下に置くと、発見先がずれて別サーバーと誤認される。そのため公開ホストはこの用途に1つ占有し、ルートにプロキシを置く。

## OAuth フロー

実装しているエンドポイント:

- `GET /.well-known/oauth-protected-resource`（RFC 9728）
- `GET /.well-known/oauth-authorization-server`（RFC 8414）
- `POST /oauth/register` — Dynamic Client Registration（RFC 7591）。`redirect_uri` は https（localhost のみ http 可）を必須とし、登録済み URI 以外へのリダイレクトは拒否
- `GET /oauth/authorize` — 承認フォーム。未登録の `client_id` は拒否（GET での自動登録はしない）
- `POST /oauth/authorize` — `owner_code`（またはログイン Cookie）を確認して認可コードを発行（10分・単回使用）
- `POST /oauth/token` — `authorization_code`（PKCE S256 検証。public クライアントは S256 必須）と `refresh_token` の2グラントのみ。`client_credentials` は owner 承認を迂回できるため廃止済み

## トークン寿命の設計（このリポジトリの要点）

| 対象 | 既定 | 環境変数 | 狙い |
|---|---|---|---|
| アクセストークン | 30日 | `MCP_ACCESS_TTL`（秒） | クライアントのリフレッシュ実装が雑でも切れにくくする |
| リフレッシュトークン | 無期限・**非ローテーション** | `MCP_REFRESH_TTL`（秒、0=無期限）/ `MCP_REFRESH_ROTATE=1` | ローテーションに失敗したクライアントが接続ごと死ぬ事故を防ぐ。同じトークンで何度でも更新可 |
| 認可コード | 10分・単回 | — | 標準どおり短く |
| ログイン Cookie | 30日 | `MCP_OWNER_COOKIE_TTL`（秒） | 承認済みブラウザの再承認をワンクリック化 |

リフレッシュトークンをローテーションしないのは、セキュリティの教科書的には弱めの選択だが、「個人のマシンを、本人のクライアント1つが使う」前提では、接続が死んで再登録になる実害のほうが大きいという判断による。気になる場合は `MCP_REFRESH_ROTATE=1` で標準動作に戻せる。

## ログイン Cookie

- 承認成功時に `mcp_owner=<exp>.<HMAC-SHA256(exp)>` を Set-Cookie（HttpOnly / Secure / SameSite=Lax / Path=/oauth）。`owner_code` 承認では毎回再発行し、ワンクリック承認では残り有効期間が半分を切ったときだけ再発行する（CSRF トークンの紐付け先を変えず、同じ承認ページの再送信を失敗させないため）
- 署名鍵は `cookie_secret`（設定ディレクトリ内、0600）。`owner_code` そのものは Cookie に入れない
- フォーム表示時と送信時の両方で検証し、有効かつ **`redirect_uri` のホストが信頼リスト（`MCP_TRUSTED_REDIRECT_HOSTS`、既定 `oauth-redirect.googleusercontent.com,gemini.google.com`、完全一致）にある場合のみ**、入力欄を出さず「ログイン済みです。ボタンを押すだけで承認できます。」と表示する。信頼リスト外のホストは Cookie があっても毎回 `owner_code` 必須で、画面に警告を出す（DCR は誰でもできるため、攻撃者が登録したクライアントをワンクリックで承認させないため）

## 永続化

- 設定ディレクトリ（既定 `~/.config/mcp-auth-proxy`、0700）に `store.json`（0600）を置き、クライアント登録・認可コード・アクセストークン・リフレッシュトークンを保存する。再起動しても Gemini 側の登録が失効しない
- 書き込みは一時ファイル + `os.replace` で原子的に行い、読み込み時に期限切れのエントリを削除する
- `owner_code` / `master_bearer` はリクエストごとにファイルを読み直すため、書き換えれば再起動なしで反映される

## /mcp プロキシ

- Bearer 検証: 発行済みアクセストークン、または `master_bearer`（スクリプト用）
- 未認証時は 401 と `WWW-Authenticate: Bearer resource_metadata="..."` を返し、クライアントを発見フローへ誘導する（`HEAD /mcp` の接続プローブにも 501 ではなく 401 で応答）
- HTTP/1.1 でリクエスト/レスポンスを転送し、SSE（`text/event-stream`）は `read1()` + `Transfer-Encoding: chunked` + 即時 `flush()` でバッファリングせずリアルタイム転送する。上流は supergateway の `/mcp` 固定
- 未読のリクエストボディは応答前に一元的に読み捨てる（上限 4MB）。読み捨てられない場合は `Connection: close` で接続を閉じる（401 などで本文を読まずに返すと、keep-alive 接続に残った本文が次のリクエストとして解釈され `400 Bad request syntax` になっていた）。ボディ形式不正は 400、上限超過は 413
- タイムアウト: 通常リクエストは `MCP_UPSTREAM_TIMEOUT`（既定 120秒）、SSE（`GET /mcp` / `text/event-stream`）のアイドル上限は `MCP_STREAM_TIMEOUT`（既定 0 = 無制限。SSE は長時間無通信でも正常なため）。切断済み・半開きのクライアントは両ソケットの TCP keepalive（約2分で判定）と `GET /mcp` 中継中のクライアントソケット監視で検知し、即座に上流接続を閉じる
- ログには認可コードやトークンを出さない（authorize / token / mcp の行は秘匿パターンをマスク）

## セキュリティモデル

- 信頼境界はプロキシの手前まで。Desktop Commander は任意コマンド実行を含むフル操作ツールなので、上流2層は localhost から出さない
- 門番は `owner_code` の知識のみ（個人運用前提）。公開ホストを知る第三者でも、DCR はできても承認を通過できない。総当たり対策として `POST /oauth/authorize` 失敗時に回数制限（既定5分間に5回失敗で 429、`MCP_AUTH_FAIL_WINDOW` / `MCP_AUTH_FAIL_MAX`、単調クロック `time.monotonic()` 使用）を設けている（ログイン済み `mcp_owner` Cookie があるオーナー操作は先に判定するため外部からの失敗連打で締め出されない）
- `POST /oauth/register`（DCR）には時間窓レートリミット（既定1時間に30件、`MCP_DCR_WINDOW` / `MCP_DCR_MAX_PER_WINDOW`）と保存クライアント数上限（既定200件、`MCP_DCR_MAX_CLIENTS`。上限到達時はトークン未使用の古いクライアントから整理）を設けて `store.json` 肥大化を防ぐ
- ワンクリック承認（ログイン Cookie のみでの `POST /oauth/authorize`、信頼リスト内のホスト限定）では、`GET /oauth/authorize` が発行する Cookie バインド済み署名付き短命 CSRF トークン（`mcp_owner` Cookie の SHA-256・`client_id`・`redirect_uri` に紐付け、15分有効）を必須とし、あわせて `frame-ancestors 'none'` / `X-Frame-Options: DENY` と承認画面上の `redirect_uri` 明示表示を行う。Cookie 発行前に表示した承認ページの再送信は `owner_code` 付きなら通常の `owner_code` 承認として扱い、なしなら `invalid_csrf`。承認ページの CSP は `form-action 'self' https:`（ループバック http の `redirect_uri` はそのオリジンも追加。Chromium はフォーム送信後のリダイレクト連鎖の各ホップにも `form-action` を適用するため。理由は SECURITY.md）
- 秘密ファイル（`owner_code` / `master_bearer` / `cookie_secret` / `store.json`）は `os.open(..., 0o600)` + `fsync` で作成し、`store.json` は変更時のみ一時ファイル + `os.replace` で原子的に更新する（未認証 `/mcp` リクエストでのディスク書き込みを抑止）
- `redirect_uri` の完全一致・フラグメント/userinfo 拒否、PKCE S256 限定（`plain` 不許可）、認可コードの単回使用、CL/TE 同時指定・負チャンクサイズ拒否、上流への `Cookie` 非転送で標準的な防御を揃えている
