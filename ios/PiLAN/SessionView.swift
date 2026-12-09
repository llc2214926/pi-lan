import SwiftUI
import UIKit

struct SessionView: View {
    let item: PairedSession
    @EnvironmentObject private var store: SessionStore
    @ViewState private var history: Snapshot?
    @ViewState private var historyRequest: HistoryRequest?
    private enum HistoryDirection: Equatable { case older, newer }
    private struct HistoryRequest: Equatable {
        let cursor: String?
        let direction: HistoryDirection
        let id = UUID()
    }
    @ViewState private var historyNavigation = HistoryPageTrail()
    private var loading: Bool { historyRequest != nil }
    @ViewState private var notice = ""
    @ViewState private var catalogNotice = ""
    @ViewState private var submitRevision = 0
    @ViewState private var dockOpen = false
    @ViewState private var dockError = ""
    @ViewState private var dockAttempt = 0
    @Environment(\.scenePhase) private var phase
    @ViewState private var collapsedBlocks: Set<String> = []
    @FocusState private var draftFocused: Bool
    @ScaledMetric(relativeTo: .subheadline) private var actionHeight = Chip.defaultHeight
    @ViewState private var showBroadcast = false
    @ViewState private var followOutput = true
    @ViewState private var previousTop: CGFloat?
    @ViewState private var dragStartTop: CGFloat?
    @ViewState private var didTranscriptMove = false
    @ViewState private var transcriptLaidOut = false
    @ViewState private var isTranscriptDrag = false

