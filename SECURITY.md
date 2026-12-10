# SECURITY.md — セキュリティ設計と保護範囲

このリポジトリは、インターネットから HTTPS 公開する認証プロキシ（`proxy/server.py`）の背後に `supergateway`（`127.0.0.1:8010`）と Desktop Commander（stdio）を隔離し、個人マシンの MCP 接続を保護する構成です。

## 何が守れているか

### 1. ネットワーク隔離と認証（OAuth 2.0）

| 脅威・対象 | 実装されている防御 |
| :--- | :--- |
| **MCP 本体の直接露出** | `supergateway` は `--host 127.0.0.1` 固定。外部公開は認証プロキシ（`127.0.0.1:8020`）のみ |
| **秘密値のタイミング攻撃** | `owner_code` / `master_bearer` / `client_secret` / HMAC 署名はすべて `hmac.compare_digest` で定数時間比較 |
| **承認迂回・不正クライアント** | `client_credentials` グラントを廃止。未登録 `client_id` による `GET /oauth/authorize` での自動登録を拒否 |
| **認可コード横取り・再利用** | 認可コードは 24 バイト乱数・10分失効・単回使用（交換時に即削除）。PKCE は **`S256` のみ許可**（`plain` 拒否、public クライアントは PKCE 必須） |
| **オープンリダイレクト** | `redirect_uri` は登録済み URI との完全一致を検証し、`https`（loopback のみ `http` 可）以外・フラグメント（`#`）・userinfo・制御文字を拒否 |

### 2. ブラウザ承認・セッション保護

| 脅威・対象 | 実装されている防御 |
| :--- | :--- |
| **Cookie 窃取・改ざん** | `mcp_owner` Cookie は HMAC-SHA256 署名付き、`HttpOnly; Secure; SameSite=Lax; Path=/oauth`（`owner_code` 本体は Cookie に含めない） |
| **ワンクリック承認の CSRF** | Cookie のみでの `POST /oauth/authorize` には、`mcp_owner` Cookie の SHA-256・`client_id`・`redirect_uri` に紐付く署名付き短命 CSRF トークン（15分有効）を必須化。未認証 GET で取得したトークンの流用を拒否。トークンが現在の Cookie に紐付いていない送信（Cookie 発行前に表示した承認ページの再送信＝二度押し・戻る/再読み込み・ブラウザの再試行）は、`owner_code` が付いている場合に限り通常の `owner_code` 承認として扱う（失敗回数制限・定数時間比較もそのまま適用）。`owner_code` なしなら従来どおり `invalid_csrf` で拒否する。ワンクリック承認では、Cookie の残り有効期間が半分を切るまで Cookie を再発行しない（再発行するとトークンの紐付け先が変わり、同じページの再送信が失敗するため） |
| **クリックジャッキング・XSS** | `Content-Security-Policy`（`default-src 'none'; style-src 'unsafe-inline'; form-action 'self' [ループバック http の登録オリジン] https:; base-uri 'none'; frame-ancestors 'none'`）、`X-Frame-Options: DENY`、`X-Content-Type-Options: nosniff`、`Referrer-Policy: no-referrer`、全出力の HTML エスケープ。`form-action` を `https:` 全体にしている理由は下記「CSP `form-action` に `https:` を許可している理由」を参照 |
| **承認画面のフィッシング** | 承認画面に `client_name`（未検証と明記）/ `client_id` に加えて **リダイレクト先ホストを大きく表示**。`/oauth/authorize` は CORS 許可対象から除外 |
| **攻撃者が登録したクライアントのワンクリック承認** | DCR は誰でも実行できるため、ログイン Cookie だけでの承認（ワンクリック）は `redirect_uri` のホストが `MCP_TRUSTED_REDIRECT_HOSTS`（既定 `oauth-redirect.googleusercontent.com,gemini.google.com`、完全一致）にある場合のみ。それ以外は Cookie があっても毎回 `owner_code` 必須で、警告を表示 |
| **非ASCII文字による認証処理のクラッシュ** | 秘密値の比較は UTF-8 の bytes に変換して `hmac.compare_digest`（`_ct_eq`）。非ASCIIの `owner_code` も使え、非ASCIIのトークン等を送られても 401/403 で拒否 |

