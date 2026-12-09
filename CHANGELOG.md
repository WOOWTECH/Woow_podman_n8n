# 變更紀錄

這個套件沒有自己的版本號：顯示的版本是 n8n 映像的標籤（`quadlet/n8n.container` 的 `Image=`）。
每一段記錄一批合併進 `main` 的套件變更，最新的在最上面。

## 未發布

### Cockpit 設定頁（三平台設定對齊）

- 新增設定清單 `config/settings.json` 與共用設定引擎：`scripts/lib/woow_app_settings.py`（2.0.1，與
  WOOWTECH/Woow_cockpit `app-settings/` 的正本逐位元相同）和呼叫它的薄殼 `scripts/settings.py`。
  Cockpit「工具 → 應用軟體 → n8n → 設定」可以讀寫下列項目，名稱與說明和 Home Assistant 外掛、PaaS 一致：
  - 時區（`GENERIC_TIMEZONE`、`TZ`；重新執行安裝程式）
  - 記錄等級（`N8N_LOG_LEVEL`）
  - 寄信 SMTP：主機、連接埠、SSL、帳號、密碼、寄件者（`N8N_SMTP_*`；有主機才寫入 `N8N_EMAIL_MODE=smtp`）
  - 進階：主機位址、編輯器公開網址、Webhook 公開網址、反向代理層數（`N8N_HOST`、`N8N_EDITOR_BASE_URL`、
    `N8N_WEBHOOK_URL`、`N8N_PROXY_HOPS`）；執行模式與 worker 同時執行數（`EXECUTIONS_MODE`、
    `WORKER_CONCURRENCY`，切換執行模式前安裝程式會先做冷備份，頁面會先要求確認）；自訂環境變數
  - 維護動作「清除 Redis 快取」：只在佇列模式提供，清空 Valkey 後重新啟動正在執行的 n8n 程序
    （`scripts/clear-redis.sh`）
- SMTP 密碼存成 podman secret `n8n-smtp-password`，掛進 n8n 容器，由 n8n 以 `N8N_SMTP_PASS_FILE` 讀取，
  工作流程的 `$env` 讀不到。`install.sh` 在它不存在時建立隨機的佔位值（標籤 `io.woowtech.placeholder=true`），
  設定頁把它當成「未設定」；`backup.sh` 只在它有實際值時才收進 `secrets/`。
- `install.sh` 每次執行都把這個 checkout 的路徑寫進 `~/.config/n8n/package-dir`（0600），Cockpit 由此找到
  `scripts/settings.py`。
- `n8n.env` 裡若有 `N8N_SMTP_PASS`，`install.sh` 會提出警告（它會蓋過 secret）。