    private var theme: TUITheme { store.theme }
    private var page: Snapshot { history ?? item.snapshot }
    private var draft: Binding<String> { store.draft(for: item.id) }
    private var visibleNotice: String {
        [notice, catalogNotice, item.notice].first { !$0.isEmpty } ?? ""
    }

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
            if history == nil && !item.visibleQuestionnaires.isEmpty { questionnairePanel }
            tuiDock.id(ObjectIdentifier(item.client))
            HStack(spacing: 7) {
                Text(history != nil ? "历史消息" : status).accessibilityIdentifier("status")
                Rectangle().fill(theme.border).frame(height: 1)
                if !item.online {
                    Chip(item.submitting ? "重连中…" : "↻ 重连", theme.green) {
                        Task { await store.reconnect(item.id) }
                    }.disabled(item.submitting)
                } else if item.busy { Text("可插话或停止") }
                else { Text("自动同步").foregroundStyle(theme.dim) }
                if history != nil {
                    if let cursor = historyNavigation.newerCursor {
                        Chip(loading ? "正在读取…" : "↓ 较新 40 条", theme.muted) {
                            historyRequest = HistoryRequest(cursor: cursor, direction: .newer)
                        }.disabled(loading || !item.online).accessibilityIdentifier("loadNewer")
                    }
                    Chip("返回最新", theme.accent) {
                        historyRequest = nil; historyNavigation.reset(); followOutput = true; history = nil; notice = ""
                    }.accessibilityIdentifier("returnLatest")
                }
            }.font(.system(size: 11, design: .monospaced)).foregroundStyle(item.color(theme))
                .padding(.horizontal, 12).padding(.vertical, 4).background(theme.bgDeep)
            if !visibleNotice.isEmpty {
                Text(visibleNotice).font(.caption).foregroundStyle(theme.muted).padding(.horizontal)
            }
            if history == nil { composer }
        }.sheet(isPresented: $showBroadcast) { BroadcastForm(store: store) }
            .task(id: historyRequest) {
                guard let request = historyRequest else { return }
                await load(request)
            }
            .onChange(of: ObjectIdentifier(item.client)) { _, _ in
                historyRequest = nil; historyNavigation.reset(); history = nil; notice = ""
            }
            .onChange(of: phase) { _, phase in if phase != .active { historyRequest = nil } }
            .onDisappear { historyRequest = nil }
    }
    private var tuiDock: some View {
        Group {
            if history == nil, item.online, let summary = item.snapshot.dockSummary?.chips, !summary.isEmpty {
                let rev = item.snapshot.dockRev
                let details = item.dockDetails?.dockRev == rev ? item.dockDetails : nil
                let blocks = details?.dockBlocks ?? item.snapshot.dockBlocks
                let footer = details?.dockFooter ?? item.snapshot.dockFooter
                VStack(spacing: 0) {
                    Button { dockOpen.toggle() } label: {
                        HStack(spacing: 6) {
                            Text(dockOpen ? "▾" : "▸").foregroundStyle(theme.accent).bold()
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 5) {
                                    ForEach(Array(summary.enumerated()), id: \.offset) { _, chip in
                                        let tone = theme.color(for: chip.cls)
                                        Text(chip.text).font(.system(size: 10, design: .monospaced))
                                            .foregroundStyle(tone ?? theme.muted)
                                            .padding(.horizontal, 6).padding(.vertical, 2)
                                            .panel((tone ?? theme.surface).opacity(tone == nil ? 1 : 0.13), (tone ?? theme.border).opacity(tone == nil ? 1 : 0.42))
                                    }
                                }
                            }
                            Text("r\(rev ?? 0) · \(dockOpen ? "收起" : "展开")").font(.system(size: 9.5, design: .monospaced)).foregroundStyle(theme.dim)
                        }.padding(.horizontal, 10).padding(.vertical, 2).frame(minHeight: 28)
                            .contentShape(Rectangle()).background(theme.accent.opacity(0.06))
                    }.buttonStyle(.plain).accessibilityIdentifier("dockToggle")
                    if dockOpen {
                        ScrollView {
                            VStack(spacing: 6) {
                                if blocks == nil && footer == nil {
                                    if !dockError.isEmpty { Button("\(dockError) · 重试") { dockAttempt += 1 } }
                                    else { Text(rev == nil ? "暂无状态详情" : "正在读取状态…").foregroundStyle(theme.muted) }
                                }
                                ForEach(blocks ?? [], id: \.key) { blk in
                                    let collapsed = collapsedBlocks.contains(blk.key)
                                    VStack(spacing: 0) {
                                        Button {
                                            if collapsed { collapsedBlocks.remove(blk.key) } else { collapsedBlocks.insert(blk.key) }
                                        } label: {
                                            HStack {
                                                Text(collapsed ? "▸" : "▾").foregroundStyle(theme.accent)
                                                Text(blk.title).bold().lineLimit(1)
                                                Spacer(minLength: 4)
                                                if let meta = blk.meta { Text(meta).font(.system(size: 9.5)).foregroundStyle(theme.muted) }
                                            }.font(.system(size: 10.5, design: .monospaced)).padding(.horizontal, 8).padding(.vertical, 5)
                                                .contentShape(Rectangle()).background(theme.surface2)
                                        }.buttonStyle(.plain).accessibilityIdentifier("dockBlock-\(blk.key)")
                                        if !collapsed, let lines = blk.lines, !lines.isEmpty {
                                            VStack(alignment: .leading, spacing: 2) {
                                                ForEach(Array(lines.enumerated()), id: \.offset) { _, ln in
                                                    Text(verbatim: ln.text).foregroundStyle(theme.color(for: ln.cls) ?? theme.muted)
                                                }
                                            }.font(.system(size: 10, design: .monospaced)).padding(.horizontal, 8).padding(.vertical, 5)
                                                .frame(maxWidth: .infinity, alignment: .leading)
                                        }
                                    }.panel(theme.surface, theme.border)
                                }
                                if let footer, !footer.isEmpty {
                                    Text(verbatim: footer.joined(separator: " · "))
                                        .font(.system(size: 9.8, design: .monospaced)).foregroundStyle(theme.muted)
                                        .padding(.horizontal, 8).padding(.vertical, 5).frame(maxWidth: .infinity, alignment: .leading)
                                        .panel(theme.bg, theme.border)
                                }
                            }.padding(.horizontal, 10).padding(.vertical, 6)
                        }.frame(maxHeight: 224).background(theme.bgDeep)
                            .onAppear { store.watchedDock = item.id }
                            .onDisappear { if store.watchedDock == item.id { store.watchedDock = nil } }
                            .task(id: phase == .active ? [rev ?? -1, dockAttempt] : []) {
                                guard phase == .active else { return }
                                dockError = ""
                                do { try await store.refreshDock(item) }
                                catch { if !Task.isCancelled { dockError = error.localizedDescription } }
                            }
                    }
                }.background(theme.bgDeep).overlay(alignment: .top) { Rectangle().fill(theme.border).frame(height: 1) }
            }
        }
    }

    private var status: String {
        if !item.online { return item.submitting ? "⠋ 正在恢复连接" : "未连接" }
        if item.failed { return "Pi 出错" }
        return item.busy ? "⠋ Pi 正在运行" : "Pi 空闲"
    }

    private var transcript: some View {
        ScrollViewReader { scroll in
            GeometryReader { viewport in
                let queuedInputs = history == nil && item.online ? (item.snapshot.queuedInputs ?? []) : []
                let queuedInputIDs = queuedInputs.map(\.id).joined(separator: ",")
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        LazyVStack(alignment: .leading, spacing: 6) {
                            if let cursor = page.before, item.online {
                                HStack {
                                    Rectangle().fill(theme.border).frame(height: 1)
                                    Chip(loading ? "正在读取…" : "↑ 查看更早 40 条消息", theme.muted) {
                                        historyRequest = HistoryRequest(cursor: cursor, direction: .older)
                                    }.disabled(loading).accessibilityIdentifier("loadOlder")
                                    Rectangle().fill(theme.border).frame(height: 1)
                                }
                            }
                            if page.messages.isEmpty, page.live == nil, (page.activeTools ?? []).isEmpty, queuedInputs.isEmpty {
                                Text("暂无消息").foregroundStyle(theme.dim)
                            }
                            ForEach(page.messages) { message($0) }
                            if history == nil && item.online {
                                ForEach(page.activeTools ?? []) { message($0) }
                                if let live = page.live { message(live, streaming: true) }
                            }
                            ForEach(queuedInputs) { queuedInput($0) }
                        }.padding(.horizontal, 12).padding(.vertical, 8).frame(maxWidth: .infinity, alignment: .leading)
                            .onGeometryChange(for: CGRect.self) { proxy in
                                proxy.frame(in: .named("transcript"))
                            } action: { frame in
                                if !transcriptLaidOut {
                                    transcriptLaidOut = true; followOutput = true
                                    DispatchQueue.main.async { scroll.scrollTo("bottom", anchor: .bottom) }
                                } else if frame.maxY <= viewport.size.height + 12 { followOutput = true }
                                else if isTranscriptDrag, let dragStartTop, abs(frame.minY - dragStartTop) > 1 {
                                    didTranscriptMove = true; followOutput = false
                                }
                                previousTop = frame.minY
                            }
                        Color.clear.frame(height: 1).id("bottom")
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }.coordinateSpace(name: "transcript")
                    .simultaneousGesture(DragGesture(minimumDistance: 8).onChanged { _ in
                        if !isTranscriptDrag { dragStartTop = previousTop; didTranscriptMove = false }
                        isTranscriptDrag = true
                    }.onEnded { _ in
                        isTranscriptDrag = false
                        if !didTranscriptMove { followOutput = true }
                        dragStartTop = nil
                    })
                    .onChange(of: [
                        page.messages.last?.id, page.live?.text, page.activeTools?.last?.id, queuedInputIDs,
                    ], initial: true) { _, _ in
                        if history == nil && followOutput { scroll.scrollTo("bottom", anchor: .bottom) }
                    }
                    .overlay(alignment: .bottomTrailing) {
                        if history == nil && !followOutput {
                            Chip("↓ 回到最新", theme.accent) { followOutput = true; scroll.scrollTo("bottom", anchor: .bottom) }
                                .padding(6).accessibilityIdentifier("followLatest")
                        }
                    }
            }
        }
    }
    private var questionnairePanel: some View {
        VStack(spacing: 6) {
            if item.visibleQuestionnaires.count > 1 {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(item.visibleQuestionnaires) { questionnaire in
                            let selected = item.selectedQuestionnaireID == questionnaire.id
                            Button { store.selectQuestionnaire(questionnaire.id, for: item.id) } label: {
                                Text(questionnaire.headerLabel).font(.caption.monospaced()).lineLimit(1)
                                    .padding(.horizontal, 9).frame(minHeight: 36)
                                    .foregroundStyle(selected ? theme.accent : theme.muted)
                                    .background(selected ? theme.accentDim : theme.surface2)
                            }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
                        }
                    }.padding(.horizontal, 12)
                }
            }
            if let questionnaire = item.selectedQuestionnaire {
                ScrollView {
                    QuestionnaireCard(item: item, questionnaire: questionnaire, store: store, theme: theme)
                }.scrollBounceBehavior(.basedOnSize).accessibilityIdentifier("questionBody")
                    .id(store.questionPage(for: item.id, questionnaire: questionnaire.id)).id(questionnaire.id)
            }
        }.frame(maxHeight: 370).background(theme.surface)
    }

    @MainActor private func load(_ request: HistoryRequest) async {
        let client = item.client
        defer { if historyRequest?.id == request.id { historyRequest = nil } }
        do {
            let (next, _) = try await client.snapshot(before: request.cursor)
            try Task.checkCancellation()
            guard historyRequest?.id == request.id,
                  let current = store.sessions.first(where: { $0.id == item.id && $0.client === client && $0.online }) else { return }
            guard let next, next.sameSession(as: current.snapshot) else { throw LANFailure("会话已更换，请返回最新消息。") }
            if request.direction == .older {
                guard let cursor = request.cursor else { return }
                historyNavigation.loadedOlder(cursor: cursor)
            } else { historyNavigation.loadedNewer() }
            history = next; notice = ""
        } catch {
            guard !Task.isCancelled, historyRequest?.id == request.id,
                  store.sessions.contains(where: { $0.id == item.id && $0.client === client && $0.online }) else { return }
            notice = error.localizedDescription
        }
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
                    let fresh = item.draft.isEmpty
                    if item.commandsRev != nil {
                        Chip("/ 命令建议", theme.accent) {
                            if fresh { draft.wrappedValue = "/" }
                            draftFocused = true
                        }.disabled(!fresh && commandQuery(item.draft) == nil)
                            .keepsDraftFocus().accessibilityIdentifier("slashSuggestions")
                    }
                    Chip("继续", theme.muted) {
                        draft.wrappedValue = fresh ? "继续" : "\(item.draft) 继续"
                    }
                }
            }
            HStack(alignment: .bottom, spacing: 7) {
                HStack(alignment: .center, spacing: 7) {
                    Image(systemName: "chevron.right").font(.caption.weight(.bold))
                        .foregroundStyle(theme.accent).accessibilityHidden(true)
                    TextField("发给 \(item.name)…", text: draft, axis: .vertical)
                        .lineLimit(1...5).focused($draftFocused).disabled(!item.online).accessibilityIdentifier("draft")
                }.padding(.vertical, 8)
                HStack(spacing: 7) {
                    if item.busy {
                        Chip("■ 停止", theme.red, height: actionHeight) { submit(stop: true) }.disabled(item.submitting)
                            .accessibilityLabel("停止本轮").accessibilityIdentifier("abort")
                    }
                    draftAction
                }.padding(.vertical, 4)
            }.padding(.horizontal, 8).panel(theme.bg, theme.borderStrong)
                .overlay(alignment: .top) {
                    commandPopup.alignmentGuide(.top) { $0[.bottom] + 3 }
                }.zIndex(1)
        }.padding(.horizontal, 12).padding(.vertical, 8).background(theme.surface)
            .task(id: catalogRequest) {
                guard catalogRequest.revision != nil else { catalogNotice = ""; return }
                let requestRevision = submitRevision
                catalogNotice = ""
                do { try await store.refreshCommands(item); catalogNotice = "" }
                catch {
                    if !Task.isCancelled && requestRevision == submitRevision {
                        catalogNotice = "暂时无法读取命令建议，可重新输入 / 重试。"
                    }
                }
            }
    }

    @ViewBuilder private var draftAction: some View {
        let choosing = modelQuery(item.draft) != nil
        let empty = item.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let disabled = item.submitting || (!choosing && (!item.online || empty))
        let button = Button {
            if choosing { draft.wrappedValue = ""; notice = ""; catalogNotice = "" }
            else { submit(stop: false) }
        } label: {
            Text(choosing ? "取消" : "发送").font(.subheadline.weight(.semibold)).lineLimit(1)
                .padding(.horizontal, 8).frame(minWidth: 72, minHeight: actionHeight)
                .foregroundStyle(choosing ? theme.accent : theme.bg)
                .panel(choosing ? theme.accentDim : theme.accent, theme.accent).contentShape(Rectangle())
        }.buttonStyle(.plain).disabled(disabled).opacity(disabled ? 0.45 : 1)
        if choosing {
            button.keepsDraftFocus()
                .accessibilityLabel("取消选择模型")
                .accessibilityIdentifier("cancelModel")
        } else {
            button.accessibilityValue(item.submitting ? (item.online ? "操作提交中，请稍候" : "正在恢复连接，请稍候") : "")
                .accessibilityIdentifier("send")
        }
    }

    private struct CatalogRequest: Equatable { let client: ObjectIdentifier; let revision: Int? }
    private var catalogRequest: CatalogRequest {
        let needs = phase == .active && modelQuery(item.draft) == nil && commandQuery(item.draft) != nil && item.commandDirectory?.commandsRev != item.commandsRev
        return CatalogRequest(client: ObjectIdentifier(item.client), revision: needs ? item.commandsRev : nil)
    }

    @ViewBuilder private var commandPopup: some View {
        if let query = modelQuery(item.draft) {
            if phase == .active, item.online, item.commandsValidated {
                if item.snapshot.modelPicker != nil {
                    ModelPopup(item: item, query: query, theme: theme) { model in
                        notice = ""
                        try await store.selectModel(model, for: item)
                    }.id(ObjectIdentifier(item.client))
                } else {
                    Text("电脑扩展不支持模型选择，请更新扩展后重新配对。")
                        .font(.caption).padding(8).frame(maxWidth: .infinity).panel(theme.surface, theme.border)
                }
            }
        } else if let rev = item.commandsRev {
            if let query = commandQuery(item.draft), let directory = item.commandDirectory, directory.commandsRev == rev {
                let matches = CommandMatcher.matches(directory.commands, query: query)
                if !matches.isEmpty {
                    CommandPopup(items: matches, mirror: nil, theme: theme, pick: pickCommand).id(item.draft)
                }
            } else if item.draft.isEmpty, let menu = item.snapshot.commandMenu, menu.valid {
                CommandPopup(items: menu.items, mirror: menu, theme: theme, pick: pickCommand)
            }
        }
    }

    private func pickCommand(_ cmd: CommandItem, fill: Bool) {
        let editArgs = fill || cmd.name == "model"
        guard store.stageCommand(cmd.name, for: item, editArgs: editArgs) else { return }
        if editArgs { draftFocused = true } else { submit(stop: false, picked: cmd.name) }
    }
    private func submit(stop: Bool, picked: String? = nil) {
        submitRevision &+= 1; notice = ""; catalogNotice = ""; draftFocused = false
        Task { await store.submit(item.id, stop: stop, picked: picked) }
    }
}

