import SwiftUI
import UIKit

typealias ViewState<Value> = SwiftUI.State<Value>

@main
struct PiLANApp: App {
    var body: some Scene {
        WindowGroup {
            MainView().backgroundPreferenceValue(DraftFocusRegions.self) { regions in
                KeyboardDismissTap(regions: regions).allowsHitTesting(false)
            }
        }
    }
}

// Taps on a command suggestion or its shortcut belong to the draft, not to outside-tap dismissal.
struct DraftFocusRegions: PreferenceKey {
    static let defaultValue: [CGRect] = []
    static func reduce(value: inout [CGRect], nextValue: () -> [CGRect]) { value += nextValue() }
}

extension View {
    func keepsDraftFocus() -> some View {
        background(GeometryReader { proxy in
            Color.clear.preference(key: DraftFocusRegions.self, value: [proxy.frame(in: .global)])
        })
    }
}

// Observe the window so the same tap works in sheets without covering buttons or scroll views.
private struct KeyboardDismissTap: UIViewRepresentable {
    let regions: [CGRect]
    func makeUIView(context: Context) -> Host { Host() }
    func updateUIView(_ view: Host, context: Context) { view.regions = regions }

    final class Host: UIView, UIGestureRecognizerDelegate {
        var regions: [CGRect] = []
        private lazy var tap: UITapGestureRecognizer = {
            let tap = UITapGestureRecognizer(target: self, action: #selector(dismissKeyboard))
            tap.delegate = self
            tap.cancelsTouchesInView = false
            tap.delaysTouchesEnded = false
            return tap
        }()

        override func didMoveToWindow() {
            super.didMoveToWindow()
            tap.view?.removeGestureRecognizer(tap)
            window?.addGestureRecognizer(tap)
        }

        @objc private func dismissKeyboard() {
            // Finish the control's tap before keyboard dismissal can move its sheet.
            DispatchQueue.main.async { [weak window] in window?.endEditing(true) }
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            if regions.contains(where: { $0.contains(touch.location(in: window)) }) { return false }
            var view = touch.view
            while let current = view {
                if current is UITextField || (current as? UITextView)?.isEditable == true { return false }
                view = current.superview
            }
            return true
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
    }
}

struct MainView: View {
    @StateObject private var store = SessionStore()
    @Environment(\.scenePhase) private var phase
    @ViewState private var showPair = false
    @ViewState private var pairingLink = ""
    @ViewState private var formID = UUID()

    private var theme: TUITheme { store.theme }
    private enum ConnectionTask: Hashable { case paused, reconnect, poll(ObjectIdentifier) }

    var body: some View {
        VStack(spacing: 0) {
            topBar
            sessionStrip
            switch store.screen {
            case .sessionList:
                SessionList(store: store, paste: { openPair() })
            case .chat:
                if let item = store.activeSession { SessionView(item: item).id(item.id) }
                else { SessionList(store: store, paste: { openPair() }) }
            case .scan:
                QRScannerView(store: store, paused: showPair, paste: { openPair() })
            case .split:
                SplitView(store: store)
            }
        }
        .environmentObject(store)
        .foregroundStyle(theme.text).tint(theme.accent).background(theme.bg.ignoresSafeArea())
        .preferredColorScheme(store.isDarkTheme ? .dark : .light)
        .sheet(isPresented: $showPair) {
            PairForm(store: store, link: $pairingLink, scan: { showPair = false; store.screen = .scan },
                     connected: { showPair = false; store.screen = .chat }).id(formID)
        }
        .onOpenURL { url in
            guard url.scheme == "pilan" else { return }
            store.screen = .sessionList
            openPair(url.absoluteString) // An external link only fills the form; connecting requires a tap.
        }
        .onChange(of: store.visibleIDs) { _, ids in store.markRead(ids) }
        .onChange(of: phase) { _, next in
            if next == .background { store.suspend() }
        }
        .background {
            // One session reconnecting must not cancel another session's poll or retry delay.
            ForEach(store.sessions) { item in
                let taskID: ConnectionTask = phase != .active ? .paused : item.online ? .poll(ObjectIdentifier(item.client)) : .reconnect
                Color.clear.frame(width: 0, height: 0)
                    .task(id: taskID) {
                        guard phase == .active else { return }
                        if item.online { await store.poll(item) }
                        else if !item.manualDisconnect { await store.reconnect(item.id, quiet: true) }
                    }
            }
        }
    }

    private func openPair(_ link: String = "") { pairingLink = link; formID = UUID(); showPair = true }

