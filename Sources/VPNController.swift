// 連線控制：透過 `sudo -n /usr/local/libexec/splitswan-helper` 操作 strongSwan，
// 狀態列選單與主視窗共用同一個實例。
//
// F1 自動重連（docs/SPEC-1.3.md §3）：
//   - 使用者按過「連線」後（wantConnected），睡眠喚醒、換網路、通道失聯都會自動重連
//   - 所有連線動作都經過同一個協調器，同一時間只執行一個
//   - 只有使用者按「斷線」才會清除連線意圖
import AppKit
import Combine
import Network

let helperPath = "/usr/local/libexec/splitswan-helper"

enum VPNState: Equatable {
    case disconnected
    case connecting(String)
    case connected(String, String)   // 連線名稱、虛擬 IP
    case helperMissing

    var isConnected: Bool { if case .connected = self { return true }; return false }
    var isConnecting: Bool { if case .connecting = self { return true }; return false }
}

/// 輔助程式 `status` 的解析結果。新版多了本機 IP 與已建立秒數，舊版只有前三欄
struct HelperStatus: Equatable {
    var state: VPNState
    var localIP: String?          // SA 的本機位址（@ 後面），舊版輔助程式沒有
    var establishedSeconds: Int?  // SA 已建立秒數，舊版輔助程式沒有
    var extended: Bool { localIP != nil }

    static func parse(_ line: String) -> HelperStatus {
        let p = line.split(separator: " ").map(String.init)
        switch p.first {
        case "connected" where p.count >= 3:
            let lip = p.count >= 4 && p[3] != "-" ? p[3] : nil
            let est = p.count >= 5 ? Int(p[4]) : nil
            return HelperStatus(state: .connected(p[1], p[2]), localIP: lip, establishedSeconds: est)
        case "connecting" where p.count >= 2:
            return HelperStatus(state: .connecting(p[1]), localIP: nil, establishedSeconds: nil)
        case "disconnected":
            return HelperStatus(state: .disconnected, localIP: nil, establishedSeconds: nil)
        default:
            return HelperStatus(state: .helperMissing, localIP: nil, establishedSeconds: nil)
        }
    }
}

/// 輔助程式 `up N` 失敗時回報的原因。新版輔助程式在「fail vpnN」之前多印一行「reason vpnN <代碼>」，
/// 舊版沒有這一行（解析結果為 nil，畫面維持原本的文字）
enum ConnectFailReason: String, Equatable, CaseIterable {
    case auth, proposal, ts, timeout, unreachable, unknown
    /// 閘道已配發虛擬 IP，但本機 strongSwan 裝不上 utun（輔助程式已重啟 strongSwan 再試一次仍失敗才會留下這個原因）
    case vip
    /// App 端判定：輔助程式超過時限沒有回應、已中止（不是輔助程式印的代碼）
    case helperTimeout = "helper-timeout"

    /// 畫面上顯示的短句
    var text: String {
        switch self {
        case .auth: return "帳號、密碼或預先共用金鑰（PSK）錯誤"
        case .proposal: return "加密參數與閘道不符"
        case .ts: return "通道網段不被閘道接受"
        case .vip: return "本機無法建立 VPN 虛擬網卡（已重新啟動 strongSwan 仍失敗，請重新開機）"
        case .timeout: return "協商逾時"
        case .unreachable: return "閘道沒有回應或連不到"
        case .unknown: return "原因不明，請開啟連線紀錄查看"
        case .helperTimeout: return "輔助程式沒有回應，已逾時中止"
        }
    }

    /// 從 `up N` 的輸出找「reason vpnN <代碼>」。沒有這一行（舊版輔助程式、sudo 失敗）回傳 nil；
    /// 代碼認不得（例：更新版輔助程式新增的代碼）回傳 .unknown
    static func parse(_ output: String, gateway n: Int) -> ConnectFailReason? {
        for line in output.split(whereSeparator: \.isNewline) {
            let p = line.split(separator: " ").map(String.init)
            guard p.count >= 3, p[0] == "reason", p[1] == "vpn\(n)" else { continue }
            guard let r = ConnectFailReason(rawValue: p[2]), r != .helperTimeout else { return .unknown }
            return r
        }
        return nil
    }

    /// 一次 runHelper(["up", N]) 的結果 → 原因。App 端逾時優先；其餘交給 parse
    static func from(code: Int32, output: String, gateway n: Int) -> ConnectFailReason? {
        guard code != 0 else { return nil }
        if HelperRun.isTimeout(code: code, output: output) { return .helperTimeout }
        return parse(output, gateway: n)
    }

    /// 一輪連線都失敗後顯示的訊息。reasons 只放有原因的閘道；全部沒有原因（舊版輔助程式）時維持原本的文字
    static func message(order: [Int], reasons: [Int: ConnectFailReason], isSingle: Bool) -> String {
        if isSingle, let n = order.first {
            guard let r = reasons[n] else { return "VPN\(n) 連線失敗，將自動重試同一台；請開啟連線 log 查看原因" }
            return "VPN\(n) 連線失敗：\(r.text)。將自動重試同一台"
        }
        let known = order.compactMap { n in reasons[n].map { (n, $0) } }
        if known.isEmpty { return "所有閘道都連不上，將自動重試" }
        let kinds = Set(known.map(\.1))
        if kinds.count == 1, known.count == order.count, let r = kinds.first {
            return "所有閘道都連不上：\(r.text)。將自動重試"
        }
        let detail = known.map { "VPN\($0.0)：\($0.1.text)" }.joined(separator: "；")
        return "所有閘道都連不上（\(detail)），將自動重試"
    }
}

/// 輔助程式 `up N` 連上後的路由檢查結果。新版輔助程式發現遠端網段的路由沒走 utun 時，
/// 會重啟 strongSwan（charon）再連一次，並另起一行「route vpnN fixed|bad|failed <原本的介面>」；
/// 舊版沒有這一行（解析結果為 nil，行為不變）。「ok vpnN／fail vpnN」那一行照舊，成敗仍看結束代碼
enum RouteRepair: Equatable {
    /// 重啟後路由改走 utun
    case fixed(interface: String)
    /// 重啟後路由仍沒走 utun（通道本身已建立，結束代碼 0）
    case bad(interface: String)
    /// 重啟後重新連線失敗（結束代碼非 0，原因在 reason 行）
    case failed(interface: String)

    static func parse(_ output: String, gateway n: Int) -> RouteRepair? {
        for line in output.split(whereSeparator: \.isNewline) {
            let p = line.split(separator: " ").map(String.init)
            guard p.count >= 3, p[0] == "route", p[1] == "vpn\(n)" else { continue }
            let iface = p.count >= 4 ? p[3] : "?"
            switch p[2] {
            case "fixed": return .fixed(interface: iface)
            case "bad": return .bad(interface: iface)
            case "failed": return .failed(interface: iface)
            default: continue         // killed、skip 另外解析；認不得的狀態（更新版輔助程式）當作沒有這一行
            }
        }
        return nil
    }

    /// 這一行的狀態欄（第 3 欄）等於 status 的 route 行，回傳其餘欄位
    private static func line(_ output: String, gateway n: Int, status: String) -> [String]? {
        for line in output.split(whereSeparator: \.isNewline) {
            let p = line.split(separator: " ").map(String.init)
            if p.count >= 3, p[0] == "route", p[1] == "vpn\(n)", p[2] == status { return Array(p.dropFirst(3)) }
        }
        return nil
    }

