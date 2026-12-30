import Foundation
var pass = 0, fail = 0
func check(_ n: String, _ ok: Bool) { print((ok ? "✅ " : "❌ ") + n); ok ? (pass += 1) : (fail += 1) }

// 狀態解析：新格式（5 欄）與舊格式（3 欄）
let n = HelperStatus.parse("connected vpn1 10.255.0.4 192.168.1.10 3")
check("新格式：狀態", n.state == .connected("vpn1", "10.255.0.4"))
check("新格式：本機 IP", n.localIP == "192.168.1.10")
check("新格式：已建立秒數", n.establishedSeconds == 3)
check("新格式：extended", n.extended)
let o = HelperStatus.parse("connected vpn2 10.0.0.9")
check("舊格式：狀態", o.state == .connected("vpn2", "10.0.0.9"))
check("舊格式：沒有本機 IP，extended = false", o.localIP == nil && !o.extended)
check("本機 IP 為 - 時視為沒有", HelperStatus.parse("connected vpn1 10.0.0.1 - -").localIP == nil)
check("connecting", HelperStatus.parse("connecting vpn3").state == .connecting("vpn3"))
check("disconnected", HelperStatus.parse("disconnected").state == .disconnected)
check("無法辨識 → helperMissing", HelperStatus.parse("sudo: a password is required").state == .helperMissing)

// 連線沒連上時，哪些算終局失敗（外掛 requiresVPN 的 failureGeneration 只看這些）
check("准入 busy：只是短重試，不算失敗",
      ConnectEnd.admissionRefused(message: "忙碌中", retryable: true).terminalFailureReason == nil)
check("准入其他拒絕：失敗，原因是拒絕訊息",
      ConnectEnd.admissionRefused(message: "分流尚未允許", retryable: false).terminalFailureReason == "分流尚未允許")
check("准入 busy 以外的代碼都不可重試",
      CompanyAdmissionFailure(code: "busy", message: "").retryable && !CompanyAdmissionFailure(code: "denied", message: "").retryable)
check("未設定閘道：失敗", ConnectEnd.noGateway.terminalFailureReason == "尚未設定閘道")
check("沒有網路：失敗", ConnectEnd.noNetwork.terminalFailureReason == "沒有網路，恢復後自動重連")
check("一輪全部失敗：失敗，原因是那輪的訊息",
      ConnectEnd.allGatewaysFailed(message: "所有閘道都連不上，將自動重試", retrySoon: false).terminalFailureReason
      == "所有閘道都連不上，將自動重試")
check("一輪全部失敗但網路剛恢復（retrySoon）：不算失敗",
      ConnectEnd.allGatewaysFailed(message: "所有閘道都連不上，將自動重試", retrySoon: true).terminalFailureReason == nil)

// 退避
check("退避 5→15→30→60→60", (0...5).map(ReconnectPolicy.backoff) == [5, 15, 30, 60, 60, 60])

// F4 閘道順序（docs/SPEC-1.3.md §6）
let g = ["a", "b", "c"]
let now = Date(timeIntervalSince1970: 2_000_000)
/// 依序加入 (閘道, 成功, 耗時, 幾秒前)
func hist(_ items: [(Int, Bool, Double, TimeInterval)], gateways: [String] = g) -> GatewayHistory {
    var h = GatewayHistory()
    for (n, ok, secs, ago) in items {
        h.record(GatewayAttempt(gateway: n, address: gateways[n - 1], success: ok, seconds: secs, time: now.addingTimeInterval(-ago)))
    }
    return h
}
extension GatewayHistory {
    func adding(_ a: GatewayAttempt) -> GatewayHistory { var h = self; h.record(a); return h }
}
func order(_ h: GatewayHistory, _ gws: [String] = g) -> [Int] { GatewayHistory.order(gateways: gws, history: h, now: now) }
let empty = GatewayHistory()
check("沒有紀錄：1→2→3", order(empty) == [1, 2, 3])
check("上次連上 VPN3 → 先試 VPN3", order(hist([(1, true, 2, 3000), (3, true, 5, 2000)])).first == 3)
check("上次成功 VPN3（其他台無紀錄）：3→1→2", order(hist([(3, true, 5, 2000)])) == [3, 1, 2])
check("上次成功的閘道優先於成功率更高的閘道",
      order(hist([(1, true, 1, 5000), (1, true, 1, 4000), (3, false, 16, 3000), (3, true, 9, 2000)])) == [3, 1, 2])
check("VPN3 剛失敗（冷卻中）→ 排最後", order(hist([(3, true, 3, 3000), (3, false, 16, 60)])) == [1, 2, 3])
check("冷卻中仍會嘗試，不跳過", order(hist([(1, false, 16, 10), (2, false, 16, 10), (3, false, 16, 10)])).count == 3)
check("失敗超過 10 分鐘就不算冷卻", !hist([(2, false, 16, 601)]).isCooling(2, now: now)
      && hist([(2, false, 16, 599)]).isCooling(2, now: now))
check("某台連續失敗（已過冷卻）→ 排在其他有紀錄的後面",
      order(hist([(1, false, 16, 5000), (1, false, 16, 4000), (1, false, 16, 3000), (2, true, 4, 2500), (3, true, 6, 2400), (2, true, 4, 2300)])) == [2, 3, 1])
check("某台連續失敗（冷卻中）→ 排最後",
      order(hist([(2, true, 4, 5000), (1, false, 16, 300), (1, false, 16, 200), (1, false, 16, 100)])) == [2, 3, 1])
check("成功率高的在前（VPN3 是上次成功，排第一）",
      order(hist([(1, true, 3, 5000), (1, false, 16, 4900), (2, true, 3, 4800), (2, true, 3, 4700),
                  (3, false, 16, 4600), (3, false, 16, 4500), (3, true, 3, 4400)])) == [3, 2, 1])
check("成功率同分比平均耗時（只算成功的）",
      order(hist([(1, true, 8, 5000), (1, false, 1, 4900), (2, true, 3, 4800), (2, false, 16, 4700),
                  (3, false, 16, 4600), (3, false, 16, 4500), (3, false, 16, 4400), (3, true, 9, 4300)])) == [3, 2, 1])
check("無紀錄的排在有成功紀錄的後面", order(hist([(3, true, 4, 5000), (3, false, 16, 4000), (2, true, 4, 3000)])) == [2, 3, 1])
check("成功率 0（全部失敗）排在無紀錄的後面", order(hist([(1, false, 16, 5000)])) == [2, 3, 1]
      && order(hist([(2, true, 4, 5000), (3, false, 16, 4000)])) == [2, 1, 3])
check("多台成功率 0：彼此照設定順序、都在無紀錄之後", order(hist([(3, false, 16, 5000), (1, false, 16, 4000)])) == [2, 1, 3])
check("無紀錄的閘道彼此照設定順序", order(hist([(3, true, 4, 5000)])) == [3, 1, 2]
      && order(hist([(2, true, 4, 5000)])) == [2, 1, 3])
check("多台冷卻中：彼此照成功率排",
      order(hist([(1, true, 3, 5000), (1, false, 16, 100), (3, true, 3, 4000), (3, true, 3, 3900), (3, false, 16, 90), (2, true, 5, 3000)])) == [2, 3, 1])
check("多台冷卻中：同分照平均耗時、再照設定順序",
      order(hist([(3, true, 2, 5000), (3, false, 16, 50), (1, true, 7, 4000), (1, false, 16, 40), (2, false, 16, 30)])) == [3, 1, 2]
      && order(hist([(2, false, 16, 50), (1, false, 16, 40)])) == [3, 1, 2])
