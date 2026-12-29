// 主執行緒停頓監看：畫面卡住時先留下堆疊紀錄，太久沒恢復就重新開啟 App。
// VPN 通道與分流路由由 root 端維持，App 重新開啟不會中斷；反過來 App 卡住時分流檢查也會停，所以不能放著不管。
import Foundation

/// 判斷何時留紀錄、何時重新開啟（純邏輯）。時間一律用不含睡眠的開機時間。
struct HangJudge {
    enum Action: Equatable { case none, capture, relaunch(seconds: Int), recovered(seconds: Int) }

    var captureAfter = 3.0
    var relaunchAfter = 20.0
    /// 這次不能重開（冷卻中、有操作在跑）時，隔多久再問一次
    var retryEvery = 5.0
    /// 兩次檢查隔太久代表整個程序被暫停過，不是主執行緒卡住
    var maxGap = 3.0

    private var stuckSince: Double?
    private var lastTick: Double?
    private var captured = false
    private var nextRelaunch: Double?

    init(captureAfter: Double = 3, relaunchAfter: Double = 20, maxGap: Double = 3) {
        self.captureAfter = captureAfter; self.relaunchAfter = relaunchAfter; self.maxGap = maxGap
    }

    /// answered：主執行緒是否已回應上一次的呼叫
    mutating func tick(now: Double, answered: Bool) -> Action {
        defer { lastTick = now }
        if answered {
            defer { stuckSince = nil; captured = false; nextRelaunch = nil }
            guard captured, let since = stuckSince else { return .none }
            return .recovered(seconds: Int(now - since))
        }
        guard let since = stuckSince, let last = lastTick, now - last <= maxGap else { stuckSince = now; nextRelaunch = nil; return .none }
        let stuck = now - since
        if stuck >= captureAfter, !captured { captured = true; return .capture }
        if stuck >= nextRelaunch ?? relaunchAfter { nextRelaunch = stuck + retryEvery; return .relaunch(seconds: Int(stuck)) }
        return .none
    }

    /// 重新開啟後很快又卡住時不再重開，避免反覆循環
    static func mayRelaunch(last: Date?, now: Date, cooldown: TimeInterval = 600) -> Bool {
        guard let last else { return true }
        let passed = now.timeIntervalSince(last)
        return passed < 0 || passed >= cooldown
    }
}

/// 堆疊紀錄檔：~/Library/Logs/<App>/hang-<時間>.txt，只留最近幾份
enum HangLog {
    static let keep = 5

    static func url(in directory: URL, at date: Date) -> URL {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmmss"
        return directory.appendingPathComponent("hang-\(f.string(from: date)).txt")
    }

    static func prune(_ directory: URL, keep: Int = keep) {
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [])
            .filter { $0.range(of: #"^hang-[0-9]{8}-[0-9]{6}\.txt$"#, options: .regularExpression) != nil }.sorted()
        for name in names.dropLast(keep) { try? FileManager.default.removeItem(at: directory.appendingPathComponent(name)) }
    }
}

final class HangWatchdog: @unchecked Sendable {
    struct Actions: Sendable {
        var capture: @Sendable () -> Void
        var relaunch: @Sendable (_ seconds: Int) -> Void
        var recovered: @Sendable (_ seconds: Int) -> Void
    }

    private let queue = DispatchQueue(label: "hang-watchdog", qos: .userInitiated)
    private let interval: Double
    private let actions: Actions
    private var judge: HangJudge          // 只在 queue 上存取
    private var timer: DispatchSourceTimer?
    private let lock = NSLock()
    private var answered = true           // 由 lock 保護

    init(judge: HangJudge = HangJudge(), interval: Double = 1, actions: Actions) {
        self.judge = judge; self.interval = interval; self.actions = actions
    }

    func start() {
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(Int(interval * 200)))
        t.setEventHandler { [weak self] in self?.check() }
        timer = t
        t.resume()
    }

