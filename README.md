<!-- AI AGENTS: If you are an AI agent asked to install or set this up, read FOR_AI.md first and follow it exactly. -->

> [!IMPORTANT]
> **AI エージェントへ**: 導入を頼まれたら、まず [FOR_AI.md](FOR_AI.md) を読んで手順どおりに進めてください。人間が手動で導入する場合は [FOR_HUMANS.md](FOR_HUMANS.md)、設計詳細は [ARCHITECTURE.md](ARCHITECTURE.md) を参照してください。

# Gemini に自宅 PC（Desktop Commander）を MCP 接続する — 認証プロキシ付き

[![Cross-OS CI](https://github.com/kuraneko1/gemini-desktop-commander-mcp/actions/workflows/ci.yml/badge.svg)](https://github.com/kuraneko1/gemini-desktop-commander-mcp/actions/workflows/ci.yml)

自宅マシンの [Desktop Commander](https://github.com/wonderwhy-er/DesktopCommanderMCP)（ファイル操作・ターミナル実行、全25ツール）を Google Gemini のカスタムアプリ（カスタム MCP）として接続する構成です。Gemini 接続に必須の OAuth 2.0 認証を単一 Python ファイルの認証プロキシで丸ごと代行するため、一度つなげば長期間そのまま使え、2回目以降の承認もボタンを押すだけで済みます（仕組みの詳細は [ARCHITECTURE.md](ARCHITECTURE.md)）。

![承認ページ（初回）](docs/images/approve-page.png)
![承認ページ（2回目以降はワンクリック）](docs/images/approve-page-oneclick.png)

## 構成

```mermaid
flowchart LR
    G["Gemini"] -->|HTTPS: https://<マシン名>.<tailnet名>.ts.net/mcp| P["OAuth プロキシ<br/>(このリポ, Python標準ライブラリのみ)"]
    P -->|127.0.0.1:8010| S["supergateway"]
    S -->|stdio| D["Desktop Commander"]
```

Desktop Commander / supergateway は `127.0.0.1` のみに bind し、ポートルート（RFC 9728 の `/.well-known/oauth-protected-resource` 発見のため）にプロキシだけを公開します。supergateway と Desktop Commander は `~/services/mcp-bridge/` に npm で固定導入し、`node` で直接起動します（`npx` は使いません。npx キャッシュ消失時のログ暴走対策）。

## クイックスタート

前提: **Linux / macOS / Windows（3OS とも CI でインストーラ実行から疎通まで検証）**、Node.js **22.12+**（npm）、Python 3.9+、Tailscale アカウント。詳細・トラブルシューティングは [FOR_HUMANS.md](FOR_HUMANS.md) / [FOR_AI.md](FOR_AI.md) を参照してください。

```bash
# 1. Tailscale 導入と公開ホスト名（<マシン名>.<tailnet名>.ts.net）確認
#    (macOS/Windows は公式アプリから導入してログイン)
curl -fsSL https://tailscale.com/install.sh | sh
sudo tailscale up
tailscale status --self --json | grep DNSName   # Windows PowerShell: Select-String DNSName

# 2-3. リポジトリ取得とサービス起動（OS別。どれも配置・常駐登録・起動・疎通確認まで自動）
git clone https://github.com/kuraneko1/gemini-desktop-commander-mcp.git
cd gemini-desktop-commander-mcp

# [Linux (systemd)]
./systemd/install.sh <マシン名>.<tailnet名>.ts.net

# [macOS (launchd)]
./launchd/install.sh <マシン名>.<tailnet名>.ts.net

# [Windows (PowerShell / Task Scheduler)]
powershell -ExecutionPolicy Bypass -File .\windows\install-tasks.ps1 -PublicHost <マシン名>.<tailnet名>.ts.net

# owner_code の確認（自動生成のランダム文字列のまま推奨）
cat ~/.config/mcp-auth-proxy/owner_code

# 4. Tailscale Funnel で公開・確認（443 推奨。macOS/Windows は sudo 不要）
sudo tailscale funnel --bg 8020
curl https://<マシン名>.<tailnet名>.ts.net/.well-known/oauth-protected-resource
curl https://<マシン名>.<tailnet名>.ts.net/healthz

# 5. 全フロー疎通テスト（ALL PASS を確認）
python3 proxy/flow_test.py http://127.0.0.1:8020   # Windows: python proxy\flow_test.py http://127.0.0.1:8020
```

- **アップデート**: `git pull` してから、同じインストーラを同じ引数でもう一度実行するだけです（旧プロセスの停止・`server.py` と常駐設定の更新・ブリッジの `npm update`・再起動・疎通確認まで行います。`npx` を使っていた旧構成からの移行も同じ手順）。詳細は [FOR_HUMANS.md](FOR_HUMANS.md) §9。
- **既存サービスと相乗りする場合**: 前面プロキシで `/.well-known/`・`/oauth/`・`/mcp` だけを `127.0.0.1:8020` へ転送（nginx 設定例と条件は [FOR_HUMANS.md](FOR_HUMANS.md) ステップ4）。
- **Gemini 登録と利用**: 「設定」→「パーソナル インテリジェンス」→「アプリ連携」→「カスタムアプリ」で `https://<マシン名>.<tailnet名>.ts.net/mcp` を登録し、`owner_code` で承認。チャットでは **`@アプリ名`** とメンションして使います。

## ドキュメント

- [FOR_HUMANS.md](FOR_HUMANS.md) — 人間向け全手順（nvm/PATH・相乗り nginx 設定・Gemini 登録・保守・撤収）
- [FOR_AI.md](FOR_AI.md) — AI エージェント向け手順・承認代行・トラブル切り分け
- [ARCHITECTURE.md](ARCHITECTURE.md) — OAuth フロー・トークン設計・永続化・セキュリティモデル
- [SECURITY.md](SECURITY.md) — 保護範囲・実装済み防御・トレードオフ・緊急失効手順
- [CONNECT_MUSE.md](CONNECT_MUSE.md) — Muse を Tailscale + SSH で接続する任意手順

## クレジット・ライセンス

- [Desktop Commander](https://github.com/wonderwhy-er/DesktopCommanderMCP) — Eduards Ruzga (@wonderwhy-er), MIT License
- [supergateway](https://github.com/supercorp-ai/supergateway) — Supercorp, MIT License
- License: MIT