check("上次成功但冷卻中：不排第一", order(hist([(2, true, 3, 5000), (1, true, 3, 3000), (1, false, 16, 20)])) == [2, 3, 1])
check("略過未設定的閘道", order(empty, ["a", " ", "c"]) == [1, 3])
check("上次成功的閘道被清空：照設定順序", order(hist([(2, true, 3, 100)]), ["a", "", "c"]) == [1, 3])
check("全部未設定：空", order(empty, ["", "", ""]).isEmpty)

// 清除紀錄
var cleared = hist([(3, true, 3, 3000), (1, false, 16, 60)])
check("清除前：3 優先、1 冷卻", order(cleared) == [3, 2, 1])
cleared = GatewayHistory()   // VPNController.clearHistory() 做的事
check("清除紀錄 → 恢復設定順序", order(cleared) == [1, 2, 3] && cleared.lastSuccess == nil)
var all = hist([(3, true, 3, 3000), (1, false, 16, 60), (2, true, 2, 50)])
all.removeAll()   // VPNController.clearHistory() 呼叫的就是這個
check("removeAll → 排序回到設定順序", all.attempts.isEmpty && order(all) == [1, 2, 3])
var one = hist([(3, true, 3, 3000), (1, false, 16, 3000)])
one.clear(gateway: 3)
check("清除單台：上次成功也跟著消失", one.lastSuccess == nil && one.records(3).isEmpty && one.records(1).count == 1)

// 每台只保留最近 10 筆
var many = GatewayHistory()
for k in 0..<15 { many.record(GatewayAttempt(gateway: 1, address: "a", success: k >= 5, seconds: Double(k), time: now.addingTimeInterval(Double(k)))) }
many.record(GatewayAttempt(gateway: 2, address: "b", success: false, seconds: 1, time: now))
check("每台只留 10 筆", many.records(1).count == 10 && many.records(2).count == 1)
check("丟掉的是最舊的", many.records(1).first?.seconds == 5 && many.records(1).last?.seconds == 14)
check("成功率只算最近 10 次", many.successRate(1) == 1.0)

// 位址變更：該台舊紀錄清除
let moved = hist([(1, true, 3, 100), (2, true, 4, 90)]).pruned(gateways: ["a", "b2", "c"])
check("位址改了：該台紀錄清除，其他台保留", moved.records(2).isEmpty && moved.records(1).count == 1)
check("閘道被清空：該台紀錄清除", hist([(3, true, 3, 100)]).pruned(gateways: ["a", "b", ""]).attempts.isEmpty)
check("位址只差大小寫與空白：保留", hist([(1, true, 3, 100)], gateways: ["VPN.Example.com", "b", "c"])
      .pruned(gateways: [" vpn.example.COM ", "b", "c"]).records(1).count == 1)
check("位址沒變：原樣保留", hist([(1, true, 3, 100)]).pruned(gateways: [" a ", "b", "c"]).records(1).count == 1)

// 存檔格式（F3 診斷報告會讀）
let saved = hist([(1, true, 3.2, 100), (2, false, 16, 50)])
check("JSON 來回不變", GatewayHistory.decode(saved.encoded()) == saved)
check("壞掉的資料 → 空紀錄", GatewayHistory.decode(Data("x".utf8)) == GatewayHistory() && GatewayHistory.decode(nil) == GatewayHistory())
check("JSON 欄位可讀", String(data: saved.encoded() ?? Data(), encoding: .utf8).map {
    ["\"attempts\"", "\"gateway\"", "\"success\"", "\"seconds\"", "\"time\"", "\"address\""].allSatisfy($0.contains)
} ?? false)

// 要不要記錄（審查第 2、6 條）
check("成功一律記", GatewayHistory.shouldRecord(gateway: 2, success: true, output: "ok vpn2", interrupted: true))
check("helper 印 fail vpnN：記", GatewayHistory.shouldRecord(gateway: 2, success: false, output: "initiate failed\nfail vpn2", interrupted: false))
check("sudo 失敗（沒有 fail vpnN）：不記", !GatewayHistory.shouldRecord(gateway: 1, success: false,
      output: "sudo: a password is required", interrupted: false))
check("輔助程式不存在：不記", !GatewayHistory.shouldRecord(gateway: 1, success: false,
      output: "sudo: /usr/local/libexec/splitswan-helper: command not found", interrupted: false))
check("台號不符：不記", !GatewayHistory.shouldRecord(gateway: 1, success: false, output: "fail vpn2", interrupted: false))
check("fail all 不算單台：不記", !GatewayHistory.shouldRecord(gateway: 1, success: false, output: "fail all", interrupted: false))
check("被斷線搶先或網路中斷：不記", !GatewayHistory.shouldRecord(gateway: 3, success: false, output: "fail vpn3", interrupted: true))
check("連線名稱 → 台號", GatewayHistory.gateway(fromConnection: "vpn2") == 2 && GatewayHistory.gateway(fromConnection: "VPN3") == 3)
check("連線名稱認不出來 → nil", [nil, "", "vpn", "vpn4", "corp", "vpnx"].allSatisfy { GatewayHistory.gateway(fromConnection: $0) == nil })

// 連上後被踢／卡在連線中補記的失敗（耗時不明）：進冷卻、也不再是上次成功
let kicked = hist([(3, true, 3, 100)]).adding(GatewayAttempt(gateway: 3, address: "c", success: false, seconds: nil, time: now))
check("補記失敗後進冷卻、排最後", kicked.isCooling(3, now: now) && order(kicked) == [1, 2, 3])
check("補記失敗不影響平均耗時", kicked.averageSuccessSeconds(3) == 3)

// 遷移舊的 LastGoodGateway（審查第 4 條）
let seeded = GatewayHistory.migrated(GatewayHistory(), legacyLastGood: 2, gateways: g, now: now)
check("舊 key → 種子成功紀錄，先試該台", seeded.records(3).count == 1 && seeded.lastSuccess == 3 && order(seeded) == [3, 1, 2])
check("種子耗時不明：不算進平均", seeded.records(3).first?.seconds == nil && seeded.averageSuccessSeconds(3) == nil)
let seededMore = seeded.adding(GatewayAttempt(gateway: 3, address: "c", success: true, seconds: 4, time: now))
check("種子之後的成功：平均只算有耗時的", seededMore.averageSuccessSeconds(3) == 4)
check("種子狀態文字：上次連上", seeded.statusText(3) == "VPN3 · 上次連上")
check("已有紀錄：不遷移", GatewayHistory.migrated(hist([(1, true, 3, 100)]), legacyLastGood: 2, gateways: g, now: now).records(3).isEmpty)
check("舊 key 指到未設定或超出範圍：不遷移",
      GatewayHistory.migrated(GatewayHistory(), legacyLastGood: 1, gateways: ["a", " ", "c"], now: now).attempts.isEmpty
      && GatewayHistory.migrated(GatewayHistory(), legacyLastGood: 5, gateways: g, now: now).attempts.isEmpty
      && GatewayHistory.migrated(GatewayHistory(), legacyLastGood: nil, gateways: g, now: now).attempts.isEmpty)
