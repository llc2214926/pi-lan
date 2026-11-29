import SwiftUI

struct SessionView: View {
    let item: PairedSession
    @EnvironmentObject private var store: SessionStore
    @ViewState private var history: Snapshot?
    @ViewState private var loading = false
    @ViewState private var expandedTools: Set<String> = []
    @ViewState private var notice = ""
    @FocusState private var draftFocused: Bool
    @ViewState private var showPrompts = false
    @ViewState private var showBroadcast = false

    private var theme: TUITheme { store.theme }
    private var page: Snapshot { history ?? item.snapshot }
    private var draft: Binding<String> { store.draft(for: item.id) }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Text([page.cwd ?? item.address, page.branch.map { "(\($0))" }, page.contextLabel].compactMap { $0 }.joined(separator: " · "))
                    .truncationMode(.head)
                Spacer(minLength: 0); Text(page.model ?? ""); sessionBadge(item, theme)
            }.font(.system(size: 10, design: .monospaced)).lineLimit(1).foregroundStyle(theme.muted)
                .padding(.horizontal, 12).padding(.vertical, 5).background(theme.surface)
            if let reason = item.disconnectReason {
                Text(reason).font(.caption).foregroundStyle(theme.red).padding(6).frame(maxWidth: .infinity).background(theme.redBg)
            }
            transcript
            HStack(spacing: 7) {
                Text(history != nil ? "历史消息" : status).accessibilityIdentifier("status")
                Rectangle().fill(theme.border).frame(height: 1)
                if !item.online {
                    Chip(item.submitting ? "重连中…" : "↻ 重连", theme.green) {
                        Task { await store.reconnect(item.id) }
                    }.disabled(item.submitting)
                } else if item.busy { Text("可插话或停止") }
                else { Text("ETag 1s").foregroundStyle(theme.dim) }
                if history != nil { Chip("返回最新", theme.accent) { history = nil; notice = "" } }
            }.font(.system(size: 11, design: .monospaced)).foregroundStyle(item.color(theme))
                .padding(.horizontal, 12).padding(.vertical, 4).background(theme.bgDeep)
            if !notice.isEmpty || !item.notice.isEmpty {
                Text(notice.isEmpty ? item.notice : notice).font(.caption).foregroundStyle(theme.muted).padding(.horizontal)
            }
            if history == nil { composer }
        }.sheet(isPresented: $showPrompts) { promptsSheet }
            .sheet(isPresented: $showBroadcast) { BroadcastForm(store: store) { notice = $0; showBroadcast = false } }
    }
    private var status: String {
        if !item.online { return item.submitting ? "⠋ 正在恢复连接" : "未连接" }
        if item.failed { return "Pi 出错" }
        return item.busy ? "⠋ Pi 正在运行" : "Pi 空闲"
    }

    private var transcript: some View {
        ScrollViewReader { scroll in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    if let cursor = page.before, item.online {
                        HStack {
                            Rectangle().fill(theme.border).frame(height: 1)
                            Chip(loading ? "正在读取…" : "↑ 查看更早 40 条消息", theme.muted) { Task { await load(cursor) } }.disabled(loading)
                            Rectangle().fill(theme.border).frame(height: 1)
                        }
                    }
                    if page.messages.isEmpty && page.live == nil && (page.activeTools ?? []).isEmpty {
                        Text("暂无消息").foregroundStyle(theme.dim)
                    }
                    ForEach(page.messages) { message($0) }
                    if history == nil && item.online {
                        ForEach(page.activeTools ?? []) { message($0) }
                        if let live = page.live { message(live, streaming: true) }
                    }
                    Color.clear.frame(height: 1).id("bottom")
                }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
            }.onChange(of: [page.messages.last?.id, page.live?.text, page.activeTools?.last?.id], initial: true) { _, _ in
                if history == nil { scroll.scrollTo("bottom", anchor: .bottom) }
            }
        }
    }
    @MainActor private func load(_ cursor: String) async {
        guard !loading else { return }; loading = true
        defer { loading = false }
        let snapshotID = item.snapshot.id
        do {
            let (next, _) = try await item.client.snapshot(before: cursor)
            guard let next, next.id == snapshotID else { throw LANFailure("会话已更换，请返回最新消息。") }
            history = next; notice = ""
        } catch { notice = error.localizedDescription }
    }

    private var composer: some View {
        VStack(spacing: 7) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    if item.busy {
                        Chip(item.deliverMode.label, theme.blue) {
                            store.setDeliverMode(item.deliverMode == .steer ? .followUp : .steer, for: item.id)
                        }.accessibilityIdentifier("deliverMode")
                    }
                    Chip("↗ 多会话群发", theme.accent) {
                        showBroadcast = true
                    }.disabled(store.liveSessions.isEmpty)
                    Chip("/ 快捷指令", theme.muted) { showPrompts = true }
                    Chip("继续", theme.muted) { insert("继续") }
                }
            }
            HStack(alignment: .bottom, spacing: 7) {
                Text("›").font(.headline.monospaced()).foregroundStyle(theme.accent)
                TextField("发给 \(item.name)…", text: draft, axis: .vertical)
                    .lineLimit(1...5).focused($draftFocused).disabled(!item.online).accessibilityIdentifier("draft")
                if item.busy {
                    Chip("■ 停止", theme.red) { submit(stop: true) }.disabled(item.submitting)
                        .accessibilityLabel("停止本轮").accessibilityIdentifier("abort")
                }
                Button("发送") { submit(stop: false) }.buttonStyle(.borderedProminent)
                    .disabled(!item.online || item.submitting || item.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("send")
            }.padding(8).panel(theme.bg, theme.borderStrong)
        }.padding(.horizontal, 12).padding(.vertical, 8).background(theme.surface)
    }
    private func submit(stop: Bool) {
        notice = ""; draftFocused = false
        Task { await store.submit(item.id, stop: stop) }
    }
    private func insert(_ text: String) { draft.wrappedValue = item.draft.isEmpty ? text : "\(item.draft) \(text)" }
    private var promptsSheet: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack { Text("[/] 快捷指令").bold(); Spacer(); Chip("关闭", theme.muted) { showPrompts = false } }
            ForEach([("继续当前任务", "继续"), ("汇报改动与结果", "汇报改动和运行结果"), ("停下等待确认", "先停下修改等我确认")], id: \.0) { title, text in
                Button { insert(text); showPrompts = false } label: {
                    HStack { Text(title); Spacer(); Text("填入 ›").foregroundStyle(theme.accent) }.padding(10).panel(theme.bg, theme.border)
                }.buttonStyle(.plain)
            }
        }.padding().font(.callout.monospaced()).presentationDetents([.medium]).presentationBackground(theme.surface)
    }
}

