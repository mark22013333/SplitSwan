import AppKit
var pass = 0, fail = 0
func check(_ n: String, _ ok: Bool) { print((ok ? "✅ " : "❌ ") + n); ok ? (pass += 1) : (fail += 1) }

// 判斷邏輯
func run(_ ticks: [(Double, Bool)]) -> [HangJudge.Action] {
    var j = HangJudge(); return ticks.map { j.tick(now: $0.0, answered: $0.1) }.filter { $0 != .none }
}
let stuck = (0...25).map { (Double($0), false) }
check("一直有回應 → 不動作", run((0...30).map { (Double($0), true) }).isEmpty)
check("停頓 2 秒 → 不動作", run([(0, false), (1, false), (2, false), (2.5, true)]).isEmpty)
check("卡住 → 3 秒記錄一次、20 秒重開，沒重開成就每 5 秒再試", run(stuck) == [.capture, .relaunch(seconds: 20), .relaunch(seconds: 25)])
check("記錄後自行恢復 → 回報秒數、不重開", run(Array(stuck.prefix(9)) + [(9, true)]) == [.capture, .recovered(seconds: 9)])
check("恢復後再卡住 → 重新計時並再記錄", run(Array(stuck.prefix(5)) + [(5, true)] + (6...9).map { (Double($0), false) }) == [.capture, .recovered(seconds: 5), .capture])
check("整個程序暫停 60 秒 → 不算卡住", run([(0, false), (1, false), (61, false), (62, false), (62.5, true)]).isEmpty)

let now = Date()
check("沒重開過 → 可以重開", HangJudge.mayRelaunch(last: nil, now: now))
check("5 分鐘前重開過 → 不可", !HangJudge.mayRelaunch(last: now.addingTimeInterval(-300), now: now))
check("10 分鐘前重開過 → 可以", HangJudge.mayRelaunch(last: now.addingTimeInterval(-600), now: now))
check("上次時間在未來（時鐘調過）→ 可以", HangJudge.mayRelaunch(last: now.addingTimeInterval(9999), now: now))

// 紀錄檔只留最近幾份，不碰其他檔案
let dir = URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent("logs")
try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
for name in (1...7).map({ "hang-20260101-00000\($0).txt" }) + ["app.log", "hang-notes.txt"] { try! Data("x".utf8).write(to: dir.appendingPathComponent(name)) }
HangLog.prune(dir)
let left = Set(try! FileManager.default.contentsOfDirectory(atPath: dir.path))
check("清理後留最新 5 份與其他檔案", left == Set((3...7).map { "hang-20260101-00000\($0).txt" } + ["app.log", "hang-notes.txt"]))

// 真的卡住主執行緒
final class Box: @unchecked Sendable {
    private let l = NSLock(); private var v: [String] = []
    func add(_ s: String) { l.withLock { v.append(s) } }
    func take() -> [String] { l.withLock { defer { v = [] }; return v } }
}
let box = Box()
func spin(_ s: Double) { RunLoop.main.run(until: Date().addingTimeInterval(s)) }
let dog = HangWatchdog(judge: HangJudge(captureAfter: 0.4, relaunchAfter: 1.2, maxGap: 2), interval: 0.1,
                       actions: .init(capture: { box.add("capture") }, relaunch: { _ in box.add("relaunch") }, recovered: { _ in box.add("recovered") }))
dog.start()
spin(1); check("主執行緒正常 → 不動作", box.take().isEmpty)
Thread.sleep(forTimeInterval: 0.8); spin(0.4)
check("卡住後恢復 → 記錄並回報恢復", box.take() == ["capture", "recovered"])
Thread.sleep(forTimeInterval: 1.8); spin(0.4)
check("卡住更久 → 記錄、重開", box.take() == ["capture", "relaunch", "recovered"])

// 對話框開著時主佇列不會執行，但畫面沒有卡住
_ = NSApplication.shared
DispatchQueue.main.async {
    let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 10, height: 10), styleMask: .titled, backing: .buffered, defer: false)
    let t = Timer(timeInterval: 2, repeats: false) { _ in NSApplication.shared.stopModal() }
    RunLoop.main.add(t, forMode: .common)
    NSApplication.shared.runModal(for: w); w.orderOut(nil)
}
spin(2.6); check("從主佇列開對話框 2 秒 → 不誤判", box.take().isEmpty)

// 正式動作：open 與結束程序換成假的，sample 真的執行
let liveBox = Box()   // 上面的監看器仍在跑，主執行緒等待時它會照實回報，不可共用紀錄
let suite = "hang-test-\(getpid())", prefs = UserDefaults(suiteName: suite)!
let live = URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent("live")
final class Flag: @unchecked Sendable { var on = false }
let busy = Flag()
func actions(app: String = "/x/T.app", args: Bool = false) -> HangWatchdog.Actions {
    .live(directory: live, appPath: app, hasArguments: args, suite: suite, open: "/usr/bin/true", isBusy: { busy.on }, exit: { liveBox.add("exit") })
}
func appLog() -> String { (try? String(contentsOf: live.appendingPathComponent("app.log"), encoding: .utf8)) ?? "" }
let a = actions()
busy.on = true; a.relaunch(20); a.relaunch(25)
check("有操作進行中 → 不重開，紀錄只寫一次", liveBox.take().isEmpty && appLog().components(separatedBy: "等進行中的操作").count == 2)
busy.on = false; a.capture(); a.relaunch(30)
check("堆疊還沒寫完 → 先不重開", liveBox.take().isEmpty)
let limit = Date().addingTimeInterval(20)
func hangFiles() -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: live.path)) ?? []).filter { $0.hasPrefix("hang-") } }
func mode(_ n: String) -> Int { ((try? FileManager.default.attributesOfItem(atPath: live.appendingPathComponent(n).path))?[.posixPermissions] as? Int) ?? 0 }
while Date() < limit, hangFiles().first.map({ mode($0) == 0o600 }) != true { usleep(100_000) }
check("堆疊紀錄已寫出、權限 600", hangFiles().count == 1 && mode(hangFiles()[0]) == 0o600)
usleep(300_000); a.relaunch(35)
check("寫完後重開並記下時間", liveBox.take() == ["exit"] && prefs.object(forKey: "HangRelaunchedAt") is Date)
a.relaunch(40); check("10 分鐘內 → 不再重開", liveBox.take().isEmpty)
prefs.set(Date().addingTimeInterval(-601), forKey: "HangRelaunchedAt")
actions(args: true).relaunch(45); actions(app: "/x/T").relaunch(45)
check("帶開發參數或不是 .app → 不重開", liveBox.take().isEmpty)
a.relaunch(45); check("同一次卡住，冷卻到期後可再重開", liveBox.take() == ["exit"])

let runTask = Task.detached { _ = await ProcessRunner.execute("/bin/sleep", ["1"], timeout: 5) }
usleep(400_000); check("外部指令執行中 → 忙碌", ProcessRunner.isBusy)
usleep(1_500_000); check("外部指令結束 → 不忙碌", !ProcessRunner.isBusy)
_ = runTask

print("通過 \(pass)，失敗 \(fail)")
prefs.removePersistentDomain(forName: suite)
exit(fail == 0 ? 0 : 1)
