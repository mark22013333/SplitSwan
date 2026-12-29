// SplitSwan — 公司 VPN 狀態列 App（strongSwan 前端）
// 從「應用程式」點開時顯示主視窗；登入時自動啟動則只常駐狀態列。
import AppKit
import SwiftUI
import Combine


extension VPNState {
    /// 給外掛的 VPN 狀態；helperMissing 視為沒連線
    var pluginContext: PluginVPNContext {
        switch self {
        case .connected(let name, let ip): return PluginVPNContext(state: .connected, gateway: name, ip: ip)
        case .connecting(let name): return PluginVPNContext(state: .connecting, gateway: name)
        case .disconnected, .helperMissing: return .disconnected
        }
    }
}

@MainActor
final class VPNControllerPluginGate: PluginActionVPN {
    private let vpn: VPNController
    init(_ vpn: VPNController) { self.vpn = vpn }
    var gateStatus: PluginVPNGate.Status {
        .init(connected: vpn.state.isConnected, busy: vpn.busy, wantConnected: vpn.wantConnected,
              lastError: vpn.lastError, failureGeneration: vpn.failureGeneration, failureReason: vpn.failureReason,
              intentGeneration: vpn.intentGeneration)
    }
    func connectAuto() { vpn.connect("auto") }
    func cancelConnectionIntent() { vpn.cancelConnectionIntent() }
    func observeChanges(_ onChange: @escaping () -> Void) -> AnyCancellable {
        vpn.objectWillChange.sink { _ in onChange() }
    }
    /// 平常 PluginRunner 經 RunLoop 延後一輪才收到狀態，連上後立刻執行的外掛會讀到舊值，所以這裡直接同步。
    func publishToPlugins() { PluginRunner.shared.updateVPN(vpn.state.pluginContext) }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let vpn = VPNController()
    private let env = EnvChecker()
    private let windowModel = WindowModel()
    private var window: NSWindow?
    private var bag = Set<AnyCancellable>()

    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let menu = NSMenu()
    private let statusLine = NSMenuItem(title: "檢查中…", action: nil, keyEquivalent: "")
    private var connectItems: [NSMenuItem] = []
    private var disconnectItem: NSMenuItem!
    private let updateItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let updateSeparator = NSMenuItem.separator()
    private let pluginAnchor = NSMenuItem.separator()    // 「外掛」根項目插在這條分隔線之前（「結束」之上）
    private var pluginItem: NSMenuItem?
    private var menuIsTracking = false
    private var pluginRenderPending = false
    private lazy var externalMenu = ExternalVPNMenu(model: .shared, availability: { [weak self] in
        guard let self else { return .init(helperReady: false, installing: false, companyBusy: true) }
        return .init(helperReady: env.externalVPNReady, installing: env.running,
                     companyBusy: vpn.busy || vpn.wantConnected || vpn.state.isConnected || vpn.state.isConnecting)
    }, openSettings: { [weak self] in
        self?.showWindow()
        self?.windowModel.tab = .externalVPN
    })

    private let hangWatchdog = HangWatchdog(actions: .live())