private struct BroadcastForm: View {
    @ObservedObject var store: SessionStore
    let finish: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @ViewState private var excluded: Set<UUID> = []
    @ViewState private var text = "先停下手头操作，总结当前状态"
    @ViewState private var sending = false
    // Freeze recipients at presentation; a later connection must not silently join this send.
    @ViewState private var recipients: [UUID]
    init(store: SessionStore, finish: @escaping (String) -> Void) {
        self.store = store; self.finish = finish
        _recipients = ViewState(initialValue: store.liveSessions.map(\.id))
    }
    private var online: [PairedSession] { store.liveSessions.filter { recipients.contains($0.id) } }
    private var targets: [PairedSession] { online.filter { !excluded.contains($0.id) } }
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                HStack { Text("[↗] 多会话群发").bold(); Spacer(); Chip("关闭", store.theme.muted) { dismiss() } }
                ForEach(online) { target in
                    Toggle("[\(target.index)] \(target.name)", isOn: Binding(get: { !excluded.contains(target.id) }, set: { on in
                        if on { excluded.remove(target.id) } else { excluded.insert(target.id) }
                    })).padding(8).panel(store.theme.bg, store.theme.border)
                }
                TextField("输入群发指令…", text: $text, axis: .vertical).padding(10).panel(store.theme.bg, store.theme.borderStrong)
                Button("发送到选中会话") { Task { await send() } }.buttonStyle(.borderedProminent)
                    .disabled(sending || targets.isEmpty || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("broadcastSend")
            }.padding().disabled(sending)
        }.font(.callout.monospaced()).presentationDetents([.medium, .large]).presentationBackground(store.theme.surface)
            .interactiveDismissDisabled(sending)
    }
    @MainActor private func send() async {
        guard !sending, !targets.isEmpty else { return }
        let selected = targets, message = text
        sending = true
        var failed: [String] = []
        for target in selected {
            do { try await target.client.send(message, id: UUID(), deliverAs: target.deliverMode) }
            catch { failed.append(target.name) }
        }
        let result = "已送达 \(selected.count - failed.count)/\(selected.count) 个会话。"
        sending = false
        finish(failed.isEmpty ? result : result + "请核对：\(failed.joined(separator: "、"))。")
    }
}

