// 連線紀錄：在 App 內顯示 strongSwan 的即時 log（取代另開終端機），
// 並把 App 自己的動作（連線、重試、重建通道）一起記進來。畫面只保留最近 1,000 行；
// App 自己的動作另外寫進 ~/Library/Logs/<App>/app.log（AppLogFile），App 重開後仍在，也會併入診斷報告。
import Foundation
import Combine

/// App 動作紀錄檔（A3）。檔案 600、目錄 700；超過 maxBytes 就只留最後 keepBytes（丟掉被切斷的半行）。
/// 只有 App 自己寫，所以輪替用「寫暫存檔再改名」即可。函式都接受路徑參數，方便測試
enum AppLogFile {
    static let maxBytes = 1024 * 1024
    static let keepBytes = 512 * 1024

    static var defaultURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/\(AppInfo.name)/app.log")
    }

    enum Failure: Error { case unsafe(String) }

    /// 例：「2026-10-09 23:05:01 開始連線（手動）…」
    static func format(_ text: String, at date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        // 一筆紀錄固定一行，內容裡的換行改成空白
        let oneLine = text.replacingOccurrences(of: "\r", with: " ").replacingOccurrences(of: "\n", with: " ")
        return "\(f.string(from: date)) \(oneLine)\n"
    }

    /// 附加一行，必要時輪替。目錄或檔案是 symlink 一律拒絕
    static func append(_ line: String, to url: URL, maxBytes: Int = maxBytes, keepBytes: Int = keepBytes) throws {
        let dir = url.deletingLastPathComponent()
        try ensureDirectory(dir)
        let fd = open(url.path, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw Failure.unsafe("無法開啟 \(url.path)：\(String(cString: strerror(errno)))") }
        let h = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        fchmod(fd, 0o600)   // 既有檔案權限不對時一併修正
        try h.write(contentsOf: Data(line.utf8))
        let size = try h.seekToEnd()
        try h.close()
        if size > UInt64(maxBytes) { try rotate(url, keepBytes: keepBytes) }
    }

    /// 只留最後 keepBytes：寫到同目錄的暫存檔（600）再改名蓋過去
    static func rotate(_ url: URL, keepBytes: Int = keepBytes) throws {
        guard let h = FileHandle(forReadingAtPath: url.path) else { return }
        let size = try h.seekToEnd()
        let start = size > UInt64(keepBytes) ? size - UInt64(keepBytes) : 0
        try h.seek(toOffset: start)
        var data = try h.readToEnd() ?? Data()
        try h.close()
        if start > 0, let nl = data.firstIndex(of: 0x0A) { data = Data(data[data.index(after: nl)...]) }
        let tmp = url.deletingLastPathComponent().appendingPathComponent(".app.log.\(getpid()).tmp")
        let fd = open(tmp.path, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw Failure.unsafe("無法建立 \(tmp.path)：\(String(cString: strerror(errno)))") }
        let w = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        fchmod(fd, 0o600)
        try w.write(contentsOf: data)
        try w.close()
        guard rename(tmp.path, url.path) == 0 else { throw Failure.unsafe("無法輪替 \(url.path)：\(String(cString: strerror(errno)))") }
    }

    /// 建立目錄（700）；已存在就確認是自己的一般目錄並修正權限
    static func ensureDirectory(_ dir: URL) throws {
        var st = stat()
        if lstat(dir.path, &st) == 0 {
            guard st.st_mode & S_IFMT == S_IFDIR else { throw Failure.unsafe("\(dir.path) 不是目錄") }
            guard st.st_uid == getuid() else { throw Failure.unsafe("\(dir.path) 不屬於目前使用者") }
            if st.st_mode & 0o777 != 0o700 { chmod(dir.path, 0o700) }
            return
        }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        chmod(dir.path, 0o700)   // 不受 umask 影響
    }
}

@MainActor
final class LogStore: ObservableObject {
    static let shared = LogStore()

    struct Line: Identifiable, Equatable {
        let id: Int
        let time: Date
        let text: String
        let fromApp: Bool   // true：App 自己的動作；false：strongSwan 的 log
    }

    @Published private(set) var lines: [Line] = []
    /// 讀得到 charon 紀錄檔
    @Published private(set) var following = false
    private var nextID = 0
    private let maxLines = 1000
    /// 寫檔在背景依序進行，不卡主執行緒
    private let fileQueue = DispatchQueue(label: "splitswan.applog")
    private var fileErrorLogged = false

    /// App 自己的動作：顯示在連線紀錄，並寫進 app.log
    func app(_ text: String) {
        append(text, fromApp: true)
        let line = AppLogFile.format(text, at: Date())
        let url = AppLogFile.defaultURL
        fileQueue.async { [weak self] in
            do { try AppLogFile.append(line, to: url) } catch {
                let why = "\(error)"
                Task { @MainActor in self?.fileFailed(why) }
            }
        }
    }

    /// 寫不進 app.log 只提示一次（不再寫檔，避免遞迴）
    private func fileFailed(_ why: String) {
        guard !fileErrorLogged else { return }
        fileErrorLogged = true
        append("無法寫入 App 紀錄檔：\(why)", fromApp: true)
    }

    func clear() { lines.removeAll() }

