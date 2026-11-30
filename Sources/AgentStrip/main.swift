import AgentStripCore
import AppKit
import Combine
import ServiceManagement
import SwiftUI

/// Entry points views can reach without holding the app delegate.
@MainActor
enum AppActions {
    static var connect: (AgentKind) -> Void = { _ in }
    static var openSettings: () -> Void = {}
    static var openConversations: () -> Void = {}
    static var hideStrip: () -> Void = {}
    static var openMain: () -> Void = {}
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let store = HUDStore()
    private var strip: StripController!
    private lazy var mainWindow = MainWindow(store: store, strip: strip)
    private var statusItem: NSStatusItem!

    func applicationDidFinishLaunching(_ notification: Notification) {
        // One AgentStrip at a time: a second launch hands over to the one already running.
        let me = NSRunningApplication.current
        if let other = NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "")
            .first(where: { $0.processIdentifier != me.processIdentifier }) {
            other.activate()
            NSApp.terminate(nil)
            return
        }
        strip = StripController(store: store)
        AppActions.connect = { [store] agent in Connect.run(agent, store: store) }
        AppActions.openSettings = { [weak self] in self?.mainWindow.show(tab: .agents) }
        AppActions.openConversations = { [weak self] in self?.mainWindow.show(tab: .conversations) }
        AppActions.hideStrip = { [weak self] in self?.strip.hide() }
        AppActions.openMain = { [weak self] in self?.mainWindow.show() }
        NSApp.applicationIconImage = Self.dockIcon()
        NSApp.mainMenu = Self.mainMenu()
        store.start()
        strip.show()

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "capsule.portrait", accessibilityDescription: "AgentStrip")
        statusItem.menu = buildMenu()
        // In 選單列 mode the status item shows every agent's quota ring.
        store.$summaries.combineLatest(AppearanceSettings.shared.$mode)
            .sink { [weak self] summaries, mode in self?.updateStatusItem(summaries, mode: mode) }
            .store(in: &cancellables)
        if CommandLine.arguments.contains("--settings") { mainWindow.show(tab: .agents) }
        if CommandLine.arguments.contains("--main") { mainWindow.show() }
    }

    private func buildMenu() -> NSMenu {
        let menu = NSMenu()
        menu.delegate = self
        return menu
    }

    private let installer = HookInstaller()

    static let hookFiles: [AgentKind: String] = [
        .claude: "~/.claude/settings.json（也會串接 status line 以取得 Claude 額度）",
        .codex: "~/.codex/hooks.json（Codex 會要求你信任新 hook 一次）",
        .gemini: "~/.gemini/settings.json（只在執行指令、寫檔、改檔前詢問）",
        .copilot: "~/.copilot/hooks/agentstrip.json（新檔）",
        .grok: "~/.grok/hooks/agentstrip.json（新檔，Grok 只能顯示狀態）",
    ]

    @objc private func installAllHooks() { confirmAndInstall(AgentKind.allCases.filter { !installer.isInstalled($0) }) }

    @objc private func toggleHook(_ sender: NSMenuItem) {
        guard let agent = sender.representedObject as? String, let kind = AgentKind(rawValue: agent) else { return }
        if installer.isInstalled(kind) {
            do { try installer.uninstall(kind) } catch { showError("移除 \(kind.displayName) hooks 失敗", error) }
        } else {
            confirmAndInstall([kind])
        }
    }

    @objc private func uninstallAllHooks() {
        for agent in AgentKind.allCases where installer.isInstalled(agent) {
            do { try installer.uninstall(agent) } catch { showError("移除 \(agent.displayName) hooks 失敗", error) }
        }
    }

    private func confirmAndInstall(_ agents: [AgentKind]) {
        guard !agents.isEmpty else { return }
        let alert = NSAlert()
        alert.messageText = "安裝 AgentStrip hooks？"
        alert.informativeText = """
        會在以下設定加入 AgentStrip 的 hooks，原有內容（包括 Orca 的）都保留，修改前會備份成 *.agentstrip-backup：

        \(agents.map { "• " + (Self.hookFiles[$0] ?? $0.rawValue) }.joined(separator: "\n"))

        AgentStrip 沒在執行時，代理會照常在自己的視窗詢問你。隨時可以從這個選單移除。
        """
        alert.addButton(withTitle: "安裝")
        alert.addButton(withTitle: "取消")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        do { try HookBinary.install() } catch { showError("找不到 hook 程式，請用打包好的 AgentStrip.app 執行", error); return }
        for agent in agents {
            do { try installer.install(agent) } catch { showError("安裝 \(agent.displayName) hooks 失敗", error) }
        }
    }

    @objc private func toggleAgentVisible(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let agent = AgentKind(rawValue: raw) else { return }
        if store.hiddenAgents.contains(agent) { store.hiddenAgents.remove(agent) } else { store.hiddenAgents.insert(agent) }
    }

    @objc private func toggleLoginItem() {
        let service = SMAppService.mainApp
        do {
            if service.status == .enabled { try service.unregister() } else { try service.register() }
        } catch { showError("無法設定登入時開啟（需要從 AgentStrip.app 執行）", error) }
    }

    private func showError(_ title: String, _ error: Error) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = error.localizedDescription
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    @objc private func openSettings() { mainWindow.show(tab: .agents) }
    @objc private func openMain() { mainWindow.show() }
    private var cancellables = Set<AnyCancellable>()

    private func updateStatusItem(_ summaries: [AgentSummary], mode: AppearanceMode) {
        guard let button = statusItem?.button else { return }
        if mode == .menubar, !summaries.isEmpty {
            let renderer = ImageRenderer(content: MenuBarRings(summaries: summaries))
            renderer.scale = NSScreen.main?.backingScaleFactor ?? 2
            statusItem.length = NSStatusItem.variableLength
            button.image = renderer.nsImage
        } else {
            statusItem.length = NSStatusItem.squareLength
            button.image = NSImage(systemSymbolName: "capsule.portrait", accessibilityDescription: "AgentStrip")
        }
    }

    /// Clicking the Dock icon brings the main window back.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        mainWindow.show()
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationWillTerminate(_ notification: Notification) { store.saveCacheNow() }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu()
        for (title, action) in [("打開 AgentStrip", #selector(openMain)), ("連線與設定…", #selector(openSettings)),
                                (strip.isVisible ? "隱藏長條" : "顯示長條", #selector(toggleStrip))] {
            let i = NSMenuItem(title: title, action: action, keyEquivalent: "")
            i.target = self
            menu.addItem(i)
        }
        return menu
    }

    static func mainMenu() -> NSMenu {
        let main = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "關於 AgentStrip", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "隱藏 AgentStrip", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "結束 AgentStrip", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        main.addItem(appItem)
        let windowItem = NSMenuItem()
        let windowMenu = NSMenu(title: "視窗")
        windowMenu.addItem(withTitle: "關閉", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowMenu.addItem(withTitle: "縮到最小", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowItem.submenu = windowMenu
        main.addItem(windowItem)
        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: "編輯")
        editMenu.addItem(withTitle: "拷貝", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "貼上", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "全選", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu
        main.addItem(editItem)
        return main
    }

    /// A black capsule with one dot per agent colour, echoing the strip.
    static func dockIcon() -> NSImage {
        NSImage(size: NSSize(width: 512, height: 512), flipped: false) { rect in
            let bg = NSBezierPath(roundedRect: rect.insetBy(dx: 40, dy: 40), xRadius: 100, yRadius: 100)
            NSColor(white: 0.11, alpha: 1).setFill()
            bg.fill()
            let capsule = NSBezierPath(roundedRect: NSRect(x: 196, y: 84, width: 120, height: 344), xRadius: 60, yRadius: 60)
            NSColor.black.setFill()
            capsule.fill()
            for (i, agent) in [AgentKind.claude, .codex, .grok].enumerated() {
                let c = agent.rgb
                let y = 330 - CGFloat(i) * 104
                let ring = NSBezierPath(ovalIn: NSRect(x: 216, y: y, width: 80, height: 80))
                ring.lineWidth = 12
                NSColor(red: c.0, green: c.1, blue: c.2, alpha: 1).setStroke()
                ring.stroke()
            }
            return true
        }
    }

    @objc private func toggleStrip() { strip.isVisible ? strip.hide() : strip.show() }
    @objc private func resetPosition() { strip.resetPosition() }
    @objc private func refreshQuotas() { store.refreshQuotas() }

    @objc private func toggleRemoteQuota() {
        if store.remoteQuotaEnabled {
            store.remoteQuotaEnabled = false
            return
        }
        let alert = NSAlert()
        alert.messageText = "開啟線上額度查詢？"
        alert.informativeText = """
        AgentStrip 會沿用各代理已有的登入來查詢額度：
        • Claude：讀取鑰匙圈中 Claude Code 的登入，只送往 api.anthropic.com
        • Gemini：讀取 ~/.gemini/oauth_creds.json，只送往 Google
        • Copilot：執行 gh auth token，只送往 api.github.com
        • Grok：解鎖 Grok Bot 鑰匙圈裡的登入，只送往 cursor.com 帳單 API，用來顯示額外用量餘額

        憑證只放在記憶體、不寫入檔案，也不會傳到其他地方。macOS 可能會先詢問是否允許存取鑰匙圈。
        """
        alert.addButton(withTitle: "開啟")
        alert.addButton(withTitle: "取消")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn { store.remoteQuotaEnabled = true }
    }
}

extension AppDelegate: NSMenuDelegate {
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        func item(_ title: String, _ action: Selector, state: Bool? = nil) {
            let i = NSMenuItem(title: title, action: action, keyEquivalent: "")
            i.target = self
            if let state { i.state = state ? .on : .off }
            menu.addItem(i)
        }
        item("打開 AgentStrip", #selector(openMain))
        item("連線與設定…", #selector(openSettings))
        menu.addItem(.separator())
        item(strip.isVisible ? "隱藏 HUD" : "顯示 HUD", #selector(toggleStrip))
        item("重設位置", #selector(resetPosition))
        menu.addItem(.separator())
        item("線上額度查詢（Claude / Gemini / Copilot / Grok）", #selector(toggleRemoteQuota), state: store.remoteQuotaEnabled)
        if store.remoteQuotaEnabled { item("立即更新額度", #selector(refreshQuotas)) }
        menu.addItem(.separator())

        let hooksItem = NSMenuItem(title: "核准與狀態 hooks", action: nil, keyEquivalent: "")
        let hooksMenu = NSMenu()
        for agent in AgentKind.allCases {
            let i = NSMenuItem(title: agent.displayName, action: #selector(toggleHook(_:)), keyEquivalent: "")
            i.target = self
            i.representedObject = agent.rawValue
            i.state = installer.isInstalled(agent) ? .on : .off
            hooksMenu.addItem(i)
        }
        hooksMenu.addItem(.separator())
        for (title, action) in [("全部安裝", #selector(installAllHooks)), ("全部移除", #selector(uninstallAllHooks))] {
            let i = NSMenuItem(title: title, action: action, keyEquivalent: "")
            i.target = self
            hooksMenu.addItem(i)
        }
        hooksItem.submenu = hooksMenu
        menu.addItem(hooksItem)
        if let error = store.hookServerError {
            let i = NSMenuItem(title: error, action: nil, keyEquivalent: "")
            i.isEnabled = false
            menu.addItem(i)
        }
        let showItem = NSMenuItem(title: "顯示的代理", action: nil, keyEquivalent: "")
        let showMenu = NSMenu()
        for agent in AgentKind.allCases {
            let i = NSMenuItem(title: agent.displayName, action: #selector(toggleAgentVisible(_:)), keyEquivalent: "")
            i.target = self
            i.representedObject = agent.rawValue
            i.state = store.hiddenAgents.contains(agent) ? .off : .on
            showMenu.addItem(i)
        }
        showItem.submenu = showMenu
        menu.addItem(showItem)
        item("登入時自動開啟", #selector(toggleLoginItem), state: SMAppService.mainApp.status == .enabled)
        menu.addItem(.separator())
        let quit = NSMenuItem(title: "結束 AgentStrip", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quit)
    }
}

// MARK: - Command-line modes used for verification

@MainActor
func dump(withQuota: Bool) async {
    let store = HUDStore()
    store.scanNow()
    store.saveCacheNow()
    if withQuota {
        await store.fetchQuotasNow()
    }
    for s in store.summaries {
        let quota = (s.quota?.windows ?? []).map { "\($0.label) \(Int($0.usedPercent))%" }.joined(separator: ", ")
        print("\(s.agent.displayName.padding(toLength: 8, withPad: " ", startingAt: 0)) status=\(s.status.rawValue) "
            + "sessions24h=\(s.sessions.count) tokens24h=\(Format.tokens(s.tokens24h.total)) tokens7d=\(Format.tokens(s.tokens7d.total)) "
            + "quota=[\(quota)] note=\(s.quota?.note ?? "-") error=\(s.quota?.error ?? "-")"
            + (s.cost24hUSD.map { String(format: " cost24h=$%.2f", $0) } ?? "")
            + (s.quota?.extra.map { " extra=\($0.remaining)" } ?? "")
            + " cost7d=\(Format.usd(s.cost7d)) cost30d=\(Format.usd(s.cost30d)) cacheHit7d=\(Format.percent(s.cacheHit7d)) unpriced30d=\(Format.tokens(s.unpricedTokens30d))")
        let models = s.models7d.sorted { $0.value > $1.value }.prefix(3).map { "\($0.key) \(Format.tokens($0.value))" }
        print("         models7d: " + models.joined(separator: ", ") + "  daily7d: " + s.daily.map(Format.tokens).joined(separator: " "))
    }
}

@MainActor
func snapshot(to dir: String) {
    let store = HUDStore()
    store.scanNow()
    func write<V: View>(_ view: V, _ name: String, dark: Bool = true) {
        let renderer = ImageRenderer(content: view.environment(\.colorScheme, dark ? .dark : .light))
        renderer.scale = 2
        guard let image = renderer.nsImage, let tiff = image.tiffRepresentation,
              let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else {
            print("render failed: \(name)"); return
        }
        try? png.write(to: URL(fileURLWithPath: dir + "/" + name))
        print("wrote \(name)")
    }
    let backdrop = LinearGradient(colors: [Color(red: 0.25, green: 0.3, blue: 0.75), Color(red: 0.6, green: 0.45, blue: 0.8)],
                                  startPoint: .top, endPoint: .bottom)
    store.setBubbleForPreview(Bubble(agent: .claude, text: "開工！", urgent: false))
    write(StripView(store: store, edge: .left).padding(20).background(backdrop), "strip-left.png")
    store.setBubbleForPreview(Bubble(agent: .copilot, text: "等你核准", urgent: true))
    write(StripView(store: store, edge: .top).padding(20).background(backdrop), "strip-top.png")
    for s in store.summaries {
        write(DetailCard(summary: s).background(Color(nsColor: .windowBackgroundColor)), "detail-\(s.agent.rawValue).png")
    }
    write(DetailCard(summary: store.summaries.first!).background(Color.white), "detail-light.png", dark: false)
}

/// `--install-hooks claude,codex` / `--uninstall-hooks ...`: the same work as the menu, for scripting.
func installFromCommandLine(_ list: String, uninstall: Bool) -> Int32 {
    let agents = list.split(separator: ",").compactMap { AgentKind(rawValue: String($0)) }
    let installer = HookInstaller()
    if !uninstall {
        do { try HookBinary.install() } catch { print("複製 hook 程式失敗：\(error)"); return 1 }
    }
    var status: Int32 = 0
    for agent in agents {
        do {
            if uninstall { try installer.uninstall(agent) } else { try installer.install(agent) }
            print("\(agent.displayName): \(uninstall ? "已移除" : "已安裝")")
        } catch {
            print("\(agent.displayName): 失敗 \(error)"); status = 1
        }
    }
    return status
}

let args = CommandLine.arguments
if let i = args.firstIndex(where: { $0 == "--install-mcp" || $0 == "--uninstall-mcp" }), i + 1 < args.count {
    let install = args[i] == "--install-mcp"
    if install { try? HookBinary.install() }
    var status: Int32 = 0
    for agent in args[i + 1].split(separator: ",").compactMap({ AgentKind(rawValue: String($0)) }) {
        let semaphore = DispatchSemaphore(value: 0)
        var ok = false
        Task { ok = install ? await MCPInstaller.install(agent) : await MCPInstaller.uninstall(agent); semaphore.signal() }
        while semaphore.wait(timeout: .now()) == .timedOut { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        print("\(agent.displayName) 對話（MCP）：\(ok ? (install ? "已開啟" : "已關閉") : "失敗")")
        if !ok { status = 1 }
    }
    exit(status)
}
if let i = args.firstIndex(where: { $0 == "--install-hooks" || $0 == "--uninstall-hooks" }), i + 1 < args.count {
    exit(installFromCommandLine(args[i + 1], uninstall: args[i] == "--uninstall-hooks"))
}
let app = NSApplication.shared
if args.contains("--dump") {
    let semaphore = DispatchSemaphore(value: 0)
    Task { @MainActor in
        await dump(withQuota: args.contains("--quota"))
        semaphore.signal()
    }
    while semaphore.wait(timeout: .now()) == .timedOut { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
} else if let i = args.firstIndex(of: "--snapshot"), i + 1 < args.count {
    MainActor.assumeIsolated { snapshot(to: args[i + 1]) }
} else {
    let delegate = MainActor.assumeIsolated { AppDelegate() }
    app.delegate = delegate
    // A regular app: it has a Dock icon you can open the main window from, and quit with.
    app.setActivationPolicy(.regular)
    app.run()
}
