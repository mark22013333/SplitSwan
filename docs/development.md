# 開發

需要 Xcode Command Line Tools（Swift 6.1 以上）。

## 編譯與打包

```bash
bash build.sh             # 編譯到 build/SplitSwan.app
bash build.sh --install   # 編譯並安裝到 /Applications，會先結束執行中的 App
bash make-dmg.sh          # 檢查版號、跑測試、打包 dist/SplitSwan-<版本>.dmg
```

版本號是 `build.sh` 開頭的 `VERSION` 與 `BUILD_NUM`，README 的「版本：」要一起改。

## 測試

下列測試都用一般權限執行，不連 VPN，也不改系統設定。

| 指令 | 測什麼 |
|------|--------|
| `bash Tests/run-tests.sh` | 全部單元測試 |
| `bash tools/test-logtrim.sh` | 紀錄檔的截斷與保留天數 |
| `bash tools/test-classify.sh` | 連線失敗原因的分類 |
| `bash tools/test-stale-route.sh` | 路由沒走 `utun` 時重啟 charon |
| `bash tools/test-keepalive-hold.sh` | 調整與還原 `net.necp.pass_keepalives` |
| `bash tools/test-punch-example.sh` | 打卡提醒外掛範例 |

`sudo bash tools/test-dpd.sh` 是實機測試。它會暫時封鎖閘道，量自動重連要幾秒。驗收結果見 [F1-實機驗收.md](F1-實機驗收.md)。

## 啟動參數

```bash
open build/SplitSwan.app --args -InitialTab settings    # 也可以是 environment 或 about
open -n build/SplitSwan.app --args -PluginsEnabled YES -PluginsDir /絕對路徑/plugins -PluginStateDir /絕對路徑/state -WantConnected NO
```

第二行用來測外掛，不會動到你自己的外掛資料夾。兩個資料夾都要用絕對路徑，權限 700。build 版和 `/Applications` 的版本共用設定，所以加 `-WantConnected NO` 讓它不自動連線。

## 改名

App 名稱與 bundle id 在 [`app.env`](../app.env)，改完重新編譯。改 bundle id 之後，App 的設定與登入項目會重新開始。

下列內部識別字不一定要改。要改就把同一列的檔案一起改。

| 識別字 | 出現位置 |
|--------|----------|
| `/usr/local/libexec/splitswan-helper` | `splitswan-helper`、`install-root.sh`、`Sources/VPNController.swift`、`Sources/EnvChecker.swift`、`diag.sh`、`build.sh` |
| `/etc/sudoers.d/splitswan` | `install-root.sh` |
| `/var/log/splitswan/charon.log` | `tools/external-vpn/`、`install-root.sh`、`Sources/ConfigStore.swift`、`Sources/DiagnosticRunner.swift` |
| `~/.config/splitswan/company.env` | `Sources/CompanyPreset.swift` |
| 環境變數前綴 `SPLITSWAN_` | `Sources/CompanyPreset.swift`、`config/company.env.example` |

## 架構

原始碼的分工與設計限制見 [`CLAUDE.md`](../CLAUDE.md)。