private extension Questionnaire {
    var headerLabel: String { questions.first?.header ?? "问卷" }
}

private struct QuestionnaireCard: View {
    let item: PairedSession
    let questionnaire: Questionnaire
    @ObservedObject var store: SessionStore
    let theme: TUITheme

    private var active: Bool { item.snapshot.questionnaires?.contains(where: { $0.id == questionnaire.id }) == true }
    private var submission: QuestionSubmission? {
        let attempts = item.questionSubmissions[questionnaire.id] ?? []
        return attempts.last(where: { $0.status == .accepted }) ?? attempts.last
    }
    private var status: QuestionSubmissionStatus? { submission?.status }
    private var receiptCapacityReached: Bool {
        item.unresolvedQuestionAttemptCount(for: questionnaire.id) >= PairedSession.maxUnresolvedQuestionAttempts
    }
    private var page: Int { min(store.questionPage(for: item.id, questionnaire: questionnaire.id), max(0, questionnaire.questions.count - 1)) }
    private var question: Question? { questionnaire.questions.indices.contains(page) ? questionnaire.questions[page] : nil }
    private var draft: QuestionDraft { store.questionDraft(for: item.id, questionnaire: questionnaire.id, index: page) }
    private var canEdit: Bool {
        active && item.online && questionnaire.readOnlyReason == nil && submission?.code != "unsupported_host" && submission?.code != "expired" &&
            status != .pending && status != .accepted && status != .closed
    }
    private var complete: Bool {
        questionnaire.questions.indices.allSatisfy { index in
            let answer = store.questionDraft(for: item.id, questionnaire: questionnaire.id, index: index)
            return !answer.optionIndexes.isEmpty || answer.customSelected && !answer.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Image(systemName: "questionmark.circle").foregroundStyle(theme.accent).accessibilityHidden(true)
                Text(question?.header ?? questionnaire.headerLabel).font(.subheadline.weight(.semibold))
                Spacer()
                if !questionnaire.questions.isEmpty { Text("\(page + 1) / \(questionnaire.questions.count)").font(.caption.monospaced()).foregroundStyle(theme.muted) }
            }
            if let reason = questionnaire.readOnlyReason {
                Text(reason).font(.caption).foregroundStyle(theme.yellow)
            }
            if !item.online {
                Text("连接中断，问卷仅可查看。重连后先核对结果，不会自动重发。").font(.caption).foregroundStyle(theme.yellow)
            }
            switch status {
            case .accepted:
                Text("已提交 · \(submission?.summary ?? "")").font(.caption).foregroundStyle(theme.green).accessibilityLabel("已提交，\(submission?.summary ?? "")")
            case .closed:
                Text("问卷已结束").font(.caption).foregroundStyle(theme.muted)
            case .pending:
                HStack {
                    Text("正在提交…").font(.caption).foregroundStyle(theme.yellow)
                    Spacer()
                    if submission?.receiptChecked == true {
                        Button("查询结果") { Task { await store.refreshQuestionReceipt(for: item.id, questionnaire: questionnaire.id, force: true) } }
                            .disabled(!item.online).frame(minHeight: 44)
                    }
                }
            case .unknown:
                HStack {
                    Text(submission?.code == "expired" ? "回执已过期，请核对电脑上的结果" : active ? (submission?.receiptChecked == true ? "结果未知" : "未确认是否送达") : "问卷已结束，答复结果未确认")
                        .font(.caption).foregroundStyle(theme.yellow)
                    if submission?.code != "expired" {
                        Button(active ? (submission?.receiptChecked == true ? "再查回执" : "查询结果") : "查询回执") {
                            Task { await store.refreshQuestionReceipt(for: item.id, questionnaire: questionnaire.id, force: true) }
                        }.disabled(!item.online).frame(minHeight: 44)
                    }
                }
            case .rejected:
                Text(submission?.rejection ?? receiptMessage(submission?.code)).font(.caption).foregroundStyle(theme.red)
            case nil: EmptyView()
            }
            if receiptCapacityReached {
                Text("有多条问卷回执仍待确认。为避免重复提交，请先查询结果或核对电脑上的答复。")
                    .font(.caption).foregroundStyle(theme.yellow)
            }
            if let question, canEdit {
                Text(verbatim: question.question).font(.callout.weight(.medium)).fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                VStack(spacing: 0) {
                    ForEach(Array(question.options.enumerated()), id: \.offset) { index, option in
                        optionRow(option, index: index, selected: draft.optionIndexes.contains(index))
                        if index < question.options.count - 1 { Divider().overlay(theme.border).padding(.leading, 38) }
                    }
                    Button { chooseCustom(question) } label: {
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: draft.customSelected ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(draft.customSelected ? theme.accent : theme.muted).frame(width: 22)
                            Text("自定义回答").frame(maxWidth: .infinity, alignment: .leading)
                        }.padding(.horizontal, 8).frame(minHeight: 44).contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityLabel("自定义回答")
                        .accessibilityIdentifier("questionnaireCustom")
                        .accessibilityAddTraits(draft.customSelected ? .isSelected : [])
                    if draft.customSelected {
                        TextField("填写回答", text: customTextBinding, axis: .vertical)
                            .lineLimit(2...5).padding(9).background(theme.bg).accessibilityLabel("自定义回答内容")
                            .accessibilityIdentifier("questionnaireCustomAnswer").keepsDraftFocus()
                    }
                }.background(theme.surface2.opacity(0.55))
            } else if let question {
                Text(verbatim: question.question).font(.callout).fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                ForEach(Array(question.options.enumerated()), id: \.offset) { _, option in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: option.label).fontWeight(.semibold)
                        Text(verbatim: option.description).font(.caption).foregroundStyle(theme.muted)
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(8).panel(theme.surface2, theme.border)
                }
            }
            if question != nil && (canEdit || questionnaire.questions.count > 1) {
                HStack(spacing: 8) {
                    Button("‹ 上题") { store.setQuestionPage(max(0, page - 1), for: item.id, questionnaire: questionnaire.id) }
                        .disabled(page == 0).frame(minHeight: 44).accessibilityIdentifier("previousQuestion")
                    Spacer()
                    if page + 1 < questionnaire.questions.count {
                        Button("下一题 ›") { store.setQuestionPage(page + 1, for: item.id, questionnaire: questionnaire.id) }
                            .frame(minHeight: 44).accessibilityIdentifier("nextQuestion")
                    } else if canEdit {
                        Button { Task { await store.submitQuestion(questionnaire.id, for: item.id) } } label: {
                            Label(status == .unknown && submission?.receiptChecked == true ? "使用新请求重试" : "提交选择", systemImage: "arrow.up.circle.fill")
                                .frame(minHeight: 44).padding(.horizontal, 10).foregroundStyle(theme.bg).background(theme.accent)
                        }.buttonStyle(.plain).disabled(!complete || !item.online || receiptCapacityReached || status == .unknown && submission?.canRetry() != true)
                            .accessibilityIdentifier("submitQuestion-\(item.index)")
                    }
                }.font(.subheadline.weight(.semibold))
                if canEdit && questionnaire.questions.count > 1 {
                    Text(complete ? "所有题目已完成" : "请完成所有题目后提交").font(.caption).foregroundStyle(theme.muted)
                }
            }
        }.font(.system(.body, design: .monospaced)).padding(10)
            .frame(maxWidth: .infinity, alignment: .leading).panel(theme.bgDeep, theme.borderStrong)
            .task(id: status == .unknown ? submission?.requestID : nil) {
                guard status == .unknown, item.online else { return }
                await store.refreshQuestionReceipt(for: item.id, questionnaire: questionnaire.id)
            }
    }

    private var customTextBinding: Binding<String> {
        Binding(get: { draft.text }, set: { value in
            var next = draft; next.text = value
            store.setQuestionDraft(next, for: item.id, questionnaire: questionnaire.id, index: page)
        })
    }

    private func chooseCustom(_ question: Question) {
        var next = draft
        next.customSelected.toggle()
        if !question.multiSelect { next.optionIndexes.removeAll() }
        store.setQuestionDraft(next, for: item.id, questionnaire: questionnaire.id, index: page)
    }

    private func optionRow(_ option: QuestionOption, index: Int, selected: Bool) -> some View {
        Button {
            var next = draft
            if question?.multiSelect == true {
                if !next.optionIndexes.insert(index).inserted { next.optionIndexes.remove(index) }
            } else {
                next.optionIndexes = [index]; next.customSelected = false
            }
            store.setQuestionDraft(next, for: item.id, questionnaire: questionnaire.id, index: page)
        } label: {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: question?.multiSelect == true
                      ? (selected ? "checkmark.square.fill" : "square")
                      : (selected ? "checkmark.circle.fill" : "circle"))
                    .foregroundStyle(selected ? theme.accent : theme.muted).frame(width: 22).padding(.top, 2)
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: option.label).font(.subheadline.weight(.semibold))
                    Text(verbatim: option.description).font(.caption).foregroundStyle(theme.muted).fixedSize(horizontal: false, vertical: true)
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.padding(8).frame(minHeight: 48).contentShape(Rectangle())
                .background(selected ? theme.accentDim : .clear)
        }.buttonStyle(.plain).accessibilityElement(children: .ignore)
            .accessibilityLabel("\(option.label). \(option.description)")
            .accessibilityValue(selected ? "已选择" : "未选择")
            .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func receiptMessage(_ code: String?) -> String {
        switch code {
        case "invalid_answer", "invalid_payload": "答案未被接受，修改后可重新提交。"
        case "unsupported_host": "此运行环境不支持远程回答，请在电脑处理。"
        default: "答案未被接受，请刷新问卷后重试。"
        }
    }
}