### 3. 総当たり・DoS・HTTP プロキシ層

| 脅威・対象 | 実装されている防御 |
| :--- | :--- |
| **`owner_code` 総当たり** | 失敗回数制限（既定5分間に5回失敗で `429` + `Retry-After`、単調クロック `time.monotonic()` 使用）。信頼リスト内ホストへのログイン済み `mcp_owner` Cookie ワンクリック承認は先に評価するため、外部からの失敗連打でオーナーが締め出されない |
| **DCR 枠枯渇・ストレージ肥大** | `POST /oauth/register` に時間窓レート制限（既定1時間30件）と保存クライアント上限（既定200件、超過時はトークン未使用の古いクライアントから自動整理） |
| **未認証 `/mcp` の I/O DoS** | `_check_mcp_auth` は期限切れ削除が発生した時だけ `store.json` を書き戻す（通常・失敗リクエストでのディスク書き込みなし） |
| **HTTP Smuggling / OOM / 情報漏洩** | `Transfer-Encoding` と `Content-Length` の同時指定・複数 CL・不正な CL・`chunked` 以外の TE・壊れたチャンク形式は `400`、ボディ上限（4MB）やチャンク数上限の超過は `413` で拒否し、どちらも `Connection: close` で接続を閉じる。チャンクサイズは厳格な16進正規表現（負数 OOM 防止）、トレーラー行数上限・ソケットタイムアウト（既定30秒）を設定。上流への `Cookie` 非転送、`502` / `500` 応答での内部エラー詳細非露出、ログ内の `bearer` / `code=` / `secret` / `access_token` / `refresh_token` / 発行トークン接頭辞（`mcp_at_` 等）を含む行のマスク |
| **keep-alive 上の要求取り違え（desync）** | ハンドラがボディを読まずに応答する経路（`401`・`404`・`405`・`429`・`OPTIONS`・`HEAD`・例外時の `500` など）でも、未読ボディは応答ヘッダ送出前に一元的に読み捨てる（上限 4MB・読み取りタイムアウト付き）。読み捨てられない場合（形式不正・上限超過・タイムアウト）は `Connection: close` を付けて接続を閉じ、残りを短時間吸収してから閉じる（RST で応答が失われないように）。未読ボディが次のリクエスト行として解釈され、その内容がログに出る問題を防ぐ |
| **切断済み・半開き接続の滞留** | クライアント・上流の両ソケットで TCP keepalive を有効化（約60秒無通信で探査開始・約2分で切断判定。Linux / macOS / Windows それぞれの方式で設定し、未対応 OS では無視）。`GET /mcp` の SSE 中継中はクライアントソケットを監視し、切断（FIN/RST/keepalive 失敗）を検知したら即座に上流接続を閉じる（上流の MCP セッションも解放される）。SSE のアイドル上限 `MCP_STREAM_TIMEOUT` は既定 0（無制限）のまま。SSE は長時間無通信でも正常なため、死活は上記の仕組みで判定する |

### 4. 秘密ファイルと承認代行スクリプト

- **秘密ファイル保護**: 設定ディレクトリ `0700`、`owner_code` / `master_bearer` / `cookie_secret` / `store.json` は `os.open(..., 0o600)` + `fsync` で作成し、`store.json` は一時ファイル + `os.replace` で原子的に更新（Windows では `%USERPROFILE%` の既定 NTFS ACL に依存）。
- **一時リダイレクト（`proxy/approve_redirect.py`）**: 192bit ランダムトークン、初回 302 返却で即自動終了（ワンショット。同時アクセスでも 302 は1回だけ）、既定 180 秒 TTL で自動終了、`Cache-Control: no-store` / `Referrer-Policy: no-referrer` を付与。接続ごとにスレッドで処理し、各接続に 10 秒のソケットタイムアウトを設定するため、無通信の接続が居座っても本物のリダイレクトや終了を妨げない。
- **`redirect_uri` の入力制限**: ASCII のみ・1件 2048 文字以内・1クライアント 10 件まで（DCR は認証なしで実行でき、`store.json` は `/mcp` の各リクエストで読み込まれるため、肥大化を防ぐ）。