    /// 「route vpnN killed」：結束 charon 時 TERM 無效、動用了 KILL
    static func killed(_ output: String, gateway n: Int) -> Bool {
        line(output, gateway: n, status: "killed") != nil
    }

    /// 「route vpnN skip <略過數>」：遠端網段都無法判斷（IPv6、位址範圍、/0、與本機網路重疊），沒有做路由檢查。
    /// 沒有這一行回 nil；略過數讀不到時回 0
    static func skipped(_ output: String, gateway n: Int) -> Int? {
        guard let rest = line(output, gateway: n, status: "skip") else { return nil }
        return rest.first.flatMap { Int($0) } ?? 0
    }

    /// up N 的輸出中所有要寫進連線紀錄的路由訊息（依處理順序）；舊版輔助程式回空陣列
    static func notes(_ output: String, gateway n: Int) -> [String] {
        var out: [String] = []
        if let k = skipped(output, gateway: n) {
            out.append("VPN\(n) 的通道網段都無法檢查路由（IPv6、位址範圍或與本機網路重疊，略過 \(k) 個），未做路由檢查")
        }
        if killed(output, gateway: n) {
            out.append("VPN\(n) 重啟 strongSwan 時一般結束沒有回應，已強制結束；若之後連線異常，請重新開機")
        }
        if let r = parse(output, gateway: n) { out.append(r.note(gateway: n)) }
        return out
    }

    /// 寫進連線紀錄的一句話
    func note(gateway n: Int) -> String {
        switch self {
        case .fixed(let i):
            return "VPN\(n) 偵測到路由沒走 VPN（走 \(i)），已重啟 strongSwan 並重新連線，路由已恢復"
        case .bad(let i):
            return "VPN\(n) 偵測到路由沒走 VPN，重啟 strongSwan 並重新連線後路由仍未走 VPN（走 \(i)）"
        case .failed(let i):
            return "VPN\(n) 偵測到路由沒走 VPN（走 \(i)），已重啟 strongSwan，但重新連線失敗"
        }
    }

    /// 連上了但路由仍沒走 VPN 時顯示在主畫面的提示；其他情況 nil
    var warning: String? {
        guard case .bad = self else { return nil }
        return "已連線，但路由沒走 VPN，公司主機可能連不上。請斷線後再連線；若仍如此，請在「環境檢查」產生診斷報告交給管理者"
    }
}

/// 輔助程式 `up N` 遇到「閘道已配發虛擬 IP，但本機 strongSwan 裝不上 utun」時，會重啟 strongSwan（charon）
/// 再連一次，並另起一行「vip vpnN fixed|failed」（強制結束時多一行「vip vpnN killed」）。
/// 舊版沒有這些行（notes 回空陣列）。成敗仍看結束代碼
enum VIPRepair {
    private static func has(_ output: String, gateway n: Int, status: String) -> Bool {
        output.split(whereSeparator: \.isNewline).contains { line in
            let p = line.split(separator: " ").map(String.init)
            return p.count >= 3 && p[0] == "vip" && p[1] == "vpn\(n)" && p[2] == status
        }
    }

    /// up N 的輸出中要寫進連線紀錄的句子（依處理順序）
    static func notes(_ output: String, gateway n: Int) -> [String] {
        var out: [String] = []
        if has(output, gateway: n, status: "killed") {
            out.append("VPN\(n) 重啟 strongSwan 時一般結束沒有回應，已強制結束；若之後連線異常，請重新開機")
        }
        if has(output, gateway: n, status: "fixed") {
            out.append("VPN\(n) 本機無法建立 VPN 虛擬網卡，已重啟 strongSwan 並重新連線")
        } else if has(output, gateway: n, status: "failed") {
            out.append("VPN\(n) 本機無法建立 VPN 虛擬網卡，已重啟 strongSwan，但重新連線失敗")
        }
        return out
    }
}

/// 呼叫輔助程式的時限（A2）。值依子命令與 splitswan-helper 內部的 swanctl --timeout 推得
struct CompanyAdmissionFailure {
    let code: String
    let message: String
    var retryable: Bool { code == "busy" }
    static func parse(_ output: String) -> Self? {
        for line in output.split(whereSeparator: \.isNewline) {
            let fields = line.split(separator: " ", maxSplits: 2)
            if fields.count == 3, fields[0] == "admission" {
                return Self(code: String(fields[1]), message: String(fields[2]))
            }
        }
        return nil
    }
}

/// 一次連線沒有連上時是怎麼結束的。外掛 requiresVPN 只把「協調器真的放棄」當失敗（failureGeneration）。
enum ConnectEnd: Equatable {
    case admissionRefused(message: String, retryable: Bool)
    case noGateway
    case noNetwork
    /// 一輪閘道全部失敗；retrySoon＝跑的途中網路才恢復，會在 1 秒後重試
    case allGatewaysFailed(message: String, retrySoon: Bool)

    static let noGatewayMessage = "尚未設定閘道"
    static let noNetworkMessage = "沒有網路，恢復後自動重連"

    /// 算終局失敗時回原因文字；只是排了短重試（准入 busy、retrySoon）時回 nil。
    /// retrySoon 那輪多半是斷網造成，1 秒後的重試才算數。
    var terminalFailureReason: String? {
        switch self {
        case .admissionRefused(let message, let retryable): retryable ? nil : message
        case .noGateway: Self.noGatewayMessage
        case .noNetwork: Self.noNetworkMessage
        case .allGatewaysFailed(let message, let retrySoon): retrySoon ? nil : message
        }
    }
}

enum HelperRun {
    /// 逾時時 run 回傳的結束代碼（跟 coreutils timeout 相同）
    static let timeoutCode: Int32 = 124
    /// 逾時時附加在輸出最後的說明，用來跟「輔助程式自己回 124」區分
    static let timeoutMarker = "（逾時：超過"

    /// 子命令的時限；nil 代表不限時（log 是長時間串流）
    static func timeout(for args: [String]) -> TimeInterval? {
        switch args.first {
        case "log":
            return nil
        case "up":
            // 啟動 charon 最多等 5 秒、terminate_all 3 台各 5 秒、每台 initiate 20 秒＋失敗後 terminate 5 秒；
            // up auto 輪完三台約 95 秒（App 只呼叫 up N）。
            // up N 連上後路由沒走 utun 時會再做一輪：terminate_all 15、結束 charon 最多約 7、啟動 5、
            // initiate 20＋失敗後 terminate 5 秒，單台最壞約 5＋15＋20＋52＝92 秒，仍在時限內。
            // 連線失敗原因是 vip 時也會重啟再連（同樣 52 秒），但每次 up 最多重啟一次 charon：
            // 最壞是 5＋15＋（initiate 20＋terminate 5）＋52＝97 秒；允許兩次重啟會超過 120 秒。
            // 路由檢查每次查 SA、ifconfig 與每個可判斷網段各一次 route get（都是本機查詢、毫秒級），共兩輪。
            // 設定頁主機檢查等連線的上限（HostCheckPanel.waitConnected 130 秒）要大於這個值
            return 120
        case "down":
            return 30      // terminate_all：3 台各 5 秒
        case "status", "sas":
            return 15      // 只有 swanctl --list-sas
        default:
            return 30      // reload、reload-settings、logtrim
        }
    }

