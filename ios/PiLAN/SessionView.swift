import SwiftUI

struct SessionView: View {
    let item: PairedSession
    @Environment(\.scenePhase) private var scenePhase
    @ViewState private var page: Snapshot?
    @ViewState private var cursor: String?
    @ViewState private var offline = ""
    @ViewState private var draft = ""
    @ViewState private var notice = ""
    @ViewState private var submitting = false
    @ViewState private var pending: (text: String, id: UUID)?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(!offline.isEmpty ? "未连接" : cursor != nil ? "历史消息" : page == nil ? "连接中…" : page?.busy == true ? "Pi 正在运行" : "Pi 空闲")
                    .font(.subheadline.bold()).accessibilityIdentifier("status")
                Spacer()
                if cursor != nil { Button("返回最新") { cursor = nil } }
                if page?.busy == true && cursor == nil {
                    Button("停止本轮", role: .destructive) { Task { await submit(stop: true) } }
                        .disabled(submitting || !offline.isEmpty).accessibilityIdentifier("abort")
                }
            }.padding(.horizontal).padding(.vertical, 8)
            if !offline.isEmpty { Text(offline).font(.caption).foregroundStyle(.red).padding(.horizontal) }
            Divider()
            transcript
            if cursor == nil {
                Divider()
                if !notice.isEmpty { Text(notice).font(.caption).foregroundStyle(.secondary).padding(.horizontal) }
                HStack(alignment: .bottom) {
                    TextField("发给这个 Pi 会话…", text: $draft, axis: .vertical).lineLimit(1...5)
                        .textFieldStyle(.roundedBorder).accessibilityIdentifier("draft")
                    Button("发送") { Task { await submit(stop: false) } }.buttonStyle(.borderedProminent)
                        .disabled(submitting || !offline.isEmpty || page == nil || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .accessibilityIdentifier("send")
                }.padding()
            }
        }.navigationTitle(page?.name ?? item.name).navigationBarTitleDisplayMode(.inline)
        .task(id: scenePhase == .active ? (cursor ?? "latest") : nil) {
            if scenePhase == .active { await refresh(before: cursor) }
        }
    }

    private var transcript: some View {
        ScrollViewReader { scroll in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    if let earlier = page?.before { Button("查看更早的消息") { cursor = earlier } }
                    if let page, page.messages.isEmpty, page.live == nil { Text("暂无消息").foregroundStyle(.secondary) }
                    ForEach(page?.messages ?? []) { row in bubble(row) }
                    if let live = page?.live { bubble(live) }
                    Color.clear.frame(height: 1).id("bottom")
                }.padding().frame(maxWidth: .infinity, alignment: .leading)
            }.onChange(of: page?.live?.id ?? page?.messages.last?.id) { _, _ in
                if cursor == nil { scroll.scrollTo("bottom", anchor: .bottom) }
            }
        }
    }
    private func bubble(_ row: ChatLine) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(row.label).font(.caption.bold()).foregroundStyle(.secondary)
            Text(verbatim: row.text).font(row.role == "tool" ? .callout.monospaced() : .body).textSelection(.enabled)
        }.accessibilityElement(children: .contain)
    }

    @MainActor private func refresh(before: String?) async {
        var tag: String?
        page = nil; offline = ""
        while !Task.isCancelled {
            do {
                let (next, newTag) = try await item.client.snapshot(before: before, tag: tag)
                try Task.checkCancellation()
                if let next { page = next }
                tag = newTag; offline = ""
                if before != nil { return }
            } catch {
                guard !Task.isCancelled else { return }
                offline = "\(error.localizedDescription) 正在重连；也可返回会话列表重新配对。"
            }
            try? await Task.sleep(for: .seconds(offline.isEmpty ? 1 : 3))
        }
    }

    @MainActor private func submit(stop: Bool) async {
        guard !submitting else { return }
        submitting = true; notice = ""
        defer { submitting = false }
        do {
            if stop { try await item.client.abort(); notice = "已请求停止本轮。"; return }
            let text = draft
            guard text.utf8.count <= 32768 else { throw LANFailure("每条消息最多 32 KiB，请分开发送。") }
            let requestID = pending.flatMap { $0.text == text ? $0.id : nil } ?? UUID()
            pending = (text, requestID)
            try await item.client.send(text, id: requestID)
            if draft == text { draft = "" }; pending = nil
            notice = "已交给电脑上的 Pi。"
        } catch { notice = "\(error.localizedDescription) 请先核对电脑会话，再决定是否重试。" }
    }
}