    private func check() {
        let ok = lock.withLock { answered }
        switch judge.tick(now: ProcessInfo.processInfo.systemUptime, answered: ok) {
        case .none: break
        case .capture: actions.capture()
        case .relaunch(let s): actions.relaunch(s)
        case .recovered(let s): actions.recovered(s)
        }
        guard ok else { return }
        lock.withLock { answered = false }
        // 用 run loop 而不是 DispatchQueue.main：從主佇列開出的對話框（runModal）期間主佇列不會執行，會誤判成卡住
        CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) { [weak self] in
            guard let self else { return }
            self.lock.withLock { self.answered = true }
        }
        CFRunLoopWakeUp(CFRunLoopGetMain())
    }
}

extension HangWatchdog.Actions {
    /// 一次卡住期間的狀態；動作都在監看佇列上依序執行，所以不用鎖
    private final class Episode: @unchecked Sendable {
        var sample: Process?
        var noted = Set<String>()
    }

    /// 正式環境的動作。都在背景執行緒執行，不可碰主執行緒的物件（LogStore 等）
    static func live(directory: URL = AppLogFile.defaultURL.deletingLastPathComponent(),
                     appPath: String = Bundle.main.bundlePath, hasArguments: Bool = CommandLine.arguments.count > 1,
                     suite: String? = nil, open: String = "/usr/bin/open",
                     isBusy: @escaping @Sendable () -> Bool = { ProcessRunner.isBusy },
                     exit: @escaping @Sendable () -> Void = { _exit(0) }) -> Self {
        let relaunchKey = "HangRelaunchedAt"
        let episode = Episode()
        let note: @Sendable (String) -> Void = { text in
            try? AppLogFile.append(AppLogFile.format(text, at: Date()), to: directory.appendingPathComponent("app.log"))
        }
        let noteOnce: @Sendable (String) -> Void = { text in if episode.noted.insert(text).inserted { note(text) } }
        return Self(capture: {
            guard (try? AppLogFile.ensureDirectory(directory)) != nil else { return }
            let file = HangLog.url(in: directory, at: Date())
            note("畫面沒有回應，正在記錄原因：\(file.lastPathComponent)")
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/sample")
            p.arguments = ["\(getpid())", "2", "-mayDie", "-file", file.path]
            p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
            p.terminationHandler = { _ in
                chmod(file.path, 0o600)
                HangLog.prune(directory)
            }
            do { try p.run(); episode.sample = p } catch { note("無法記錄畫面卡住的原因：\(error.localizedDescription)") }
        }, relaunch: { seconds in
            // 帶參數啟動的是開發測試；重新開啟不會帶參數，會改用真實設定
            guard appPath.hasSuffix(".app"), !hasArguments else { return }
            // 結束 App 會中止進行中的 root 操作；主執行緒卡住時不會有新操作，既有的都有時限，等它做完再重開
            if isBusy() { noteOnce("畫面沒有回應，等進行中的操作結束後重新開啟"); return }
            if episode.sample?.isRunning == true, seconds < 60 { return }   // 原因還沒寫完
            let defaults = suite.flatMap { UserDefaults(suiteName: $0) } ?? .standard
            guard HangJudge.mayRelaunch(last: defaults.object(forKey: relaunchKey) as? Date, now: Date()) else {
                noteOnce("畫面沒有回應，但 10 分鐘內已重新開啟過一次，稍後再試")
                return
            }
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/sh")
            p.arguments = UpdateLogic.relaunchArguments(pid: getpid(), appPath: appPath, open: open)
            do { try p.run() } catch { noteOnce("無法重新開啟：\(error.localizedDescription)"); return }
            defaults.set(Date(), forKey: relaunchKey)
            defaults.synchronize()   // 接著直接結束，不會有機會自動寫入
            note("畫面已 \(seconds) 秒沒有回應，自動重新開啟 App")
            exit()
        }, recovered: {
            note("畫面恢復回應，約停頓 \($0) 秒")
            episode.sample = nil; episode.noted = []
        })
    }
}