    private var topBar: some View {
        let item = store.activeSession
        let host = item?.snapshot.host ?? item?.client.pair.base.host
        let title = store.screen == .sessionList ? "链接管理" : item?.name ?? "Pi LAN"
        return HStack(spacing: 6) {
            Chip("⊞ 链接(\(store.sessions.count))", store.screen == .sessionList ? theme.accent : theme.muted) {
                store.screen = store.screen == .sessionList && item != nil ? .chat : .sessionList
            }.accessibilityIdentifier("links")
            VStack(alignment: .leading, spacing: 2) {
                Text(host.map { "\(title) @\($0)" } ?? title).font(.system(size: 13, weight: .bold, design: .monospaced))
                Text("\(store.liveSessions.count) 通信中 · \(store.offlineSessions.count) 已断开 · \(store.liveSessions.filter(\.busy).count) 运行中")
                    .font(.system(size: 10, design: .monospaced)).foregroundStyle(theme.muted)
            }.lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
            Chip(store.isDarkTheme ? "☀" : "☾", theme.muted) { store.isDarkTheme.toggle() }
                .accessibilityLabel(store.isDarkTheme ? "切换浅色" : "切换深色")
            Chip("⊟ 分屏", store.screen == .split ? theme.accent : theme.muted) {
                store.screen = store.screen == .split && item != nil ? .chat : .split
            }.accessibilityIdentifier("split")
        }.padding(.horizontal, 12).padding(.vertical, 6)
    }

    private var sessionStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(store.liveSessions) { item in
                    let selected = store.activeSessionID == item.id && store.screen == .chat
                    Button {
                        store.select(item.id); store.screen = .chat
                    } label: {
                        HStack(spacing: 6) {
                            Text("\(item.index)").foregroundStyle(selected ? theme.accent : theme.dim)
                            Circle().fill(item.color(theme)).frame(width: 7, height: 7)
                            Text(item.name).lineLimit(1)
                            if let count = item.snapshot.questionnaires?.count, count > 0 {
                                Text("待回答 \(count)").foregroundStyle(theme.yellow).fontWeight(.semibold)
                            }
                            if item.unread { Text("NEW").foregroundStyle(theme.green).fontWeight(.bold) }
                        }.font(.system(size: 12, design: .monospaced)).padding(.horizontal, 10).frame(height: 30)
                            .panel(selected ? theme.surface2 : theme.surface, selected ? theme.accent : theme.border)
                    }.buttonStyle(.plain).accessibilityIdentifier("tab-\(item.index)")
                }
                Chip("+ 扫码添加", theme.accent, dashed: true) { store.screen = .scan }
                    .accessibilityIdentifier("scan")
            }.padding(.horizontal, 12).padding(.vertical, 7)
        }.background(theme.bgDeep)
    }
}

struct SessionList: View {
    @ObservedObject var store: SessionStore
    let paste: () -> Void
    private var theme: TUITheme { store.theme }

