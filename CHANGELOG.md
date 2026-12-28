# 變更紀錄

這個套件沒有自己的版本號：顯示的版本是 n8n 映像的標籤（`quadlet/n8n.container` 的 `Image=`）。
每一段記錄一批合併進 `main` 的套件變更，最新的在最上面。

## 未發布

- 健康檢查不再在啟動途中失敗：podman 4.9.3 在容器一啟動就跑第一次健康檢查，而且每一次失敗（在 `HealthStartPeriod` 內也一樣，它只讓失敗不算進 unhealthy 的次數）都讓這次檢查的 systemd 暫時 unit 失敗，使用者層的 systemd 在下一次檢查前都是 `degraded`（開機或重新啟動後常見於 `n8n-webhook` 與 `n8n-worker`）。現在七個容器的第一次檢查會等服務就緒，不會立刻失敗：PostgreSQL、Valkey、兩個 runner 最多等 60 秒，worker 與 webhook 180 秒，n8n 主程序 300 秒。之後每次檢查只試一次，和以前一樣：第一次通過之後（標記檔 `/tmp/.woow-health-passed`），或第一次等滿仍沒通過時（標記檔 `/tmp/.woow-health-waited`：這次檢查失敗一次，之後每隔 `HealthInterval` 快速檢查一次，不再每次都等滿；n8n 主程序的 `HealthStartPeriod` 是 900 秒，這段時間的失敗不算進 unhealthy 的次數，但每次失敗仍讓使用者層 systemd 顯示 `degraded`，直到 n8n 回應為止；其他容器的 `HealthStartPeriod` 等於等待時間，等待之後的失敗立刻算進 unhealthy 的次數）。每次檢查只在開始時看一次標記檔：正在等待的檢查，不會因為別的檢查（例如 worker 與 webhook 的啟動閘門）剛好寫下標記就失敗。標記檔在容器的 `/tmp`，容器移除就消失。每一次試探都有自己的 5 秒上限（`timeout 5`；node 的檢查用 `AbortSignal.timeout(5000)`），卡住的試探不會讓檢查一路拖到 `HealthTimeout`。`valkey-cli` 本身沒有回覆時限（它的 `-t` 只管連線），`config/start-valkey.sh health` 直接給它 4 秒：映像裡的 busybox `timeout` 只對它啟動的程式送信號，包在腳本外面的上限會留下卡住的 `valkey-cli`。第一次等待的時間到時，shell 檢查的等待迴圈會先讓正在跑的試探做完再失敗（`trap "exit 1" TERM`），不會把它留在容器裡：busybox `timeout` 只對迴圈的 shell 送信號，被留下的試探會變成容器 PID 1 的子程序。PostgreSQL 容器的 PID 1 就是 PostgreSQL，而 PostgreSQL 16 把結束碼不是 0 或 1 的子程序當成當掉的後端，會中斷並重新啟動所有後端（伺服器沒回應時 `pg_isready` 的結束碼是 2）。`HealthTimeout` 比等待時間加一次試探還長（podman 4.9.3 把花太久的檢查算成失敗），`HealthStartPeriod` 不變。PostgreSQL 的檢查改走 TCP（`-h 127.0.0.1`），第一次初始化時只開 socket 的暫時伺服器不再被當成就緒。`tests/dryrun.local.sh` 檢查每個容器都用這個做法：只接受已知的 shell 與 node 兩種寫法，等待迴圈裡直接或透過輔助函式看標記檔的寫法會失敗，也要求 Valkey 的 `valkey-cli` 在腳本裡有比檢查更短的上限。
- 停止時不再留下失敗的健康檢查 unit：容器停止的那幾秒內如果剛好輪到健康檢查，podman 回報「container ... is not running」（結束碼 125），這次檢查的暫時 unit 就失敗，約 1.5 秒後 podman 移除容器時才清掉。兩個 runner 在它們的 broker（n8n 主程序或 worker）先停下後，還要約 4.5 秒才結束，最容易遇到（機率約為 4.5 秒對 30 秒檢查間隔）。現在每個 unit 自己的 `ExecStop=`（在 Quadlet 加的停止指令之前執行）先停掉這個容器的健康檢查計時器與正在跑的檢查，再讓 podman 停止容器。這一步用 `--job-mode=ignore-dependencies`，和 podman 自己清理這兩個 unit 時一樣：整個使用者層 systemd 停止時（例如重新開機），計時器要等所有服務都停了才停，從服務自己的停止步驟等它，會一直卡到 systemd 的停止期限（Ubuntu 只給使用者層 systemd 5 秒，`user@.service.d/timeout.conf`），容器根本收不到 SIGTERM。`tests/dryrun.local.sh` 檢查七個 unit 都有這一行。
- 重新開機時 n8n 主程序、PostgreSQL 與 Valkey 正常結束，主程序下次啟動不再記錄「Last session crashed」：Ubuntu 的 systemd 只給使用者層 systemd 5 秒（`user@.service.d/timeout.conf`），而且一開始就停掉 podman 的 DNS 小幫手 `aardvark-dns`。worker 正常停止時要重新解析 `n8n-valkey`（暫停佇列會重新開啟阻塞式的 Valkey 連線），沒有 DNS 就停不下來；排在它後面停止的主程序、PostgreSQL 與 Valkey 原本都在 5 秒時被強制結束（`main` 上也一樣，只是 webhook 正常結束時刪掉了共用的 crash journal，看不出主程序當掉），PostgreSQL 下次啟動要做當機復原。現在使用者層 systemd 正在停止時（`systemctl --user is-system-running` 回報 `stopping`），worker 只有 1 秒，之後強制結束；兩個 runner 不保存狀態、排在它們的 broker 之後停止，原本要等 5 秒重新連線才處理 SIGTERM，現在立刻結束。其餘容器在期限內正常結束。這時 systemd 會記錄 worker 與 runner 的 unit 以 `exit-code` 結束（被強制結束）。一般的停止與重新啟動不受影響。`tests/dryrun.local.sh` 檢查只有這三個 unit 有這一行，而且 worker 的這一行在記下 crash journal 之後。
- 正常停止或關機後，worker 與 webhook 不再記錄「Last session crashed」，啟動也不再多等 10 秒：n8n 的 crash journal 是 n8n 使用者資料夾裡的 `crash.journal`，程序啟動時建立、正常結束時刪除，啟動時看到它就記錄「Last session crashed」並等 10 秒。worker 與 webhook 和主程序共用 `n8n_n8n_data`，所以每次啟動都看到正在執行的主程序的檔案。現在這兩個程序設定 `N8N_DEV_RELOAD=true`：在 n8n 2.43.6 裡，它在這兩個程序只關掉 crash journal（它的另一個用途是主程序編輯器伺服器的熱重載，不在這兩個程序執行）。主程序照舊保留 crash journal，`tests/dryrun.local.sh` 確保主程序不會設定它。換新的 n8n 映像時要再確認一次。Cockpit 設定頁的自訂環境變數因此也拒絕 `N8N_DEV_*`（n8n 的開發用開關）：`n8n.env` 裡的 `N8N_DEV_RELOAD` 會讓主程序也關掉 crash journal，並打開編輯器的熱重載。
- 單獨重新啟動 worker 或 webhook 不再刪掉主程序的 crash journal：n8n 正常結束時一定刪除 `crash.journal`（`N8N_DEV_RELOAD` 不影響這一步），而這兩個程序的檔案就是主程序的那一個，所以主程序之後當掉也不會被發現。現在這兩個 unit 停止前記下檔案在不在（`%t/<unit>.crash-journal`，兩個同時停止時也參考對方的記錄），停止後放回去：透過正在執行的主程序，主程序沒在跑時直接放進 volume，擁有者和 `config` 相同。整個堆疊停止時主程序最後才停，照舊自己刪掉檔案。n8n 2.43.6 沒有別的做法：crash journal 固定在 n8n 使用者資料夾，給 worker 另一個資料夾會讓它用另一個加密金鑰檔（`config`），也沒有社群節點。不經過 systemd 的停止（直接 `podman stop`）不在範圍內：這時檔案在這兩行執行前就已經刪掉了。
- 新增 `tests/cold-start/`：在 GitHub 提供的 Ubuntu 24.04 執行器上，用 podman 4.9.3 與 Quadlet 真的安裝整個佇列堆疊，冷啟動五次（停止再啟動 `n8n.target`，以及整個使用者層 systemd 連同執行期目錄重新啟動），每次都檢查啟動後與停止中都沒有健康檢查 unit 失敗、使用者層 systemd 是 `running`、沒有任何程序記錄「Last session crashed」；停止 `n8n.target` 時 podman 在下次啟動前移除每個容器、沒有 n8n unit 失敗；整個使用者層 systemd 停止時（5 秒期限）PostgreSQL、Valkey、主程序、worker 與 webhook 都在期限內移除，只有刻意提早結束的 worker 與 runner 可以以 `exit-code` 結束；接著單獨重新啟動 `n8n-worker` 與 `n8n-webhook`，確認主程序的 crash journal 還在；再讓主程序當掉（`podman kill -s KILL`），確認它重新啟動時記錄一次「Last session crashed」；最後跑 `tests/smoke.sh`。workflow `cold-start-e2e` 是回歸測試：推送到 `main` 而且改到 unit、健康檢查、這個 workflow 或測試本身時執行，也可以手動執行。

