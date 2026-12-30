// 主視窗：連線、自動分流、設定、環境檢查、關於五個分頁；共用元件在 DesignSystem.swift
import SwiftUI
import ServiceManagement

enum MainTab: Hashable { case connection, externalVPN, settings, environment, about }

@MainActor
final class WindowModel: ObservableObject {
    @Published var tab: MainTab = .connection
    @Published var showLog = false
    @Published private(set) var pluginSettingsRequest = 0

    func focusPluginSettings() {
        tab = .settings
        pluginSettingsRequest &+= 1
    }
}

struct MainView: View {
    @ObservedObject var vpn: VPNController
    @ObservedObject var env: EnvChecker
    @ObservedObject var window: WindowModel
    @ObservedObject private var externalVPN = ExternalVPNController.shared

    var body: some View {
        TabView(selection: $window.tab) {
            ConnectionTab(vpn: vpn, env: env, window: window)
                .tabItem { Label("連線", systemImage: "network") }
                .tag(MainTab.connection)
            ExternalVPNTab(model: externalVPN, helperReady: env.externalVPNReady, installing: env.running,
                           fortiBusy: vpn.wantConnected || vpn.state.isConnected || vpn.state.isConnecting,
                           install: { env.installHelper() })
                .tabItem { Label("自動分流", systemImage: "arrow.triangle.branch") }
                .tag(MainTab.externalVPN)
            SettingsTab(vpn: vpn, env: env, window: window)
                .tabItem { Label("設定", systemImage: "gearshape") }
                .tag(MainTab.settings)
            EnvironmentTab(env: env, window: window)
                .tabItem { Label("環境檢查", systemImage: "checklist") }
                .tag(MainTab.environment)
            AboutTab()
                .tabItem { Label("關於", systemImage: "info.circle") }
                .tag(MainTab.about)
        }
        .padding(16)
        .controlSize(.large)
        .toastHost()
        .frame(minWidth: 560, idealWidth: 600, minHeight: 620, idealHeight: 720)
    }
}

// MARK: - 連線