    func applicationDidFinishLaunching(_ notification: Notification) {
        hangWatchdog.start()
        vpn.companyAdmission = {
            ExternalVPNController.shared.companyPolicyAllowsConnection ? nil : "自動分流尚未允許公司連線；需使用新版系統元件、沿用 VPN DNS 並等分流啟用"
        }
        ExternalVPNController.shared.willStop = { [weak self] in self?.vpn.cancelConnectionIntent() }
        buildMainMenu()
        buildMenu()
        PluginConfigurationWindows.shared.vpn = VPNControllerPluginGate(vpn)
        GlobalHotKey.shared.onPress = { PluginConfigurationWindows.shared.open(pluginID: $0) }
        PluginRunner.shared.$isActive.removeDuplicates()
            .combineLatest(PluginRunner.shared.$plugins.map { GlobalHotKey.candidates($0).map(\.id) }.removeDuplicates())
            .receive(on: RunLoop.main)
            .sink { _ in GlobalHotKey.shared.sync() }
            .store(in: &bag)
        vpn.$state.combineLatest(vpn.$busy, vpn.$settings, vpn.$retryNote)
            .receive(on: RunLoop.main)
            .sink { [weak self] _, _, _, _ in self?.renderMenu() }
            .store(in: &bag)
        vpn.$state.map(\.pluginContext).removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { PluginRunner.shared.updateVPN($0) }
            .store(in: &bag)
        vpn.$wantConnected.receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.renderMenu() }
            .store(in: &bag)
        vpn.$history.receive(on: RunLoop.main)          // F4 閘道最近狀態
            .sink { [weak self] _ in self?.renderMenu() }
            .store(in: &bag)
        ExternalVPNController.shared.$status.combineLatest(ExternalVPNController.shared.$busy)
            .receive(on: RunLoop.main)
            .sink { [weak self] _, _ in self?.renderMenu() }
            .store(in: &bag)
        env.$externalVPNReady.combineLatest(env.$running)
            .receive(on: RunLoop.main)
            .sink { [weak self] _, _ in self?.renderMenu() }
            .store(in: &bag)
        NotificationCenter.default.publisher(for: .splitSwanShowWindow)
            .receive(on: RunLoop.main)
            .sink { [weak self] n in
                if let tab = n.object as? MainTab { self?.windowModel.tab = tab }
                self?.showWindow()
            }
            .store(in: &bag)
        // 有新版本時在選單最上面提示（每日自動檢查或手動檢查的結果）
        UpdateCenter.shared.$check.receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.renderUpdateItem() }
            .store(in: &bag)
        UpdateCenter.shared.startAutoCheck()
        // 連線紀錄在 App 內顯示（連線頁），啟動時就開始收，才看得到之前發生的事
        LogStore.shared.startStreaming()
        // 設定頁換了圖示樣式 → 立刻更新狀態列
        NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.renderMenu() }
            .store(in: &bag)
        // 升級時把既有設定檔換成目前版本的參數（例：縮短 DPD），有變更就讓 charon 重新載入
        if ConfigStore.migrateIfNeeded() { vpn.reloadConfig() }
        vpn.start()
        env.check()
        // 外掛區塊（設定頁開關，預設關）：狀態變了就重畫選單中的外掛區段
        PluginRunner.shared.notifier = { title, subtitle, body, href in
            DropNotifier.shared.sendPlugin(plugin: title, title: title, subtitle: subtitle, body: body, href: href)
        }
        PluginRunner.shared.baselineNotifier = { pluginID, title, body in
            DropNotifier.shared.sendPluginSettings(pluginID: pluginID, title: title, body: body)
        }
        DropNotifier.shared.openPluginSettings = { PluginConfigurationWindows.shared.open(pluginID: $0) }
        Publishers.CombineLatest3(PluginRunner.shared.$plugins, PluginRunner.shared.$isActive, PluginRunner.shared.$baselineMissing)
            .removeDuplicates { previous, current in
                previous.0 == current.0 && previous.1 == current.1 && previous.2 == current.2
            }
            .receive(on: RunLoop.main)
            .sink { [weak self] _, _, _ in self?.renderPlugins() }
            .store(in: &bag)
        PluginRunner.shared.start()

        // 登入時自動啟動不跳視窗，其他情況（手動點開）跳視窗
        if !launchedAsLoginItem() { showWindow() }
    }

    /// 已在執行中又從 Finder／Launchpad 點一次 → 顯示視窗
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showWindow()
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationWillTerminate(_ notification: Notification) {
        LogStore.shared.stop()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard ExternalVPNController.shared.isManaging else { return .terminateNow }
        Task {
            await ExternalVPNController.shared.stop()
            if ExternalVPNController.shared.isManaging {
                showWindow()
                windowModel.tab = .externalVPN
                sender.reply(toApplicationShouldTerminate: false)
            } else { sender.reply(toApplicationShouldTerminate: true) }
        }
        return .terminateLater
    }

    private func launchedAsLoginItem() -> Bool {
        guard let event = NSAppleEventManager.shared().currentAppleEvent else { return false }
        return event.eventID == kAEOpenApplication
            && event.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
    }

    // MARK: 視窗

    @objc func showWindow() {
        if window == nil {
            let host = NSHostingController(rootView: MainView(vpn: vpn, env: env, window: windowModel))
            let w = NSWindow(contentViewController: host)
            w.title = AppInfo.name
            w.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            w.isReleasedWhenClosed = false
            w.setContentSize(NSSize(width: 600, height: 720))
            w.center()
            w.setFrameAutosaveName("SplitSwanMainWindow")   // 記住使用者調整過的大小與位置
            window = w
        }
        env.check()
        // 環境沒準備好就直接開環境檢查頁
        if vpn.state == .helperMissing { windowModel.tab = .environment }
        // 開發用：open SplitSwan.app --args -InitialTab settings|environment|about [-ShowLog YES] 直接開指定分頁（截圖檢查排版用）
        switch UserDefaults.standard.string(forKey: "InitialTab") {
        case "external-vpn": windowModel.tab = .externalVPN
        case "settings": windowModel.tab = .settings
        case "environment": windowModel.tab = .environment
        case "about": windowModel.tab = .about
        default: break
        }
        if UserDefaults.standard.bool(forKey: "ShowLog") { windowModel.showLog = true }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    // MARK: 主選單

    /// 狀態列 App 沒有主選單，⌘C／⌘V／⌘A 等快捷鍵就送不到輸入框（快捷鍵是靠「編輯」選單派送的）。
    /// 這裡補一份不會顯示出來的主選單，視窗在前景時快捷鍵就能用
    private func buildMainMenu() {
        let main = NSMenu()

        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(NSMenuItem(title: "關閉視窗", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w"))
        appMenu.addItem(NSMenuItem(title: "結束 \(AppInfo.name)", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        appItem.submenu = appMenu
        main.addItem(appItem)

        let editItem = NSMenuItem()
        let edit = NSMenu(title: "編輯")
        edit.addItem(NSMenuItem(title: "還原", action: Selector(("undo:")), keyEquivalent: "z"))
        let redo = NSMenuItem(title: "重做", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(redo)
        edit.addItem(.separator())
        edit.addItem(NSMenuItem(title: "剪下", action: #selector(NSText.cut(_:)), keyEquivalent: "x"))
        edit.addItem(NSMenuItem(title: "拷貝", action: #selector(NSText.copy(_:)), keyEquivalent: "c"))
        edit.addItem(NSMenuItem(title: "貼上", action: #selector(NSText.paste(_:)), keyEquivalent: "v"))
        edit.addItem(NSMenuItem(title: "全選", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a"))
        editItem.submenu = edit
        main.addItem(editItem)

        NSApp.mainMenu = main
    }

    // MARK: 狀態列選單

    private func buildMenu() {
        updateItem.action = #selector(openAbout)
        updateItem.isHidden = true
        updateSeparator.isHidden = true
        menu.addItem(updateItem)
        menu.addItem(updateSeparator)
        statusLine.isEnabled = false
        menu.addItem(statusLine)
        menu.addItem(.separator())

        let auto = NSMenuItem(title: "連線（自動輪替）", action: #selector(connect(_:)), keyEquivalent: "c")
        auto.representedObject = "auto"
        connectItems.append(auto)
        menu.addItem(auto)
        for i in 0..<3 {
            let item = NSMenuItem(title: "", action: #selector(connect(_:)), keyEquivalent: "")
            item.representedObject = "\(i + 1)"
            connectItems.append(item)
            menu.addItem(item)
        }
        disconnectItem = NSMenuItem(title: "斷線", action: #selector(disconnect), keyEquivalent: "d")
        menu.addItem(disconnectItem)
        menu.addItem(.separator())
        externalMenu.append(to: menu)

        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "開啟 \(AppInfo.name) 視窗…", action: #selector(showWindow), keyEquivalent: "o"))
        menu.addItem(NSMenuItem(title: "查看連線紀錄…", action: #selector(openLog), keyEquivalent: "l"))
        menu.addItem(pluginAnchor)
        menu.addItem(NSMenuItem(title: "結束 \(AppInfo.name)", action: #selector(quit), keyEquivalent: "q"))

        for item in menu.items where item.action != nil && item.target == nil { item.target = self }
        menu.autoenablesItems = false
        menu.delegate = self
        statusItem.menu = menu
    }

    func menuWillOpen(_ menu: NSMenu) {
        menuIsTracking = true
    }

    func menuDidClose(_ menu: NSMenu) {
        menuIsTracking = false
        guard pluginRenderPending else { return }
        pluginRenderPending = false
        renderPlugins()
    }

    private func renderMenu() {
        externalMenu.render()
        switch vpn.state {
        case .connected(let c, let ip):
            statusLine.title = "已連線：\(c.uppercased())  \(ip)"
        case .connecting(let c):
            statusLine.title = "連線中：\(c.uppercased())…"
        case .disconnected:
            statusLine.title = vpn.busy ? vpn.busyText : (vpn.retryNote ?? "未連線")
        case .helperMissing:
            statusLine.title = "系統元件未就緒，請開啟視窗檢查"
        }
        // 圖示樣式在設定頁選擇（MenuBarIcon）
        statusItem.button?.image = MenuBarIcon.image(style: MenuBarIcon.style,
                                                     state: MenuBarIcon.state(for: vpn.state, busy: vpn.busy),
                                                     colored: MenuBarIcon.colorConnected)

        let ready = !vpn.busy && vpn.state != .helperMissing && ExternalVPNController.shared.canConnectCompany
        let active = vpn.state.isConnected || vpn.state.isConnecting
        connectItems[0].isEnabled = ready && !active
        for i in 0..<3 {
            let item = connectItems[i + 1]
            // 附上最近狀態，例：「連線 VPN2（203.0.113.2） · 上次 3.2 秒連上」（F4）
            item.title = "連線 " + vpn.gatewayTitle(i) + (vpn.history.detail(i + 1).map { " · \($0)" } ?? "")
            item.isEnabled = ready && !active && !vpn.settings.gateways[i].isEmpty
        }
        // 斷線可以搶先執行中的連線（規格 §3.3）
        disconnectItem.title = vpn.state.isConnected ? "斷線" : "停止連線"
        disconnectItem.isEnabled = (active || vpn.wantConnected) && vpn.busyText != "斷線中…"
    }

    @objc private func connect(_ sender: NSMenuItem) {
        guard ExternalVPNController.shared.canConnectCompany,
              !vpn.busy, vpn.state != .helperMissing, !vpn.state.isConnected, !vpn.state.isConnecting,
              let target = sender.representedObject as? String,
              target == "auto" || (Int(target).map { (1...3).contains($0) && !vpn.settings.gateways[$0 - 1].isEmpty } == true) else { return }
        vpn.connect(target)
    }
    @objc private func disconnect() { vpn.disconnect() }
    @objc private func openLog() {
        windowModel.tab = .connection
        windowModel.showLog = true
        showWindow()
    }
    @objc private func quit() { NSApp.terminate(nil) }
    @objc private func openAbout() {
        windowModel.tab = .about
        showWindow()
    }

    /// 外掛根項目：VPN 項目之後、「結束」之前，主選單永遠只保留這一個入口。
    private func renderPlugins() {
        // 移除正在顯示的祖先 NSMenuItem 會強制關閉整個選單；先保留畫面，關閉後再套用新狀態。
        if menuIsTracking {
            pluginRenderPending = true
            return
        }
        let runner = PluginRunner.shared
        let snapshots = runner.plugins.filter(\.isEnabled).map { plugin in
            PluginMenu.PluginSnapshot(
                id: plugin.id,
                title: plugin.title,
                blockingError: plugin.blocking,
                actionError: plugin.actionError,
                output: plugin.output.map {
                    PluginMenu.PluginSnapshot.Output(items: $0.items, truncated: $0.truncated,
                                                     settingsAvailable: $0.settingsAvailable, card: $0.card)
                },
                baselineMissing: runner.baselineMissing[plugin.id].map(PluginSettingsBaseline.summary)
            )
        }
        let tree = PluginMenu.project(isActive: runner.isActive, plugins: snapshots)
        let newItem = PluginMenu.rootItem(tree, target: self, action: #selector(pluginCommand(_:)))
        if let pluginItem { menu.removeItem(pluginItem) }
        menu.insertItem(newItem, at: menu.index(of: pluginAnchor))
        pluginItem = newItem
    }

    @objc private func pluginCommand(_ sender: Any) {
        let command: PluginMenu.Command?
        if let item = sender as? NSMenuItem {
            command = item.representedObject as? PluginMenu.Command
        } else if let button = sender as? PluginMenu.StickyActionButton {
            command = button.command
        } else {
            command = nil
        }
        guard let command else { return }
        switch command {
        case .pluginAction(let pluginID, let item):
            PluginRunner.shared.perform(pluginID: pluginID, item: item)
        case .settings:
            showWindow()
            windowModel.focusPluginSettings()
        case .pluginSettings(let pluginID):
            PluginConfigurationWindows.shared.open(pluginID: pluginID)
        case .refreshAll:
            PluginRunner.shared.requestRefresh()
        }
    }

    private func renderUpdateItem() {
        let v = UpdateCenter.shared.newerVersion
        updateItem.title = v.map { "有新版本 \($0)，前往更新…" } ?? ""
        updateItem.isHidden = v == nil
        updateSeparator.isHidden = v == nil
    }
}

// 程式進入點本來就在主執行緒，明確宣告給編譯器
MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)   // 只在狀態列，不出現在 Dock
    app.run()
}