    /// 逾時送 SIGTERM 後，等多久才 SIGKILL
    static let termGrace: TimeInterval = 3

    /// status 連續逾時 n 次後，暫停輪詢多久：1 次不暫停，2 次起 30、60、120 秒（上限 120）。
    /// charon 卡住時每次 status 都要等滿時限，不暫停的話會每 15 秒堆一次 sudo
    static func statusPause(afterTimeouts n: Int) -> TimeInterval {
        guard n >= 2 else { return 0 }
        return min(30 * pow(2, Double(min(n - 2, 8))), 120)
    }

    static func isTimeout(code: Int32, output: String) -> Bool {
        code == timeoutCode && output.contains(timeoutMarker)
    }

    static func timeoutNote(_ seconds: TimeInterval) -> String {
        "\(timeoutMarker) \(Int(seconds)) 秒沒有完成，已中止）"
    }
}

/// 自動重連用到的純邏輯，不碰系統狀態，方便單獨測試
enum ReconnectPolicy {
    /// 一整輪都失敗後，第 n 次（從 0 起）重試前要等的秒數：5、15、30、60，之後固定 60
    static func backoff(_ n: Int) -> TimeInterval {
        let steps: [TimeInterval] = [5, 15, 30, 60]
        return steps[min(max(n, 0), steps.count - 1)]
    }

    // 自動輪替的嘗試順序在 GatewayHistory.order（F4）

    /// 是不是 VPN 自己的介面（連線、斷線時會增減，不能當成「換網路」）
    static func isTunnelInterface(_ name: String) -> Bool {
        name.hasPrefix("utun") || name.hasPrefix("ipsec") || name.hasPrefix("ppp")
    }
}

/// 已連線時檢查通道網段的路由有沒有走 VPN（純邏輯）。
/// 連線中切換網路後曾觀察到：charon 自行 reauth 失敗，但舊 SA 仍是 ESTABLISHED、本機位址已更新成新網路，
/// 所以比對 IP 看不出異常；遠端網段的路由卻走實體介面，畫面顯示已連線、流量沒進通道
enum RouteHealth {
    /// 本機實體介面直接相連的網段（DiagnosticReport.ipv4 的表示法）
    struct LocalNet: Equatable {
        let address: UInt32
        let mask: UInt32
    }

    /// 網路變更後檢查路由的時間點（秒，從網路變更算起）。charon 自行 reauth 期間狀態是 connecting、不檢查，
    /// 放棄後才會回到「已連線但路由沒走 VPN」；實測放棄時間 20、29 秒，各不相同，所以排到 60 秒
    static let checkTimes: [TimeInterval] = [3, 10, 20, 30, 45, 60]

    /// 要查路由的位址：沿用 DiagnosticReport.targets 的推導，扣掉落在本機網段內的
    /// （家用 LAN 或 VM 網路與通道網段重疊時，本來就走實體介面，不可當成異常；輔助程式的路由檢查同樣略過）
    static func targets(remoteTS: String, localNets: [LocalNet]) -> [String] {
        DiagnosticReport.targets(remoteTS: remoteTS).filter { t in
            guard let ip = DiagnosticReport.ipv4(t) else { return false }
            return !localNets.contains { $0.mask != 0 && ip & $0.mask == $0.address & $0.mask }
        }
    }

    /// 某個通道網段的路由介面算不算「沒走 SplitSwan」。tunnel 是虛擬 IP 所在的介面：
    /// 知道時只認它（同時連著其他 VPN 時，它們的 0/1、128.0/1 也是 utun，SplitSwan 的路由不見了照樣會落到那裡）；
    /// 不知道時（舊版輔助程式沒有虛擬 IP、或查不到介面）退回「任何 VPN 介面都算」
    static func isOffTunnel(routeInterface: String, tunnel: String?) -> Bool {
        if let tunnel { return routeInterface != tunnel }
        return !ReconnectPolicy.isTunnelInterface(routeInterface)
    }
}

/// 輔助程式 up N 的路由自我修復期間，暫停 F2 斷線計時（純邏輯，方便單獨測試）。
/// 修復的樣子是：up 還在跑、狀態先變成已連線，接著輔助程式斷線並重啟 strongSwan，再連一次。
/// 判準：up 進行中、而且這次 up 期間曾觀察到已連線，之後又沒連上 → 暫停。
/// 一般的連線嘗試（從沒連上過）照常計時，F2 的 30 秒不受影響
struct RepairWindow {
    private(set) var upRunning = false
    private(set) var sawConnected = false

    mutating func begin() { upRunning = true; sawConnected = false }
    mutating func end() { upRunning = false; sawConnected = false }

    /// 每次狀態更新呼叫一次；回傳 F2 這次要不要暫停
    mutating func observe(isConnected: Bool) -> Bool {
        guard upRunning else { return false }
        if isConnected { sawConnected = true; return false }
        return sawConnected
    }
}

/// 定時查詢狀態的節奏。查一次要經 sudo 啟動十多個程序，是 App 耗電的主要來源，所以通道穩定時放慢：
/// 狀態變化由 CharonLogWatcher 即時通知，定時查詢只當保險（charon 當掉不會留下任何一行）
enum StatusPoll {
    static let watchedInterval: TimeInterval = 60
    /// 紀錄檔監看不到時，通道失聯最多晚這麼久才發現
    static let unwatchedInterval: TimeInterval = 10
    /// SA 事件後照原節奏查一陣子：「deleting IKE_SA」寫出時 SA 可能還沒消失
    static let settleAfterEvent: TimeInterval = 15
    /// 路徑變更後的 IP 比對（checkLocalIPChanged）要用新鮮的 SA 本機位址
    static let settleAfterPathChange: TimeInterval = 60

    static func due(state: VPNState, wantConnected: Bool, sinceLast: TimeInterval,
                    settling: Bool, watching: Bool) -> Bool {
        let idle = state == .disconnected && !wantConnected
        let stable = state.isConnected || idle
        // 扣 1 秒：Timer 有誤差，剛好差一點時不要再多等一輪
        // sinceLast 為負表示系統時間被往回調，當成到期
        // 不想連又沒連上時紀錄本來就安靜，不必因此查得勤
        let interval = (watching || idle ? watchedInterval : unwatchedInterval) - 1
        return !stable || settling || !(0..<interval).contains(sinceLast)
    }
}

/// 記住最近由本機主動終止的連線（charon 紀錄的 `vici terminate`）。自動分流撤回公司通道走這條，
/// 閘道踢線、失聯不會有這行
struct LocalTeardowns {
    static let window: TimeInterval = 15
    private var seen: [String: Date] = [:]

    mutating func observe(_ lines: [String], now: Date = Date()) {
        for line in lines {
            guard let r = line.range(of: "vici terminate IKE_SA '") else { continue }
            let name = line[r.upperBound...].prefix { $0 != "'" }
            seen[String(name)] = now
        }
    }

    func covers(_ connection: String, now: Date = Date()) -> Bool {
        seen[connection].map { (0..<Self.window).contains(now.timeIntervalSince($0)) } ?? false
    }

    mutating func clear() { seen = [:] }

