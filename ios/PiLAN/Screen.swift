import SwiftUI

enum Screen { case sessionList, chat, scan, split }

struct TUITheme {
    let dark: Bool
    var bg: Color { Color(hex: dark ? 0x16161d : 0xf1f0ee) }
    var bgDeep: Color { Color(hex: dark ? 0x0f0f14 : 0xe4e3e0) }
    var surface: Color { Color(hex: dark ? 0x1d1e28 : 0xfaf9f7) }
    var surface2: Color { Color(hex: dark ? 0x252634 : 0xeeedea) }
    var border: Color { Color(hex: dark ? 0x383a50 : 0xcbc9c4) }
    var borderStrong: Color { Color(hex: dark ? 0x585b7a : 0x8f8d88) }
    var text: Color { Color(hex: dark ? 0xe2e3ea : 0x2a2b30) }
    var muted: Color { Color(hex: dark ? 0x9a9db2 : 0x5f616e) }
    var dim: Color { Color(hex: dark ? 0x686b82 : 0x8a8c99) }
    var accent: Color { Color(hex: dark ? 0xb87ee6 : 0x8e3eb8) }
    var accentDim: Color { accent.opacity(dark ? 0.16 : 0.10) }
    var blue: Color { Color(hex: dark ? 0x7089e8 : 0x3650c4) }
    var userBg: Color { Color(hex: dark ? 0x222842 : 0xe5e7f0) }
    var green: Color { Color(hex: dark ? 0x58c998 : 0x148558) }
    var greenBg: Color { green.opacity(dark ? 0.13 : 0.10) }
    var yellow: Color { Color(hex: dark ? 0xd9cf5b : 0x997600) }
    var yellowBg: Color { yellow.opacity(dark ? 0.14 : 0.11) }
    var red: Color { Color(hex: dark ? 0xe3735b : 0xc44127) }
    var redBg: Color { red.opacity(dark ? 0.14 : 0.10) }
    var noticeBg: Color { accent.opacity(dark ? 0.10 : 0.08) }
}

extension Color {
    init(hex: UInt32) {
        self.init(red: Double((hex >> 16) & 255) / 255,
                  green: Double((hex >> 8) & 255) / 255,
                  blue: Double(hex & 255) / 255)
    }
}

extension TUITheme {
    func color(for cls: String?) -> Color? {
        switch cls {
        case "todo": accent
        case "agent", "run", "dock-line-run": blue
        case "warn", "dock-line-warn": yellow
        case "err", "dock-line-err": red
        case "ok", "dock-line-ok": green
        case "dock-line-hi": text
        default: nil
        }
    }
}

struct PairedSession: Identifiable {
    let id = UUID()
    let index: Int
    var client: LANClient
    var expandedSegments: Set<String> = []
    var snapshot: Snapshot {
        didSet {
            if snapshot.id != oldValue.id || snapshot.commandsRev != oldValue.commandsRev { commandDirectory = nil }
            guard snapshot.id == oldValue.id else { expandedSegments.removeAll(); return }
            guard let old = oldValue.live, old.id != snapshot.live?.id || old.time != snapshot.live?.time,
                  expandedSegments.remove(old.id) != nil, let time = old.time else { return }
            if let final = snapshot.messages.last(where: { $0.role == "assistant" && $0.time == time }) {
                expandedSegments.insert(final.id)
            }
        }
    }
    var etag: String?
    var alias = ""
    var unread = false
    var manualDisconnect = false
    var disconnectReason: String?
    // A menu selection stays a command while editing its arguments, including on retry.
    var menuCommand: String?
    var draft = "" {
        didSet {
            if let menuCommand, draft.split(maxSplits: 1, whereSeparator: \.isWhitespace).first != "/\(menuCommand)" { self.menuCommand = nil }
        }
    }
    var pending: (text: String, id: UUID)?
    var submitting = false
    var notice = ""
    var deliverMode: DeliverMode = .steer
    var dockDetails: DockDetails?
    var commandDirectory: CommandDirectory?
    // A cached snapshot (including its menu) isn't live until the replacement connection revalidates it.
    var commandsValidated = true
    var commandsRev: Int? { online && commandsValidated ? snapshot.commandsRev : nil }

    mutating func interruptConnection() {
        commandDirectory = nil; commandsValidated = false
        client.close()
        if online && submitting { notice = "连接已切换，上一操作可能已送达。请核对对话后再重试。" }
        submitting = false // Keep the draft and its pending message ID for an explicit retry.
    }