private extension SessionView {
    @ViewBuilder func message(_ line: ChatLine, streaming: Bool = false) -> some View {
        switch line.role {
        case "user":
            VStack(alignment: .leading, spacing: 4) {
                HStack { Text("› YOU"); Spacer(); timestamp(line) }.font(.caption2.monospaced()).foregroundStyle(theme.blue)
                Text(verbatim: line.text).textSelection(.enabled)
            }.font(.callout).padding(10).frame(maxWidth: .infinity, alignment: .leading).panel(theme.userBg, theme.blue.opacity(0.25))
                .overlay(alignment: .leading) { Rectangle().fill(theme.blue).frame(width: 3) }
        case "tool":
            let parts = line.text.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
            let running = line.state == "running", failed = line.state == "error" || (line.state == nil && parts.first?.hasSuffix(" · 失败") == true)
            let color = running ? theme.yellow : (failed ? theme.red : theme.green), expanded = expandedTools.contains(line.id)
            VStack(alignment: .leading, spacing: 5) {
                Button {
                    if expanded { expandedTools.remove(line.id) } else { expandedTools.insert(line.id) }
                } label: {
                    HStack {
                        Text(expanded ? "▾" : "▸"); Text("→ \(line.tool ?? String(parts.first ?? "工具"))").bold().lineLimit(1)
                        if line.tool == "bash", parts.first?.hasPrefix("$ ") == true { Text(String(parts[0])).lineLimit(1).foregroundStyle(theme.muted) }
                        Spacer(); Text(running ? "运行中" : (failed ? "失败" : "完成")).foregroundStyle(color)
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain)
                if parts.count > 1 {
                    Text(verbatim: String(parts[1])).lineLimit(expanded ? nil : 2).textSelection(.enabled).foregroundStyle(theme.muted)
                }
            }.font(.caption.monospaced()).padding(9).panel(color.opacity(0.12), color.opacity(0.42))
        case "notice":
            Text(verbatim: "ⓘ \(line.text)").font(.caption.monospaced()).padding(8)
                .frame(maxWidth: .infinity, alignment: .leading).panel(theme.noticeBg, theme.accent, dashed: true)
        default:
            VStack(alignment: .leading, spacing: 4) {
                HStack { Text("◆ PI"); if streaming { Text("STREAMING").foregroundStyle(theme.yellow) } else { timestamp(line) } }
                    .font(.caption2.monospaced()).foregroundStyle(theme.accent)
                Text(verbatim: line.text + (streaming ? " ▍" : "")).font(.callout).textSelection(.enabled)
            }
        }
    }
    @ViewBuilder func timestamp(_ line: ChatLine) -> some View {
        if let time = line.time { Text(Date(timeIntervalSince1970: time / 1000), style: .time) }
    }
}