struct ConnectionTab: View {
    @ObservedObject private var externalVPN = ExternalVPNController.shared
    @ObservedObject var vpn: VPNController
    @ObservedObject var env: EnvChecker
    @ObservedObject var window: WindowModel
    @AppStorage(MenuBarIcon.styleKey) private var styleRaw = MenuBarIconStyle.shield.rawValue

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// 有連線意圖（含自動重連中、等待重試）或通道還在，就顯示斷線；斷線可以搶先執行中的連線
    private var showsDisconnect: Bool { vpn.wantConnected || vpn.state.isConnected || vpn.state.isConnecting }
    private var cannotConnect: Bool { vpn.busy || vpn.state == .helperMissing || !externalVPN.canConnectCompany }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                StatusCard(title: title, tone: tone, badge: badge) {
                    bigIcon
                        .symbolEffect(.pulse, isActive: !reduceMotion && (vpn.busy || vpn.state.isConnecting))
                } detail: {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(summary)
                        if case .connected(_, let ip) = vpn.state {
                            Text("虛擬 IP：\(ip)").textSelection(.enabled)
                            if let since = vpn.connectedSince {
                                TimelineView(.periodic(from: .now, by: 1)) { ctx in
                                    Text("已連線 \(duration(since, ctx.date))").monospacedDigit()
                                }
                            }
                        }
                        if vpn.busy { Text(vpn.busyText) }
                        else if let note = vpn.retryNote { Text(note).foregroundStyle(.orange) }
                    }
                } actions: {
                    primaryButton
                }

                if let err = vpn.lastError {
                    ErrorBanner(message: err, nextStep: "展開下方「連線紀錄」查看協商過程；仍無法連線時，到「環境檢查」產生診斷報告。")
                        .transition(DSMotion.transition(reduceMotion))
                }

                if !showsDisconnect {
                    DSCard("指定閘道", systemImage: "server.rack", subtitle: "自動輪替會先試最近連得上、連得快的閘道；也可以直接指定一台。") {
                        gatewayButtons
                    }
                }

                DSCard("其他功能", systemImage: "square.grid.2x2") {
                    overviewRow("環境檢查", systemImage: "checklist", tab: .environment,
                                tone: env.isChecking ? .working : env.hasFailure ? .error : .ok,
                                badge: env.isChecking ? "檢查中" : env.hasFailure ? "需要處理" : "已就緒")
                    Divider()
                    overviewRow("自動分流", systemImage: "arrow.triangle.branch", tab: .externalVPN,
                                tone: externalVPN.status.phase.tone, badge: externalVPN.status.phase.badge)
                }

                DSCard {
                    LogPanel(expanded: $window.showLog)
                }
            }
            .padding(4)
            .animation(DSMotion.standard(reduceMotion), value: vpn.lastError)
            .animation(DSMotion.standard(reduceMotion), value: showsDisconnect)
        }
    }

    @ViewBuilder private var primaryButton: some View {
        if showsDisconnect {
            LoadingButton(vpn.state.isConnected ? "斷線" : "停止連線", systemImage: "xmark.circle",
                          isLoading: vpn.busyText == "斷線中…", role: .destructive, fillWidth: true) { vpn.disconnect() }
                .controlSize(.large)
                .disabled(vpn.busyText == "斷線中…")
        } else {
            LoadingButton("連線（自動輪替）", systemImage: "bolt.horizontal.circle",
                          isLoading: vpn.busy, prominent: true, fillWidth: true,
                          succeeded: { vpn.state.isConnected }) { vpn.connect("auto") }
                .controlSize(.large)
                .disabled(cannotConnect)
        }
    }

    /// 整列可點，切到對應分頁；狀態用和該頁頂端相同的標籤，兩處說法一致
    private func overviewRow(_ title: String, systemImage: String, tab: MainTab, tone: StatusTone, badge: String) -> some View {
        Button { window.tab = tab } label: {
            HStack(spacing: 10) {
                Image(systemName: systemImage).foregroundStyle(.secondary).frame(width: 22)
                Text(title)
                Spacer(minLength: 8)
                StatusBadge(text: badge, tone: tone)
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
            }
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint("切換到「\(title)」分頁")
    }

    private var gatewayButtons: some View {
        HStack(alignment: .top, spacing: 8) {
            ForEach(0..<3, id: \.self) { i in
                VStack(spacing: 4) {
                    Button { vpn.connect("\(i + 1)") } label: { Text("VPN\(i + 1)").frame(maxWidth: .infinity) }
                        .help(vpn.gatewayTitle(i))
                        .disabled(cannotConnect || vpn.settings.gateways[i].isEmpty)
                    // 最近狀態（F4），例：「上次 3.2 秒連上」；沒有紀錄就不顯示
                    if let d = vpn.history.detail(i + 1) {
                        Text(d).font(.caption).foregroundStyle(.secondary)
                            .lineLimit(1).minimumScaleFactor(0.8)
                            .help(vpn.history.statusText(i + 1))
                    } else if vpn.settings.gateways[i].isEmpty {
                        Text("未設定").font(.caption).foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity)
            }
        }
    }

    /// 狀態卡大字下的一句話：告訴使用者現在該按哪裡
    private var summary: String {
        switch vpn.state {
        case .connected: return "公司網段走 VPN，其他流量走原本網路。"
        case .connecting: return "正在與閘道協商，通常數秒內完成。"
        case .helperMissing: return "需要先安裝系統元件，才能連線。"
        case .disconnected:
            if vpn.busy { return "請稍候。" }
            if !externalVPN.canConnectCompany { return "自動分流正在處理，暫時無法連線；請到「自動分流」頁查看。" }
            return "按下方按鈕連線；連不上時會自動換下一台閘道。"
        }
    }

    private var badge: String {
        switch vpn.state {
        case .connected: return "已連線"
        case .connecting: return "連線中"
        case .disconnected: return vpn.busy ? "處理中" : "未連線"
        case .helperMissing: return "需要設定"
        }
    }

    private var tone: StatusTone {
        switch vpn.state {
        case .connected: return .ok
        case .connecting: return .working
        case .disconnected: return vpn.busy ? .working : .neutral
        case .helperMissing: return .error
        }
    }

    private var title: String {
        switch vpn.state {
        case .connected(let c, _): return "已連線：\(c.uppercased())"
        case .connecting(let c): return "連線中：\(c.uppercased())…"
        case .disconnected: return vpn.busy ? "處理中…" : "未連線"
        case .helperMissing: return "系統元件未就緒"
        }
    }
    /// 跟狀態列同一組樣式的大圖示
    @ViewBuilder private var bigIcon: some View {
        let style = MenuBarIconStyle(rawValue: styleRaw) ?? .shield
        let st = MenuBarIcon.state(for: vpn.state, busy: vpn.busy)
        if let name = style.symbol(st) {
            Image(systemName: name).font(.system(size: 26, weight: .medium))
        } else {
            Image(nsImage: MenuBarIcon.textImage(state: st, height: 40, tint: nil))
                .renderingMode(.template)
                .resizable().scaledToFit()
                .frame(maxWidth: 40, maxHeight: 22)
        }
    }
    private func duration(_ from: Date, _ now: Date) -> String {
        let s = max(0, Int(now.timeIntervalSince(from)))
        return String(format: "%02d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
    }
}

// MARK: - 設定

struct SettingsTab: View {
    @ObservedObject var vpn: VPNController
    @ObservedObject var env: EnvChecker
    @ObservedObject var window: WindowModel

    @State private var draft = VPNSettings()
    @State private var saved = VPNSettings()          // 上次載入的設定，判斷哪些分類有未儲存修改
    @State private var password = ""
    @State private var psk = ""
    @State private var shownMessage: (String, Bool)?     // 訊息、是否為錯誤
    @State private var messageSerial = 0
    // 每次設定訊息都遞增序號：同一則錯誤或成功訊息再出現時，仍要搖晃或跳吐司
    private var message: (String, Bool)? {
        get { shownMessage }
        nonmutating set {
            shownMessage = newValue
            if newValue != nil { messageSerial += 1 }
        }
    }
    @State private var secretState = (psk: false, password: false)
    // 預設值在主視窗每次重畫都會重新計算，不可放同步查詢；實際值由 onAppear 的 loadDraft() 讀取
    @State private var launchAtLogin = false
    @State private var preset: CompanyPreset?

    @AppStorage(DropDetector.enabledKey) private var notifyDrop = true
    @State private var notifyDenied = false          // macOS 通知權限被拒絕
    @State private var tsText = ""                  // 通道網段編輯框：一行一個
    @State private var showHelp = false
    @State private var handledPluginSettingsRequest = 0
    @AppStorage(SettingsCategory.storageKey) private var categoryRaw = SettingsCategory.connection.rawValue
    @MainActor private static var launchCategoryApplied = false
    @State private var errorShake = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var category: Binding<SettingsCategory> {
        Binding(get: { SettingsCategory(rawValue: categoryRaw) ?? .connection }, set: { categoryRaw = $0.rawValue })
    }

    var body: some View {
        // 訊息都留在底部列（按儲存的位置看得到）；成功另補一則吐司，錯誤另在面板頂端說明下一步並搖晃一次
        SettingsSplitView(selection: category, dirty: dirtyCategories, message: message.map { (text: $0.0, isError: $0.1) },
                          revert: { loadDraft() }, save: { save() }) {
            if let errorText {
                ErrorBanner(message: errorText, nextStep: "修正後再試一次；不確定原因時，可到「環境檢查」產生診斷報告。")
                    .shake(trigger: errorShake)
                    .transition(DSMotion.transition(reduceMotion))
            }
            switch category.wrappedValue {
            case .connection:
                ConnectionSettingsPanel(draft: $draft, password: $password, psk: $psk, secretState: secretState,
                                        canClearHistory: !vpn.history.attempts.isEmpty,
                                        clearHistory: {
                                            vpn.clearHistory()
                                            message = ("已清除閘道連線紀錄，自動輪替恢復設定順序", false)
                                        })
            case .subnets:
                SubnetsSettingsPanel(tsText: $tsText, showHelp: $showHelp) {
                    HostCheckPanel(vpn: vpn,
                                   savedTS: { ConfigStore.load().remoteTS },
                                   isDirty: { isDirty },
                                   apply: { add in try addSubnets(add) },
                                   // 系統元件需要安裝或更新：沿用 EnvChecker 逐 byte 比對的結果
                                   helperOutdated: { env.items.contains { $0.id == "helper" && $0.action == .installHelper } },
                                   openEnvironment: { window.tab = .environment })
                }
            case .profile:
                ProfileSettingsPanel(
                    presetText: preset.map { "公司設定：\($0.name)（\($0.source == CompanyPresetStore.path ? "~/.config/splitswan/company.env" : $0.source)）" } ?? "尚未匯入公司設定檔",
                    canRestore: preset != nil,
                    importPreset: { importPreset() },
                    exportConfig: { exportConfig() },
                    restorePreset: {
                        guard let p = preset else { return }
                        draft.gateways = p.gateways
                        tsText = Self.lines(p.remoteTS)
                        message = ("已填入公司設定，按「儲存」後生效", false)
                    })
            case .appearance:
                SettingsCard("狀態列圖示") { IconStylePicker() }
            case .plugins:
                PluginSettingsView().controlSize(.small)   // 外掛的按鈕列不會換行，側欄旁的寬度用大尺寸會被截斷
            case .general:
                GeneralSettingsPanel(launchAtLogin: $launchAtLogin, notifyDrop: $notifyDrop, notifyDenied: notifyDenied,
                                     launchAtLoginChanged: { setLaunchAtLogin($0) },
                                     notifyDropChanged: { checkNotifyPermission() })
            }
        }
        .textFieldStyle(.roundedBorder)
        .onAppear {
            loadDraft(); checkNotifyPermission(); PluginRunner.shared.refreshIfEnabled()
            // 開發用：-InitialTab settings -SettingsCategory plugins 直接開到指定分類（截圖檢查排版用）
            if !Self.launchCategoryApplied {
                Self.launchCategoryApplied = true
                if let c = UserDefaults.standard.string(forKey: SettingsCategory.launchArgumentKey).flatMap(SettingsCategory.init) { categoryRaw = c.rawValue }
            }
            focusPluginSettings(request: window.pluginSettingsRequest)
        }
        .onChange(of: window.pluginSettingsRequest) { _, request in focusPluginSettings(request: request) }
        .onChange(of: categoryRaw) { _, _ in message = nil }
        .onChange(of: messageSerial) { _, _ in
            guard let message else { return }
            if message.1 { errorShake += 1 } else { ToastCenter.shared.show(message.0) }
        }
        .animation(DSMotion.standard(reduceMotion), value: errorText)
    }

    private var errorText: String? { message.flatMap { $0.1 ? $0.0 : nil } }

    private func focusPluginSettings(request: Int) {
        guard request > handledPluginSettingsRequest else { return }
        handledPluginSettingsRequest = request
        categoryRaw = SettingsCategory.plugins.rawValue
    }

    private func checkNotifyPermission() {
        Task { notifyDenied = await DropNotifier.isDenied() }
    }

    /// 「a, b, c」→ 一行一個（實作在 SettingsLogic.swift，方便單元測試）
    static func lines(_ ts: String) -> String { SettingsLogic.lines(ts) }

    /// 編輯框的內容（換行或逗號分隔都接受）→ 設定檔用的「a, b, c」
    static func commaList(_ text: String) -> String { SettingsLogic.commaList(text) }

    private func loadDraft() {
        draft = ConfigStore.load()
        saved = draft
        while draft.gateways.count < 3 { draft.gateways.append("") }
        tsText = Self.lines(draft.remoteTS)
        password = ""; psk = ""; message = nil
        secretState = ConfigStore.secretsStatus()
        launchAtLogin = SMAppService.mainApp.status == .enabled
        preset = CompanyPresetStore.load()
    }

    /// 匯入設定檔：加密的 .splitswan（會詢問密碼）或明文的 company.env。
    /// 公司設定存到 ~/.config/splitswan/company.env；PSK 先放進欄位，按「儲存」才寫入 strongSwan
    private func importPreset() {
        let panel = NSOpenPanel()
        panel.title = "選擇設定檔"
        panel.message = "選擇管理者提供的設定檔（加密的 .splitswan，或 company.env）"
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.showsHiddenFiles = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let data = try Data(contentsOf: url)
            if ConfigExport.isEncryptedFile(data) {
                guard let pass = Self.askPassphrase(title: "輸入設定檔密碼",
                                                    info: "這是加密的設定檔，請輸入匯出時設定的密碼。", confirm: false) else { return }
                let payload = try ConfigExport.decrypt(data, passphrase: pass)
                // 來源不可信：整份嚴格驗證，並讓使用者確認閘道與網段後才寫入
                let p = try CompanyPresetStore.strictPreset(name: payload.name,
                                                             gatewaysCSV: payload.gateways.joined(separator: ","),
                                                             remoteTS: payload.remoteTS)
                if let k = payload.psk, k.contains(where: { $0.isNewline }) {
                    throw ConfigError.invalid("設定檔裡的 PSK 含有換行，已拒絕")
                }
                guard Self.confirmImport(p, hasPSK: payload.psk?.isEmpty == false) else { return }
                try CompanyPresetStore.apply(p)
                preset = p
                draft.gateways = p.gateways
                tsText = Self.lines(p.remoteTS)
                if let k = payload.psk, !k.isEmpty { psk = k }
                message = (payload.psk == nil ? "已匯入「\(p.name)」（不含 PSK），填好帳號密碼與 PSK 後按「儲存」"
                                              : "已匯入「\(p.name)」與 PSK，填好帳號密碼後按「儲存」", false)
            } else {
                let p = try CompanyPresetStore.readFile(at: url)
                guard Self.confirmImport(p, hasPSK: false) else { return }
                try CompanyPresetStore.apply(p)
                preset = p
                draft.gateways = p.gateways
                tsText = Self.lines(p.remoteTS)
                message = ("已匯入「\(p.name)」，確認帳號密碼後按「儲存」", false)
            }
        } catch {
            message = (error.localizedDescription, true)
        }
    }

    /// 匯出加密設定檔：目前畫面上的閘道、通道網段＋PSK（不含個人帳號密碼），用自訂密碼加密
    private func exportConfig() {
        var probe = draft
        probe.username = "probe"
        probe.remoteTS = Self.commaList(tsText)
        do { try ConfigStore.validate(probe) } catch { message = (error.localizedDescription, true); return }

        let key = psk.isEmpty ? ConfigStore.currentPSK() : psk
        if key == nil {
            let a = NSAlert()
            a.messageText = "尚未設定 PSK"
            a.informativeText = "匯出的檔案不會包含預設共享金鑰，同事匯入後要自己輸入。要繼續嗎？"
            a.addButton(withTitle: "繼續匯出")
            a.addButton(withTitle: "取消")
            guard a.runModal() == .alertFirstButtonReturn else { return }
        }
        guard let pass = Self.askPassphrase(title: "設定匯出密碼",
                                            info: "同事匯入時需要輸入這組密碼。請把檔案與密碼分開傳送（例：檔案用 email、密碼用 Teams 口頭告知）。至少 \(ConfigExport.minPassphraseLength) 個字元。",
                                            confirm: true) else { return }

        let panel = NSSavePanel()
        panel.title = "匯出加密設定檔"
        panel.nameFieldStringValue = "\(preset?.name ?? "公司")-VPN設定.\(ConfigExport.fileExtension)"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let payload = ExportPayload(name: preset?.name ?? "公司設定", gateways: draft.gateways,
                                        remoteTS: Self.commaList(tsText), psk: key)
            let data = try ConfigExport.encrypt(payload, passphrase: pass)
            // 一建立就是 600，再換到目標位置
            let tmp = url.path + ".tmp-\(ProcessInfo.processInfo.processIdentifier)"
            guard FileManager.default.createFile(atPath: tmp, contents: data, attributes: [.posixPermissions: 0o600]) else {
                throw ConfigError.invalid("無法寫入 \(url.lastPathComponent)")
            }
            if FileManager.default.fileExists(atPath: url.path) {
                _ = try FileManager.default.replaceItemAt(url, withItemAt: URL(fileURLWithPath: tmp))
            } else {
                try FileManager.default.moveItem(atPath: tmp, toPath: url.path)
            }
            message = ("已匯出到 \(url.lastPathComponent)\(key == nil ? "（不含 PSK）" : "（含 PSK，不含帳號密碼）")", false)
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } catch {
            message = (error.localizedDescription, true)
        }
    }

    /// 匯入前讓使用者確認閘道與網段：加密只能保密，不能證明檔案是管理者發的，
    /// 惡意檔案可能把閘道換成別人的主機（帳號密碼會送過去）
    static func confirmImport(_ p: CompanyPreset, hasPSK: Bool) -> Bool {
        let a = NSAlert()
        a.messageText = "確認要套用這份設定嗎？"
        let gws = p.gateways.enumerated().filter { !$0.element.isEmpty }.map { "VPN\($0.offset + 1)：\($0.element)" }.joined(separator: "\n")
        let nets = p.remoteTS.split(separator: ",").map { "  " + $0.trimmingCharacters(in: .whitespaces) }.joined(separator: "\n")
        a.informativeText = """
        名稱：\(p.name)
        \(gws)
        \(hasPSK ? "含預設共享金鑰（PSK）" : "不含 PSK")

        會走 VPN 的網段：
        \(nets)

        請確認閘道位址是公司的。來路不明的設定檔可能把你的帳號密碼送到別人的主機。
        """
        a.addButton(withTitle: "套用")
        a.addButton(withTitle: "取消")
        return a.runModal() == .alertFirstButtonReturn
    }

    /// 詢問密碼的對話框；confirm = true 時要輸入兩次。取消回傳 nil
    static func askPassphrase(title: String, info: String, confirm: Bool) -> String? {
        while true {
            let a = NSAlert()
            a.messageText = title
            a.informativeText = info
            a.addButton(withTitle: "確定")
            a.addButton(withTitle: "取消")
            let p1 = NSSecureTextField(frame: NSRect(x: 0, y: confirm ? 30 : 0, width: 280, height: 24))
            p1.placeholderString = "密碼"
            let p2 = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
            p2.placeholderString = "再輸入一次"
            let box = NSView(frame: NSRect(x: 0, y: 0, width: 280, height: confirm ? 54 : 24))
            box.addSubview(p1)
            if confirm { box.addSubview(p2) }
            a.accessoryView = box
            a.window.initialFirstResponder = p1
            guard a.runModal() == .alertFirstButtonReturn else { return nil }
            let v = p1.stringValue
            if confirm && v.count < ConfigExport.minPassphraseLength {
                Self.warn("密碼至少要 \(ConfigExport.minPassphraseLength) 個字元"); continue
            }
            if confirm && v != p2.stringValue { Self.warn("兩次輸入的密碼不一致"); continue }
            return v
        }
    }

    private static func warn(_ text: String) {
        let a = NSAlert()
        a.messageText = text
        a.alertStyle = .warning
        a.runModal()
    }

    private func save() {
        do {
            try persist()
            message = ("已儲存；目前的連線不受影響，下次連線時套用", false)
        } catch {
            message = (error.localizedDescription, true)
        }
    }

    /// 「儲存」與一鍵加入網段共用：寫入設定、重新載入、重讀表單
    private func persist() throws {
        draft.remoteTS = Self.commaList(tsText)
        try ConfigStore.save(draft, psk: psk.isEmpty ? nil : psk, password: password.isEmpty ? nil : password)
        vpn.reloadConfig()
        env.check()
        loadDraft()
    }

    /// 一鍵檢查確認後：把網段加在編輯框尾端再存檔，失敗就還原編輯框
    private func addSubnets(_ add: [String]) throws {
        let before = tsText
        tsText = Self.lines(([tsText] + add).joined(separator: "\n"))
        do { try persist() } catch { tsText = before; throw error }
        message = ("已加入 \(add.joined(separator: ", "))", false)
    }

    private var isDirty: Bool {
        Self.isDirty(draft: draft, tsText: tsText, psk: psk, password: password, saved: ConfigStore.load())
    }

    /// 側欄與儲存列用：跟上次載入的設定比，不必每次重畫都讀設定檔
    private var dirtyCategories: Set<SettingsCategory> {
        SettingsLogic.dirtyCategories(draft: draft, tsText: tsText, psk: psk, password: password, saved: saved)
    }

    /// 表單是否有還沒儲存的修改（一鍵加入網段會整份存檔，有未儲存的修改時要先擋下）
    static func isDirty(draft: VPNSettings, tsText: String, psk: String, password: String, saved: VPNSettings) -> Bool {
        SettingsLogic.isDirty(draft: draft, tsText: tsText, psk: psk, password: password, saved: saved)
    }

    private func setLaunchAtLogin(_ on: Bool) {
        do {
            if on, SMAppService.mainApp.status != .enabled { try SMAppService.mainApp.register() }
            if !on, SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
        } catch {
            message = ("無法設定自動啟動：\(error.localizedDescription)", true)
            launchAtLogin = SMAppService.mainApp.status == .enabled
        }
    }
}

