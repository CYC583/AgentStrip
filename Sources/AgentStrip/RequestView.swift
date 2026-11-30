import AgentStripCore
import AppKit
import SwiftUI

/// The column of cards beside the strip: what an agent is waiting on (a question or a permission) first,
/// then turns that finished. Nothing here takes focus away from the app you are working in.
struct RequestView: View {
    @ObservedObject var store: HUDStore
    @ObservedObject var mesh: MeshCoordinator

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let id = mesh.approvals.first, let thread = mesh.thread(id) {
                ConversationApprovalCard(mesh: mesh, thread: thread).id(id)
            }
            if let request = store.pending.first {
                Group {
                    if let questions = request.message.questions {
                        QuestionCard(store: store, request: request, questions: questions)
                    } else {
                        PermissionCard(store: store, request: request)
                    }
                }
                .id(request.id)
            }
        }
        .padding(8)
        .frame(width: 356, alignment: .leading)
    }
}

/// Shared look for the cards.
struct CardBackground: ViewModifier {
    var accent: Color
    func body(content: Content) -> some View {
        content
            .padding(14)
            .frame(width: 340, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 14).fill(.regularMaterial)
                    .overlay(RoundedRectangle(cornerRadius: 14).stroke(accent.opacity(0.55), lineWidth: 1.5))
                    .shadow(color: .black.opacity(0.3), radius: 10, y: 3))
    }
}

/// Drawn by hand so the colours hold even while the panel is not the key window.
struct PillButton: View {
    let title: String
    var style: Style = .neutral
    let action: () -> Void

    enum Style { case neutral, primary, destructive, selected }