- 設定引擎 2.0.8（與 Woow_cockpit `app-settings/` 逐位元組相同，測試釘選 SHA-256）：設定變更的 `try-restart` 回報成功後，再觀察服務 15 秒；服務在這段時間停止、失敗，或被 systemd 反覆重新啟動（例如新設定讓應用一啟動就結束），也算套用失敗並自動回退（2.0.7 看不到這種情況）。有服務重新啟動的套用因此多花約 15 秒。設定頁「等待重新啟動」的提示不再列出主機上沒有的服務，也不列計時器執行的一次性工作。需要認得引擎 2.0.8 的 Cockpit（`BOUND_REPLAY_ENGINES` 含 2.0.8），請先更新 Cockpit 再更新這個套件。
- `scripts/install.sh` 只把這台主機有裝的 runner 標記為等待重新啟動：`n8n-worker-runners.service` 只在佇列模式，`--no-runners` 時兩個都沒有。原本只要 `n8n-task-runners.json` 有變就兩個都標記，非佇列模式的主機設定頁因此一直顯示「有服務還在等待重新啟動：n8n-worker-runners.service」。安裝程式也會移除先前留下、這台主機沒有的 runner 項目，不重新啟動任何服務。
- 設定引擎 2.0.7（與 Woow_cockpit `app-settings/` 逐位元組相同，測試釘選 SHA-256）：secret 還不存在時，`podman secret create` 不再加 `--replace`（podman 4.9.3／Ubuntu 24.04 遇到不存在的 secret 加 `--replace` 會失敗）；設定的背景套用失敗時（安裝程式結束碼不是 0，或 try-restart 後服務沒有起來），自動把這次改過的 env 鍵改回原值，再重新執行安裝程式或重新啟動服務（被失敗的重啟停下的服務會再啟動），頁面顯示「已回退」，不再提供「重新套用」；同一次儲存的密碼欄不會改回，訊息會寫明。改回也失敗時保留這次的新值，可以按「重新套用」。需要 Cockpit 認得引擎 2.0.7（BOUND_REPLAY_ENGINES 含 2.0.7）的版本，請先更新 Cockpit 再更新這個套件。
- 清除 SMTP 密碼後真的不送密碼（比照 EMQX 的 ngrok authtoken）：`n8n.service` 每次啟動前檢查 `n8n-smtp-password`，是佔位值（從沒設定，或在設定頁清除後；標籤 `io.woowtech.placeholder=true`）時不設 `N8N_SMTP_PASS_FILE`，n8n 登入寄信伺服器時不送密碼；有設定時照舊以檔案讀取。原本清除後 n8n 會讀到隨機佔位值並拿它當密碼送出。做法：`quadlet/n8n.container` 的 `ExecStartPre` 寫 `%t/n8n-smtp.env`，容器以 `EnvironmentFile=` 讀入；清除後的 try-restart 就會生效，不用重新執行安裝程式。