/// 連線紀錄：strongSwan 的即時 log＋App 自己的動作，可展開收合、拷貝、清除
struct LogPanel: View {
    @Binding var expanded: Bool
    @ObservedObject var store = LogStore.shared
    @State private var appOnly = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let timeFmt: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss"; return f
    }()

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Button {
                    withAnimation(DSMotion.standard(reduceMotion)) { expanded.toggle() }
                } label: {
                    Label("連線紀錄（\(store.lines.count)）", systemImage: expanded ? "chevron.down" : "chevron.right")
                        .font(.headline)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if !store.following {
                    StatusBadge(text: "讀不到 strongSwan 紀錄", tone: .warning)
                }
                Spacer(minLength: 4)
                if expanded {
                    Toggle("只看 App 動作", isOn: $appOnly).toggleStyle(.switch).controlSize(.mini).font(.caption)
                    Button("拷貝") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(store.allText, forType: .string)
                        ToastCenter.shared.show("已拷貝連線紀錄")
                    }
                    .controlSize(.small)
                    Button("清除") { store.clear() }.controlSize(.small)
                }
            }
            if expanded {
                let shown = appOnly ? store.lines.filter(\.fromApp) : store.lines
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            ForEach(shown) { line in
                                Text("\(Self.timeFmt.string(from: line.time))  \(line.text)")
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(line.fromApp ? Color.accentColor : Color.primary)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .id(line.id)
                            }
                            if shown.isEmpty {
                                Text("還沒有紀錄。連線時這裡會顯示協商過程。")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .textSelection(.enabled)
                        .padding(8)
                    }
                    .frame(height: 220)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .textBackgroundColor)))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.secondary.opacity(0.3)))
                    .onChange(of: store.lines.last?.id) { _, id in
                        if let id { proxy.scrollTo(id, anchor: .bottom) }   // 新紀錄自動捲到底
                    }
                    .onAppear { if let id = shown.last?.id { proxy.scrollTo(id, anchor: .bottom) } }
                }
            }
        }
        .frame(maxWidth: .infinity)
    }
}