private struct ModelPopup: View {
    let item: PairedSession
    let query: String
    let theme: TUITheme
    let select: (ModelItem) async throws -> Void
    @ViewState private var models: [ModelItem]?
    @ViewState private var problem: String?
    @ViewState private var attempt = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(item.submitting ? "正在切换模型…" : "选择会话模型").bold()
                Spacer()
                Text("空格后输入关键词筛选").foregroundStyle(theme.muted)
            }
            if let problem {
                Text(problem).foregroundStyle(theme.red)
                Button("刷新列表") { attempt += 1 }
            } else if let models {
                let matches = models.filter { $0.matches(query) }
                if matches.isEmpty {
                    Text(models.isEmpty ? "当前会话没有可用模型，请检查电脑上的模型配置。" : "没有匹配的模型")
                        .foregroundStyle(theme.muted).padding(.vertical, 6)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(matches, id: \.self) { model in row(model) }
                        }
                    }.frame(height: CGFloat(min(5, matches.count)) * 44).id(query)
                }
            } else { ProgressView("正在读取模型…") }
        }.font(.caption.monospaced()).padding(8).frame(maxWidth: .infinity, alignment: .leading)
            .panel(theme.bgDeep, theme.borderStrong).keepsDraftFocus()
            .task(id: attempt) { await load() }
    }

    private func row(_ model: ModelItem) -> some View {
        let current = item.snapshot.modelPicker?.current == model
        return Button {
            Task {
                do { try await select(model) }
                catch is CancellationError { }
                catch { problem = error.localizedDescription }
            }
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: model.id).fontWeight(.semibold)
                    Text(verbatim: model.name == model.id ? model.provider : "\(model.provider) · \(model.name)")
                        .foregroundStyle(theme.muted)
                }.lineLimit(1)
                Spacer()
                if current { Text("✓ 当前").foregroundStyle(theme.accent) }
            }.padding(.horizontal, 6).frame(height: 44).contentShape(Rectangle())
                .background(current ? theme.accentDim : .clear, in: RoundedRectangle(cornerRadius: 5))
        }.buttonStyle(.plain).disabled(item.submitting).accessibilityIdentifier("model-\(model.reference)")
            .accessibilityAddTraits(current ? .isSelected : [])
    }

    @MainActor private func load() async {
        problem = nil; models = nil
        do {
            var choices = try await item.client.models(for: item.snapshot.id)
            try Task.checkCancellation()
            if let current = item.snapshot.modelPicker?.current, let index = choices.firstIndex(of: current) {
                choices.insert(choices.remove(at: index), at: 0)
            }
            models = choices
        } catch { if !Task.isCancelled { problem = error.localizedDescription } }
    }
}