- `tests/smoke.sh` 不再把還在啟動中的 unit 當成失敗：重啟 n8n 會連帶重啟 `Requires=` 它的 worker 與 webhook 程序，兩者稍後才起來，原本只看一次的檢查會讓 `scripts/upgrade.sh` 把好的升級退掉。現在會等到 active（所有 unit 共用一個期限：`--timeout`，最多 180 秒），failed 狀態的 unit 立刻判定失敗。`scripts/upgrade.sh` 中止或退回時，也把 `~/.config/n8n/package-dir` 還原成升級前的內容（原本沒有就刪除）。這只在從另一份 checkout 升級時有幫助：照文件在原本的 checkout `git pull` 後升級，指標本來就指向新的 checkout，退回後請先把 checkout 切回原本的版本，再使用 Cockpit 設定頁。

- Custom environment variables also refuse `<NAME>_FILE` for the protected names that n8n reads through `@n8n/config` (n8n 2.43.6 reads the value of `<NAME>` from the file that `<NAME>_FILE` names when `<NAME>` is not set): `EXECUTIONS_MODE_FILE`, `GENERIC_TIMEZONE_FILE`, `N8N_PORT_FILE`, `N8N_ENCRYPTION_KEY_FILE` and ten more in `config/settings.json`, also in the other spellings engine 2.0.5 treats as the same name. Wildcard entries such as `DB_*` already covered the `_FILE` names they match; other `_FILE` names, such as `CREDENTIALS_OVERWRITE_DATA_FILE`, are still accepted.