    /// 連上後就斷掉的處置。太快斷掉一律退避（本機反覆收掉時也不能無間斷重連）；
    /// 只有閘道那邊斷的才記失敗
    static func quickDrop(upFor: TimeInterval, local: Bool) -> (backoff: Bool, recordFailure: Bool) {
        let quick = upFor < 60
        return (quick, quick && !local)
    }
}

/// NWPathMonitor 在內容沒變時也會每隔幾秒回呼（實測 60 秒 6 次），不能每次回呼都當成換網路
struct NetworkSignature {
    private var last: [String]?

    /// addresses：主要介面的 IPv4，沒有網路時傳空陣列。跟上次不同才回傳 true
    mutating func changed(to addresses: [String]) -> Bool {
        let new = addresses.sorted()
        defer { last = new }
        return new != last
    }
}

/// F2 非預期斷線通知的判定（docs/SPEC-1.3.md §4），純邏輯，不碰系統狀態，方便單獨測試。
/// 每次狀態更新餵一次，回傳這次要不要發通知
struct DropDetector {
    enum Action: Equatable { case none, notifyDrop, notifyRestore }

    /// 想連線但沒連上持續多久才算掉線
    static let grace: TimeInterval = 30
    /// 設定頁「VPN 中斷時通知」的 UserDefaults key，預設開啟
    static let enabledKey = "NotifyOnDrop"
    static var enabled: Bool { UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true }

    private(set) var downSince: Date?        // 第一次觀察到「想連線但沒連上」的時間
    private(set) var dropNotified = false    // 這次掉線已發過通知

    /// 通知關閉時直接不發，並重置狀態：重新開啟後從頭計時，也不會補發恢復通知。
    /// paused：沒有網路、或讀不到輔助程式狀態（helperMissing）時，這段時間不算掉線，
    /// 恢復後重新計時；已發過的掉線通知保留，之後接回仍會發恢復通知
    mutating func update(now: Date, wantConnected: Bool, isConnected: Bool, enabled: Bool,
                         paused: Bool = false) -> Action {
        guard wantConnected, enabled else { reset(); return .none }
        if isConnected {
            let notified = dropNotified
            reset()
            return notified ? .notifyRestore : .none
        }
        if paused { downSince = nil; return .none }
        if downSince == nil { downSince = now }
        if !dropNotified, let since = downSince, now.timeIntervalSince(since) >= Self.grace {
            dropNotified = true
            return .notifyDrop
        }
        return .none
    }

    mutating func reset() {
        downSince = nil
        dropNotified = false
    }

    /// 睡眠喚醒時呼叫：睡眠期間不算進寬限時間，從喚醒後重新計時（規格 §4.2 喚醒重建不通知）
    mutating func restartGrace() { downSince = nil }

    // 通知文字
    static func dropTitle(app: String) -> String { "\(app) 已斷線" }
    static let dropBody = "VPN 中斷超過 30 秒，正在自動重連"
    static func restoreTitle(app: String) -> String { "\(app) 已恢復連線" }
    /// connection 是 status 回報的連線名稱（例：vpn2）；取不到台號就省略
    static func restoreBody(connection: String?) -> String {
        guard let c = connection, c.lowercased().hasPrefix("vpn"), c.count > 3 else { return "VPN 已重新連上" }
        return "\(c.uppercased()) 已重新連上"
    }
}

@MainActor
final class VPNController: ObservableObject {
    @Published private(set) var state: VPNState = .disconnected
    @Published private(set) var busy = false            // 協調器正在執行連線／斷線
    @Published private(set) var busyText = ""
    @Published private(set) var lastError: String?
    @Published private(set) var connectedSince: Date?
    @Published private(set) var retryNote: String?      // 自動重連的等待狀態，例：「連線中斷，15 秒後重試」
    @Published var settings: VPNSettings = ConfigStore.load()

    /// 使用者的連線意圖。只有按「斷線」才會變成 false（規格 §3.2）
    @Published private(set) var wantConnected: Bool = UserDefaults.standard.bool(forKey: "WantConnected") {
        didSet {
            UserDefaults.standard.set(wantConnected, forKey: "WantConnected")
            intentGeneration += 1
        }
    }
    /// 連線意圖每被設定一次就遞增（值沒變也算），讓外掛 requiresVPN 分辨意圖是不是還停在它設的那一次。
    @Published private(set) var intentGeneration = 0
    /// 協調器真正放棄這次連線時遞增（哪些結束方式算放棄見 `ConnectEnd.terminalFailureReason`）。
    /// 外掛 requiresVPN 看這個判斷失敗，不從 retryNote 文字推斷。
    @Published private(set) var failureGeneration = 0
    private(set) var failureReason: String?
    private func reportConnectEnd(_ end: ConnectEnd) {
        guard let reason = end.terminalFailureReason else { return }
        failureReason = reason
        failureGeneration += 1
    }
    /// F4 閘道連線紀錄。「上次成功的閘道」也由它推得（取代舊的 LastGoodGateway），只有一個來源
    @Published private(set) var history: GatewayHistory = {
        let ud = UserDefaults.standard
        let gateways = ConfigStore.load().gateways
        let legacy = ud.object(forKey: "LastGoodGateway") as? Int   // 1.3 以前的舊 key
        let h = GatewayHistory.migrated(GatewayHistory.decode(ud.data(forKey: GatewayHistory.defaultsKey)),
                                        legacyLastGood: legacy, gateways: gateways, now: Date())
            .pruned(gateways: gateways)
        if legacy != nil {
            // 先存下遷移結果再移除舊 key（初始值不會觸發 didSet）
            ud.set(h.encoded(), forKey: GatewayHistory.defaultsKey)
            ud.removeObject(forKey: "LastGoodGateway")
        }
        return h
    }() {
        didSet { UserDefaults.standard.set(history.encoded(), forKey: GatewayHistory.defaultsKey) }
    }

    private var timer: Timer?
    private var logTrimTimer: Timer?
    private var refreshing = false
    private var statusTimeouts = 0                    // status 連續逾時次數
    private var statusPausedUntil = Date.distantPast  // 連續逾時時暫停輪詢到這個時間
    private var status = HelperStatus(state: .disconnected, localIP: nil, establishedSeconds: nil)
    private var firstRefreshDone = false

    // 協調器狀態
    private var opTask: Task<Void, Never>?           // 目前執行中的連線動作
    private var retryTask: Task<Void, Never>?        // 排定中的下一次重試
    private var backoffStep = 0
    private var pendingDown = false                  // up 執行中按了斷線：回來後馬上 down
    private var recheckAfterOp = false               // 執行中收到網路事件：完成後重新比對一次
    private var ignorePathUntil = Date.distantPast   // App 自己的 up/down 之後 10 秒內忽略路徑變更
    private var lastWake = Date.distantPast
    private var connectingSince: Date?
    private var disconnectedAt: Date?
    private var lastUpAt = Date.distantPast           // 最近一次 up 成功的時間（判斷「連上就被踢」）
    private var retryTargets: [Int]?                 // 手動指定單台失敗時，重試同一台；nil 代表自動輪替
    private var retrySoon = false                    // 連線動作執行中網路恢復：失敗後 1 秒就重試
    private var dropDetector = DropDetector()        // F2 非預期斷線通知的判定
    private var repairWindow = RepairWindow()        // 路由自我修復期間暫停 F2 計時

