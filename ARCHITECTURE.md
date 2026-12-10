# ARCHITECTURE.md — 設計詳細

## コンポーネント

| 層 | 実体 | 待ち受け | 役割 |
|---|---|---|---|
| MCP サーバー | Desktop Commander（`npx -y @wonderwhy-er/desktop-commander`、stdio） | — | ファイル操作・ターミナル等のツール25件を提供 |
| ブリッジ | supergateway（streamable HTTP 化） | 127.0.0.1:8010 のみ | stdio ⇄ HTTP 変換 |
| 認証プロキシ | `proxy/server.py`（Python 標準ライブラリのみ、依存ゼロ） | 127.0.0.1:8020 | OAuth 2.0 認可サーバー + Bearer 検証 + `/mcp` のリバースプロキシ |
| 公開 | Tailscale Funnel / Cloudflare Tunnel 等 | 公開ホストのポートルート | HTTPS 終端。プロキシだけを公開する |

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

- 承認成功時に `mcp_owner=<exp>.<HMAC-SHA256(exp)>` を Set-Cookie（HttpOnly / Secure / SameSite=Lax / Path=/oauth）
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
- タイムアウト: 通常リクエストは `MCP_UPSTREAM_TIMEOUT`（既定 120秒）、SSE ストリーム（`GET /mcp` / `text/event-stream`）は `MCP_STREAM_TIMEOUT`（既定 0 = 無制限）を適用し、長寿命ストリームが 120秒で強制切断されないようにしている
- ログには認可コードやトークンを出さない（authorize / token / mcp の行は秘匿パターンをマスク）

## セキュリティモデル

- 信頼境界はプロキシの手前まで。Desktop Commander は任意コマンド実行を含むフル操作ツールなので、上流2層は localhost から出さない
- 門番は `owner_code` の知識のみ（個人運用前提）。公開ホストを知る第三者でも、DCR はできても承認を通過できない。総当たり対策として `POST /oauth/authorize` 失敗時に回数制限（既定5分間に5回失敗で 429、`MCP_AUTH_FAIL_WINDOW` / `MCP_AUTH_FAIL_MAX`、単調クロック `time.monotonic()` 使用）を設けている（ログイン済み `mcp_owner` Cookie があるオーナー操作は先に判定するため外部からの失敗連打で締め出されない）
- `POST /oauth/register`（DCR）には時間窓レートリミット（既定1時間に30件、`MCP_DCR_WINDOW` / `MCP_DCR_MAX_PER_WINDOW`）と保存クライアント数上限（既定200件、`MCP_DCR_MAX_CLIENTS`。上限到達時はトークン未使用の古いクライアントから整理）を設けて `store.json` 肥大化を防ぐ
- ワンクリック承認（ログイン Cookie のみでの `POST /oauth/authorize`、信頼リスト内のホスト限定）では、`GET /oauth/authorize` が発行する Cookie バインド済み署名付き短命 CSRF トークン（`mcp_owner` Cookie の SHA-256・`client_id`・`redirect_uri` に紐付け、15分有効）を必須とし、あわせて `frame-ancestors 'none'` / `X-Frame-Options: DENY` と承認画面上の `redirect_uri` 明示表示を行う
- 秘密ファイル（`owner_code` / `master_bearer` / `cookie_secret` / `store.json`）は `os.open(..., 0o600)` + `fsync` で作成し、`store.json` は変更時のみ一時ファイル + `os.replace` で原子的に更新する（未認証 `/mcp` リクエストでのディスク書き込みを抑止）
- `redirect_uri` の完全一致・フラグメント/userinfo 拒否、PKCE S256 限定（`plain` 不許可）、認可コードの単回使用、CL/TE 同時指定・負チャンクサイズ拒否、上流への `Cookie` 非転送で標準的な防御を揃えている
