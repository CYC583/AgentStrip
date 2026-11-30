import AgentStripCore
import AppKit
import Charts
import ServiceManagement
import SwiftUI

enum MainTab: String, CaseIterable, Identifiable {
    case overview = "總覽", conversations = "對話", sessions = "Sessions", agents = "代理與連線", appearance = "外觀", settings = "設定"
    var id: String { rawValue }
    var symbol: String {
        switch self {
        case .overview: "chart.bar.xaxis"
        case .conversations: "bubble.left.and.bubble.right"
        case .sessions: "list.bullet.rectangle"
        case .agents: "person.2.wave.2"
        case .appearance: "paintpalette"
        case .settings: "gearshape"
        }
    }
}

/// Which tab the main window shows; shared so the menu and the strip can jump to a tab.
@MainActor
final class MainNavigation: ObservableObject {
    @Published var tab: MainTab = .overview
}

/// The window behind the Dock icon: numbers, sessions, agents and settings in one place.
struct MainView: View {
    @ObservedObject var store: HUDStore
    @ObservedObject var nav: MainNavigation
    let strip: StripController

    var body: some View {
        NavigationSplitView {
            List(MainTab.allCases, selection: Binding(get: { nav.tab }, set: { if let t = $0 { nav.tab = t } })) { t in
                Label(t.rawValue, systemImage: t.symbol).tag(t)
            }
            .navigationSplitViewColumnWidth(min: 160, ideal: 180)
        } detail: {
            switch nav.tab {
            case .overview: OverviewView(store: store)
            case .conversations: ConversationsView(mesh: store.mesh)
            case .sessions: SessionsView(store: store)
            case .agents: ScrollView { ConnectView(store: store) }
            case .appearance: AppearanceView(strip: strip)
            case .settings: SettingsView(store: store, strip: strip)
            }
        }
        .frame(minWidth: 860, minHeight: 560)
    }
}

// MARK: - Settings

struct SettingsView: View {
    @ObservedObject var store: HUDStore
    let strip: StripController
    @State private var grokWebhook = GrokMailbox.webhookURL
    @State private var webhookStatus: String?
    @State private var grokKey = ""
    @State private var grokKeyHeader = GrokMailbox.keyHeader

    private func saveGrok() {
        GrokMailbox.webhookURL = grokWebhook
        GrokMailbox.keyHeader = grokKeyHeader
        if !grokKey.isEmpty { GrokMailbox.key = grokKey; grokKey = "" }
    }
    @State private var loginItem = SMAppService.mainApp.status == .enabled
    @State private var error: String?