// MARK: - 環境檢查

struct EnvironmentTab: View {
    @ObservedObject var env: EnvChecker
    @ObservedObject var window: WindowModel
    @ObservedObject private var report = DiagnosticRunner.shared

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// 檢查結果還沒出來（第一次開啟，或還有項目在背景查詢）
    private var loading: Bool { env.items.isEmpty || env.items.contains { $0.level == .checking } }
    private var problems: [CheckItem] { env.items.filter { $0.level == .fail } }
    /// 下一步：第一個有動作可按的失敗項目
    private var nextAction: CheckItem? { problems.first { $0.action != .none } }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                StatusCard(title: statusTitle, tone: statusTone, badge: statusBadge) {
                    Image(systemName: loading ? "hourglass" : statusTone.symbol).font(.system(size: 26, weight: .medium))
                } detail: {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(statusDetail)
                        if let msg = env.lastMessage, !env.running { Text(msg).textSelection(.enabled) }
                    }
                } actions: {
                    HStack(spacing: 10) {
                        if let item = nextAction {
                            LoadingButton(item.actionTitle, systemImage: "wrench.and.screwdriver", isLoading: env.running,
                                          prominent: true) { perform(item.action) }
                                .disabled(env.running)
                            LoadingButton("重新檢查", systemImage: "arrow.clockwise", isLoading: false) { env.check() }
                                .disabled(env.running)
                        } else {
                            LoadingButton("重新檢查", systemImage: "arrow.clockwise", isLoading: env.running || loading,
                                          prominent: true, succeeded: { env.allOK }) { env.check() }
                                .disabled(env.running)
                        }
                        Spacer(minLength: 0)
                    }
                }

                if env.running {
                    BusyIndicator(text: env.runningText)
                        .transition(DSMotion.transition(reduceMotion))
                }

                DSCard("檢查項目", systemImage: "checklist") {
                    if env.items.isEmpty {
                        ForEach(0..<5, id: \.self) { _ in SkeletonRow() }
                    } else {
                        ForEach(Array(env.items.enumerated()), id: \.element.id) { index, item in
                            if index > 0 { Divider() }
                            itemRow(item).staggeredAppear(index)
                        }
                    }
                }

                // F3：診斷報告（規格 §5）。只讀取現況，不會改變連線狀態
                DSCard("診斷報告", systemImage: "doc.text.magnifyingglass",
                       subtitle: "連線有問題時，產生報告傳給管理者（不含密碼與預設共享金鑰）") {
                    HStack(spacing: 10) {
                        LoadingButton("產生診斷報告", systemImage: "doc.badge.plus", isLoading: report.running,
                                      succeeded: { report.lastMessage?.hasPrefix("已產生") == true }) {
                            report.generate(checks: env.items)
                        }
                        .disabled(report.running)
                        Group {
                            if report.running { Text(report.progressText) }
                            else if let msg = report.lastMessage { Text(msg).textSelection(.enabled) }
                        }
                        .font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                    }
                }
            }
            .padding(4)
            .animation(DSMotion.standard(reduceMotion), value: env.running)
        }
        .onAppear { env.check() }
    }

    private func itemRow(_ item: CheckItem) -> some View {
        HStack(alignment: .top, spacing: 10) {
            if item.level == .checking {
                BusyIndicator(.spinner).frame(width: 22)
            } else {
                Image(systemName: symbol(item.level))
                    .foregroundStyle(color(item.level))
                    .font(.title3)
                    .frame(width: 22)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title).font(.body.weight(.medium))
                Text(item.detail).font(.callout)
                    .foregroundStyle(item.level == .fail ? Color.red : Color.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            Spacer(minLength: 8)
            if item.action != .none {
                Button(item.actionTitle) { perform(item.action) }
                    .disabled(env.running)
            }
        }
        .padding(.vertical, 2)
    }

    private var statusTone: StatusTone {
        if loading { return .working }
        if !problems.isEmpty { return .error }
        return env.items.contains { $0.level == .warn } ? .warning : .ok
    }

    private var statusTitle: String {
        if loading { return "檢查中…" }
        if !problems.isEmpty { return "有 \(problems.count) 項需要處理" }
        return env.items.contains { $0.level == .warn } ? "可以使用，有項目要留意" : "環境已就緒"
    }

    private var statusBadge: String {
        if loading { return "檢查中" }
        return "\(env.items.filter { $0.level == .ok }.count)/\(env.items.count) 通過"
    }

    private var statusDetail: String {
        if loading { return "正在確認 strongSwan、系統元件與設定檔。" }
        if let item = nextAction { return "下一步：\(item.title)，按「\(item.actionTitle)」。" }
        if let item = problems.first { return "下一步：依「\(item.title)」的說明處理後，按「重新檢查」。" }
        if let item = env.items.first(where: { $0.level == .warn }) { return "\(item.title)：\(item.detail)" }
        return "所有項目都通過，可以到「連線」頁連線。"
    }

    private func perform(_ a: CheckAction) {
        switch a {
        case .installStrongSwan: env.installStrongSwan()
        case .installHelper: env.installHelper()
        case .openSettings: window.tab = .settings
        case .none: break
        }
    }
    private func symbol(_ l: CheckLevel) -> String {
        switch l {
        case .ok: return "checkmark.circle.fill"
        case .warn: return "exclamationmark.triangle.fill"
        case .fail: return "xmark.circle.fill"
        case .checking: return "clock"
        }
    }
    private func color(_ l: CheckLevel) -> Color {
        switch l {
        case .ok: return .green
        case .warn: return .orange
        case .fail: return .red
        case .checking: return .secondary
        }
    }
}

