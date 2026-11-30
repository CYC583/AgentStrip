import AgentStripCore
import SwiftUI

/// Every conversation between agents, read like a chat.
struct ConversationsView: View {
    @ObservedObject var mesh: MeshCoordinator
    @State private var selected: String?

    var body: some View {
        HSplitView {
            List(selection: $selected) {
                ForEach(mesh.threads) { t in
                    ThreadRow(thread: t, needsYou: mesh.approvals.contains(t.id)).tag(t.id)
                }
            }
            .frame(minWidth: 230, idealWidth: 260, maxWidth: 320)
            .overlay {
                if mesh.threads.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "bubble.left.and.bubble.right").font(.largeTitle).foregroundStyle(.secondary)
                        Text("還沒有代理之間的對話").foregroundStyle(.secondary)
                        Text("在「代理與連線」開啟「對話」後，跟 Claude 或 Codex 說「請 Codex 幫我審查」就會出現在這裡。")
                            .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    }
                    .padding(24)
                }
            }
            Group {
                if let id = selected ?? mesh.threads.first?.id, let t = mesh.thread(id) {
                    ThreadDetail(mesh: mesh, thread: t)
                } else {
                    Color.clear
                }
            }
            .frame(minWidth: 420, maxWidth: .infinity, maxHeight: .infinity)
        }
        .navigationTitle("對話")
    }
}

private struct ThreadRow: View {
    let thread: MeshThread
    let needsYou: Bool

    var body: some View {
        HStack(spacing: 8) {
            ZStack(alignment: .bottomTrailing) {
                AgentIcon(agent: thread.a.agent, size: 24)
                AgentIcon(agent: thread.b.agent, size: 16).offset(x: 6, y: 4)
            }
            .frame(width: 32)
            VStack(alignment: .leading, spacing: 2) {
                Text("\(thread.a.agent.displayName) ↔ \(thread.b.agent.displayName)").font(.callout.weight(.semibold))
                Label(thread.project, systemImage: "folder").font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            if needsYou {
                Circle().fill(Color.orange).frame(width: 8, height: 8).accessibilityLabel("等你同意")
            } else {
                Text(Format.ago(thread.updated)).font(.caption2).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 3)
    }
}

private struct ThreadDetail: View {
    @ObservedObject var mesh: MeshCoordinator
    let thread: MeshThread

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(thread.a.agent.displayName) ↔ \(thread.b.agent.displayName)").font(.headline)
                    Text("\(thread.project) · \(thread.messages.count) 則 · \(status)").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if mesh.approvals.contains(thread.id) {
                    Button("允許") { mesh.approve(thread.id) }.buttonStyle(.borderedProminent)
                }
                if !thread.stopped {
                    Button("停止對話") { mesh.stop(thread.id) }
                }
                Button(role: .destructive) { mesh.delete(thread.id) } label: { Image(systemName: "trash") }
                    .help("刪除這段對話紀錄")
            }
            .padding(14)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(thread.messages) { m in
                            MessageBubble(message: m, leading: m.from.agent == thread.a.agent && m.from.sessionID == thread.a.sessionID
                                || (m.from.agent == thread.a.agent && thread.a.agent != thread.b.agent))
                                .id(m.id)
                        }
                    }
                    .padding(16)
                }
                .onAppear { if let last = thread.messages.last { proxy.scrollTo(last.id, anchor: .bottom) } }
                .onChange(of: thread.messages.count) { if let last = thread.messages.last { proxy.scrollTo(last.id, anchor: .bottom) } }
            }
        }
    }

    private var status: String {
        if mesh.approvals.contains(thread.id) { return "等你同意" }
        if thread.stopped { return "已停止" }
        if thread.messages.contains(where: { $0.state == .delivering }) { return "傳送中" }
        return thread.approved ? "進行中" : "未開始"
    }
}

private struct MessageBubble: View {
    let message: MeshMessage
    let leading: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            if !leading { Spacer(minLength: 60) }
            if leading { AgentIcon(agent: message.from.agent, size: 26) }
            VStack(alignment: leading ? .leading : .trailing, spacing: 4) {
                HStack(spacing: 6) {
                    Text(message.from.agent.displayName).font(.caption.weight(.semibold))
                    Text(Format.ago(message.at)).font(.caption2).foregroundStyle(.secondary)
                    stateLabel
                }
                Text(message.text)
                    .font(.callout)
                    .textSelection(.enabled)
                    .padding(10)
                    .background(RoundedRectangle(cornerRadius: 12).fill(message.from.agent.color.opacity(0.14)))
                if let detail = message.detail {
                    Text(detail).font(.caption).foregroundStyle(.orange)
                }
            }
            if !leading { AgentIcon(agent: message.from.agent, size: 26) }
            if leading { Spacer(minLength: 60) }
        }
    }

    @ViewBuilder private var stateLabel: some View {
        switch message.state {
        case .awaitingApproval: Text("等你同意").font(.caption2).foregroundStyle(.orange)
        case .queued: Text("排隊中").font(.caption2).foregroundStyle(.secondary)
        case .delivering: HStack(spacing: 3) { ProgressView().controlSize(.mini); Text("對方處理中").font(.caption2) }
        case .delivered: EmptyView()
        case .failed: Text("送達失敗").font(.caption2).foregroundStyle(.red)
        case .refused: Text("未送出").font(.caption2).foregroundStyle(.secondary)
        case .inMailbox: Text("在 Grok 信箱").font(.caption2).foregroundStyle(.blue)
        }
    }
}
