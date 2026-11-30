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

struct QuestionDraft {
    var optionIndexes: Set<Int> = []
    var customSelected = false
    var text = ""
}
enum QuestionSubmissionStatus: String { case pending, accepted, rejected, closed, unknown }
struct QuestionSubmission {
    var requestID: String
    var status: QuestionSubmissionStatus
    var summary: String
    var code: String?
    var receiptChecked = false
}

struct PairedSession: Identifiable {
    let id = UUID()
    let index: Int
    var client: LANClient
    var expandedSegments: Set<String> = []
    var questionDrafts: [String: [Int: QuestionDraft]] = [:]
    var questionPages: [String: Int] = [:]
    var selectedQuestionnaireID: String?
    var questionSubmissions: [String: [QuestionSubmission]] = [:]
    var completedQuestionnaires: [String: Questionnaire] = [:]
    var snapshot: Snapshot {
        didSet {
            if snapshot.id != oldValue.id || snapshot.commandsRev != oldValue.commandsRev { commandDirectory = nil }
            guard snapshot.id == oldValue.id else {
                expandedSegments.removeAll(); questionDrafts.removeAll(); questionPages.removeAll()
                selectedQuestionnaireID = nil; questionSubmissions.removeAll(); completedQuestionnaires.removeAll(); return
            }
            let active = Set(snapshot.questionnaires ?? [])
            if snapshot.questionnairesRev == nil {
                for questionnaire in oldValue.questionnaires ?? [] {
                    completedQuestionnaires[questionnaire.id] = Questionnaire(toolCallId: questionnaire.toolCallId,
                        questions: questionnaire.questions, readOnlyReason: "当前扩展不支持问卷同步，无法确认状态。")
                }
            } else {
                for questionnaire in oldValue.questionnaires ?? [] where !active.contains(questionnaire) {
                    completedQuestionnaires[questionnaire.id] = questionnaire
                    if questionSubmissions[questionnaire.id] == nil {
                        questionSubmissions[questionnaire.id] = [QuestionSubmission(requestID: "", status: .closed, summary: "", code: nil)]
                    } else if let last = questionSubmissions[questionnaire.id]?.indices.last {
                        if questionSubmissions[questionnaire.id]?[last].status == .pending {
                            questionSubmissions[questionnaire.id]?[last].status = .unknown
                            questionSubmissions[questionnaire.id]?[last].receiptChecked = false
                        } else if questionSubmissions[questionnaire.id]?[last].status != .accepted && questionSubmissions[questionnaire.id]?[last].status != .unknown {
                            questionSubmissions[questionnaire.id]?[last].status = .closed
                        }
                    }
                }
                for questionnaire in active { completedQuestionnaires.removeValue(forKey: questionnaire.id) }
            }
            while completedQuestionnaires.count > 8, let key = completedQuestionnaires.keys.first { completedQuestionnaires.removeValue(forKey: key) }
            if selectedQuestionnaireID == nil || !visibleQuestionnaires.contains(where: { $0.id == selectedQuestionnaireID }) {
                selectedQuestionnaireID = visibleQuestionnaires.first?.id
            }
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
    var visibleQuestionnaires: [Questionnaire] {
        let active = snapshot.questionnaires ?? []
        return active + completedQuestionnaires.values.filter { question in
            !active.contains(where: { $0.id == question.id })
        }.sorted { $0.id < $1.id }
    }
    var selectedQuestionnaire: Questionnaire? {
        visibleQuestionnaires.first(where: { $0.id == selectedQuestionnaireID }) ?? visibleQuestionnaires.first
    }

    mutating func markQuestionReceiptsUnknown() {
        for key in questionSubmissions.keys {
            guard let last = questionSubmissions[key]?.indices.last, questionSubmissions[key]?[last].status == .pending else { continue }
            questionSubmissions[key]?[last].status = .unknown
            questionSubmissions[key]?[last].receiptChecked = false
        }
    }
    mutating func interruptConnection() {
        commandDirectory = nil; commandsValidated = false
        client.close()
        if online && submitting { notice = "连接已切换，上一操作可能已送达。请核对对话后再重试。" }
        markQuestionReceiptsUnknown()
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
        // The authenticated session ID, not its transient IP, identifies this Pi session.
        if let index = sessions.firstIndex(where: { $0.client.pair == client.pair || $0.snapshot.id == value.id }) {
            sessions[index].markQuestionReceiptsUnknown()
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
            await refreshQuestionReceipts(for: id)
            guard let latestIndex = sessions.firstIndex(where: { $0.id == id && $0.client === client && $0.online }) else { return }
            if !quiet { sessions[latestIndex].notice = "已重新连接。" }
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
    func selectQuestionnaire(_ questionnaire: String, for id: UUID) {
        guard let index = sessions.firstIndex(where: { $0.id == id && $0.visibleQuestionnaires.contains(where: { $0.id == questionnaire }) }) else { return }
        sessions[index].selectedQuestionnaireID = questionnaire
    }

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

    func questionDraft(for id: UUID, questionnaire: String, index: Int) -> QuestionDraft {
        sessions.first(where: { $0.id == id })?.questionDrafts[questionnaire]?[index] ?? QuestionDraft()
    }
    func setQuestionDraft(_ draft: QuestionDraft, for id: UUID, questionnaire: String, index: Int) {
        guard let session = sessions.firstIndex(where: { $0.id == id }) else { return }
        sessions[session].questionDrafts[questionnaire, default: [:]][index] = draft
    }
    func questionPage(for id: UUID, questionnaire: String) -> Int {
        sessions.first(where: { $0.id == id })?.questionPages[questionnaire] ?? 0
    }
    func setQuestionPage(_ page: Int, for id: UUID, questionnaire: String) {
        guard let session = sessions.firstIndex(where: { $0.id == id }) else { return }
        sessions[session].questionPages[questionnaire] = page
    }
    func refreshQuestionReceipts(for id: UUID) async {
        guard let session = sessions.first(where: { $0.id == id }) else { return }
        let pending = session.questionSubmissions.flatMap { key, attempts in
            attempts.filter { $0.status == .unknown || $0.status == .pending }.map { (key, $0.requestID) }
        }
        for (key, requestID) in pending { await refreshQuestionReceipt(for: id, questionnaire: key, requestID: requestID) }
    }
    func refreshQuestionReceipt(for id: UUID, questionnaire: String, requestID: String? = nil) async {
        guard let sessionIndex = sessions.firstIndex(where: { $0.id == id }),
              let attempts = sessions[sessionIndex].questionSubmissions[questionnaire],
              let submission = requestID.flatMap({ id in attempts.first(where: { $0.requestID == id }) }) ?? attempts.last(where: { $0.status == .unknown || $0.status == .pending }),
              submission.status == .unknown || submission.status == .pending else { return }
        let client = sessions[sessionIndex].client, sessionID = sessions[sessionIndex].snapshot.id
        do {
            let receipt = try await client.questionReceipt(submission.requestID)
            guard let index = sessions.firstIndex(where: { $0.id == id && $0.client === client && $0.snapshot.id == sessionID }),
                  receipt.requestId == submission.requestID,
                  let attempt = sessions[index].questionSubmissions[questionnaire]?.firstIndex(where: { $0.requestID == receipt.requestId }) else { return }
            let status = QuestionSubmissionStatus(rawValue: receipt.status) ?? .unknown
            sessions[index].questionSubmissions[questionnaire]?[attempt].status = status
            sessions[index].questionSubmissions[questionnaire]?[attempt].code = receipt.code
            sessions[index].questionSubmissions[questionnaire]?[attempt].receiptChecked = true
        } catch { }
    }
    func submitQuestion(_ questionnaireID: String, for id: UUID) async {
        guard let index = sessions.firstIndex(where: { $0.id == id && $0.online }),
              let questionnaire = sessions[index].snapshot.questionnaires?.first(where: { $0.id == questionnaireID }),
              questionnaire.readOnlyReason == nil, sessions[index].snapshot.questionnairesRev != nil else { return }
        let prior = sessions[index].questionSubmissions[questionnaireID] ?? []
        guard !prior.contains(where: { $0.status == .accepted }),
              prior.last?.status != .pending,
              prior.last?.status != .unknown || prior.last?.receiptChecked == true else { return }
        let item = sessions[index], client = item.client, sessionID = item.snapshot.id
        var answers: [QuestionAnswerEntry] = [], summaries: [String] = []
        for (questionIndex, question) in questionnaire.questions.enumerated() {
            let draft = questionDraft(for: id, questionnaire: questionnaireID, index: questionIndex)
            let text = draft.customSelected ? draft.text.trimmingCharacters(in: .whitespacesAndNewlines) : ""
            guard !draft.optionIndexes.isEmpty || !text.isEmpty else { return }
            answers.append(QuestionAnswerEntry(questionIndex: questionIndex,
                optionIndexes: draft.optionIndexes.isEmpty ? nil : draft.optionIndexes.sorted(), text: text.isEmpty ? nil : text))
            let labels = draft.optionIndexes.sorted().compactMap { question.options.indices.contains($0) ? question.options[$0].label : nil }
            summaries.append(([labels.joined(separator: "、"), text].filter { !$0.isEmpty }).joined(separator: "；"))
        }
        let requestID = UUID().uuidString.lowercased()
        var attempts = prior
        attempts.append(QuestionSubmission(requestID: requestID, status: .pending,
                                           summary: summaries.joined(separator: " / "), code: nil))
        sessions[index].questionSubmissions[questionnaireID] = Array(attempts.suffix(8))
        let attemptIndex = sessions[index].questionSubmissions[questionnaireID]!.count - 1
        do {
            let receipt = try await client.answerQuestion(questionnaire, requestID: requestID, answers: answers, sessionID: sessionID)
            guard let current = sessions.firstIndex(where: { $0.id == id && $0.client === client && $0.snapshot.id == sessionID }),
                  receipt.requestId == requestID else { return }
            let status = QuestionSubmissionStatus(rawValue: receipt.status) ?? .unknown
            sessions[current].questionSubmissions[questionnaireID]?[attemptIndex].status = status
            sessions[current].questionSubmissions[questionnaireID]?[attemptIndex].code = receipt.code
            sessions[current].questionSubmissions[questionnaireID]?[attemptIndex].receiptChecked = status != .unknown
            if sessions[current].snapshot.questionnaires?.contains(where: { $0.id == questionnaireID }) != true {
                sessions[current].completedQuestionnaires[questionnaireID] = questionnaire
            }
        } catch {
            guard let current = sessions.firstIndex(where: { $0.id == id && $0.client === client && $0.snapshot.id == sessionID }) else { return }
            let snapshot = sessions[current].snapshot
            let ended = snapshot.questionnairesRev != nil && snapshot.questionnaires?.contains(where: { $0.id == questionnaireID }) != true
            sessions[current].questionSubmissions[questionnaireID]?[attemptIndex].status = ended ? .closed : .unknown
        }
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
        await refreshQuestionReceipts(for: item.id)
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