check("舊版 JSON（耗時非 nil）仍可讀", GatewayHistory.decode(Data(#"{"attempts":[{"gateway":1,"address":"a","success":true,"seconds":2.5,"time":0}]}"#.utf8)).averageSuccessSeconds(1) == 2.5)

// 狀態文字
let st = hist([(2, true, 3.24, 100), (1, true, 3, 900), (1, false, 16, 800), (1, false, 16, 700), (1, false, 16, 600)])
check("狀態文字：上次 3.2 秒連上", st.statusText(2) == "VPN2 · 上次 3.2 秒連上")
check("狀態文字：最近 3 次失敗（連續失敗次數）", st.statusText(1) == "VPN1 · 最近 3 次失敗")
check("狀態文字：無紀錄只顯示 VPNn", st.statusText(3) == "VPN3" && st.detail(3) == nil)
check("狀態文字：失敗後又成功，顯示成功", hist([(1, false, 16, 200), (1, true, 4, 100)]).detail(1) == "上次 4.0 秒連上")
check("狀態文字：失敗 1 次", hist([(1, true, 4, 200), (1, false, 16, 100)]).statusText(1) == "VPN1 · 最近 1 次失敗")

// VPN 介面判斷
check("utun/ipsec/ppp 是 VPN 介面", ["utun6", "ipsec0", "ppp0"].allSatisfy(ReconnectPolicy.isTunnelInterface))
check("en0/en7 不是", !["en0", "en7", "bridge100"].contains(where: ReconnectPolicy.isTunnelInterface))
let ips = VPNController.primaryIPv4s()
print("   本機實體介面 IPv4：\(ips)")
check("實體介面 IP 不含 loopback", !ips.contains("127.0.0.1"))

// 產生的設定檔帶到新參數
var s = VPNSettings(); s.username = "u"; s.gateways = ["203.0.113.1", "", ""]; s.remoteTS = "10.0.0.0/24"
let conf = ConfigStore.renderConf(s)
check("dpd_delay = 10s", conf.contains("dpd_delay = 10s") && !conf.contains("dpd_delay = 20s"))
check("dpd_action = clear", conf.contains("dpd_action = clear") && !conf.contains("dpd_action = restart"))
check("大括號成對", conf.filter { $0 == "{" }.count == conf.filter { $0 == "}" }.count)

// F2 非預期斷線通知
let t0 = Date(timeIntervalSince1970: 1_000_000)
func at(_ s: TimeInterval) -> Date { t0.addingTimeInterval(s) }
/// 依序餵 (秒, 想連線, 已連線)，回傳每一步的結果
func feed(_ d: inout DropDetector, _ steps: [(TimeInterval, Bool, Bool)], enabled: Bool = true) -> [DropDetector.Action] {
    steps.map { d.update(now: at($0.0), wantConnected: $0.1, isConnected: $0.2, enabled: enabled) }
}
var d = DropDetector()
check("掉線 29 秒不發", feed(&d, [(0, true, true), (3, true, false), (32, true, false)]).allSatisfy { $0 == .none })
check("滿 30 秒發一次掉線通知", d.update(now: at(33), wantConnected: true, isConnected: false, enabled: true) == .notifyDrop)
check("之後持續斷線不重複", feed(&d, [(36, true, false), (120, true, false), (600, true, false)]).allSatisfy { $0 == .none })
check("恢復時發恢復通知", d.update(now: at(603), wantConnected: true, isConnected: true, enabled: true) == .notifyRestore)
check("恢復通知只發一次", feed(&d, [(606, true, true), (609, true, true)]).allSatisfy { $0 == .none })
check("再掉線超過 30 秒可以再發", feed(&d, [(700, true, false), (730, true, false)]) == [.none, .notifyDrop])
check("第二次恢復也會發", d.update(now: at(733), wantConnected: true, isConnected: true, enabled: true) == .notifyRestore)

d = DropDetector()
// App 自己重建通道（down → up）28 秒內完成：不發，且重置計時
check("30 秒內恢復不發任何通知", feed(&d, [(0, true, true), (3, true, false), (30, true, false), (31, true, true)]).allSatisfy { $0 == .none })
check("恢復後重置計時", d.downSince == nil)
check("重置後重新計時：再斷 29 秒不發", feed(&d, [(40, true, false), (69, true, false)]).allSatisfy { $0 == .none })

d = DropDetector()
check("按斷線：不發通知", feed(&d, [(0, true, false), (20, false, false), (60, false, false), (100, false, true)]).allSatisfy { $0 == .none })
check("按斷線：計時已重置", d.downSince == nil && !d.dropNotified)
d = DropDetector()
_ = feed(&d, [(0, true, false), (30, true, false)])
check("掉線通知後按斷線：不發恢復通知", feed(&d, [(40, false, false), (50, true, true)]).allSatisfy { $0 == .none })
d = DropDetector()
_ = feed(&d, [(0, true, false), (25, true, false)])
d.reset()   // VPNController.disconnect() 立即重置
check("reset 後從頭計時", feed(&d, [(26, true, false), (50, true, false)]).allSatisfy { $0 == .none })

d = DropDetector()
check("開關關閉：掉線不發", feed(&d, [(0, true, false), (30, true, false), (300, true, false), (303, true, true)], enabled: false).allSatisfy { $0 == .none })
d = DropDetector()
_ = feed(&d, [(0, true, false), (30, true, false)])
check("掉線通知後關閉開關：恢復也不發", feed(&d, [(40, true, false), (43, true, true)], enabled: false).allSatisfy { $0 == .none })

// 暫停計時：沒網路或讀不到輔助程式狀態時不算掉線（審查發現：避免誤發與錯誤的「正在自動重連」）
func step(_ d: inout DropDetector, _ s: TimeInterval, connected: Bool = false, paused: Bool = false) -> DropDetector.Action {
    d.update(now: at(s), wantConnected: true, isConnected: connected, enabled: true, paused: paused)
}
d = DropDetector()
check("暫停期間不發", [step(&d, 0), step(&d, 10, paused: true), step(&d, 100, paused: true)].allSatisfy { $0 == .none })
check("暫停結束後重新計時：29 秒不發", [step(&d, 110), step(&d, 139)].allSatisfy { $0 == .none })
check("暫停結束後滿 30 秒才發", step(&d, 140) == .notifyDrop)
check("已發掉線通知後暫停：不重複發", step(&d, 150, paused: true) == .none && d.dropNotified)
check("暫停後接回：仍發恢復通知", step(&d, 160, connected: true) == .notifyRestore)

// 睡眠喚醒：睡前開始的計時不算，喚醒後重新計時（規格 §4.2）
d = DropDetector()
_ = step(&d, 0)
d.restartGrace()
check("喚醒後第一次更新不因睡眠時間發通知", step(&d, 600) == .none)
check("喚醒後 30 秒內接回不發", step(&d, 620, connected: true) == .none)
d = DropDetector()
_ = [step(&d, 0), step(&d, 30)]
d.restartGrace()
check("已發掉線通知時喚醒：保留，接回仍發恢復通知", d.dropNotified && step(&d, 700, connected: true) == .notifyRestore)

check("掉線標題", DropDetector.dropTitle(app: "SplitSwan") == "SplitSwan 已斷線")
check("恢復標題", DropDetector.restoreTitle(app: "SplitSwan") == "SplitSwan 已恢復連線")
check("恢復內文帶台號", DropDetector.restoreBody(connection: "vpn2") == "VPN2 已重新連上")
check("取不到台號就省略", DropDetector.restoreBody(connection: nil) == "VPN 已重新連上")
check("掉線內文", DropDetector.dropBody == "VPN 中斷超過 30 秒，正在自動重連")

// MARK: A1 連線失敗原因（輔助程式 up N 的 reason 行）
let newFail = "reason vpn2 auth\nfail vpn2"
check("新格式：解析出 auth", ConnectFailReason.parse(newFail, gateway: 2) == .auth)
let helperCodes: [String] = ["auth", "proposal", "ts", "timeout", "unreachable", "unknown"]
check("新格式：每種代碼都認得", helperCodes.allSatisfy { (c: String) in
    ConnectFailReason.parse("reason vpn1 \(c)\nfail vpn1", gateway: 1)?.rawValue == c })
check("舊格式（只有 fail vpnN）：沒有原因 → nil", ConnectFailReason.parse("fail vpn2", gateway: 2) == nil)
check("sudo 失敗：沒有原因 → nil", ConnectFailReason.parse("sudo: a password is required", gateway: 1) == nil)
check("台號不符：不採用", ConnectFailReason.parse("reason vpn1 auth\nfail vpn1", gateway: 2) == nil)
check("認不得的代碼 → unknown", ConnectFailReason.parse("reason vpn3 cert\nfail vpn3", gateway: 3) == .unknown)
check("輔助程式不能冒充 App 端逾時", ConnectFailReason.parse("reason vpn1 helper-timeout", gateway: 1) == .unknown)
check("up auto 多行：取該台那一行", ConnectFailReason.parse("reason vpn1 auth\nreason vpn2 ts\nfail all", gateway: 2) == .ts)
check("成功（code 0）→ nil", ConnectFailReason.from(code: 0, output: "ok vpn1", gateway: 1) == nil)
check("App 端逾時 → helperTimeout", ConnectFailReason.from(code: HelperRun.timeoutCode,
      output: HelperRun.timeoutNote(120), gateway: 1) == .helperTimeout)
check("輔助程式自己回 124 但沒有逾時說明 → 照輸出解析", ConnectFailReason.from(code: 124, output: "reason vpn1 ts\nfail vpn1", gateway: 1) == .ts)
check("每種原因都有中文短句", ConnectFailReason.allCases.allSatisfy { !$0.text.isEmpty && $0.text != $0.rawValue })

// 失敗原因不改變 F4 記錄語意：新格式仍以「fail vpnN」那一行判斷
check("新格式失敗：照樣記錄", GatewayHistory.shouldRecord(gateway: 2, success: false, output: newFail, interrupted: false))
check("新格式失敗但被中斷：照樣不記", !GatewayHistory.shouldRecord(gateway: 2, success: false, output: newFail, interrupted: true))
check("只有 reason 行、沒有 fail vpnN：不記", !GatewayHistory.shouldRecord(gateway: 2, success: false, output: "reason vpn2 auth", interrupted: false))
check("App 端逾時：不記（原因不確定在閘道）", !GatewayHistory.shouldRecord(gateway: 1, success: false,
      output: HelperRun.timeoutNote(120), interrupted: false))

// MARK: 路由沒走 utun 的自動處置（輔助程式 up N 的 route 行）
// 以下輸出取自 tools/test-stale-route.sh 實際跑出的格式
let fixedOut = "route vpn1 fixed en0\nok vpn1"
let badOut = "route vpn2 bad en0\nok vpn2"
let failedOut = "reason vpn3 unreachable\nroute vpn3 failed en0\nfail vpn3"
check("route fixed → .fixed(en0)", RouteRepair.parse(fixedOut, gateway: 1) == .fixed(interface: "en0"))
check("route bad → .bad(en0)", RouteRepair.parse(badOut, gateway: 2) == .bad(interface: "en0"))
check("route failed → .failed(en0)", RouteRepair.parse(failedOut, gateway: 3) == .failed(interface: "en0"))
check("新 App＋舊輸出（沒有 route 行）→ nil，行為不變",
      RouteRepair.parse("ok vpn1", gateway: 1) == nil && RouteRepair.parse("reason vpn1 auth\nfail vpn1", gateway: 1) == nil
      && RouteRepair.parse("sudo: a password is required", gateway: 1) == nil)
check("台號不符：不採用", RouteRepair.parse(fixedOut, gateway: 2) == nil)
check("認不得的狀態 → nil", RouteRepair.parse("route vpn1 weird en0\nok vpn1", gateway: 1) == nil)
check("缺介面欄位也能解析", RouteRepair.parse("route vpn1 bad\nok vpn1", gateway: 1) == .bad(interface: "?"))
check("連線紀錄文字含台號與介面", RouteRepair.fixed(interface: "en0").note(gateway: 1).contains("VPN1")
      && RouteRepair.fixed(interface: "en0").note(gateway: 1).contains("en0")
      && RouteRepair.bad(interface: "en0").note(gateway: 2).contains("仍未走 VPN")
      && RouteRepair.failed(interface: "en0").note(gateway: 3).contains("重新連線失敗"))
check("只有 bad 會在主畫面提示", RouteRepair.bad(interface: "en0").warning != nil
      && RouteRepair.fixed(interface: "en0").warning == nil && RouteRepair.failed(interface: "en0").warning == nil)
// 舊版 App 的解析規則套在新輸出上：成功與否、失敗原因、F4 記錄都不受 route 行影響
check("新輸出 fixed／bad：沒有失敗原因（舊規則）", ConnectFailReason.parse(fixedOut, gateway: 1) == nil
      && ConnectFailReason.parse(badOut, gateway: 2) == nil)
check("新輸出 fixed／bad（結束代碼 0）：照樣記成功", GatewayHistory.shouldRecord(gateway: 1, success: true, output: fixedOut, interrupted: false))
check("新輸出 failed：原因照舊解析為 unreachable", ConnectFailReason.from(code: 1, output: failedOut, gateway: 3) == .unreachable)
check("新輸出 failed：「fail vpn3」整行仍在 → 照樣記失敗",
      GatewayHistory.shouldRecord(gateway: 3, success: false, output: failedOut, interrupted: false))

// MARK: 本機裝不上虛擬 IP 的自動處置（輔助程式 up N 的 vip 行，取自 tools/test-stale-route.sh 的實際輸出）
let vipFixedOut = "vip vpn1 fixed\nok vpn1"
let vipFailedOut = "reason vpn1 vip\nvip vpn1 failed\nfail vpn1"
let vipKilledOut = "vip vpn1 killed\nvip vpn1 fixed\nok vpn1"
let vipThenRouteOut = "vip vpn1 fixed\nroute vpn1 bad en0\nok vpn1"
check("vip fixed：一句「已重啟並重新連線」", VIPRepair.notes(vipFixedOut, gateway: 1).count == 1
      && VIPRepair.notes(vipFixedOut, gateway: 1)[0].contains("VPN1") && VIPRepair.notes(vipFixedOut, gateway: 1)[0].contains("已重啟"))
check("vip failed：一句「重新連線失敗」", VIPRepair.notes(vipFailedOut, gateway: 1) == ["VPN1 本機無法建立 VPN 虛擬網卡，已重啟 strongSwan，但重新連線失敗"])
check("vip killed：強制結束一句＋fixed 一句", VIPRepair.notes(vipKilledOut, gateway: 1).count == 2
      && VIPRepair.notes(vipKilledOut, gateway: 1)[0].contains("強制結束"))
check("vip 行：台號不符、舊輸出、route 行都不採用", VIPRepair.notes(vipFixedOut, gateway: 2).isEmpty
      && VIPRepair.notes("ok vpn1", gateway: 1).isEmpty && VIPRepair.notes(fixedOut, gateway: 1).isEmpty)
check("vip 後路由仍錯：route 行照樣解析為 bad", RouteRepair.parse(vipThenRouteOut, gateway: 1) == .bad(interface: "en0")
      && VIPRepair.notes(vipThenRouteOut, gateway: 1).count == 1)
check("vip failed：原因解析為 vip、照樣記失敗", ConnectFailReason.from(code: 1, output: vipFailedOut, gateway: 1) == .vip
      && GatewayHistory.shouldRecord(gateway: 1, success: false, output: vipFailedOut, interrupted: false))
check("vip fixed（結束代碼 0）：沒有失敗原因、照樣記成功", ConnectFailReason.from(code: 0, output: vipFixedOut, gateway: 1) == nil
      && GatewayHistory.shouldRecord(gateway: 1, success: true, output: vipFixedOut, interrupted: false))
check("reason 行的 vip 代碼解析為 .vip", ConnectFailReason.parse("reason vpn2 vip\nfail vpn2", gateway: 2) == .vip)

// MARK: 網路變更後的路由檢查（RouteHealth）
let lan = RouteHealth.LocalNet(address: DiagnosticReport.ipv4("192.168.3.135")!, mask: 0xFFFFFF00)
let hotspot = RouteHealth.LocalNet(address: DiagnosticReport.ipv4("172.20.10.2")!, mask: 0xFFFFFFF0)
check("沒有重疊：每個網段都檢查（/24 取網路位址＋1、/32 取本身）",
      RouteHealth.targets(remoteTS: "10.0.1.0/24, 203.0.113.7/32", localNets: [lan]) == ["10.0.1.1", "203.0.113.7"])
check("與家用 LAN 重疊的網段略過，其餘照查",
      RouteHealth.targets(remoteTS: "192.168.3.0/24, 10.0.1.0/24", localNets: [lan]) == ["10.0.1.1"])
check("熱點 172.20.10.0/28：只略過落在熱點網段內的位址",
      RouteHealth.targets(remoteTS: "172.20.10.0/28, 172.20.0.0/16", localNets: [hotspot]) == ["172.20.0.1"])
check("/0、IPv6、空字串：沒有可檢查的位址",
      RouteHealth.targets(remoteTS: "0.0.0.0/0, fd00::/64", localNets: []).isEmpty && RouteHealth.targets(remoteTS: "", localNets: []).isEmpty)
check("遮罩 0 的本機網段不當成涵蓋全部",
      RouteHealth.targets(remoteTS: "10.0.1.0/24", localNets: [RouteHealth.LocalNet(address: 0, mask: 0)]) == ["10.0.1.1"])
check("檢查時間點遞增、第一次 3 秒內、最後一次涵蓋實測最晚的 reauth 放棄時間（29 秒）並留餘裕",
      RouteHealth.checkTimes == RouteHealth.checkTimes.sorted() && RouteHealth.checkTimes.first! <= 3
      && RouteHealth.checkTimes.last! >= 45 && RouteHealth.checkTimes.last! <= 90)
check("檢查間隔不小於 5 秒（避免網路變更後密集執行 route）",
      zip(RouteHealth.checkTimes, RouteHealth.checkTimes.dropFirst()).allSatisfy { $1 - $0 >= 5 })
// 同時連著其他 VPN（例：F5 裝了 0/1、128.0/1 在 utun6）時，只認 SplitSwan 虛擬 IP 所在的介面
check("知道通道介面：走同一個 utun 算正常", !RouteHealth.isOffTunnel(routeInterface: "utun8", tunnel: "utun8"))
check("知道通道介面：走別的 VPN 的 utun 算沒走 SplitSwan", RouteHealth.isOffTunnel(routeInterface: "utun6", tunnel: "utun8"))
check("知道通道介面：走實體介面算沒走", RouteHealth.isOffTunnel(routeInterface: "en0", tunnel: "utun8"))
check("不知道通道介面：退回任何 VPN 介面都算", !RouteHealth.isOffTunnel(routeInterface: "utun6", tunnel: nil)
      && RouteHealth.isOffTunnel(routeInterface: "en0", tunnel: nil))
check("interfaceHolding：非 VPN 介面的位址、不是 IPv4 都回 nil",
      VPNController.interfaceHolding(ipv4: "127.0.0.1") == nil && VPNController.interfaceHolding(ipv4: "-") == nil
      && VPNController.interfaceHolding(ipv4: "203.0.113.250") == nil)
do {  // 正對照：本機若有帶 IPv4 的 utun，用它的位址查回來必須是同一個介面
    var found: (String, String)?
    var ifaddr: UnsafeMutablePointer<ifaddrs>?
    if getifaddrs(&ifaddr) == 0, let first = ifaddr {
        for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let ifa = ptr.pointee
            guard let a = ifa.ifa_addr, a.pointee.sa_family == UInt8(AF_INET) else { continue }
            let name = String(cString: ifa.ifa_name)
            guard name.hasPrefix("utun") else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(a, socklen_t(a.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                found = (String(cString: host), name); break
            }
        }
        freeifaddrs(ifaddr)
    }
    if let (ip, name) = found {
        check("interfaceHolding：實機 \(name) 的位址查回 \(name)", VPNController.interfaceHolding(ipv4: ip) == name)
    } else {
        print("  （本機沒有帶 IPv4 的 utun，略過 interfaceHolding 正對照）")
    }
}
check("本機網段讀得到、遮罩都不是 0（實機 getifaddrs）",!VPNController.localIPv4Networks().isEmpty
      && VPNController.localIPv4Networks().allSatisfy { $0.mask != 0 })

// killed、skip 行（取自 tools/test-stale-route.sh 的實際輸出）
let killedOut = "route vpn1 killed\nroute vpn1 fixed en0\nok vpn1"
let skipOut = "route vpn1 skip 3\nok vpn1"
check("killed 行不影響 fixed 的解析", RouteRepair.parse(killedOut, gateway: 1) == .fixed(interface: "en0"))
check("killed 解析", RouteRepair.killed(killedOut, gateway: 1) && !RouteRepair.killed(fixedOut, gateway: 1))
check("skip 解析出略過數", RouteRepair.skipped(skipOut, gateway: 1) == 3 && RouteRepair.skipped(fixedOut, gateway: 1) == nil)
check("skip 不算修復", RouteRepair.parse(skipOut, gateway: 1) == nil)
let kn = RouteRepair.notes(killedOut, gateway: 1)
check("killed＋fixed：兩則紀錄，強制結束的提醒含「重新開機」", kn.count == 2 && kn[0].contains("強制結束") && kn[0].contains("重新開機"))
check("skip：一則紀錄，含略過數", RouteRepair.notes(skipOut, gateway: 1).count == 1 && RouteRepair.notes(skipOut, gateway: 1)[0].contains("3"))
check("舊版輸出：沒有任何路由紀錄", RouteRepair.notes("ok vpn1", gateway: 1).isEmpty
      && RouteRepair.notes("reason vpn1 auth\nfail vpn1", gateway: 1).isEmpty)
check("新輸出 killed／skip：舊規則照樣不算失敗", ConnectFailReason.parse(killedOut, gateway: 1) == nil
      && !GatewayHistory.shouldRecord(gateway: 1, success: false, output: skipOut, interrupted: false))

// MARK: 路由修復期間暫停 F2（RepairWindow）
var rw = RepairWindow()
check("沒在跑 up：不暫停", !rw.observe(isConnected: false))
rw.begin()
check("up 進行中、還沒連上過：不暫停（一般連線嘗試照常計時）", !rw.observe(isConnected: false))
check("up 進行中、連上了：不暫停", !rw.observe(isConnected: true))
check("up 進行中、連上後又斷（輔助程式在重啟 strongSwan）：暫停", rw.observe(isConnected: false))
rw.end()
check("up 結束後：不暫停", !rw.observe(isConnected: false))
rw.begin()
check("下一次 up 重新開始判斷", !rw.observe(isConnected: false))
// 跟 DropDetector 一起跑：修復期間斷線超過 30 秒也不發通知
var dd2 = DropDetector()
var rw2 = RepairWindow()
func stepR(_ s: TimeInterval, _ connected: Bool) -> DropDetector.Action {
    let p = rw2.observe(isConnected: connected)
    return dd2.update(now: at(s), wantConnected: true, isConnected: connected, enabled: true, paused: p)
}
rw2.begin()
let seq = [stepR(0, false), stepR(10, true), stepR(20, false), stepR(50, false), stepR(70, false)]
check("修復中（連上→斷 50 秒）不發斷線通知", seq.allSatisfy { $0 == .none })
rw2.end()
check("修復結束後仍沒連上：重新計時，30 秒後才發", stepR(80, false) == .none && stepR(105, false) == .none && stepR(111, false) == .notifyDrop)
var dd3 = DropDetector()
var rw3 = RepairWindow()
rw3.begin()
let plain = [0, 10, 31].map { (s: TimeInterval) in dd3.update(now: at(s), wantConnected: true, isConnected: false, enabled: true,
                                                               paused: rw3.observe(isConnected: false)) }
check("正對照：一般連線嘗試（從沒連上）超過 30 秒照樣發通知", plain.last == .notifyDrop)

// 畫面訊息
check("單台＋原因", ConnectFailReason.message(order: [2], reasons: [2: .auth], isSingle: true)
      == "VPN2 連線失敗：帳號、密碼或預先共用金鑰（PSK）錯誤。將自動重試同一台")
check("單台、舊版輔助程式：維持原本文字", ConnectFailReason.message(order: [2], reasons: [:], isSingle: true)
      == "VPN2 連線失敗，將自動重試同一台；請開啟連線 log 查看原因")
check("多台同一原因：合併成一句", ConnectFailReason.message(order: [1, 2, 3], reasons: [1: .auth, 2: .auth, 3: .auth], isSingle: false)
      == "所有閘道都連不上：帳號、密碼或預先共用金鑰（PSK）錯誤。將自動重試")
check("多台不同原因：逐台列出", ConnectFailReason.message(order: [3, 1], reasons: [1: .unreachable, 3: .ts], isSingle: false)
      == "所有閘道都連不上（VPN3：通道網段不被閘道接受；VPN1：閘道沒有回應或連不到），將自動重試")
check("多台部分有原因：只列有原因的", ConnectFailReason.message(order: [1, 2], reasons: [2: .auth], isSingle: false)
      == "所有閘道都連不上（VPN2：帳號、密碼或預先共用金鑰（PSK）錯誤），將自動重試")
check("多台都沒有原因：維持原本文字", ConnectFailReason.message(order: [1, 2], reasons: [:], isSingle: false)
      == "所有閘道都連不上，將自動重試")

// MARK: A2 輔助程式逾時
check("log 不限時", HelperRun.timeout(for: ["log"]) == nil)
check("up 時限 > 三台輪替的 swanctl --timeout 總和（5＋15＋3×25＝95 秒）", (HelperRun.timeout(for: ["up", "2"]) ?? 0) > 95)
check("status、down、reload 都有時限", [["status"], ["down"], ["reload"], ["reload-settings"], ["logtrim"], ["sas"]]
      .allSatisfy { (HelperRun.timeout(for: $0) ?? 0) > 0 })
var t1 = Date()
let (slowCode, slowOut) = await VPNController.run("/bin/sleep", ["10"], timeout: 1)
var took = Date().timeIntervalSince(t1)
check("逾時：1 秒時限、sleep 10 → \(String(format: "%.1f", took)) 秒內回來", took < 4)
check("逾時：回 124 與可辨識的說明", slowCode == HelperRun.timeoutCode && HelperRun.isTimeout(code: slowCode, output: slowOut)
      && slowOut.contains("超過 1 秒"))
t1 = Date()
let (stubCode, _) = await VPNController.run("/bin/sh", ["-c", "trap '' TERM; sleep 10"], timeout: 1)
took = Date().timeIntervalSince(t1)
check("逾時：不理 SIGTERM 的程式在寬限 \(Int(HelperRun.termGrace)) 秒後被 SIGKILL（\(String(format: "%.1f", took)) 秒）",
      stubCode == HelperRun.timeoutCode && took >= 1 + HelperRun.termGrace - 0.2 && took < 1 + HelperRun.termGrace + 3)
// 會處理 SIGTERM 的程式（像新版輔助程式的 trap）：寬限內就結束，不用等滿
t1 = Date()
let (trapCode, trapOut) = await VPNController.run("/bin/bash", ["-c", "trap 'echo 收尾; exit 143' TERM; sleep 10 & wait"], timeout: 1)
took = Date().timeIntervalSince(t1)
check("逾時：有 TERM trap 的程式收尾後就回來（\(String(format: "%.1f", took)) 秒）、收尾輸出保留",
      trapCode == HelperRun.timeoutCode && took < 1 + HelperRun.termGrace && trapOut.contains("收尾"))
check("status 連續逾時：1 次不暫停，2 次起 30→60→120，上限 120",
      [0, 1, 2, 3, 4, 5, 50].map { HelperRun.statusPause(afterTimeouts: $0) } == [0, 0, 30, 60, 120, 120, 120])
let (fastCode, fastOut) = await VPNController.run("/bin/sh", ["-c", "echo reason vpn1 auth; echo fail vpn1; exit 1"], timeout: 5)
check("時限內完成：照常回傳結束代碼與輸出", fastCode == 1 && fastOut == "reason vpn1 auth\nfail vpn1" && !HelperRun.isTimeout(code: fastCode, output: fastOut))
let (bigCode, bigOut) = await VPNController.run("/bin/sh", ["-c", "yes 0123456789 | head -c 300000"], timeout: 5)
check("大量輸出不會卡住 pipe", bigCode == 0 && bigOut.utf8.count >= 299_000)
let (nlCode, nlOut) = await VPNController.run("/bin/echo", ["ok"])
check("不限時（brew、osascript 用）：行為不變", nlCode == 0 && nlOut == "ok")
let (missCode, _) = await VPNController.run("/nonexistent/bin", [], timeout: 1)
check("執行檔不存在 → 127", missCode == 127)
// 共用的 ProcessRunner：預設寬限 1 秒（診斷、主機檢查、一鍵更新沿用），逾時本身不改寫結束代碼
t1 = Date()
// exec 讓 sleep 直接取代 sh（忽略 TERM 的設定會沿用），被 SIGKILL 後沒有孫程序握著 pipe，計時才準
let pr = await ProcessRunner.execute("/bin/sh", ["-c", "trap '' TERM; exec sleep 10"], timeout: 1)
took = Date().timeIntervalSince(t1)
check("ProcessRunner：預設寬限 1 秒後 SIGKILL（\(String(format: "%.1f", took)) 秒）",
      pr.timedOut && pr.code == SIGKILL && took >= 1.8 && took < 3.5)
let prMiss = await ProcessRunner.runLimited("/nonexistent/bin", [], timeout: 1)
check("ProcessRunner.runLimited：執行檔不存在 → 127 與說明", prMiss.code == 127 && !prMiss.timedOut
      && prMiss.output.hasPrefix("無法執行 /nonexistent/bin"))
let prEnv = await ProcessRunner.execute("/bin/sh", ["-c", "printf %s \"$SPLITSWAN_T\""], env: ["SPLITSWAN_T": "x1"], timeout: 5)
check("ProcessRunner：env 會傳給子程序", prEnv.code == 0 && prEnv.output == "x1" && !prEnv.timedOut)

// MARK: A3 app.log 落檔、權限、輪替
let base = (CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : NSTemporaryDirectory()) + "/applog-\(getpid())"
let logURL = URL(fileURLWithPath: base + "/Logs/SplitSwan/app.log")
func perm(_ p: String) -> Int { ((try? FileManager.default.attributesOfItem(atPath: p))?[.posixPermissions] as? Int) ?? -1 }
func fsize(_ p: String) -> Int { ((try? FileManager.default.attributesOfItem(atPath: p))?[.size] as? Int) ?? -1 }
let stamp = Date(timeIntervalSince1970: 1_800_000_000)
check("格式：時間＋內容、一筆一行", AppLogFile.format("開始連線\n第二行", at: stamp).hasSuffix(" 開始連線 第二行\n")
      && AppLogFile.format("x", at: stamp).filter { $0 == "\n" }.count == 1)
do {
    try AppLogFile.append(AppLogFile.format("第一筆", at: stamp), to: logURL)
    check("建立目錄與檔案", FileManager.default.fileExists(atPath: logURL.path))
    check("目錄權限 700", perm(logURL.deletingLastPathComponent().path) == 0o700)
    check("檔案權限 600", perm(logURL.path) == 0o600)
    chmod(logURL.path, 0o644); chmod(logURL.deletingLastPathComponent().path, 0o755)
    try AppLogFile.append(AppLogFile.format("第二筆", at: stamp), to: logURL)
    check("權限被改過：下次寫入修正回 600／700", perm(logURL.path) == 0o600 && perm(logURL.deletingLastPathComponent().path) == 0o700)
    let content = (try? String(contentsOf: logURL, encoding: .utf8)) ?? ""
    check("附加寫入、不覆蓋", content.contains("第一筆") && content.contains("第二筆"))
    // 小上限模擬輪替：max 4000、keep 1000
    for k in 0..<200 { try AppLogFile.append(AppLogFile.format("第 \(k) 行 xxxxxxxxxx", at: stamp), to: logURL, maxBytes: 4000, keepBytes: 1000) }
    let sz = fsize(logURL.path)
    check("輪替：檔案不超過上限（\(sz) bytes）", sz > 0 && sz <= 4000)
    let after = (try? String(contentsOf: logURL, encoding: .utf8)) ?? ""
    check("輪替：保留最新的、丟掉最舊的", after.contains("第 199 行") && !after.contains("第一筆"))
    check("輪替：第一行是完整的一行", after.hasPrefix("20") && after.hasSuffix("\n"))
    check("輪替後權限仍是 600", perm(logURL.path) == 0o600)
    check("輪替不留暫存檔", ((try? FileManager.default.contentsOfDirectory(atPath: logURL.deletingLastPathComponent().path)) ?? []) == ["app.log"])
    // 預設上限：灌超過 1 MB
    let bigURL = URL(fileURLWithPath: base + "/big/app.log")
    let chunk = String(repeating: "y", count: 1000) + "\n"
    for _ in 0..<1100 { try AppLogFile.append(chunk, to: bigURL) }
    check("預設上限：不會超過 1 MB（\(fsize(bigURL.path)) bytes）", fsize(bigURL.path) <= AppLogFile.maxBytes && fsize(bigURL.path) >= AppLogFile.keepBytes / 2)
} catch {
    check("app.log 寫入不應失敗：\(error)", false)
}
// symlink 拒絕
let linkDir = URL(fileURLWithPath: base + "/linkdir")
try? FileManager.default.createSymbolicLink(atPath: linkDir.path, withDestinationPath: base + "/Logs")
check("目錄是 symlink → 拒絕", (try? AppLogFile.append("x\n", to: linkDir.appendingPathComponent("app.log"))) == nil)
let linkFileDir = URL(fileURLWithPath: base + "/lf")
try? FileManager.default.createDirectory(at: linkFileDir, withIntermediateDirectories: true)
try? FileManager.default.createSymbolicLink(atPath: linkFileDir.path + "/app.log", withDestinationPath: base + "/elsewhere.txt")
check("檔案是 symlink → 拒絕，也不會建立目標檔", (try? AppLogFile.append("x\n", to: linkFileDir.appendingPathComponent("app.log"))) == nil
      && !FileManager.default.fileExists(atPath: base + "/elsewhere.txt"))
check("預設路徑在 ~/Library/Logs/<App>/app.log", AppLogFile.defaultURL.path.hasSuffix("/Library/Logs/\(AppInfo.name)/app.log"))

// 連線紀錄畫面：行首時間拿掉
check("去掉行首日期時間", LogStore.withoutTimestamp("2026-01-02 03:04:05 12[NET] <vpn1|1> ok") == "12[NET] <vpn1|1> ok")
check("沒有時間的行原樣保留、空行丟掉", LogStore.withoutTimestamp("  plain") == "plain" && LogStore.withoutTimestamp("2026-01-02 03:04:05 ") == nil)
check("busy 保留重試意圖", CompanyAdmissionFailure.parse("admission busy 稍後重試")?.retryable == true)
check("需重新準備是不可重試拒絕", CompanyAdmissionFailure.parse("admission requiresReprepare 需要重新準備")?.retryable == false)
check("接納拒絕含明確原因", CompanyAdmissionFailure.parse("admission requiresReprepare 需要重新準備")?.code == "requiresReprepare")
check("忙碌拒絕不算閘道故障", !GatewayHistory.shouldRecord(gateway: 1, success: false, output: "admission busy 另一個操作執行中", interrupted: false))
check("正常協商輸出不當成接納拒絕", CompanyAdmissionFailure.parse("reason vpn1 auth") == nil)
check("設定基準通知：點擊取回外掛識別", DropNotifier.pluginSettingsID(["kind": "plugin", "settings": "package:example.demo"]) == "package:example.demo")
check("設定基準通知：VPN 通知與一般外掛通知不開設定", DropNotifier.pluginSettingsID(["kind": "vpn", "settings": "x"]) == nil
      && DropNotifier.pluginSettingsID(["kind": "plugin", "href": "https://example.com"]) == nil
      && DropNotifier.pluginHref(["kind": "plugin", "settings": "x"]) == nil)

// 狀態查詢節奏：通道穩定才放慢
let up = VPNState.connected("vpn1", "10.0.0.2")
func due(_ s: VPNState, want: Bool = true, after: TimeInterval, settling: Bool = false, watching: Bool = true) -> Bool {
    StatusPoll.due(state: s, wantConnected: want, sinceLast: after, settling: settling, watching: watching)
}
check("已連線且有監看：30 秒不查", !due(up, after: 30))
check("已連線且有監看：滿 60 秒保底查一次（容許計時器誤差）", due(up, after: 59.2))
check("已連線但監看不到：約 10 秒查一次", !due(up, after: 6, watching: false) && due(up, after: 9.2, watching: false))
check("事件或網路變動後的安定期：3 秒查", due(up, after: 3, settling: true))
check("不想連且未連線：放慢", !due(.disconnected, want: false, after: 3))
check("不想連且未連線、紀錄安靜：仍是 60 秒", !due(.disconnected, want: false, after: 30, watching: false)
      && due(.disconnected, want: false, after: 59.2, watching: false))
check("想連但未連線：3 秒查", due(.disconnected, after: 3))
check("連線中：3 秒查", due(.connecting("vpn1"), after: 3))
check("輔助程式未安裝：3 秒查", due(.helperMissing, after: 3))
check("系統時間往回調：照查", due(up, after: -3600))
check("SA 事件與放棄重送算變動", ["10[IKE] <vpn1|1> deleting IKE_SA vpn1[1]", "09[IKE] closing CHILD_SA corp{1}",
      "11[IKE] giving up after 5 retransmits", "00[DMN] SIGTERM received, shutting down", "00[DMN] Starting IKE charon daemon"].allSatisfy(CharonLogWatcher.signalsChange))
check("DPD 探測不算變動", !["13[IKE] <vpn3|1> sending DPD request", "13[ENC] <vpn3|1> generating INFORMATIONAL request 2613 [ ]",
      "07[NET] <vpn3|1> received packet: from 203.0.113.1[4500] to 192.0.2.2[4500] (80 bytes)"].contains(where: CharonLogWatcher.signalsChange))

// 本機主動收掉的通道（自動分流撤回、手動 swanctl terminate）不算閘道失敗
do {
    let t0 = Date(timeIntervalSince1970: 1_000_000)
    var local = LocalTeardowns()
    local.observe(["2026-01-02 03:04:05 14[CFG] vici terminate IKE_SA 'vpn2'"], now: t0)
    check("本機終止：認得是哪一台", local.covers("vpn2", now: t0.addingTimeInterval(1)) && !local.covers("vpn1", now: t0))
    check("本機終止：過了時效不算", !local.covers("vpn2", now: t0.addingTimeInterval(LocalTeardowns.window + 1)))
    local.clear()
    check("本機終止：新連線建立後清掉", !local.covers("vpn2", now: t0))
    local.observe(["13[IKE] <vpn2|1> received DELETE for IKE_SA vpn2[1]", "09[IKE] <vpn2|1> giving up after 5 retransmits",
                   "09[IKE] <vpn2|1> deleting IKE_SA vpn2[1]"], now: t0)
    check("本機終止：閘道刪除與失聯不算", !local.covers("vpn2", now: t0))
    let gateway = LocalTeardowns.quickDrop(upFor: 8, local: false), own = LocalTeardowns.quickDrop(upFor: 8, local: true)
    check("快速斷線：閘道斷的要退避也記失敗", gateway.backoff && gateway.recordFailure)
    check("快速斷線：本機收掉的仍退避、不記失敗", own.backoff && !own.recordFailure)
    let stable = LocalTeardowns.quickDrop(upFor: 120, local: false)
    check("穩定後斷線：不退避也不記", !stable.backoff && !stable.recordFailure)
}

// 網路回呼：內容沒變不算換網路
var net = NetworkSignature()
check("第一次回呼算變動", net.changed(to: ["192.0.2.2", "198.51.100.3"]))
check("同一組位址（順序不同）不算變動", !net.changed(to: ["198.51.100.3", "192.0.2.2"]))
check("換位址算變動", net.changed(to: ["192.0.2.9"]))
check("斷網與恢復都算變動", net.changed(to: []) && net.changed(to: ["192.0.2.9"]))

// 紀錄檔監看：真的寫檔，等主佇列事件
do {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("charonlog-\(UUID().uuidString)")
    try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let file = dir.appendingPathComponent("charon.log")
    var changes = 0
    let w = CharonLogWatcher(path: file.path) { changes += 1 }
    var seen: [String] = []
    w.onLines = { seen += $0 }
    // 等條件成立（最多 3 秒）；不預期有變化時固定等一小段
    func pump(until done: (() -> Bool)? = nil) async {
        for _ in 0..<150 {
            try? await Task.sleep(nanoseconds: 20_000_000)
            if let done, done() { return }
            if done == nil { break }
        }
        if done == nil { try? await Task.sleep(nanoseconds: 300_000_000) }
    }
    func append(_ text: String, until done: (() -> Bool)? = nil) async {
        let h = FileHandle(forWritingAtPath: file.path)!
        _ = try! h.seekToEnd(); try! h.write(contentsOf: Data(text.utf8)); try! h.close()
        await pump(until: done)
    }
    w.start()
    check("監看：檔案不存在時不算監看中", !w.isLive())
    FileManager.default.createFile(atPath: file.path, contents: Data("deleting IKE_SA old\n".utf8))
    w.start(); await pump()
    check("監看：開檔前的舊行不觸發，還沒看過寫入不算監看中", changes == 0 && !w.isLive())
    await append("13[IKE] sending DPD request\n", until: { w.isLive() })
    check("監看：一般行不觸發，但開始算監看中", changes == 0 && w.isLive())
    check("監看：30 秒沒寫入就不算監看中（當掉、換成不寫紀錄的設定）",
          !w.isLive(now: Date().addingTimeInterval(CharonLogWatcher.quietLimit + 1)))
    await append("10[IKE] deleting IKE")
    check("監看：半行先不處理", changes == 0)
    await append("_SA vpn1[1]\n", until: { changes == 1 })
    check("監看：整行寫完就觸發", changes == 1)
    check("監看：新寫入的整行交給紀錄畫面，不含開檔前的舊行", seen == ["13[IKE] sending DPD request", "10[IKE] deleting IKE_SA vpn1[1]"])
    seen = []
    await append(String(repeating: "07[NET] filler line\n", count: 5000) + "14[NET] last line\n", until: { seen.last == "14[NET] last line" })
    check("監看：一次超過 64 KB 只交出最後一段的整行", seen.count > 100 && seen.count < 5000 && seen.first == "07[NET] filler line")
    changes = 1
    let t = FileHandle(forWritingAtPath: file.path)!
    try! t.truncate(atOffset: 0); try! t.close(); await pump(until: { changes >= 2 })
    check("監看：就地截斷當成有變動，之後照常讀", changes >= 2)
    let before = changes
    await append("09[IKE] closing CHILD_SA corp{1}\n", until: { changes == before + 1 })
    check("監看：截斷後的新事件有收到", changes == before + 1)
    // logtrim 整理時是「清空後寫回舊內容」：App 整理前後暫停、恢復，舊內容不能當成新行
    let old = String(repeating: "07[NET] old line\n", count: 6000)
    await append(old + old, until: { !seen.isEmpty })
    await pump()
    seen = []
    w.pause(); w.pause()
    let beforeRewrite = changes
    let r = FileHandle(forWritingAtPath: file.path)!
    try! r.truncate(atOffset: 0); try! r.close(); await pump()
    await append(old); await pump()
    w.resume()
    await append(old); await pump()
    check("監看：整理時寫回的舊內容不重播（巢狀暫停未全部恢復）", seen.isEmpty)
    check("監看：整理期間仍回報有變動", changes > beforeRewrite)
    w.resume()
    await append("12[NET] fresh line\n", until: { !seen.isEmpty })
    check("監看：恢復後新行照常顯示", seen == ["12[NET] fresh line"])
    w.pause()
    let stale = changes
    await append(old); w.resume()
    check("監看：暫停期間有寫入，恢復時回報一次", changes > stale)
    await pump()
    check("監看：恢復後不補播暫停期間的內容", seen == ["12[NET] fresh line"])
    try! FileManager.default.removeItem(at: file); await pump(until: { !w.isLive() })
    check("監看：檔案刪除後不算監看中", !w.isLive())
    FileManager.default.createFile(atPath: file.path, contents: Data())
    w.start()
    let again = changes
    await append("11[IKE] giving up after 5 retransmits\n", until: { changes == again + 1 })
    check("監看：重新開檔後收得到", changes == again + 1 && w.isLive())
    w.stop()
    try? FileManager.default.removeItem(at: dir)
}

print("\n通過 \(pass)，失敗 \(fail)")