private struct CommandPopup: View {
    let items: [CommandItem]
    let mirror: CommandMenu?
    let theme: TUITheme
    let pick: (CommandItem, Bool) -> Void
    @ViewState private var firstVisible: Int?

    var body: some View {
        let selected = mirror?.selectedIndex ?? firstVisible ?? 0
        VStack(spacing: 0) {
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(items.indices, id: \.self) { index in
                        let cmd = items[index], active = selected == (mirror?.offset ?? 0) + index
                        HStack(spacing: 0) {
                            Button { pick(cmd, false) } label: {
                                HStack(spacing: 6) {
                                    Text(active ? "→" : " ").frame(width: 12)
                                    Text(verbatim: cmd.name).fontWeight(active ? .bold : .medium)
                                        .frame(width: 104, alignment: .leading)
                                    Text(verbatim: cmd.detail).foregroundStyle(active ? theme.accent : theme.muted)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }.lineLimit(1).padding(.horizontal, 6).frame(height: 44).contentShape(Rectangle())
                            }.accessibilityIdentifier("command-\(cmd.name)")
                                .accessibilityLabel("执行 /\(cmd.name)，\(cmd.detail)").accessibilityAddTraits(active ? .isSelected : [])
                            Button { pick(cmd, true) } label: {
                                Text("填参").frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                            }.foregroundStyle(theme.accent).accessibilityLabel("填入 /\(cmd.name) 并编辑参数")
                                .accessibilityIdentifier("fillCommand-\(cmd.name)")
                        }.buttonStyle(.plain).foregroundStyle(active ? theme.accent : theme.text)
                            .background(active ? theme.accentDim : .clear, in: RoundedRectangle(cornerRadius: 5)).id(index)
                    }
                }.scrollTargetLayout()
            }.scrollPosition(id: $firstVisible, anchor: .top).frame(height: CGFloat(min(5, items.count)) * 44)
            HStack {
                Text("(\(selected + 1)/\(mirror?.total ?? items.count))").accessibilityIdentifier("commandCount")
                Spacer()
                Text((mirror.map { "电脑 \($0.prefix)" } ?? "本会话命令") + " · 点命令执行，填参后发送").foregroundStyle(theme.green)
            }.font(.system(size: 10, design: .monospaced)).foregroundStyle(theme.dim).padding(.horizontal, 6).padding(.top, 3)
        }
            .frame(maxWidth: .infinity, alignment: .leading)
            .font(.system(size: 11.5, design: .monospaced)).padding(5).background(theme.bgDeep)
            .overlay(alignment: .top) { Color(hex: 0xd46a43).frame(height: 1) }
            .overlay(alignment: .bottom) { Color(hex: 0xd46a43).opacity(0.45).frame(height: 1) }
            .keepsDraftFocus()
    }
}