    var allText: String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return lines.map { "\(f.string(from: $0.time)) \($0.fromApp ? "[App] " : "")\($0.text)" }.joined(separator: "\n")
    }

    func setFollowing(_ on: Bool) {
        if following != on { following = on }
    }

    /// charon 紀錄檔的新行。行首的日期時間拿掉，畫面自己有時間欄
    func strongSwan(_ texts: [String]) {
        let new = texts.suffix(maxLines).compactMap { Self.withoutTimestamp($0) }
        guard !new.isEmpty else { return }
        var all = lines
        for text in new {
            all.append(Line(id: nextID, time: Date(), text: text, fromApp: false))
            nextID += 1
        }
        lines = Array(all.suffix(maxLines))
    }

    nonisolated static func withoutTimestamp(_ line: String) -> String? {
        let text = line.replacingOccurrences(of: #"^\d{4}-\d\d-\d\d \d\d:\d\d:\d\d "#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        return text.isEmpty ? nil : text
    }

    private func append(_ text: String, fromApp: Bool) {
        lines.append(Line(id: nextID, time: Date(), text: text, fromApp: fromApp))
        nextID += 1
        if lines.count > maxLines { lines.removeFirst(lines.count - maxLines) }
    }
}

/// 監看 charon 的 filelog，有新行就通知。檔案是 644，不需 root；charon 每行都 flush（flush_line = yes）。
/// App 內的連線紀錄也讀這個檔；`helper log` 串流（swanctl 接管線時整批緩衝）已不使用
@MainActor
final class CharonLogWatcher {
    private let path: String
    private let onSAChange: () -> Void
    private var source: DispatchSourceFileSystemObject?
    private var handle: FileHandle?
    private var offset: UInt64 = 0
    private var lastWrite = Date.distantPast
    /// 新寫入的完整行（連線紀錄畫面用）
    var onLines: (([String]) -> Void)?
    var isOpen: Bool { source != nil }
    /// logtrim 整理時檔案先縮小、再分段寫回舊內容；這段期間不解析，否則舊紀錄會被當成新行
    private var rewriteQuietUntil = Date.distantPast
    private var rewriteDeadline = Date.distantPast
    /// 寫回停止超過這麼久就算整理完；最多等 rewriteLimit，避免紀錄一直在寫時永遠不顯示
    private nonisolated static let rewriteQuiet: TimeInterval = 1
    private nonisolated static let rewriteLimit: TimeInterval = 5
    /// 超過這麼久沒寫入就不算監看中：charon 當掉、或換成不寫這個檔的設定（舊版系統元件的雙 VPN 模式沒有 filelog）。
    /// 通道閒置時 DPD 每 10 秒寫一次；有流量時不送 DPD，可能安靜，這時退回短間隔查詢
    nonisolated static let quietLimit: TimeInterval = 30
    private static let maxRead: UInt64 = 64 * 1024

    /// 只開得到檔案不算：要最近真的被寫入過
    func isLive(now: Date = Date()) -> Bool {
        source != nil && (0..<Self.quietLimit).contains(now.timeIntervalSince(lastWrite))
    }

    init(path: String, onSAChange: @escaping () -> Void) {
        self.path = path
        self.onSAChange = onSAChange
    }

    /// charon 紀錄中代表 SA 可能變動的行；平常每 10 秒一次的 DPD 探測不含這些字
    nonisolated static func signalsChange(_ text: String) -> Bool {
        ["IKE_SA", "CHILD_SA", "giving up", "SIGTERM", "Starting IKE charon"].contains { text.contains($0) }
    }

    /// 還沒開就開。檔案在 charon 第一次啟動後才存在，所以呼叫端要定期呼叫
    func start() {
        guard source == nil, let h = FileHandle(forReadingAtPath: path),
              let end = try? h.seekToEnd() else { return }
        handle = h
        offset = end
        let src = DispatchSource.makeFileSystemObjectSource(fileDescriptor: h.fileDescriptor,
                                                            // 純截斷只發 attrib，不發 write
                                                            eventMask: [.write, .extend, .attrib, .delete, .rename, .revoke], queue: .main)
        src.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.handleEvent() }
        }
        src.setCancelHandler { try? h.close() }
        source = src
        src.resume()
    }

    func stop() {
        source?.cancel()
        source = nil
        handle = nil
        lastWrite = .distantPast
    }

    private func handleEvent() {
        guard let source, let handle else { return }
        // 檔案被換掉或刪掉：放掉舊的，下次 start() 開新的
        if !source.data.isDisjoint(with: [.delete, .rename, .revoke]) {
            stop()
            onSAChange()
            return
        }
        guard let end = try? handle.seekToEnd() else { return stop() }
        // 只改屬性、大小沒變：不算寫入
        guard end != offset else { return }
        lastWrite = Date()
        let shrank = end < offset
        if shrank { rewriteDeadline = lastWrite.addingTimeInterval(Self.rewriteLimit) }
        if shrank || (lastWrite < rewriteQuietUntil && lastWrite < rewriteDeadline) {
            rewriteQuietUntil = lastWrite.addingTimeInterval(Self.rewriteQuiet)
            offset = end
            onSAChange()
            return
        }
        // 一次多到讀不完：不判斷內容，直接當成有變動，畫面只顯示最後一段
        if end - offset > Self.maxRead {
            if (try? handle.seek(toOffset: end - Self.maxRead)) != nil,
               let tail = try? handle.read(upToCount: Int(Self.maxRead)),
               let first = tail.firstIndex(of: 0x0A), let last = tail.lastIndex(of: 0x0A), first < last {
                emit(tail[tail.index(after: first)...last])
            }
            offset = end
            onSAChange()
            return
        }
        guard (try? handle.seek(toOffset: offset)) != nil,
              let data = try? handle.read(upToCount: Int(end - offset)),
              let lastNewline = data.lastIndex(of: 0x0A) else { return }   // 還沒寫完一整行，下次一起讀
        offset += UInt64(data.distance(from: data.startIndex, to: lastNewline) + 1)
        emit(data[...lastNewline])
        if Self.signalsChange(String(decoding: data[...lastNewline], as: UTF8.self)) { onSAChange() }
    }

    private func emit(_ data: Data) {
        onLines?(data.split(separator: 0x0A).map { String(decoding: $0, as: UTF8.self) })
    }
}