    var body: some View {
        List {
            Group {
                HStack(spacing: 8) {
                    hero("⌖ 扫码添加会话", "对准终端 /lan 二维码", primary: true) { store.screen = .scan }
                    hero("⎘ 粘贴链接", "剪贴板 / 手动输入", primary: false, action: paste)
                }
                sectionHeader("● 正在通信的链接", store.liveSessions.count, theme.green)
                if store.liveSessions.isEmpty { emptyNotice("当前没有通信中的链接。扫码添加或重连下方旧会话。") }
                ForEach(store.liveSessions) { item in card(item) }
                HStack {
                    sectionHeader("○ 之前断开的连接", store.offlineSessions.count, theme.muted)
                    if !store.offlineSessions.isEmpty {
                        Chip("清空已断开", theme.muted) { store.clearOffline() }.accessibilityIdentifier("clearOffline")
                    }
                }
                if store.offlineSessions.isEmpty { emptyNotice("暂无已断开的连接记录。") }
                ForEach(store.offlineSessions) { item in card(item) }
            }.listRowSeparator(.hidden).listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets(top: 5, leading: 12, bottom: 5, trailing: 12))
        }.listStyle(.plain).scrollContentBackground(.hidden)
    }

    private func hero(_ title: String, _ subtitle: String, primary: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.system(size: 13, weight: .bold, design: .monospaced))
                Text(subtitle).font(.system(size: 11, design: .monospaced)).foregroundStyle(theme.muted)
            }.frame(maxWidth: .infinity, alignment: .leading).padding(11)
                .panel(primary ? theme.accentDim : theme.surface, primary ? theme.accent : theme.borderStrong, dashed: !primary)
        }.buttonStyle(.plain)
    }

    private func sectionHeader(_ title: String, _ count: Int, _ color: Color) -> some View {
        HStack(spacing: 7) {
            Text(title).foregroundStyle(color)
            Text("\(count)").padding(.horizontal, 5).background(theme.surface2)
            Rectangle().fill(theme.border).frame(height: 1)
        }.font(.system(size: 11, weight: .semibold, design: .monospaced))
    }
    private func emptyNotice(_ text: String) -> some View {
        Text(text).font(.system(size: 12, design: .monospaced)).foregroundStyle(theme.muted)
            .padding(10).frame(maxWidth: .infinity, alignment: .leading).panel(theme.noticeBg, theme.accent, dashed: true)
    }
    private func card(_ item: PairedSession) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 7) {
                Circle().fill(item.color(theme)).frame(width: 7, height: 7)
                Text("[\(item.index)] \(item.name)").font(.system(size: 13, weight: .bold, design: .monospaced)).lineLimit(1)
                if let branch = item.snapshot.branch { Text(branch).foregroundStyle(theme.blue).lineLimit(1) }
                Spacer(minLength: 2); sessionBadge(item, theme)
            }
            HStack {
                Text(item.snapshot.cwd ?? "").truncationMode(.head); Spacer(minLength: 3)
                Text([item.address, item.snapshot.contextLabel].compactMap { $0 }.joined(separator: " · "))
            }.lineLimit(1).foregroundStyle(theme.muted)
            if let count = item.snapshot.questionnaires?.count, count > 0 {
                Text("待回答 \(count)").foregroundStyle(theme.yellow).padding(.horizontal, 7).frame(minHeight: 36)
                    .panel(theme.yellowBg, theme.yellow.opacity(0.5))
            }
            if let reason = item.disconnectReason { Text(reason).foregroundStyle(theme.red).padding(5).background(theme.redBg) }
            Text(item.lastPreview).lineLimit(1).foregroundStyle(theme.muted).padding(6)
                .frame(maxWidth: .infinity, alignment: .leading).panel(theme.bg, theme.border)
            if !item.notice.isEmpty && item.online { Text(item.notice).foregroundStyle(theme.muted) }
            HStack(spacing: 6) {
                if item.online {
                    if item.busy { Chip("■ 停止本轮", theme.red) { Task { await store.submit(item.id, stop: true) } } }
                    Chip("断开", theme.muted) { store.disconnect(item.id) }.accessibilityIdentifier("disconnect-\(item.index)")
                } else {
                    Chip(item.submitting ? "重连中…" : "↻ 重连", theme.green) { Task { await store.reconnect(item.id) } }
                        .disabled(item.submitting).accessibilityIdentifier("reconnect-\(item.index)")
                    Chip("扫码更新", theme.accent) { store.screen = .scan }
                }
                Chip("删除", theme.red) { store.delete(item.id) }
                Spacer(minLength: 2)
                Chip(item.online ? "进入对话 →" : "看离线记录", theme.accent) { store.select(item.id); store.screen = .chat }
            }
        }.font(.system(size: 11, design: .monospaced)).padding(10)
            .panel(theme.surface, item.online && store.activeSessionID == item.id ? theme.accent : theme.border, dashed: !item.online)
            .swipeActions { Button("删除", role: .destructive) { store.delete(item.id) } }
    }
}

struct SplitView: View {
    @ObservedObject var store: SessionStore
    private var theme: TUITheme { store.theme }