private struct BroadcastForm: View {
    @ObservedObject var store: SessionStore
    @ViewState private var attempts: [UUID: PendingInput] = [:]
    @ViewState private var report = ""
    @Environment(\.dismiss) private var dismiss
    @ViewState private var excluded: Set<UUID> = []
    @ViewState private var text = "先停下手头操作，总结当前状态"
    @ViewState private var sending = false
    // Freeze recipients at presentation; a later connection must not silently join this send.
    @ViewState private var recipients: [UUID]
    init(store: SessionStore) {
        self.store = store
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
                    .onChange(of: text) { attempts.removeAll(); report = "" }
                if !report.isEmpty { Text(report).font(.caption) }
                Button("发送到选中会话") { Task { await send() } }.buttonStyle(.borderedProminent)
                    .disabled(sending || targets.allSatisfy { attempts[$0.id]?.received == true } || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("broadcastSend")
            }.padding().disabled(sending)
        }.font(.callout.monospaced()).presentationDetents([.medium, .large]).presentationBackground(store.theme.surface)
            .interactiveDismissDisabled(sending)
    }
    @MainActor private func send() async {
        guard !sending, !targets.isEmpty, !Task.isCancelled else { return }
        let selected = targets, message = text
        sending = true
        defer { sending = false }
        let requests = selected.compactMap { target -> (target: PairedSession, input: PendingInput)? in
            guard attempts[target.id]?.received != true else { return nil }
            let input = attempts[target.id] ?? PendingInput(text: message, id: UUID(), mode: target.deliverMode, commandOnly: false)
            attempts[target.id] = input
            return (target, input)
        }
        var failures: [UUID: String] = [:]
        await withTaskGroup(of: (UUID, String?).self) { group in
            for (target, input) in requests {
                group.addTask {
                    do {
                        try Task.checkCancellation()
                        try await target.client.send(message, id: input.id, to: target.snapshot, deliverAs: input.mode)
                        return (target.id, nil)
                    } catch {
                        return (target.id, Task.isCancelled ? "发送已取消，可能已送达，请先核对对话。" : error.localizedDescription)
                    }
                }
            }
            for await (id, error) in group {
                if let error { failures[id] = error }
                else { attempts[id]?.received = true }
            }
        }
        let count = selected.filter { attempts[$0.id]?.received == true }.count
        let failed = selected.compactMap { target in failures[target.id].map { target.name + "：" + $0 } }
        report = "桥接已收到 \(count)/\(selected.count) 份，Pi 执行情况请核对各自对话。"
        if !failed.isEmpty { report += "\n未确认：\n" + failed.joined(separator: "\n") + "\n原文已保留。" }
    }
}