    var body: some View {
        Form {
            Section("通知") {
                Toggle("代理完成時播放提示音", isOn: $store.playSound)
                Toggle("額度剩 30% 和 10% 時發出系統通知", isOn: $store.notifyQuota)
            }
            Section("Grok Bot 信箱") {
                TextField("Grok routine 的 webhook 網址（https://…）", text: $grokWebhook)
                    .textFieldStyle(.roundedBorder)
                SecureField("發送金鑰（存在鑰匙圈）", text: $grokKey).textFieldStyle(.roundedBorder)
                TextField("金鑰放在哪個 header（照 routine 面板說明，預設 Authorization）", text: $grokKeyHeader)
                    .textFieldStyle(.roundedBorder)
                HStack {
                    Button("儲存") { saveGrok(); webhookStatus = "已儲存" }
                    Button("測試叫醒") {
                        saveGrok()
                        Task { webhookStatus = await GrokMailbox.wake(pending: store.mesh.mailboxCount).value }
                    }
                    if let webhookStatus { Text(webhookStatus).font(.caption).foregroundStyle(.secondary) }
                }
                Text("Claude 或 Codex 傳訊息給 Grok 時，訊息會放進 Grok Bot 的信箱並呼叫這個網址叫醒它；沒有信就不會呼叫，不會空耗用量。網址只存在這台電腦。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("額度") {
                Toggle("線上額度查詢（Claude、Copilot、Grok）", isOn: $store.remoteQuotaEnabled)
                Text("沿用各代理既有的登入，只送往發出那份登入的服務（Anthropic、GitHub、cursor.com），憑證只放在記憶體。Codex 的 credits 讀自本機；Grok 的每週額度讀自本機快取，額外用量餘額則即時向帳單 API 查詢。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("啟動") {
                Toggle("登入時自動開啟", isOn: Binding(get: { loginItem }, set: { on in
                    do {
                        if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
                        loginItem = on
                    } catch { self.error = "無法設定登入時開啟：\(error.localizedDescription)" }
                }))
            }
            Section("資料與安全") {
                LabeledContent("hooks 與通訊", value: "~/.agentstrip（只有你的帳號能讀寫）")
                LabeledContent("修改設定前的備份", value: "*.agentstrip-backup、~/.agentstrip/backups")
                Text("核准一律由你按下才會送出；AgentStrip 沒在執行或出錯時，代理會照常在自己的視窗詢問你。所有統計都只在這台電腦上計算，不會上傳。")
                    .font(.caption).foregroundStyle(.secondary)
                Button("在 Finder 打開 ~/.agentstrip") {
                    NSWorkspace.shared.open(URL(fileURLWithPath: Bridge.directory))
                }
            }
            if let error {
                Text(error).foregroundStyle(.orange)
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - Window

@MainActor
final class MainWindow {
    private var window: NSWindow?
    private let store: HUDStore
    private let strip: StripController
    private let nav = MainNavigation()

    init(store: HUDStore, strip: StripController) {
        self.store = store
        self.strip = strip
    }

    func show(tab: MainTab? = nil) {
        if let tab { nav.tab = tab }
        if window == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 980, height: 680),
                             styleMask: [.titled, .closable, .miniaturizable, .resizable],
                             backing: .buffered, defer: false)
            w.title = "AgentStrip"
            w.isReleasedWhenClosed = false
            w.contentView = NSHostingView(rootView: MainView(store: store, nav: nav, strip: strip))
            w.center()
            w.setFrameAutosaveName("AgentStripMain")
            window = w
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}

// MARK: - Appearance

struct AppearanceView: View {
    @ObservedObject private var appearance = AppearanceSettings.shared
    let strip: StripController
    @State private var visible = true

    private func symbol(_ m: AppearanceMode) -> String {
        switch m {
        case .strip: "capsule.portrait"
        case .mini: "smallcircle.filled.circle"
        case .notch: "rectangle.topthird.inset.filled"
        case .dynamic: "sparkles"
        case .menubar: "menubar.rectangle"
        }
    }

    var body: some View {
        Form {
            Section("顯示方式") {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 10)], spacing: 10) {
                    ForEach(AppearanceMode.allCases) { m in
                        let on = appearance.mode == m
                        Button { appearance.mode = m } label: {
                            VStack(alignment: .leading, spacing: 6) {
                                Image(systemName: symbol(m)).font(.title2).foregroundStyle(on ? Color.accentColor : .secondary)
                                Text(m.title).font(.headline)
                                Text(m.detail).font(.caption).foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .padding(12)
                            .frame(maxWidth: .infinity, minHeight: 120, alignment: .topLeading)
                            .background(RoundedRectangle(cornerRadius: 10).fill(on ? Color.accentColor.opacity(0.12) : Color.secondary.opacity(0.06)))
                            .overlay(RoundedRectangle(cornerRadius: 10).stroke(on ? Color.accentColor : .clear, lineWidth: 2))
                            .contentShape(RoundedRectangle(cornerRadius: 10))
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(on ? .isSelected : [])
                    }
                }
            }
            Section("樣式") {
                Picker("主題", selection: $appearance.theme) { ForEach(StripTheme.allCases) { Text($0.title).tag($0) } }
                    .pickerStyle(.segmented)
                    .disabled(appearance.mode == .notch || appearance.mode == .menubar || appearance.mode == .dynamic)
                if appearance.theme == .glass {
                    Slider(value: $appearance.glassOpacity, in: 0.15...1) { Text("玻璃透明度") }
                        minimumValueLabel: { Text("透").font(.caption) } maximumValueLabel: { Text("霧").font(.caption) }
                }
                Picker("大小", selection: $appearance.size) { ForEach(StripSize.allCases) { Text($0.title).tag($0) } }
                    .pickerStyle(.segmented)
                    .disabled(appearance.mode == .notch || appearance.mode == .menubar)
                Toggle("在圖示下方顯示剩餘百分比", isOn: $appearance.showPercent)
                    .disabled(appearance.mode == .mini || appearance.mode == .menubar)
            }
            Section("位置") {
                Toggle("顯示 HUD", isOn: Binding(get: { visible }, set: { on in
                    visible = on
                    on ? strip.show() : strip.hide()
                }))
                Button("放回預設位置（左側）") { strip.resetPosition() }
                    .disabled(appearance.mode == .notch || appearance.mode == .menubar)
                Text("長條、迷你、動態可以直接拖到螢幕任一邊；在上面按右鍵也能快速切換外觀。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .onAppear { visible = strip.isVisible }
    }
}