    // 網路監聽
    private let pathMonitor = NWPathMonitor()
    private var networkUp = true
    private var lastStatusAt = Date.distantPast
    private var settleUntil = Date.distantPast
    private var networkSignature = NetworkSignature()
    private var localTeardowns = LocalTeardowns()
    private lazy var charonLog: CharonLogWatcher = {
        let watcher = CharonLogWatcher(path: ConfigStore.charonLogPath) { [weak self] in self?.handleSAEvent() }
        watcher.onLines = { [weak self] in
            self?.localTeardowns.observe($0)
            LogStore.shared.strongSwan($0)
        }
        return watcher
    }()
    private var pathDebounce: Task<Void, Never>?

    var companyAdmission: () -> String? = { nil }

    func cancelConnectionIntent() {
        wantConnected = false
        retrySoon = false
        retryNote = nil
        cancelRetry()
        if opTask != nil { pendingDown = true }
    }

    func start() {
        DropNotifier.shared.activate()
        refresh()
        // 輔助程式可能剛更新：讓 charon 重新讀取重送參數（舊版輔助程式不認得這個子命令，失敗無妨）
        Task { _ = await Self.runHelper(["reload-settings"]) }
        timer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.poll() }
        }
        timer?.tolerance = 0.5   // 讓系統合併喚醒
        charonLog.start()
        LogStore.shared.setFollowing(charonLog.isOpen)
        // F3：App 執行中每小時控制一次 charon log 大小（規格 §5.3）
        logTrimTimer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { _ in
            Task { @MainActor [weak self] in await self?.trimCharonLog() }
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification,
                                                          object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.handleWake() }
        }
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let ok = path.status == .satisfied
            Task { @MainActor in self?.handlePath(satisfied: ok) }
        }
        pathMonitor.start(queue: DispatchQueue(label: "splitswan.path"))
    }

    func gatewayTitle(_ index: Int) -> String {
        let gw = settings.gateways.indices.contains(index) ? settings.gateways[index] : ""
        return gw.isEmpty ? "VPN\(index + 1)（未設定）" : "VPN\(index + 1)（\(gw)）"
    }

    // MARK: 使用者操作

    /// target：auto 或 1／2／3
    func connect(_ target: String) {
        wantConnected = true
        pendingDown = false
        lastError = nil
        cancelRetry()
        backoffStep = 0
        guard opTask == nil else { return }   // 已經有連線動作在跑（例：自動重連），讓它完成
        retryTargets = (target == "auto") ? nil : Int(target).map { [$0] }
        if target == "auto" {
            runConnectSequence(autoOrder(), reason: "手動")
        } else if let n = Int(target) {
            runConnectSequence([n], reason: "手動", isSingle: true)
        }
    }

    /// 斷線可以搶先：up 還在跑就先記下，回來後馬上 down（規格 §3.3）
    func disconnect() {
        wantConnected = false
        retryTargets = nil
        retrySoon = false
        cancelRetry()
        retryNote = nil
        dropDetector.reset()                   // 手動斷線不算掉線（規格 §4）
        if opTask != nil {
            pendingDown = true
            busyText = "斷線中…"
            return
        }
        runDown(reason: "手動")
    }

    /// 輔助程式安裝或更新完成後呼叫（規格 §2.1）
    func helperUpdated() {
        Task {
            _ = await Self.runHelper(["reload"])
            _ = await Self.runHelper(["reload-settings"])
            self.refresh()
        }
    }

    /// 設定頁「清除閘道連線紀錄」：之後自動輪替恢復設定順序（上次成功的閘道也由紀錄推得，一併清掉）
    func clearHistory() {
        history.removeAll()
        note("已清除閘道連線紀錄")
    }

    /// 儲存設定後重新載入，已連線中的通道不受影響，下次連線才套用
    func reloadConfig() {
        settings = ConfigStore.load()
        // 閘道位址改了，該台的舊紀錄就沒有參考價值
        let kept = history.pruned(gateways: settings.gateways)
        if kept != history { history = kept; note("閘道位址變更，已清除該台的連線紀錄") }
        Task {
            _ = await Self.runHelper(["reload"])
            _ = await Self.runHelper(["reload-settings"])
        }
    }

    /// 設定頁一鍵加入網段後呼叫：確定 strongSwan 已載入新設定，再斷線重連讓新網段生效。
    /// 沒在連線、或已有連線動作在跑時不做事，回傳 false
    @discardableResult
    func reconnect(reason: String) -> Bool {
        guard wantConnected, state.isConnected, opTask == nil else { return false }
        cancelRetry()
        backoffStep = 0
        Task {
            _ = await Self.runHelper(["reload"])
            self.rebuild(reason: reason)
        }
        return true
    }

    // MARK: 狀態輪詢

    private func poll() {
        charonLog.start()
        LogStore.shared.setFollowing(charonLog.isOpen)
        guard StatusPoll.due(state: state, wantConnected: wantConnected,
                             sinceLast: Date().timeIntervalSince(lastStatusAt),
                             settling: Date() < settleUntil, watching: charonLog.isLive()) else { return }
        refresh()
    }

    private func settle(for seconds: TimeInterval) {
        settleUntil = max(settleUntil, Date().addingTimeInterval(seconds))
    }

    private func handleSAEvent() {
        settle(for: StatusPoll.settleAfterEvent)
        // 查詢進行中的事件不能掉：記成過期，下一輪計時器會再查
        lastStatusAt = .distantPast
        refresh()
    }

    func refresh() {
        guard !refreshing, Date() >= statusPausedUntil else { return }
        refreshing = true
        lastStatusAt = Date()
        Task {
            defer { refreshing = false }
            let (code, out) = await Self.runHelper(["status"])
            if HelperRun.isTimeout(code: code, output: out) {
                // charon 卡住時 status 會逾時：保留上一次的狀態，不當成「輔助程式未安裝」，也不觸發重連判斷
                statusTimeouts += 1
                lastStatusAt = .distantPast   // 不等保底間隔，重試節奏交給 statusPausedUntil
                let pause = HelperRun.statusPause(afterTimeouts: statusTimeouts)
                statusPausedUntil = Date().addingTimeInterval(pause)
                if statusTimeouts == 1 { note("讀取連線狀態逾時（charon 可能沒有回應）") }
                else if pause > 0 { note("讀取連線狀態連續逾時 \(statusTimeouts) 次，\(Int(pause)) 秒後再試") }
                return
            }
            statusTimeouts = 0
            statusPausedUntil = .distantPast
            let new = code == 0 ? HelperStatus.parse(out) : HelperStatus(state: .helperMissing, localIP: nil, establishedSeconds: nil)
            apply(new)
        }
    }

    private func apply(_ new: HelperStatus) {
        let old = state
        status = new
        state = new.state

        // 已連線時間：App 啟動時已連著就用 SA 秒數初始化，之後自己計時（規格 §3.5）
        switch new.state {
        case .connected:
            connectingSince = nil
            if connectedSince == nil {
                if !firstRefreshDone, let est = new.establishedSeconds {
                    connectedSince = Date().addingTimeInterval(-TimeInterval(est))
                } else if let at = disconnectedAt, Date().timeIntervalSince(at) > 30 {
                    connectedSince = Date()
                } else {
                    connectedSince = connectedSince ?? Date()
                }
            }
            disconnectedAt = nil
            retryNote = nil
        case .connecting:
            if connectingSince == nil { connectingSince = Date() }
            if old.isConnected { disconnectedAt = Date() }
        case .disconnected, .helperMissing:
            connectingSince = nil
            if old.isConnected || (disconnectedAt == nil && connectedSince != nil) { disconnectedAt = Date() }
            // 失聯超過 30 秒才歸零已連線時間；使用者不想連就直接歸零
            if !wantConnected { connectedSince = nil }
            else if let at = disconnectedAt, Date().timeIntervalSince(at) > 30 { connectedSince = nil }
        }
        let wasFirst = !firstRefreshDone
        firstRefreshDone = true
        // 連上了：之前的終止紀錄（含 up 前清掉舊連線的那幾筆）與這條新連線無關
        if new.state.isConnected, !old.isConnected { localTeardowns.clear() }
        checkDrop(new.state)
        // 連線穩定超過 60 秒才把退避歸零；連上沒多久就被踢，下次重試仍照退避間隔
        if new.state.isConnected, Date().timeIntervalSince(lastUpAt) > 60 { backoffStep = 0 }

        guard wantConnected, opTask == nil, new.state != .helperMissing else { return }

        switch new.state {
        case .disconnected:
            guard retryTask == nil, networkUp else { break }
            var teardown = false
            if case .connected(let c, _) = old { teardown = localTeardowns.covers(c) }
            let drop = LocalTeardowns.quickDrop(upFor: Date().timeIntervalSince(lastUpAt), local: teardown)
            if old.isConnected, drop.backoff {
                // 連上不到 60 秒就失聯（例：被閘道踢掉）：視為失敗，照退避間隔重試，避免無間斷重連
                note("連上 \(Int(Date().timeIntervalSince(lastUpAt))) 秒就失聯，改走退避重試")
                if drop.recordFailure, case .connected(let c, _) = old { recordLateFailure(connection: c, why: "連上不到 60 秒就失聯") }
                scheduleRetry()
            } else {
                // App 啟動時、或通道失聯（dpd_action = clear 會移除 SA）→ 重連
                runConnectSequence(nextOrder(),
                                   reason: wasFirst ? "啟動時接回" : (teardown ? "通道由本機收掉" : (old.isConnected ? "通道失聯" : "重試")))
            }
        case .connecting:
            // 卡在連線中超過 30 秒：視為一次失敗（規格 §3.3）；啟動時看到 connecting 也走這條，不直接 up
            if retryTask == nil, let since = connectingSince, Date().timeIntervalSince(since) > 30 {
                connectingSince = nil
                if case .connecting(let c) = new.state { recordLateFailure(connection: c, why: "卡在連線中超過 30 秒") }
                runDown(reason: "卡在連線中") { [weak self] in self?.scheduleRetry() }
            }
        default:
            break
        }
    }

    /// F2：想連線但沒連上超過 30 秒發掉線通知，之後恢復時發恢復通知（規格 §4）。
    /// App 自己重建通道時的 down 也照算，30 秒內接回就不發
    private func checkDrop(_ state: VPNState) {
        let repairing = repairWindow.observe(isConnected: state.isConnected)
        let action = dropDetector.update(now: Date(), wantConnected: wantConnected,
                                         isConnected: state.isConnected, enabled: DropDetector.enabled,
                                         paused: !networkUp || state == .helperMissing || repairing)
        switch action {
        case .notifyDrop:
            note("中斷超過 \(Int(DropDetector.grace)) 秒，發送斷線通知")
            DropNotifier.shared.send(title: DropDetector.dropTitle(app: AppInfo.name), body: DropDetector.dropBody)
        case .notifyRestore:
            var conn: String?
            if case .connected(let c, _) = state { conn = c }
            note("已恢復連線，發送恢復通知")
            DropNotifier.shared.send(title: DropDetector.restoreTitle(app: AppInfo.name),
                                     body: DropDetector.restoreBody(connection: conn))
        case .none:
            break
        }
    }

    // MARK: 事件

    private func handleWake() {
        lastWake = Date()
        dropDetector.restartGrace()
        guard wantConnected else { return }
        backoffStep = 0
        cancelRetry()
        Task {
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard self.wantConnected else { return }
            if self.opTask != nil { self.recheckAfterOp = true; return }
            // 同網路下 SA 看起來還在，閘道端可能早已刪除：一律重建（規格 §3.3）
            self.rebuild(reason: "睡眠喚醒")
        }
    }

    private func handlePath(satisfied: Bool) {
        let wasUp = networkUp
        networkUp = satisfied
        guard wantConnected else { return }
        if networkSignature.changed(to: satisfied ? Self.primaryIPv4s() : []) {
            settle(for: StatusPoll.settleAfterPathChange)
        }
        if !satisfied {
            cancelRetry()
            retryNote = ConnectEnd.noNetworkMessage
            // 連線動作執行中時由它結束後回報，避免同一次斷網回報兩次
            if opTask == nil, !state.isConnected { reportConnectEnd(.noNetwork) }
            return
        }
        if !wasUp {
            // 網路恢復：重設退避
            backoffStep = 0
            retryNote = nil
            if opTask != nil {
                // 動作執行中（例：喚醒重建時網路還沒好）：失敗後 1 秒就重試，成功就重新比對 IP
                retrySoon = true
                recheckAfterOp = true
            } else if state.isConnected {
                // 換 Wi-Fi 常會短暫斷網，SA 仍顯示已連線：馬上比對 IP，不等 DPD
                scheduleIPCheck(after: 3)
            } else {
                cancelRetry(); scheduleRetry(after: 1)
            }
            return
        }
        if opTask != nil { recheckAfterOp = true; return }
        // App 自己連線／斷線造成的 utun 增減，或喚醒後 15 秒內的變化：忽略（規格 §3.3）
        if Date() < ignorePathUntil || Date().timeIntervalSince(lastWake) < 15 { return }
        scheduleIPCheck(after: 3)
    }

    /// 網路變更後的檢查：seconds 秒後比對 IP，接著在 RouteHealth.checkTimes 各時間點檢查路由
    /// （charon 自行 reauth 要重送數次才放棄，通道可能過一陣子才壞）。一旦觸發重建，剩下的檢查取消；
    /// 新的網路變更會取消這一輪、從頭排
    private func scheduleIPCheck(after seconds: UInt64) {
        pathDebounce?.cancel()
        pathDebounce = Task {
            try? await Task.sleep(nanoseconds: seconds * 1_000_000_000)
            guard !Task.isCancelled else { return }
            if self.checkLocalIPChanged() { return }
            var elapsed = TimeInterval(seconds)
            for t in RouteHealth.checkTimes where t >= elapsed {
                try? await Task.sleep(nanoseconds: UInt64((t - elapsed) * 1_000_000_000))
                guard !Task.isCancelled else { return }
                elapsed = t
                if await self.checkRoutesAfterPathChange() { return }
            }
        }
    }

    /// 已連線且 SA 本機 IP 跟目前網路一致，但通道網段的路由走實體介面 → 重建通道。觸發重建回傳 true。
    /// 只在網路變更後呼叫：連線動作剛結束時（afterOpRecheck）不檢查，輔助程式回報路由修不好（route bad）時
    /// 才不會反覆重建
    private func checkRoutesAfterPathChange() async -> Bool {
        guard wantConnected, state.isConnected, opTask == nil else { return false }
        guard case .connected(_, let vip) = state else { return false }
        guard let bad = await Self.offTunnelInterface(remoteTS: settings.remoteTS, virtualIP: vip == "-" ? nil : vip)
        else { return false }
        guard wantConnected, state.isConnected, opTask == nil else { return false }
        backoffStep = 0
        rebuild(reason: "網路改變後通道網段的路由沒走 SplitSwan 的通道（走 \(bad)）")
        return true
    }

    /// 重試要連哪些閘道：手動指定單台就重試同一台，否則自動輪替
    private func nextOrder() -> [Int] {
        retryTargets ?? autoOrder()
    }

    /// 自動輪替：依連線紀錄排序（F4）
    private func autoOrder() -> [Int] {
        GatewayHistory.order(gateways: settings.gateways, history: history, now: Date())
    }

    /// 主要介面的 IPv4 跟 SA 的本機 IP 不同 → 換了網路，重建通道。觸發重建回傳 true
    @discardableResult
    private func checkLocalIPChanged() -> Bool {
        guard wantConnected, state.isConnected, let saIP = status.localIP else { return false }
        if opTask != nil { recheckAfterOp = true; return false }
        let current = Self.primaryIPv4s()
        guard !current.isEmpty, !current.contains(saIP) else { return false }
        backoffStep = 0
        rebuild(reason: "網路改變（\(saIP) → \(current.first ?? "?")）")
        return true
    }

    // MARK: 協調器

    private func rebuild(reason: String) {
        runDown(reason: reason) { [weak self] in
            guard let self, self.wantConnected else { return }
            self.runConnectSequence(self.nextOrder(), reason: reason)
        }
    }

    private func runConnectSequence(_ order: [Int], reason: String, isSingle: Bool = false) {
        guard opTask == nil else { return }
        if let refusal = companyAdmission() {
            cancelConnectionIntent()
            lastError = refusal
            reportConnectEnd(.admissionRefused(message: refusal, retryable: false))
            return
        }
        guard !order.isEmpty else {
            lastError = ConnectEnd.noGatewayMessage
            reportConnectEnd(.noGateway)
            return
        }
        guard networkUp else {
            retryNote = ConnectEnd.noNetworkMessage
            reportConnectEnd(.noNetwork)
            return
        }
        busy = true
        retryNote = nil
        note("開始連線（\(reason)）：依序嘗試 \(order.map { "VPN\($0)" }.joined(separator: " → "))")
        opTask = Task {
            // F3：每次連線嘗試前控制 charon log 大小（規格 §5.3）；舊版輔助程式不認得，結果一律不管
            await trimCharonLog()
            var ok = false
            var admission: CompanyAdmissionFailure?
            var reasons: [Int: ConnectFailReason] = [:]   // A1：各台的失敗原因（舊版輔助程式沒有）
            var routeWarning: String?                       // 連上了但路由仍沒走 VPN（舊版輔助程式沒有）
            for n in order {
                if self.pendingDown || !self.wantConnected || !self.networkUp { break }
                self.busyText = "連線 VPN\(n)…"
                let address = self.settings.gateways.indices.contains(n - 1) ? self.settings.gateways[n - 1] : ""
                let started = Date()
                self.repairWindow.begin()
                var arguments = ["up", "\(n)"]
                if let revision = ConfigStore.companyPolicyRevision { arguments.append(revision) }
                let (code, out) = await Self.runHelper(arguments)
                self.repairWindow.end()
                if let refusal = CompanyAdmissionFailure.parse(out) {
                    admission = refusal
                    self.note(refusal.message)
                    break
                }
                self.recordAttempt(n, address: address, success: code == 0, output: out, started: started)
                // 輔助程式自動處置過路由（重啟 strongSwan 再連）：寫進連線紀錄；成敗仍照結束代碼判斷
                let repair = RouteRepair.parse(out, gateway: n)
                for s in VIPRepair.notes(out, gateway: n) + RouteRepair.notes(out, gateway: n) { self.note(s) }
                if code == 0 {
                    ok = true; self.lastUpAt = Date(); self.localTeardowns.clear(); self.note("VPN\(n) 已連線")
                    routeWarning = repair?.warning
                    break
                }
                if let r = ConnectFailReason.from(code: code, output: out, gateway: n) {
                    reasons[n] = r
                    note("VPN\(n) 連線失敗：\(r.text)")
                } else {
                    note("VPN\(n) 連線失敗")
                }
            }
            self.finishOp()
            if let admission, !self.pendingDown, self.wantConnected {
                if admission.retryable {
                    self.scheduleRetry(after: 1)
                } else {
                    self.cancelConnectionIntent()
                    self.lastError = admission.message
                }
                self.reportConnectEnd(.admissionRefused(message: admission.message, retryable: admission.retryable))
                self.refresh()
                return
            }
            if self.pendingDown || !self.wantConnected {
                self.pendingDown = false
                self.runDown(reason: "連線中按了斷線")
                return
            }
            let soon = self.retrySoon
            self.retrySoon = false
            if ok {
                // 退避要等連線穩定 60 秒才歸零（見 apply）
                // 路由仍沒走 VPN 時只提示，不當成斷線（狀態與 F2 斷線通知仍依 status 判斷）
                self.lastError = routeWarning
            } else if !self.networkUp {
                self.retryNote = ConnectEnd.noNetworkMessage
                self.reportConnectEnd(.noNetwork)
            } else {
                let message = ConnectFailReason.message(order: order, reasons: reasons, isSingle: isSingle)
                self.lastError = message
                if soon { self.scheduleRetry(after: 1) } else { self.scheduleRetry() }
                self.reportConnectEnd(.allGatewaysFailed(message: message, retrySoon: soon))
            }
            self.afterOpRecheck()
            self.refresh()
        }
    }

    /// F4：記錄一次 up N 的結果。失敗但原因可能不在閘道時不記（判斷規則見 GatewayHistory.shouldRecord）
    private func recordAttempt(_ n: Int, address: String, success: Bool, output: String, started: Date) {
        guard GatewayHistory.shouldRecord(gateway: n, success: success, output: output,
                                          interrupted: pendingDown || !wantConnected || !networkUp) else { return }
        let secs = (Date().timeIntervalSince(started) * 10).rounded() / 10
        history.record(GatewayAttempt(gateway: n, address: address, success: success, seconds: secs, time: Date()))
    }

    /// F4：up 回報成功、之後才失敗的情況（連上不到 60 秒被踢、卡在連線中超過 30 秒），
    /// 替 status 回報的那台補記一筆失敗，否則它會一直是「上次成功」、不進冷卻。
    /// 台號取自 status 的連線名稱（vpnN），不用最近一筆成功紀錄推：卡在連線中的可能是命令列或上一個程序發起的
    private func recordLateFailure(connection: String, why: String) {
        guard networkUp, let n = GatewayHistory.gateway(fromConnection: connection),
              settings.gateways.indices.contains(n - 1), !settings.gateways[n - 1].isEmpty else { return }
        history.record(GatewayAttempt(gateway: n, address: settings.gateways[n - 1], success: false, seconds: nil, time: Date()))
        note("VPN\(n) \(why)，記為一次失敗")
    }

    private func runDown(reason: String, then next: (() -> Void)? = nil) {
        guard opTask == nil else { return }
        busy = true
        busyText = "斷線中…"
        note("斷線（\(reason)）")
        opTask = Task {
            _ = await Self.runHelper(["down"])
            self.finishOp()
            self.refresh()
            if let next { next() } else { self.afterOpRecheck() }
        }
    }

    /// 寫進 App 內的連線紀錄，同時留一份在系統 log
    private func note(_ s: String) {
        NSLog("[SplitSwan] %@", s)
        LogStore.shared.app(s)
    }

    private func finishOp() {
        opTask = nil
        connectingSince = nil
        busy = false
        busyText = ""
        ignorePathUntil = Date().addingTimeInterval(10)
    }

    private func afterOpRecheck() {
        guard recheckAfterOp else { return }
        recheckAfterOp = false
        Task {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            self.refresh()
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            self.checkLocalIPChanged()
        }
    }

    private func scheduleRetry(after fixed: TimeInterval? = nil) {
        guard wantConnected, networkUp else { return }
        cancelRetry()
        let wait = fixed ?? ReconnectPolicy.backoff(backoffStep)
        if fixed == nil { backoffStep += 1 }
        retryNote = "連線中斷，\(Int(wait)) 秒後重試"
        note("\(Int(wait)) 秒後重試")
        retryTask = Task {
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self.retryTask = nil
            guard self.wantConnected, self.networkUp, !self.state.isConnected else { return }
            self.runConnectSequence(self.nextOrder(), reason: "重試")
        }
    }

    private func cancelRetry() {
        retryTask?.cancel()
        retryTask = nil
    }

    // MARK: 系統資訊

    /// 目前實體網路介面（排除 VPN 的 utun、loopback、虛擬機橋接）上的 IPv4 位址
    nonisolated static func primaryIPv4s() -> [String] {
        var result: [String] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return [] }
        defer { freeifaddrs(ifaddr) }
        for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let ifa = ptr.pointee
            guard let addr = ifa.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) else { continue }
            let flags = Int32(ifa.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0 else { continue }
            let name = String(cString: ifa.ifa_name)
            guard !ReconnectPolicy.isTunnelInterface(name), !name.hasPrefix("bridge"), !name.hasPrefix("lo") else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                result.append(String(cString: host))
            }
        }
        return result
    }

    /// 本機非 VPN 介面（含 bridge 的 VM 網路）的 IPv4 網段
    nonisolated static func localIPv4Networks() -> [RouteHealth.LocalNet] {
        var result: [RouteHealth.LocalNet] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return [] }
        defer { freeifaddrs(ifaddr) }
        func numeric(_ sa: UnsafeMutablePointer<sockaddr>) -> UInt32? {
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0
            else { return nil }
            return DiagnosticReport.ipv4(String(cString: host))
        }
        for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let ifa = ptr.pointee
            guard let addr = ifa.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET), let nm = ifa.ifa_netmask else { continue }
            let flags = Int32(ifa.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0,
                  !ReconnectPolicy.isTunnelInterface(String(cString: ifa.ifa_name)) else { continue }
            // getnameinfo 讀遮罩時需要位址族群，ifa_netmask 的 sa_family 有時是 0
            var mask = sockaddr_in()
            memcpy(&mask, nm, min(Int(nm.pointee.sa_len), MemoryLayout<sockaddr_in>.size))
            let m = UInt32(bigEndian: mask.sin_addr.s_addr)
            guard let a = numeric(addr) else { continue }
            result.append(RouteHealth.LocalNet(address: a, mask: m))
        }
        return result
    }

    /// 通道網段中第一個路由沒走 VPN 介面的位址所走的介面；都正常或沒有可檢查的位址回 nil。
    /// route get 是本機查詢（毫秒級），每個位址限時 3 秒，不需要 root
    nonisolated static func offTunnelInterface(remoteTS: String, virtualIP: String?) async -> String? {
        let tunnel = virtualIP.flatMap(interfaceHolding(ipv4:))
        for t in RouteHealth.targets(remoteTS: remoteTS, localNets: localIPv4Networks()) {
            let r = await ProcessRunner.execute("/sbin/route", ["-n", "get", t], timeout: 3, qos: .utility)
            guard !r.timedOut, let iface = DiagnosticReport.interface(fromRoute: r.output) else { continue }
            if RouteHealth.isOffTunnel(routeInterface: iface, tunnel: tunnel) { return iface }
        }
        return nil
    }

    /// 擁有這個 IPv4 位址的 VPN 介面（utun／ipsec／ppp）；沒有就回 nil
    nonisolated static func interfaceHolding(ipv4 target: String) -> String? {
        guard let want = DiagnosticReport.ipv4(target) else { return nil }
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }
        for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let ifa = ptr.pointee
            guard let addr = ifa.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) else { continue }
            let name = String(cString: ifa.ifa_name)
            guard ReconnectPolicy.isTunnelInterface(name) else { continue }
            var sin = sockaddr_in()
            memcpy(&sin, addr, min(Int(addr.pointee.sa_len), MemoryLayout<sockaddr_in>.size))
            if UInt32(bigEndian: sin.sin_addr.s_addr) == want { return name }
        }
        return nil
    }

    // MARK: 呼叫輔助程式

    /// 依子命令限時（HelperRun.timeout）。逾時回 HelperRun.timeoutCode，連線動作會照常結束、釋放協調器
    nonisolated static func runHelper(_ args: [String]) async -> (Int32, String) {
        await run("/usr/bin/sudo", ["-n", helperPath] + args, timeout: HelperRun.timeout(for: args))
    }

    /// 輔助程式 logtrim：charon log 太大時就地截斷。舊版輔助程式會回 usage 錯誤，
    /// sudo 失敗也一樣，都安靜略過，不影響連線
    func trimCharonLog() async {
        charonLog.pause()
        defer { charonLog.resume() }
        _ = await Self.runHelper(["logtrim"])
    }

    /// 執行外部指令並收集輸出。timeout 為 nil 時不限時（brew install、管理者授權視窗要等使用者）；
    /// 有時限時交給 ProcessRunner.execute：超過就先送 SIGTERM（sudo 會轉給輔助程式），
    /// HelperRun.termGrace 秒後仍在就 SIGKILL，回傳 HelperRun.timeoutCode 與附上逾時說明的輸出
    nonisolated static func run(_ exe: String, _ args: [String], env: [String: String]? = nil,
                                timeout: TimeInterval? = nil) async -> (Int32, String) {
        if let timeout {
            let r = await ProcessRunner.execute(exe, args, env: env, timeout: timeout, termGrace: HelperRun.termGrace)
            if r.launchError != nil { return (127, "") }
            var out = r.output.trimmingCharacters(in: .whitespacesAndNewlines)
            guard r.timedOut else { return (r.code, out) }
            out += (out.isEmpty ? "" : "\n") + HelperRun.timeoutNote(timeout)
            return (HelperRun.timeoutCode, out)
        }
        return await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: exe)
                p.arguments = args
                if let env { p.environment = env }
                let pipe = Pipe()
                p.standardOutput = pipe
                p.standardError = pipe
                var code: Int32 = 127
                var data = Data()
                do {
                    try p.run()
                    data = pipe.fileHandleForReading.readDataToEndOfFile()
                    p.waitUntilExit()
                    code = p.terminationStatus
                } catch {}
                let out = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                cont.resume(returning: (code, out))
            }
        }
    }
}