private extension SessionView {
    func queuedInput(_ input: QueuedInput) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(input.deliverAs == .steer ? "待插队" : "待排队")
                .font(.caption2.monospaced()).foregroundStyle(theme.dim)
            Text(verbatim: input.text).foregroundStyle(theme.muted)
                .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
        }.font(.callout).padding(10).frame(maxWidth: .infinity, alignment: .leading)
            .panel(theme.bgDeep, theme.border)
            .accessibilityIdentifier("queued-\(input.id)")
    }

    @ViewBuilder func message(_ line: ChatLine, streaming: Bool = false) -> some View {
        if line.role == "user" {
            VStack(alignment: .leading, spacing: 4) {
                HStack { Text("› YOU"); Spacer(); timestamp(line) }.font(.caption2.monospaced()).foregroundStyle(theme.blue)
                Text(verbatim: line.text).textSelection(.enabled)
            }.font(.callout).padding(10).frame(maxWidth: .infinity, alignment: .leading).panel(theme.userBg, theme.blue.opacity(0.25))
                .overlay(alignment: .leading) { Rectangle().fill(theme.blue).frame(width: 3) }
        } else {
            let expanded = item.expandedSegments.contains(line.id)
            Button { store.toggleSegment(line.id, in: item.id) } label: {
                output(line, streaming: streaming, expanded: expanded).contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityIdentifier("segment-\(line.id)")
                .accessibilityValue(expanded ? "已展开" : "已折叠")
                .contextMenu {
                    Button("复制文本", systemImage: "doc.on.doc") { UIPasteboard.general.string = line.text }
                        .accessibilityIdentifier("copy-segment-\(line.id)")
                }
                .accessibilityAction(named: Text("复制文本")) { UIPasteboard.general.string = line.text }
        }
    }
    @ViewBuilder func output(_ line: ChatLine, streaming: Bool, expanded: Bool) -> some View {
        switch line.role {
        case "tool":
            let parts = line.text.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
            let running = line.state == "running", failed = line.state == "error" || (line.state == nil && parts.first?.hasSuffix(" · 失败") == true)
            let stopped = line.state == "stopped"
            let color = stopped ? theme.muted : running ? theme.yellow : (failed ? theme.red : theme.green)
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text(expanded ? "▾" : "▸"); Text("→ \(line.tool ?? String(parts.first ?? "工具"))").bold().lineLimit(1)
                    if line.tool == "bash", parts.first?.hasPrefix("$ ") == true { Text(String(parts[0])).lineLimit(1).foregroundStyle(theme.muted) }
                    Spacer(); Text("\(stopped ? "已停止" : running ? "运行中" : (failed ? "失败" : "完成")) · \(expanded ? "收起" : "2行")").foregroundStyle(color)
                }
                if parts.count > 1 {
                    Text(verbatim: String(parts[1])).lineLimit(expanded ? nil : 2).textSelection(.enabled).foregroundStyle(theme.muted)
                }
            }.font(.caption.monospaced()).padding(9).frame(maxWidth: .infinity, alignment: .leading)
                .panel(color.opacity(0.12), color.opacity(0.42))
        case "notice":
            VStack(alignment: .leading, spacing: 3) {
                HStack { Text("\(expanded ? "▾" : "▸") ⓘ NOTICE"); Spacer(); Text(expanded ? "收起" : "2行").font(.system(size: 10)) }
                    .font(.caption2.monospaced()).foregroundStyle(theme.accent)
                Text(verbatim: line.text).font(.caption.monospaced()).lineLimit(expanded ? nil : 2).textSelection(.enabled)
            }.padding(8).frame(maxWidth: .infinity, alignment: .leading)
                .panel(theme.noticeBg, theme.accent, dashed: true)
        default:
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text(expanded ? "▾" : "▸"); Text("◆ PI")
                    if streaming { Text("STREAMING").foregroundStyle(theme.yellow) } else { timestamp(line) }
                    Spacer(); Text(expanded ? "收起为2行" : "默认2行 · 点击展开").font(.system(size: 10)).foregroundStyle(theme.muted)
                }.font(.caption2.monospaced()).foregroundStyle(theme.accent)
                Text(verbatim: line.text + (streaming ? " ▍" : ""))
                    .font(.callout).textSelection(.enabled)
                    .lineLimit(expanded ? nil : 2)
            }.padding(.horizontal, 10).padding(.vertical, 6).frame(maxWidth: .infinity, alignment: .leading)
                .panel(theme.surface, theme.border)
                .overlay(alignment: .leading) { Rectangle().fill(theme.accent).frame(width: 3).allowsHitTesting(false) }
        }
    }
    @ViewBuilder func timestamp(_ line: ChatLine) -> some View {
        if let time = line.time { Text(Date(timeIntervalSince1970: time / 1000), style: .time) }
    }
}