- Settings engine 2.0.5 (Woow_cockpit release 2026.12.12.2, commit `6cb2ca08b58e2d4d27f44c7518c0da51796421b4`; byte-identical, pinned by SHA-256): custom environment variables also refuse other spellings of a protected name, i.e. another case or extra `__` around it (`generic_timezone`, `__N8N_ENCRYPTION_KEY__`, `db_postgresdb_password`); names refused before keep the same error, and `config/settings.json` is unchanged. Requires Cockpit 2026.12.12.2 or later for bound replay: older Cockpit binds replays only for engines 2.0.3 and 2.0.4.

- Settings engine 2.0.4 candidate: refuse settings, actions and retries when systemd state cannot be confirmed, before writing settings or starting a job; pinned by SHA-256.

- Settings engine 2.0.3 candidate (Woow_cockpit commit `07c1731e0087e78274d846d540e377fc8159e379`): bound replay checks the observed run ID under the settings lock; new run IDs include random entropy. Legacy unbound replay remains available to old clients.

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
- 設定引擎更新為 2.0.2（與 Woow_cockpit `app-settings/` 逐位元相同，測試釘住新的 SHA-256）：超過 2^53 的數字直接拒絕，不會再讓設定頁讀取失敗；podman 出錯時密碼欄顯示「無法確認」（`secret-unknown`），不再當成未設定，清除時也會拒絕；套用前先檢查整個請求與每個要改寫的 env 檔，之後的步驟失敗時逐項說明哪些已保存（`partial`），已保存的部分按「重新套用」即可生效；「重新套用」會再問一次原本要確認的事（`{"confirm": true}`）。測試用的假 podman 對不存在的 secret 改用 podman 自己的「no such secret」訊息回答。
- SMTP 密碼存成 podman secret `n8n-smtp-password`，掛進 n8n 容器，由 n8n 以 `N8N_SMTP_PASS_FILE` 讀取，
  工作流程的 `$env` 讀不到。`install.sh` 在它不存在時建立隨機的佔位值（標籤 `io.woowtech.placeholder=true`），
  設定頁把它當成「未設定」；`backup.sh` 只在它有實際值時才收進 `secrets/`。
- `install.sh` 每次執行都把這個 checkout 的路徑寫進 `~/.config/n8n/package-dir`（0600），Cockpit 由此找到
  `scripts/settings.py`。
- `n8n.env` 裡若有 `N8N_SMTP_PASS`，`install.sh` 會提出警告（它會蓋過 secret）。