// MARK: - 關於

struct AboutTab: View {
    @ObservedObject private var updates = UpdateCenter.shared
    @AppStorage(UpdateCenter.autoCheckKey) private var autoCheck = false   // 預設不每日檢查
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                StatusCard(title: AppInfo.name, tone: updateTone, badge: updateBadge) {
                    Image(nsImage: NSApp.applicationIconImage)
                        .resizable().frame(width: 48, height: 48)
                } detail: {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(AboutInfo.versionText(version: AppInfo.version, build: AppInfo.build))
                            .textSelection(.enabled)
                        Text(updateSummary)
                    }
                } actions: {
                    HStack(spacing: 10) {
                        LoadingButton(updates.check == .checking ? "檢查中…" : "檢查更新", systemImage: "arrow.triangle.2.circlepath",
                                      isLoading: updates.check == .checking, prominent: true) { updates.checkNow() }
                            .disabled(updates.check == .checking || updates.isInstalling)
                        Button("拷貝版本資訊") { copyVersionInfo() }
                        Spacer(minLength: 0)
                    }
                }

                DSCard("檢查更新", systemImage: "arrow.down.app") {
                    updateResult
                    Toggle("每天自動檢查更新", isOn: $autoCheck)
                        .toggleStyle(.switch)
                        .onChange(of: autoCheck) { _, on in if on { updates.autoCheckIfDue() } }
                    Text(autoCheck ? "每天連到 GitHub 檢查一次，有新版本會顯示在這裡與狀態列選單；不會自動安裝。"
                                   : "只有按下「檢查更新」時才會連到 GitHub；不會自動下載或安裝。")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                DSCard("連結", systemImage: "link") {
                    linkButton("GitHub 專案頁", systemImage: "chevron.left.forwardslash.chevron.right", url: AppInfo.repoURL)
                    linkButton("使用說明（README）", systemImage: "book", url: AppInfo.readmeURL)
                    linkButton("所有版本下載（Releases）", systemImage: "arrow.down.circle", url: AppInfo.releasesURL)
                }

                DSCard("授權與致謝", systemImage: "checkmark.seal") {
                    HStack(spacing: 8) {
                        Text("\(AppInfo.name) 以 MIT 授權釋出。")
                        Button("查看授權") { NSWorkspace.shared.open(AppInfo.licenseURL) }
                            .buttonStyle(.link)
                        Spacer()
                    }
                    Text("使用 strongSwan（GPLv2）作為 VPN 引擎，以獨立程序呼叫，未連結或散布其程式碼，由使用者透過 Homebrew 安裝。")
                        .fixedSize(horizontal: false, vertical: true)
                    Text("FortiGate、FortiClient 是 Fortinet 的商標，本專案與 Fortinet 無關。")
                        .fixedSize(horizontal: false, vertical: true)
                }
                .font(.callout)
            }
            .padding(4)
        }
    }

    @ViewBuilder private var updateResult: some View {
        if case .done(let outcome) = updates.check {
            switch outcome {
            case .newer(let v, let url):
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 10) {
                        Label("有新版本 \(v)", systemImage: "arrow.up.circle.fill").foregroundStyle(.orange)
                        Button("下載並安裝") { updates.installLatest() }
                            .buttonStyle(.borderedProminent)
                            .disabled(updates.isInstalling)
                        Button("前往下載") { NSWorkspace.shared.open(url) }
                        Spacer()
                    }
                    switch updates.install {
                    case .idle:
                        Text("會下載並驗證簽章，再取代目前的 App 並重新開啟；VPN 連線不會中斷。")
                            .font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    case .working(let text):
                        BusyIndicator(text: text)
                    case .failed(let reason):
                        ErrorBanner(message: reason, nextStep: "可再按一次「下載並安裝」，或按「前往下載」手動安裝。")
                    }
                }
                .transition(DSMotion.transition(reduceMotion))
            case .upToDate(let v):
                Label("已是最新版本（\(v)）", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    .transition(DSMotion.transition(reduceMotion))
            case .failed(let reason):
                VStack(alignment: .leading, spacing: 8) {
                    ErrorBanner(message: reason, nextStep: "確認網路後再按「檢查更新」，或到 Releases 頁手動下載。")
                    Button("開啟 Releases 頁") { NSWorkspace.shared.open(AppInfo.releasesURL) }
                }
                .transition(DSMotion.transition(reduceMotion))
            }
        }
    }

    private var updateTone: StatusTone {
        switch updates.check {
        case .idle: return .neutral
        case .checking: return .working
        case .done(.newer): return .warning
        case .done(.upToDate): return .ok
        case .done(.failed): return .error
        }
    }

    private var updateBadge: String {
        switch updates.check {
        case .idle: return "尚未檢查"
        case .checking: return "檢查中"
        case .done(.newer(let v, _)): return "有新版本 \(v)"
        case .done(.upToDate): return "最新版本"
        case .done(.failed): return "檢查失敗"
        }
    }

    private var updateSummary: String {
        switch updates.check {
        case .idle: return "按「檢查更新」確認是否有新版本。"
        case .checking: return "正在連到 GitHub…"
        case .done(.newer): return "下方可直接下載並安裝新版本。"
        case .done(.upToDate): return "目前已是最新版本。"
        case .done(.failed): return "檢查更新失敗，下方有原因與下一步。"
        }
    }

    private func linkButton(_ title: String, systemImage: String, url: URL) -> some View {
        Button { NSWorkspace.shared.open(url) } label: { Label(title, systemImage: systemImage) }
            .buttonStyle(.link)
            .help(url.absoluteString)
    }

    private func copyVersionInfo() {
        let text = AboutInfo.copyText(app: AppInfo.name, version: AppInfo.version, build: AppInfo.build,
                                      macOS: AboutInfo.macOSVersion, chip: AboutInfo.chip)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        ToastCenter.shared.show("已拷貝版本資訊")
    }
}
