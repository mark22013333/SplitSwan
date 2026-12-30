# SplitSwan

macOS 狀態列的 VPN App。它用開源的 [strongSwan](https://www.strongswan.org) 連 FortiGate IPsec VPN（IKEv2、PSK、EAP 帳密），可以取代 FortiClient。

- 只有公司網段走 VPN，Teams、Google Meet 與一般上網走原本的網路。
- 最多三台閘道，自動先試最近連得上的那台。
- 睡眠喚醒、換網路或通道失聯後自動重連，中斷超過 30 秒會發通知。
- 可以和其他 VPN 同時使用（自動分流）。
- 公司的閘道與網段放在各自電腦的設定檔，原始碼不含任何公司位址。

> 版本：1.9.30
>
> Windows 版（beta）另見 [windows/README.md](windows/README.md)。

## 系統需求

- Apple Silicon Mac，macOS 14 以上。不支援 Intel Mac。
- [Homebrew](https://brew.sh)。
- 你的 VPN 帳號密碼，以及管理者給的加密設定檔（`.splitswan`）與匯入密碼。

## 安裝

1. 還沒有 Homebrew 的話，照 [brew.sh](https://brew.sh) 的指令安裝。
2. 到 [Releases](https://github.com/mark22013333/SplitSwan/releases/latest) 下載 `SplitSwan-<版本>.dmg`，把 SplitSwan 拖進「應用程式」。
3. 打開 SplitSwan。macOS 第一次會擋下來，因為 App 沒有經過 Apple 公證。按「完成」，再到「系統設定 → 隱私權與安全性」按「仍要打開」。
4. 在「環境檢查」分頁，由上往下把紅燈項目逐一按「安裝」。
5. 到「設定」分頁按「匯入設定檔…」，選 `.splitswan` 檔，輸入匯入密碼，核對閘道後套用。
6. 在同一頁填入你的帳號密碼，按「儲存」。
7. 先中斷 FortiClient，再到「連線」分頁按「連線（自動輪替）」。狀態列出現實心盾牌就是連上了。

「系統設定」沒有出現「仍要打開」時，在終端機執行 `xattr -dr com.apple.quarantine /Applications/SplitSwan.app`。

之後更新到「關於」頁按「檢查更新」，再按「下載並安裝」，VPN 不會斷線。「環境檢查」顯示系統元件「需要更新」時，按「更新」並輸入電腦密碼。

## 使用

- **狀態列圖示。** 空心盾牌是未連線，實心盾牌是已連線，循環箭頭是連線中，驚嘆號盾牌是環境沒設好。
- **連線。** 點圖示可以連線、斷線，或指定 VPN1、VPN2、VPN3。按「斷線」後不會自動重連。
- **連線紀錄。** 「連線」頁會顯示失敗原因，下方可以展開 strongSwan 與 App 的紀錄。
- **診斷報告。** 「環境檢查」頁按「產生診斷報告」，桌面會多一個文字檔。報告不含密碼與 PSK，但含閘道位址與網段，只傳給管理者。
- **其他設定。** 「設定」頁可以開「登入時自動啟動」、關閉斷線通知、清除閘道連線紀錄，以及換[圖示樣式](docs/menubar-icons.png)。

## VPN 自動分流

你用別的 VPN 程式連上全通道 VPN 時，這個功能讓一般 IPv4 上網仍走原本的網路。VPN 的登入與中斷仍由原本的程式處理。

1. 「自動分流」分頁出現「安裝／更新分流系統元件…」時，先按它。
2. VPN 連線之前，按「開始等待 VPN 並自動分流」。
3. 用原本的程式連上 VPN，等畫面顯示「IPv4 自動分流已啟用」。
4. 用完先按「停止並復原」，再中斷原本的 VPN。公司 VPN 連著時，按鈕名稱是「停止公司 VPN 並復原分流」。

還要同時連公司 VPN 時，DNS 處理選「沿用 VPN DNS」，分流啟用後再從「連線」分頁連線。公司網段與外部 VPN 衝突時，SplitSwan 會拒絕公司連線並保留分流。

分頁裡可以另外設定兩種清單。「指定走原本網路的 IPv4 位址」讓某些公網 IP 不走 VPN。「另外保留走 VPN 的 IPv4 網段」給使用公網 IP 的內部服務。

注意事項：

- 只支援 IPv4。VPN 接管 IPv6 或不允許改路由時，分流會停止並復原。
- 通道或 DNS 改變時，SplitSwan 會復原並自動重試一次，第二次失敗就停下來。
- 預設的「依網域分流 DNS」需要內部 DNS 網域。VPN 沒有提供時，手動填寫，或改選「沿用 VPN DNS」。
- 只支援 `/32` 的例外位址，網域的 IP 變了不會自動跟著改。
- App 被強制結束或當掉時，重新開啟後到同一頁復原。

## 某台主機連不上怎麼辦

通常是那台主機不在通道網段裡。到「設定」頁通道網段下方的「某台公司主機連不上？」：

1. 輸入網域、IP 或整段網址。
2. 按「檢查並加入」。App 查出 IP，把不在網段內的以 `/32` 加入。已連線時會重新連線。只想查不想改設定，按「只檢查」。
3. 仍然不通時，按「複製結果」傳給管理者。結果出現公網 IP 的橘色警告時，也請管理者確認。

要手動排查時，用 `dig +short <網域>` 查 IP，再用 `route -n get <IP>` 看 interface。`utun` 開頭代表走 VPN，`en0` 代表沒有。

不要把通道網段改成 `0.0.0.0/0`，macOS 上這樣會讓外網全斷。

## 管理者：分發公司設定

在已經設定好的 App 到「設定」頁按「匯出加密設定檔…」。檔案含閘道、網段與 PSK，不含個人帳密。密碼至少 8 個字元，請和檔案分開傳送。

也可以用明文的 `company.env`。複製 [`config/company.env.example`](config/company.env.example) 填好值，再私下傳給同事匯入。它含公司位址，不要放在公開的地方。

App 依下列順序取得閘道與網段：App 已儲存的設定、既有的 `swanctl.conf`、`~/.config/splitswan/company.env`、環境變數 `SPLITSWAN_GATEWAYS` 與 `SPLITSWAN_REMOTE_TS`。從 Finder 開啟的 App 讀不到 `~/.zshrc` 的環境變數。

## 疑難排解

| 狀況 | 處理方式 |
|------|----------|
| 圖示是驚嘆號盾牌 | 到「環境檢查」逐項安裝 |
| 三台閘道都連不上 | 看「連線」頁的失敗原因。常見原因是密碼或 PSK 打錯，或 FortiClient 還連著 |
| 「輔助程式沒有回應，已逾時中止」 | App 會自動重試。一直出現就重開機 |
| 顯示已連線但公司主機都不通 | 先到「環境檢查」更新系統元件，再按「斷線」與「連線」。仍不通就重開機 |
| 連上後外網全斷 | 通道網段含 `0.0.0.0/0`，按「從公司設定還原」，再按「儲存」並重新連線 |
| 畫面卡住 | App 約 20 秒後自動重開，VPN 不會斷。回報時附上 `~/Library/Logs/SplitSwan/hang-*.txt` |
| 沒有收到斷線通知 | 到「系統設定 → 通知 → SplitSwan」允許通知 |

仍無法解決時，產生診斷報告給管理者。

## 解除安裝

先在「設定」頁關掉「登入時自動啟動」，並停止自動分流、中斷 VPN。

```bash
sudo rm /etc/sudoers.d/splitswan /usr/local/libexec/splitswan-helper /usr/local/libexec/splitswan-route-helper /usr/local/libexec/splitswan-company-backend
sudo rm -r /var/log/splitswan
sudo rm -rf /var/db/splitswan-necp
rm -f /opt/homebrew/etc/strongswan.d/splitswan.conf
rm -r /Applications/SplitSwan.app ~/.config/splitswan ~/Library/Logs/SplitSwan
brew uninstall strongswan
```

`/opt/homebrew/etc/swanctl` 裡有密碼檔。不需要的話手動刪除。

## 運作方式

```
SplitSwan.app（一般使用者權限）
   │  sudo -n，只放行這一支程式
   ▼
/usr/local/libexec/splitswan-helper（root）
   ▼
swanctl ──vici──▶ charon ──IKEv2──▶ FortiGate
```

App 本身沒有 root 權限。需要 root 的動作都在輔助程式裡，它只接受固定的幾種參數。App 監看 `/var/log/splitswan/charon.log`，紀錄有變化時立即查詢連線狀態，另有定時查詢。紀錄保留 7 天，上限 50 MB。

### VPN 參數

| 項目 | 值 |
|------|----|
| 協定 | IPsec IKEv2，Mode Config |
| 驗證 | 閘道用 PSK，使用者用 EAP 帳密 |
| Phase 1 | AES128 或 AES256，SHA256，DH 20（ecp384），86400 秒，開啟 DPD |
| Phase 2 | AES128 或 AES256，SHA256，43200 秒，有無 PFS 都接受 |

FortiGate 用不同的加密參數時，改 `Sources/ConfigStore.swift` 的 `renderConf`。

## 安全

- PSK 與密碼只存在 `/opt/homebrew/etc/swanctl/conf.d/secrets.conf`（權限 600）。
- 只匯入管理者親自給的設定檔，並核對閘道位址。加密不能證明來源，假的設定檔會把你的帳密送到別人的主機。
- 匯入與輸入的內容都經過驗證，拒絕控制字元與 `/0`。
- 紀錄檔不含金鑰，但本機其他帳號讀得到連線過程與閘道位址。
- **已知限制。** `/opt/homebrew` 底下的檔案一般使用者可以改，其中包括以 root 執行的 `charon` 與它的設定。能改這些檔案的人可以取得 root 權限。

## 已知問題

1. **全通道（`0.0.0.0/0`）下 DNS 解析失敗。** 未解決。直接問 DNS 伺服器正常，macOS 系統解析會逾時。
2. **登入時自動啟動可能跳出視窗。** 尚未實測。關掉視窗即可。
3. **路由沒走 VPN。** strongSwan 長時間執行後，可能把路由裝到 `en0`，成因未查證。系統元件連線時會檢查，發現後重啟 strongSwan 再連一次。
4. **閒置的 TCP 連線被切斷（[#37](https://github.com/mark22013333/SplitSwan/issues/37)）。** 同時有其他 VPN 或網路過濾軟體時，keepalive 封包會略過 IPsec。1.9.27 起，系統元件在連線期間把 `net.necp.pass_keepalives` 改成 0，斷線時還原。

## 開發

編譯、測試與改名見 [docs/development.md](docs/development.md)。

## 授權

[MIT](LICENSE)。SplitSwan 以獨立程序呼叫 strongSwan（GPLv2），不連結也不散布它的程式碼。FortiGate 與 FortiClient 是 Fortinet 的商標，本專案與 Fortinet 無關。