    var online: Bool { disconnectReason == nil }
    var busy: Bool { online && snapshot.busy }
    var failed: Bool { online && !busy && snapshot.messages.last?.state == "error" }
    var name: String { alias.isEmpty ? snapshot.name : alias }
    var address: String { String(client.pair.base.absoluteString.dropFirst("https://".count)) }
    var cachedMessages: [ChatLine] { snapshot.messages }
    var liveMessage: ChatLine? { online ? snapshot.live : nil }
    var historyBefore: String? { snapshot.before }
    var lastPreview: String {
        let text = snapshot.live?.text ?? snapshot.activeTools?.last?.text ?? cachedMessages.last?.text ?? "暂无消息"
        return String(text.prefix(160).prefix { !$0.isNewline })
    }
    var badge: String {
        if !online { return "已断开" }
        if failed { return "ERROR" }
        return busy ? "RUNNING" : "IDLE"
    }
    func color(_ theme: TUITheme) -> Color {
        if !online { return theme.dim }
        if failed { return theme.red }
        return busy ? theme.yellow : theme.green
    }
}

@MainActor
final class SessionStore: ObservableObject {
    @Published private(set) var sessions: [PairedSession] = []
    @Published var screen: Screen = .sessionList
    @Published private(set) var activeSessionID: UUID?
    @Published private(set) var splitSessionIDs: [UUID] = []
    @Published var isDarkTheme = true
    var watchedDock: UUID?
    private var nextIndex = 1

    var theme: TUITheme { TUITheme(dark: isDarkTheme) }
    var liveSessions: [PairedSession] { sessions.filter(\.online) }
    var offlineSessions: [PairedSession] { sessions.filter { !$0.online } }
    var activeSession: PairedSession? { sessions.first { $0.id == activeSessionID } }
    var visibleIDs: [UUID] {
        if screen == .split { return splitSessionIDs }
        if screen == .chat, let activeSessionID { return [activeSessionID] }
        return []
    }

    @discardableResult
    func pairAndConnect(_ rawLink: String, alias: String = "") async throws -> PairedSession {
        let client = LANClient(try Pairing(rawLink))
        let (value, tag) = try await client.snapshot()
        try Task.checkCancellation()
        guard let value else { throw LANFailure("未收到会话。") }
        let alias = alias.trimmingCharacters(in: .whitespacesAndNewlines)
        // Re-scanning a rotated credential replaces only the verified session, never a namesake.
        if let index = sessions.firstIndex(where: { $0.client.pair == client.pair || (!$0.online && $0.snapshot.id == value.id && $0.client.pair.base.host == client.pair.base.host) }) {
            sessions[index].client.close()
            sessions[index].dockDetails = nil; sessions[index].commandDirectory = nil; sessions[index].commandsValidated = true
            sessions[index].client = client; sessions[index].snapshot = value; sessions[index].etag = tag
            sessions[index].manualDisconnect = false; sessions[index].disconnectReason = nil; sessions[index].notice = ""; sessions[index].submitting = false
            if !alias.isEmpty { sessions[index].alias = alias }
            select(sessions[index].id); syncSplitPanes()
            return sessions[index]
        }
        let item = PairedSession(index: nextIndex, client: client, snapshot: value, etag: tag, alias: alias)
        nextIndex += 1
        sessions.append(item); select(item.id); syncSplitPanes()
        return item
    }

    func reconnect(_ id: UUID, quiet: Bool = false) async {
        guard let index = sessions.firstIndex(where: { $0.id == id && !$0.online && !$0.submitting }) else { return }
        let client = LANClient(sessions[index].client.pair)
        sessions[index].client.close(); sessions[index].client = client
        sessions[index].submitting = true
        if !quiet { sessions[index].manualDisconnect = false }
        do {
            let (value, tag) = try await client.snapshot(tag: sessions[index].etag)
            guard let currentIndex = sessions.firstIndex(where: { $0.id == id && $0.client === client && $0.submitting }) else { return }
            if let value {
                let previous = sessions[currentIndex].snapshot
                guard value.id == previous.id else { throw LANFailure("原会话已更换，请重新扫码。") }
                if !visibleIDs.contains(id) && (previous.messages.last?.id != value.messages.last?.id || previous.live != value.live) {
                    sessions[currentIndex].unread = true
                }
                sessions[currentIndex].snapshot = value
            }
            sessions[currentIndex].commandsValidated = true
            sessions[currentIndex].etag = tag ?? sessions[currentIndex].etag
            sessions[currentIndex].manualDisconnect = false; sessions[currentIndex].disconnectReason = nil; sessions[currentIndex].submitting = false
            if !quiet { sessions[currentIndex].notice = "已重新连接。" }
            syncSplitPanes()
        } catch {
            client.close()
            guard let currentIndex = sessions.firstIndex(where: { $0.id == id && $0.client === client && $0.submitting }) else { return }
            sessions[currentIndex].submitting = false; sessions[currentIndex].disconnectReason = error.localizedDescription
        }
    }