    var body: some View {
        let fill: Color = switch style {
        case .destructive: Color(red: 0.86, green: 0.25, blue: 0.22)
        case .primary: Color(red: 0.18, green: 0.68, blue: 0.36)
        case .selected: Color.accentColor
        case .neutral: Color.secondary.opacity(0.2)
        }
        Button(action: action) {
            Text(title)
                .font(.callout.weight(.semibold))
                .foregroundStyle(style == .neutral ? Color.primary : Color.white)
                .multilineTextAlignment(.leading)
                .padding(.horizontal, 12).padding(.vertical, 7)
                .frame(minWidth: 64)
                .background(RoundedRectangle(cornerRadius: 8).fill(fill))
                .contentShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
    }
}

private func header(_ agent: AgentKind, _ title: String, _ subtitle: String, extra: Int = 0) -> some View {
    HStack(spacing: 8) {
        AgentIcon(agent: agent, size: 26)
        VStack(alignment: .leading, spacing: 1) {
            Text(title).font(.headline)
            Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
        Spacer()
        if extra > 0 {
            Text("還有 \(extra) 個")
                .font(.caption2.weight(.semibold))
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(Capsule().fill(Color.orange.opacity(0.2)))
                .foregroundStyle(.orange)
        }
    }
}

private func projectName(_ cwd: String?) -> String {
    guard let cwd, !cwd.isEmpty else { return "未知專案" }
    return URL(fileURLWithPath: cwd).lastPathComponent
}

struct PermissionCard: View {
    @ObservedObject var store: HUDStore
    let request: PendingRequest

    var body: some View {
        let m = request.message
        VStack(alignment: .leading, spacing: 10) {
            header(m.agent, "\(m.agent.displayName) 要求權限", projectName(m.cwd) + " · " + Format.ago(request.received),
                   extra: store.pending.count - 1)
            if let tool = m.toolName {
                Text(tool).font(.caption.monospaced().weight(.semibold))
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(RoundedRectangle(cornerRadius: 4).fill(Color.secondary.opacity(0.15)))
            }
            if let summary = m.toolSummary {
                ScrollView {
                    Text(summary)
                        .font(.system(size: 12, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 96)
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.black.opacity(0.25)))
            }
            HStack(spacing: 8) {
                PillButton(title: "拒絕", style: .destructive) { store.answer(request, .deny) }
                Spacer(minLength: 0)
                if m.canAlwaysAllow { PillButton(title: "永遠允許") { store.answer(request, .alwaysAllow) } }
                PillButton(title: "允許一次", style: .primary) { store.answer(request, .allow) }
            }
            HStack(spacing: 14) {
                Button("到 \(m.agent.displayName) 裡決定") { store.answer(request, .passThrough) }
                Button("跳回 session") {
                    JumpBack.focus(agent: m.agent, sessionID: m.sessionID, terminal: m.terminal, cwd: m.cwd, app: nil)
                }
            }
            .buttonStyle(.link).font(.caption)
        }
        .modifier(CardBackground(accent: .orange))
    }
}

/// Claude's multiple-choice questions, answered by clicking.
/// A single single-choice question is sent the moment you pick; otherwise pick, then 送出.
struct QuestionCard: View {
    @ObservedObject var store: HUDStore
    let request: PendingRequest
    let questions: [AgentQuestion]
    @State private var picked: [String: [String]] = [:]
    @State private var other: [String: String] = [:]

    private var instant: Bool { questions.count == 1 && !questions[0].multiSelect }

    var body: some View {
        let m = request.message
        VStack(alignment: .leading, spacing: 12) {
            header(m.agent, "\(m.agent.displayName) 在問你", projectName(m.cwd) + " · " + Format.ago(request.received),
                   extra: store.pending.count - 1)
            ForEach(questions, id: \.question) { q in
                VStack(alignment: .leading, spacing: 6) {
                    if let h = q.header, !h.isEmpty {
                        Text(h).font(.caption2.weight(.bold)).foregroundStyle(.secondary)
                    }
                    Text(q.question).font(.callout.weight(.semibold)).fixedSize(horizontal: false, vertical: true)
                    ForEach(q.options, id: \.label) { option in
                        optionRow(q, option)
                    }
                    HStack(spacing: 6) {
                        TextField("或輸入其他回答", text: Binding(get: { other[q.question] ?? "" },
                                                            set: { other[q.question] = $0 }))
                            .textFieldStyle(.roundedBorder)
                            .font(.callout)
                            .onSubmit { if instant { submit() } }
                    }
                }
            }
            HStack(spacing: 8) {
                Button("到 \(m.agent.displayName) 裡回答") { store.answer(request, .passThrough) }
                    .buttonStyle(.link).font(.caption)
                Spacer()
                if !instant || !(other[questions[0].question] ?? "").isEmpty {
                    PillButton(title: "送出", style: .primary) { submit() }
                        .disabled(!complete)
                        .opacity(complete ? 1 : 0.5)
                }
            }
        }
        .modifier(CardBackground(accent: .accentColor))
    }

    private func optionRow(_ q: AgentQuestion, _ option: AgentQuestion.Option) -> some View {
        let isOn = picked[q.question]?.contains(option.label) == true
        return Button {
            if q.multiSelect {
                var list = picked[q.question] ?? []
                if let i = list.firstIndex(of: option.label) { list.remove(at: i) } else { list.append(option.label) }
                picked[q.question] = list
            } else {
                picked[q.question] = [option.label]
                if instant { submit() }
            }
        } label: {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: q.multiSelect ? (isOn ? "checkmark.square.fill" : "square")
                                               : (isOn ? "largecircle.fill.circle" : "circle"))
                    .foregroundStyle(isOn ? Color.accentColor : Color.secondary)
                VStack(alignment: .leading, spacing: 1) {
                    Text(option.label).font(.callout.weight(.medium))
                    if let d = option.description, !d.isEmpty {
                        Text(d).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(8)
            .background(RoundedRectangle(cornerRadius: 8).fill(isOn ? Color.accentColor.opacity(0.15) : Color.secondary.opacity(0.1)))
            .contentShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
    }

    private func answers() -> [String: [String]] {
        var out: [String: [String]] = [:]
        for q in questions {
            var list = picked[q.question] ?? []
            if let typed = other[q.question]?.trimmingCharacters(in: .whitespacesAndNewlines), !typed.isEmpty {
                list = q.multiSelect ? list + [typed] : [typed]
            }
            if !list.isEmpty { out[q.question] = list }
        }
        return out
    }

    private var complete: Bool { answers().count == questions.count }

    private func submit() {
        guard complete else { return }
        store.answer(request, .allow, answers: answers())
    }
}

/// "Claude wants to talk to Codex": asked once per conversation (and again past the message limit).
struct ConversationApprovalCard: View {
    @ObservedObject var mesh: MeshCoordinator
    let thread: MeshThread

    var body: some View {
        let pendingText = thread.messages.last { $0.state == .awaitingApproval }
        let sender = pendingText?.from.agent ?? thread.a.agent
        let receiver = thread.other(than: pendingText?.from ?? thread.a).agent
        let again = thread.approvedAtCount != nil
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                AgentIcon(agent: sender, size: 24)
                Image(systemName: "paperplane.fill").font(.caption).foregroundStyle(.secondary)
                AgentIcon(agent: receiver, size: 24)
                VStack(alignment: .leading, spacing: 1) {
                    Text(again ? "要讓這段對話繼續嗎？" : "\(sender.displayName) 想找 \(receiver.displayName) 對話").font(.headline)
                    Text(again ? "已來回 \(MeshThread.messageLimit) 則 · \(thread.project)" : thread.project)
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if let text = pendingText?.text {
                ScrollView {
                    Text(text).font(.callout).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 110)
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(0.12)))
            }
            Text(again ? "允許後可以再來回 \(MeshThread.messageLimit) 則。" : "允許後，這段對話之後的訊息不會再問你；權限仍會照常詢問。")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                PillButton(title: "拒絕", style: .destructive) { mesh.refuse(thread.id) }
                Spacer(minLength: 0)
                PillButton(title: again ? "繼續" : "允許這段對話", style: .primary) { mesh.approve(thread.id) }
            }
            Button("在主視窗看完整對話") { AppActions.openConversations() }.buttonStyle(.link).font(.caption)
        }
        .modifier(CardBackground(accent: .purple))
    }
}