## 設計上のトレードオフ・保護範囲外

以下は利便性とのトレードオフまたはプロキシ層の責務外です。理解したうえで運用してください。

- **長寿命トークン（既定値）**: 接続切れ防止のため、アクセストークン 30日・リフレッシュトークン無期限/非ローテーションを既定としています。厳格化する場合は環境変数 `MCP_ACCESS_TTL` / `MCP_REFRESH_TTL` / `MCP_REFRESH_ROTATE=1` を設定してください。
- **認証通過後のツール実行権限**: Desktop Commander 自体は任意コマンド実行を含むフル操作ツールです。正当なトークン経由の呼び出し内容やプロンプトインジェクションはプロキシ層では制限しません。
- **nginx 相乗り（同一オリジン）**: 既存アプリと同じホスト名に相乗りする場合、既存アプリ側に XSS があると同一オリジン制約上 `mcp_owner` Cookie 経由で承認を突破され得ます。安全性を優先する場合は専用ホスト名で分離してください。
- **`owner_code` を入力して承認する場合**: 信頼リスト外のクライアントでも、`owner_code` を入力すれば承認できます。承認画面のリダイレクト先ホストを必ず確認し、心当たりのないものは承認しないでください。
- **登録枠・失敗回数の共有**: DCR（既定1時間30件）と `owner_code` 失敗回数制限は全体で共有です。第三者が枠を使い切ると、新規登録や Cookie なしの承認が一時的にできなくなることがあります（Funnel 経由では接続元 IP を取得できないため）。
- **`owner_code` の強度**: 自動生成の 32 バイトランダム値のまま使うことを推奨します（推測されやすい短い文字列に変更しないこと）。
- **CSP `form-action` に `https:` を許可している理由**: Chromium 系ブラウザは `form-action` を、フォーム送信の直接の宛先だけでなく、その後に続くリダイレクトの全段（プロキシの 302 → `oauth-redirect.googleusercontent.com` → さらに別の Google オリジン）にも適用します。`redirect_uri` のオリジンだけを許可すると途中の段がブロックされ、「承認ボタンを押しても何も起きない」状態になります（Windows 11 + Chrome + Gemini の実環境で確認・修正済み、PR #3）。Google 側のリダイレクト先ホストを列挙する方式は、Google の構成変更で予告なく壊れ、壊れたときは無言で承認できなくなるため採用していません。承認ページはスクリプトを一切実行せず（`default-src 'none'`）、全出力を HTML エスケープしているため、`form-action` は多層防御の1層です。`https:` にしても `http:`（ループバックの登録オリジンを除く）・`data:`・`javascript:` 宛ての送信は引き続きブロックされます。緩めたのはこの多層防御の1層のみで、承認自体の条件（`owner_code` または信頼リスト＋Cookie＋CSRF トークン）は変わりません。

## トークン・Cookie 漏洩時の緊急失効手順

`owner_code` の書き換えだけでは、発行済みのアクセストークン・リフレッシュトークン・ログイン Cookie・`master_bearer` は失効しません。漏洩が疑われる場合は以下を実行してください。

1. 認証プロキシを停止する（例 Linux: `systemctl --user stop mcp-auth-proxy.service`）
2. `~/.config/mcp-auth-proxy/` 内の `store.json`・`owner_code`・`master_bearer`・`cookie_secret` をすべて削除する
3. 認証プロキシを再起動する（新しいランダム値で自動再生成される）
4. Gemini 側のカスタムアプリを削除して再登録する