    func suspend() {
        for index in sessions.indices where sessions[index].online || sessions[index].submitting {
            let pair = sessions[index].client.pair
            sessions[index].interruptConnection()
            sessions[index].client = LANClient(pair)
        }
    }

    func disconnect(_ id: UUID, reason: String = "已在手机上断开，可点重连恢复。", manual: Bool = true) {
        guard let index = sessions.firstIndex(where: { $0.id == id }) else { return }
        sessions[index].interruptConnection()
        sessions[index].manualDisconnect = manual
        sessions[index].disconnectReason = reason; sessions[index].unread = false
        syncSplitPanes()
    }

    func delete(_ id: UUID) {
        sessions.first { $0.id == id }?.client.close()
        sessions.removeAll { $0.id == id }
        if activeSessionID == id { activeSessionID = liveSessions.first?.id ?? sessions.first?.id }
        syncSplitPanes()
    }

    func clearOffline() { for id in offlineSessions.map(\.id) { delete(id) } }
    func markRead(_ ids: [UUID]) {
        for index in sessions.indices where sessions[index].unread && ids.contains(sessions[index].id) { sessions[index].unread = false }
    }
    func select(_ id: UUID) { activeSessionID = id; markRead([id]) }

    func refreshCommands(_ item: PairedSession) async throws {
        guard let rev = item.commandsRev, item.commandDirectory?.commandsRev != rev else { return }
        let full = try await item.client.commandDirectory()
        try Task.checkCancellation()
        guard screen == .chat, activeSessionID == item.id, full.id == item.snapshot.id, full.commandsRev == rev,
              let index = sessions.firstIndex(where: { $0.id == item.id && $0.client === item.client && $0.commandsRev == rev }) else { return }
        sessions[index].commandDirectory = full
    }

    func refreshDock(_ item: PairedSession) async throws {
        guard item.online, let rev = item.snapshot.dockRev, item.dockDetails?.dockRev != rev,
              item.snapshot.dockBlocks == nil && item.snapshot.dockFooter == nil else { return }
        let full = try await item.client.dockDetails()
        try Task.checkCancellation()
        guard full.id == item.snapshot.id else { throw LANFailure("会话已更换，请重新扫码。") }
        // A poll, reconnect or re-pair can finish while the detail request is in flight.
        guard let fullRev = full.dockRev, fullRev >= rev, let index = sessions.firstIndex(where: {
            $0.id == item.id && $0.online && $0.client === item.client && $0.snapshot.dockRev == rev
        }) else { return }
        // Measuring a narrow widget at 88 columns can reveal new counters on first open.
        if fullRev > rev, let summary = full.dockSummary {
            sessions[index].snapshot.dockRev = fullRev; sessions[index].snapshot.dockSummary = summary
        }
        sessions[index].dockDetails = full
    }

    func draft(for id: UUID) -> Binding<String> {
        Binding(get: { self.sessions.first { $0.id == id }?.draft ?? "" }, set: { text in
            if let index = self.sessions.firstIndex(where: { $0.id == id }) { self.sessions[index].draft = text }
        })
    }
    func stageCommand(_ name: String, for item: PairedSession, editArgs: Bool) -> Bool {
        guard screen == .chat, activeSessionID == item.id, let rev = item.commandsRev,
              !name.isEmpty, commandQuery("/" + name) != nil, let index = sessions.firstIndex(where: {
                  $0.id == item.id && $0.client === item.client && $0.commandsRev == rev && !$0.submitting && $0.draft == item.draft
              }) else { return false }
        sessions[index].draft = "/\(name)" + (editArgs ? " " : "")
        sessions[index].menuCommand = name
        return true
    }
    func toggleSegment(_ segment: String, in id: UUID) {
        guard let index = sessions.firstIndex(where: { $0.id == id }) else { return }
        if !sessions[index].expandedSegments.insert(segment).inserted { sessions[index].expandedSegments.remove(segment) }
    }
    func setDeliverMode(_ mode: DeliverMode, for id: UUID) {
        if let index = sessions.firstIndex(where: { $0.id == id }) { sessions[index].deliverMode = mode }
    }
    func selectModel(_ model: ModelItem, for item: PairedSession) async throws {
        func connectionIndex() -> Int? {
            sessions.firstIndex { $0.id == item.id && $0.client === item.client && $0.online && $0.snapshot.id == item.snapshot.id }
        }
        guard screen == .chat, activeSessionID == item.id, let index = connectionIndex(), !sessions[index].submitting,
              sessions[index].draft == item.draft, modelQuery(item.draft) != nil else { throw CancellationError() }
        sessions[index].submitting = true; sessions[index].notice = ""
        defer { if let index = connectionIndex() { sessions[index].submitting = false } }
        try await item.client.selectModel(model, for: item.snapshot.id)
        guard let index = connectionIndex() else { return }
        if sessions[index].draft == item.draft { sessions[index].draft = "" }
        sessions[index].notice = "已选择模型：\(model.reference)"
    }

