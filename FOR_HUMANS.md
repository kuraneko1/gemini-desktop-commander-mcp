# 人間向け手順書 — 自分の手で全部やる場合の全ワークフロー

このリポジトリの構成（Gemini に Desktop Commander を MCP 接続する仕組み）を、AI エージェントに頼らず**人間が最初から最後まで自分の手で導入する**ための手順書です。AI に任せる場合は [FOR_AI.md](FOR_AI.md) を渡してください。

所要時間の目安は30〜45分です。詰まったら [FOR_AI.md](FOR_AI.md) の「切り分け」も見てください。

## 全体像

導入の流れは大きく5段階です（この手順書の §1〜§6 に対応します）。

1. Tailscale を入れて、PC の公開ホスト名を用意する
2. Desktop Commander と認証プロキシを PC 上で起動する
3. Tailscale Funnel でプロキシだけを公開する
4. 疎通テストで全フローが通ることを確認する
5. Gemini にカスタムアプリとして登録し、承認を通す

そのあと §7 でツール権限を設定し、§8 で動作確認、§9〜§10 が保守と撤収です。

前提: Linux（systemd）/ macOS（launchd）/ Windows（PowerShell + タスクスケジューラ）。3OS とも CI でインストーラの実行から全フローの疎通まで検証しています（Linux は実機でも運用中）。Node.js **22.12+**（同梱の npm を使います）、Python 3.9+、Google アカウント（Gemini）、Tailscale アカウント。

## 1. Tailscale の導入

- **Linux**:
  ```bash
  curl -fsSL https://tailscale.com/install.sh | sh
  sudo tailscale up   # 表示される URL をブラウザで開いてログイン
  ```