    var body: some View {
        VStack(spacing: 8) {
            ForEach(Array(store.splitSessionIDs.enumerated()), id: \.element) { pane, id in
                if let item = store.liveSessions.first(where: { $0.id == id }) {
                    VStack(spacing: 0) {
                        HStack(spacing: 6) {
                            Circle().fill(item.color(theme)).frame(width: 7, height: 7)
                            Text("[\(item.index)] \(item.name)").bold().lineLimit(1)
                            if let branch = item.snapshot.branch { Text(branch).lineLimit(1).foregroundStyle(theme.dim) }
                            Spacer(minLength: 2); sessionBadge(item, theme)
                            if let questionnaire = item.snapshot.questionnaires?.first {
                                Chip("待回答 \(item.snapshot.questionnaires?.count ?? 0)", theme.yellow) {
                                    store.selectQuestionnaire(questionnaire.id, for: id); store.select(id); store.screen = .chat
                                }.accessibilityLabel("打开待回答问卷")
                            }
                            if item.busy { Chip("■ 停", theme.red) { Task { await store.submit(id, stop: true) } } }
                            if store.splitSessionIDs.count == 2 {
                                Chip("换", theme.muted) { store.cycleSplitPane(pane) }.accessibilityLabel("切换窗格会话")
                            }
                            Chip("↗", theme.accent) { store.select(id); store.screen = .chat }.accessibilityLabel("展开会话")
                        }.padding(6).background(theme.surface2)
                        ScrollView {
                            VStack(alignment: .leading, spacing: 6) {
                                ForEach(Array(item.cachedMessages.suffix(2))) { line in
                                    Text(verbatim: (line.role == "user" ? "› " : "") + line.text)
                                        .foregroundStyle(line.role == "user" ? theme.blue : theme.text).lineLimit(4)
                                }
                                ForEach(item.snapshot.activeTools ?? []) { tool in Text(verbatim: tool.text).foregroundStyle(theme.yellow) }
                                if let live = item.liveMessage { Text(verbatim: live.text + " ▍").foregroundStyle(theme.yellow) }
                            }.frame(maxWidth: .infinity, alignment: .leading).padding(8)
                        }.frame(maxHeight: .infinity)
                        if let summary = item.snapshot.dockSummary?.chips, !summary.isEmpty {
                            Text("▾ " + summary.map(\.text).joined(separator: " · "))
                                .font(.system(size: 10, design: .monospaced)).foregroundStyle(theme.muted)
                                .lineLimit(1).frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 8).padding(.vertical, 3)
                                .background(theme.bgDeep)
                        }
                        if !item.notice.isEmpty { Text(item.notice).foregroundStyle(theme.muted) }
                        HStack {
                            Text("›").foregroundStyle(theme.accent)
                            TextField("发给 \(item.name)…", text: store.draft(for: id))
                                .accessibilityIdentifier("paneDraft-\(item.index)")
                                .onSubmit { Task { await store.submit(id) } }
                            Chip(modelQuery(item.draft) == nil ? "发" : "选模型", theme.accent) {
                                Task { await store.submit(id) }
                            }
                                .disabled(item.submitting || item.draft.isEmpty)
                                .accessibilityIdentifier("paneSend-\(item.index)")
                        }.padding(6).background(theme.bg)
                    }.panel(theme.surface, store.activeSessionID == id ? theme.accent : theme.border)
                        .simultaneousGesture(TapGesture().onEnded { store.select(id) })
                }
            }
            if store.splitSessionIDs.count < 2 {
                Text("\(store.splitSessionIDs.isEmpty ? "暂无在线会话" : "还缺一个会话") · 扫码后即可双屏查看。")
                    .foregroundStyle(theme.muted).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }.font(.system(size: 12, design: .monospaced)).padding(12)
    }
}

struct Chip: View {
    static let defaultHeight: CGFloat = 30
    let height: CGFloat
    let title: String
    let color: Color
    let dashed: Bool
    let action: () -> Void
    init(_ title: String, _ color: Color, dashed: Bool = false,
         height: CGFloat = Chip.defaultHeight, action: @escaping () -> Void) {
        self.height = height
        self.title = title; self.color = color; self.dashed = dashed; self.action = action
    }
    var body: some View {
        Button(action: action) {
            Text(title).font(.system(size: 11, weight: .semibold, design: .monospaced)).lineLimit(1)
                .padding(.horizontal, 8).frame(minHeight: height).foregroundStyle(color)
                .panel(color.opacity(0.09), color.opacity(0.6), dashed: dashed)
        }.buttonStyle(.plain)
    }
}

func sessionBadge(_ item: PairedSession, _ theme: TUITheme) -> some View {
    Text(item.badge).font(.system(size: 10, weight: .bold, design: .monospaced)).foregroundStyle(item.color(theme))
        .padding(.horizontal, 6).padding(.vertical, 2).background(item.color(theme).opacity(0.13), in: RoundedRectangle(cornerRadius: 4))
}

extension View {
    func panel(_ fill: Color, _ border: Color, dashed: Bool = false) -> some View {
        let shape = RoundedRectangle(cornerRadius: 6)
        return background(fill, in: shape).overlay { shape.strokeBorder(border, style: StrokeStyle(lineWidth: 1, dash: dashed ? [4] : [])) }
    }
}