    func submit(_ id: UUID, stop: Bool = false, picked: String? = nil) async {
        guard let index = sessions.firstIndex(where: { $0.id == id && $0.online && !$0.submitting }) else { return }
        let item = sessions[index], text = item.draft
        if let picked, text != "/\(picked)" { return } // A later edit must not be submitted by the menu tap.
        // The split composer opens the same picker; never send its command as a prompt.
        if !stop, modelQuery(text) != nil { select(id); screen = .chat; return }
        sessions[index].submitting = true; sessions[index].notice = ""
        do {
            let result: String
            if stop { try await item.client.abort(); result = "已请求停止本轮。" }
            else {
                let key = item.pending.flatMap { $0.text == text ? $0.id : nil } ?? UUID()
                sessions[index].pending = (text, key)
                let kind = try await item.client.send(text, id: key, to: item.snapshot, deliverAs: item.deliverMode, commandOnly: item.menuCommand != nil)
                result = kind == .command ? "命令已提交给 Pi。若需选择或确认，请在电脑上操作。" : "已交给电脑上的 Pi。"
            }
            guard let currentIndex = sessions.firstIndex(where: { $0.id == id && $0.online && $0.client === item.client }) else { return }
            if !stop {
                if sessions[currentIndex].draft == text { sessions[currentIndex].draft = "" }
                sessions[currentIndex].pending = nil
            }
            sessions[currentIndex].submitting = false; sessions[currentIndex].notice = result
        } catch {
            guard let currentIndex = sessions.firstIndex(where: { $0.id == id && $0.online && $0.client === item.client }) else { return }
            sessions[currentIndex].submitting = false; sessions[currentIndex].notice = "\(error.localizedDescription) 可核对会话后重试。"
        }
    }

    func poll(_ item: PairedSession) async {
        var tag = item.etag, previous = item.snapshot
        while !Task.isCancelled {
            do {
                let (next, newTag) = try await item.client.snapshot(tag: tag, previous: previous, watching: watchedDock == item.id)
                try Task.checkCancellation()
                guard let index = sessions.firstIndex(where: { $0.id == item.id && $0.online && $0.client === item.client }) else { return }
                if let next {
                    let old = sessions[index].snapshot
                    guard old.id == next.id else { throw LANFailure("原会话已更换，请重新扫码。") }
                    if !visibleIDs.contains(item.id) && (old.messages.last?.id != next.messages.last?.id || old.live != next.live) { sessions[index].unread = true }
                    previous = next
                    sessions[index].snapshot = next; sessions[index].etag = newTag
                }
                if !sessions[index].commandsValidated { sessions[index].commandsValidated = true }
                tag = newTag
            } catch {
                if !Task.isCancelled, sessions.contains(where: { $0.id == item.id && $0.client === item.client && $0.online }) {
                    disconnect(item.id, reason: error.localizedDescription, manual: false)
                }
                return
            }
            try? await Task.sleep(for: .seconds(1))
        }
    }

    private func syncSplitPanes() {
        let live = liveSessions.map(\.id)
        var ids = splitSessionIDs.filter(live.contains)
        for id in live where ids.count < 2 && !ids.contains(id) { ids.append(id) }
        splitSessionIDs = ids
    }
    func cycleSplitPane(_ pane: Int) {
        guard splitSessionIDs.count == 2 else { return }
        let choices = liveSessions.map(\.id).filter { $0 != splitSessionIDs[1 - pane] }
        if choices.count == 1 { splitSessionIDs.swapAt(0, 1) }
        else if let index = choices.firstIndex(of: splitSessionIDs[pane]) { splitSessionIDs[pane] = choices[(index + 1) % choices.count] }
    }
}