- **macOS / Windows**: [Tailscale 公式サイト](https://tailscale.com/download) からアプリをインストールしてログインします（macOS App Store 版は `PATH` に `tailscale` が置かれないため、CLI は `/Applications/Tailscale.app/Contents/MacOS/Tailscale` を使います）。

ログインできたら、公開ホスト名を確認します。通常の `tailscale status` は短縮名しか表示しないので、フルホスト名は次のコマンドで確認します:

```bash
# Linux / macOS
tailscale status --self --json | grep DNSName

# Windows (PowerShell)
tailscale status --self --json | Select-String DNSName
```

ホスト名は `<マシン名>.<tailnet名>.ts.net` という形です。あとで何度も使うので控えておいてください。

## 2. Desktop Commander（ブリッジ）と認証プロキシの起動

まずリポジトリを取得します:

```bash
git clone https://github.com/kuraneko1/gemini-desktop-commander-mcp.git
cd gemini-desktop-commander-mcp
```

OS ごとのインストーラを1本実行すると、次のことをまとめて行います（3OS とも同じ構成です）:

- supergateway と Desktop Commander を `~/services/mcp-bridge/`（Windows は `%USERPROFILE%\services\mcp-bridge\`）に npm で固定導入する（バージョンの範囲は `bridge/package.json`）
- `server.py` を `~/services/mcp-auth-proxy/` に配置し、公開ホスト名（`MCP_PUBLIC_HOST`）を設定する
- 常駐登録（systemd ユーザーサービス / LaunchAgent / タスクスケジューラ）して起動し、127.0.0.1:8010（ブリッジ）と 127.0.0.1:8020（プロキシ）が応答するまで確認する

ブリッジは `npx` を使わず、固定導入したファイルを `node` の絶対パスで直接起動します。以前の `npx -y supergateway ...` 構成では、長期稼働中に npx のキャッシュ（`~/.npm/_npx/`）が消えると、動き続けている supergateway がリクエストのたびにエラーのスタックトレースをログへ出し続けることがありました（実環境で7日間に17万行超）。

インストーラは何度実行しても同じ状態になります。アップデートや旧構成からの移行も、同じコマンドの再実行で行います（§9）。

127.0.0.1:8010 / 8020 を別のプロセスが使っている場合、インストーラはそのプロセスを表示してエラーで止まります（他のサービスを勝手に止めません）。ポートを変える場合は環境変数 `MCP_UPSTREAM_PORT`（ブリッジ）/ `MCP_PROXY_PORT`（プロキシ）を付けて実行します（Linux / macOS の例: `MCP_UPSTREAM_PORT=18010 MCP_PROXY_PORT=18020 ./systemd/install.sh ...`。Windows はユーザー環境変数として設定してから実行）。

### Linux の場合（systemd）

```bash
./systemd/install.sh <マシン名>.<tailnet名>.ts.net
curl -s http://127.0.0.1:8020/healthz   # "ok" と返れば起動しています
```

- `~/.config/systemd/user/` に `desktop-commander-bridge.service` と `mcp-auth-proxy.service` を書き込み、有効化して（再）起動します
- ユニットには、実行時の `node` / `python3` の絶対パスが書き込まれます（nvm / fnm / volta などでも `PATH` の追記は不要です）。別の Node.js / Python を使う場合は `MCP_NODE=/path/to/node` / `MCP_PYTHON=/path/to/python3` を付けて実行します。nvm などで Node.js を入れ替えて古いバージョンを削除したときは、インストーラを再実行してください
- 既存のユニットファイルを書き換えるときは、元のファイルを `~/services/mcp-auth-proxy/unit-backup/` に退避します。独自の設定（`MCP_TRUSTED_REDIRECT_HOSTS` など）は `systemctl --user edit mcp-auth-proxy.service` で作るドロップインに書いておけば、再実行しても消えません
- SSH ログアウト後もサービスを動かし続けたい場合は `sudo loginctl enable-linger $USER` を一度実行しておいてください（未設定ならインストーラが案内を表示します）

ブリッジのユニットには `--host 127.0.0.1` が入っています。**この指定を外すと Desktop Commander が認証なしで直接公開されてしまいます。**絶対に外さないでください。

インストーラを使わずに手で配置する場合は、次のとおりです（ブリッジの導入には同梱の `bridge/install.sh` を使います）:

```bash
bridge/install.sh "$(node -p process.execPath)" ~/services/mcp-bridge
mkdir -p ~/services/mcp-auth-proxy ~/.config/systemd/user
cp proxy/server.py ~/services/mcp-auth-proxy/
cp systemd/*.service ~/.config/systemd/user/
# ブリッジのユニットの /usr/bin/node（2か所）を実際の node の絶対パスに置き換える
sed -i "s|/usr/bin/node|$(node -p process.execPath)|g" ~/.config/systemd/user/desktop-commander-bridge.service
# mcp-auth-proxy.service の MCP_PUBLIC_HOST を公開ホスト名に書き換えてから:
systemctl --user daemon-reload
systemctl --user enable desktop-commander-bridge.service mcp-auth-proxy.service
systemctl --user restart desktop-commander-bridge.service mcp-auth-proxy.service
```

`enable --now` は既に動いているサービスを起動し直さないため、更新を反映するには `restart` を使います。

### macOS の場合（launchd）

```bash
./launchd/install.sh <マシン名>.<tailnet名>.ts.net
curl -s http://127.0.0.1:8020/healthz   # "ok" と返れば起動しています
```

- `~/Library/LaunchAgents/` に `com.mcp.desktop-commander-bridge` / `com.mcp.auth-proxy` を登録して起動します。**GUI でログインしているユーザーで実行してください**（SSH だけの接続では LaunchAgent を登録できません）
- launchd の `PATH` は最小限なので、`node` / `python3` の絶対パスを plist に書き込みます（`MCP_NODE` / `MCP_PYTHON` で指定も可能）。Homebrew の `/opt/homebrew/bin/node` はそのまま使うので、`brew upgrade` 後も動きます
- plist に手で追加した環境変数（例: `MCP_TRUSTED_REDIRECT_HOSTS`）は、再実行しても引き継がれます
- ログは `~/Library/Logs/desktop-commander-bridge.log` / `~/Library/Logs/mcp-auth-proxy.log` です（§9）

### Windows の場合（PowerShell / タスクスケジューラ）

Windows 既定の ExecutionPolicy が `Restricted` のため、`-ExecutionPolicy Bypass` 付きで実行します:

```powershell
powershell -ExecutionPolicy Bypass -File .\windows\install-tasks.ps1 -PublicHost <マシン名>.<tailnet名>.ts.net
Invoke-RestMethod http://127.0.0.1:8020/healthz   # "ok" と返れば起動しています
```

- `%USERPROFILE%\services\mcp-auth-proxy\` への配置と、ログオン時自動起動タスク（`DesktopCommanderBridge` / `McpAuthProxy`）の登録・起動まで行います
- タスクは `wscript.exe` と同梱の `run-hidden.vbs` を経由して PowerShell を非表示で起動するため、**ウィンドウは表示されません**。Windows 11 で既定のターミナルが Windows Terminal の場合、`powershell.exe -WindowStyle Hidden` だけではウィンドウが出てしまい、誤って閉じるとサービスが止まる問題への対策です
- 再実行（アップデート）時は、動いているタスクを止めたうえで、タスクを止めただけでは残ってしまう子プロセス（powershell / cmd / node / python）のうち**このサービスのものだけ**を終了し、ポートが空くのを待ってから更新・起動します。Claude Desktop などが起動した別の Desktop Commander には触れません
- インストール時の `node.exe` のパスを `%USERPROFILE%\services\mcp-bridge\node-path.txt` に記録し、ブリッジはその node で起動します

## 3. 認証プロキシの確認と owner_code

公開ホスト名（`MCP_PUBLIC_HOST`、スキームなし）はインストーラが設定済みです。ホスト名を変えるときは、新しいホスト名でインストーラを再実行してください（手で配置した Linux の場合は `~/.config/systemd/user/mcp-auth-proxy.service` の `Environment=MCP_PUBLIC_HOST=...` を書き換えて `daemon-reload` と `restart`）。

初回起動で `~/.config/mcp-auth-proxy/`（Windows は `%USERPROFILE%\.config\mcp-auth-proxy\`）に秘密ファイルが自動生成されます（すべて権限 0600）:

| ファイル | 役割 |
|---|---|
| `owner_code` | 承認ページで入力するパスワード。**自動生成のランダム文字列のまま使うのが推奨**（任意コマンド実行ツールのため、書き換える場合も推測されない十分長い文字列にしてください。再起動不要、その場で反映） |
| `master_bearer` | スクリプトや curl から直接 `/mcp` を叩くための長期トークン |
| `cookie_secret` | 承認ログイン Cookie の署名鍵（触らない） |
| `store.json` | クライアント登録とトークンの永続化（触らない） |

`owner_code` の確認と変更のコマンド例:

```bash
cat ~/.config/mcp-auth-proxy/owner_code                    # 現在値の確認
printf 'my-password' > ~/.config/mcp-auth-proxy/owner_code  # 変更
```

## 4. Tailscale Funnel で公開する

Gemini は Google 側のサーバーが接続してくるので、インターネットから届く公開 URL が必要です。

```bash
sudo tailscale funnel --bg 8020
```

- 初回は「Funnel が有効化されていない」という案内と管理画面の URL が表示されます。開いて有効化してから、同じコマンドを再実行してください（管理画面の DNS 設定で HTTPS 証明書が有効になっていることも必要です）
- これで `https://<マシン名>.<tailnet名>.ts.net/`（ポート 443）がプロキシ（127.0.0.1:8020）に届くようになります。Funnel で使えるポートは 443 / 8443 / 10000 のみで、443 が無難です
- このホスト名は原則 MCP 用に占有してください（同じホスト名で別の Funnel / Serve を併用すると、ポートルートの設計と競合します）。既に別のサービスを公開している場合は、前面のリバースプロキシでパスを振り分ける相乗りもできます（下の「既存の公開サービスと相乗りする場合」参照）
- 状態確認は `tailscale funnel status`、公開を止めるときは `sudo tailscale funnel reset`

### 既存の公開サービスと相乗りする場合

公開ホスト名（443）で既に別のサービスを公開している場合でも、前面にリバースプロキシ（nginx 等）を置けば相乗りできます。Gemini が必要とするのは `/.well-known/`、`/oauth/`、`/mcp` の3系統だけなので、そのパスだけを認証プロキシへ回し、残りは既存サービスへ流します。

```nginx
# 前面プロキシ（nginx）の server ブロックに足す
location /.well-known/ { proxy_pass http://127.0.0.1:8020; proxy_set_header Host $host; }
location /oauth/       { proxy_pass http://127.0.0.1:8020; proxy_set_header Host $host; }
location /mcp          { proxy_pass http://127.0.0.1:8020; proxy_set_header Host $host; proxy_http_version 1.1; proxy_buffering off; }
```

条件:

- 既存サービスがこの3系統のパスを使っていないこと（使っている場合は相乗りできません。別のホスト名を用意してください）
- この3系統にはリダイレクトやパスの書き換えを挟まないこと（Gemini の発見処理と OAuth が壊れます）
- Funnel の向き先は前面プロキシにすること（認証プロキシへ直接向けない）
- `MCP_PUBLIC_HOST` は公開ホスト名のまま変えないこと

ホスト名ごと分けられる構成（独自ドメイン + Cloudflare Tunnel 等）なら、ホスト名単位の振り分けの方が単純です。著者の環境でも、ubuntu は nginx 前面のパス振り分け、x230 はゲートウェイ前面のホスト名振り分けで、既存サービスと相乗りしています。

## 5. 疎通テスト

公開できたら、外から見えることを確認します:

```bash
curl https://<マシン名>.<tailnet名>.ts.net/.well-known/oauth-protected-resource
curl https://<マシン名>.<tailnet名>.ts.net/healthz
```

次に、全フロー（登録 → 承認 → トークン発行 → ツール呼び出し → リフレッシュ → Cookie 再承認）の自動テストを回します:

```bash
python3 proxy/flow_test.py http://127.0.0.1:8020
```

`ALL PASS` と出ればサーバー側は完成です。

なお、パッケージのダウンロードはインストール時に済んでいますが、Desktop Commander は接続（セッション）ごとに起動するため、最初の応答に数秒かかることがあります。502 が続く場合はブリッジのログ（§9）を確認してください。

## 6. Gemini に登録する

ここからはブラウザ操作です。

1. Gemini（https://gemini.google.com）を開き、「設定」→「パーソナル インテリジェンス」→「アプリ連携」へ進む
2. 「カスタムアプリを作成」を押し、MCP サーバー URL に `https://<マシン名>.<tailnet名>.ts.net/mcp` を入力して「次へ」
3. リスク確認のチェックボックスにチェックして「接続」
4. Google アカウントの連携同意画面で「同意して続行」
5. **承認ページ**（自分のホスト名のページ、「MCP 接続の承認」）が開くので、`owner_code` に手順3で設定したパスワードを入力して「承認する」
6. 「カスタムアプリの保存」ダイアログが出たら、わかりやすい名前（例: 自宅PC）を付けて保存

これで接続完了です。連携ページにアプリが「接続済み」で表示され、操作（ツール）が25件前後見えるはずです。

### 承認で詰まったら

- **2回目以降もワンクリックにならず、毎回 `owner_code` を求められる**: ワンクリック承認は、リダイレクト先のホストが `MCP_TRUSTED_REDIRECT_HOSTS`（既定 `oauth-redirect.googleusercontent.com,gemini.google.com`）にある場合だけです。Gemini が別のホストを使う場合は、承認画面に表示されるリダイレクト先ホスト（プロキシのログ `approved ... redirect_host=` にも出ます）を確認し、そのホストをサービスの環境変数 `MCP_TRUSTED_REDIRECT_HOSTS`（カンマ区切り）に追加して再起動してください。分からなければそのまま毎回入力する運用でも安全です

- **正しいはずのコードを入力しても `access_denied` になる**: パスワードマネージャーの自動入力などで入力値が化けることがあります（実測あり）。欄を一度空にして、ゆっくり手入力し直してみてください。それでもうまくいかない場合は予備手段として `proxy/approve_latest.py` があります（サーバー上で承認を代行するスクリプト。使い方は FOR_AI.md の「承認の自動解決フロー」参照）
- **承認ボタンで `{"error": "invalid_csrf"}` になる**: 承認ページが古くなっています（15分以上経過、別タブで承認した後など）。ページを再読み込みしてから押し直してください。
- **保存ダイアログが出ず「接続中に問題が発生しました」になる**: 一度アプリを削除して、手順6を最初からやり直してください。再試行で直る場合があります

## 7. ツール権限の設定

アプリの詳細設定で、ツールごとに「呼び出しのたびに確認する」か「常に許可」かを選べます。

- 既定（確認あり）: 安全ですが、使うたびに許可操作が要ります
- すべて「常に許可」: 楽ですが、Desktop Commander は任意コマンド実行を含むフル操作ツールです。**自分の PC を Gemini から自由に操作させるのと同じ**だということを理解したうえで選んでください

## 8. 動作確認

Gemini で新しいチャットを開き、入力欄で `@` を打って自分のアプリを選んでから依頼します:

```
@自宅PC /home/<ユーザー名> ディレクトリの中身を一覧表示して
```

**メンションしないと Gemini はツールを認識しません**（仕様です。実測）。実際のディレクトリ名が返ってきたら成功です。

## 9. 日常の保守

- トークンの有効期限は30日で、クライアント側が自動更新するので、普段は意識する必要がありません
- PC やサービスを再起動しても Gemini の登録は消えません（`store.json` に永続化されています）
- `owner_code` を変えたくなったら `~/.config/mcp-auth-proxy/owner_code` の中身を書き換えるだけです（再起動不要）

### アップデート

リポジトリを更新して、§2 と同じインストーラを同じ引数でもう一度実行します:

```bash
cd gemini-desktop-commander-mcp
git pull
./systemd/install.sh <マシン名>.<tailnet名>.ts.net     # macOS: ./launchd/install.sh <マシン名>.<tailnet名>.ts.net
```

```powershell
# Windows
git pull
powershell -ExecutionPolicy Bypass -File .\windows\install-tasks.ps1 -PublicHost <マシン名>.<tailnet名>.ts.net
```

- 旧プロセスの停止、`server.py`・起動スクリプト・常駐設定の更新、supergateway / Desktop Commander の `npm update`（`bridge/package.json` の範囲内の最新版へ）、再起動、疎通確認までを自動で行います。更新に失敗した場合、Windows では元のタスクを起動し直してからエラーで止まります
- `npx -y supergateway ...` で動かしていた旧構成からの移行も同じ手順です。macOS / Windows では、旧構成で肥大化したログが新しい構成の初回起動時に `.old` へ退避されます（不要なら削除して構いません）。`~/.npm/_npx/` は npm のキャッシュなので、残しても削除しても動作に影響しません
- Linux で、このリポジトリとは別名のユニット（例: 自作の `desktop-commander-mcp.service`）がポート 8010 を使っている場合、インストーラは何も変更せずに止まります。そのユニットを `systemctl --user disable --now <ユニット名>` で止めてから再実行してください
- `bridge/package.json` の範囲を超える更新（Desktop Commander の新しいマイナー版など）は、範囲を更新したリポジトリを `git pull` してから再実行すると入ります

### ログ

- Linux: `journalctl --user -u mcp-auth-proxy.service -f`（ブリッジは `-u desktop-commander-bridge.service`。サイズは journald が管理します）
- macOS: `tail -f ~/Library/Logs/mcp-auth-proxy.log`（ブリッジは `~/Library/Logs/desktop-commander-bridge.log`）
- Windows (PowerShell): `Get-Content "$HOME\.config\mcp-auth-proxy\proxy.log" -Wait`（ブリッジは同じフォルダの `bridge.log`。UTF-8）
- macOS / Windows のログファイルは、サービスの起動（再起動）のたびに 10MB を超えていれば `<名前>.old` に移します（1世代だけ保持）。動き続けている間は伸び続けるので、長期間再起動しない場合はときどきインストーラを再実行するなどして再起動してください
- ブリッジのログ（supergateway の既定のログレベル）には、MCP のリクエスト/レスポンスの本文（読み取ったファイルの内容やコマンドの出力を含む）がそのまま記録されます。ログファイルの扱いには注意してください

### 緊急失効

**トークンや Cookie の漏洩が疑われる場合**（`owner_code` の書き換えだけでは発行済みのアクセストークン・リフレッシュトークン・ログイン Cookie・`master_bearer` は失効しません）:

1. 認証プロキシを停止する（Linux: `systemctl --user stop mcp-auth-proxy.service`、macOS: `./launchd/uninstall.sh`、Windows: `powershell -ExecutionPolicy Bypass -File .\windows\uninstall-tasks.ps1`）
2. `~/.config/mcp-auth-proxy/` 内の `store.json`・`owner_code`・`master_bearer`・`cookie_secret` を削除する
3. 認証プロキシを起動する（Linux: `systemctl --user start mcp-auth-proxy.service`、macOS / Windows: §2 のインストーラを再実行）。秘密ファイルが新しいランダム値で自動再生成されます
4. Gemini 側のカスタムアプリを作り直す

## 10. やめるとき

1. Gemini のアプリ連携からカスタムアプリを削除
2. `sudo tailscale funnel reset`（macOS / Windows は `tailscale funnel reset`）で公開を停止
3. 常駐サービスを停止・削除:
   - Linux: `./systemd/uninstall.sh`
   - macOS: `./launchd/uninstall.sh`
   - Windows (PowerShell): `powershell -ExecutionPolicy Bypass -File .\windows\uninstall-tasks.ps1`（タスクの子プロセスも含めて停止します）
4. 不要になったファイルを削除: `~/services/mcp-bridge/`、`~/services/mcp-auth-proxy/`、`~/.config/mcp-auth-proxy/`（秘密ファイルを含む）。Windows は `%USERPROFILE%` 配下の同名フォルダ、macOS は `~/Library/Logs/` のログも
