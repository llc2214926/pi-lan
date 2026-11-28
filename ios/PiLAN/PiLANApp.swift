import SwiftUI

// Explicitly use the iOS 17 property wrapper (also available in macro-based SDKs).
typealias ViewState<Value> = SwiftUI.State<Value>

@main
struct PiLANApp: App {
    var body: some Scene { WindowGroup { SessionList() } }
}

struct PairedSession: Identifiable {
    let id = UUID()
    let client: LANClient
    var name: String
    var address: String { client.pair.base.absoluteString.replacingOccurrences(of: "https://", with: "") }
}

struct SessionList: View {
    @ViewState private var sessions: [PairedSession] = []
    @ViewState private var path: [UUID] = []
    @ViewState private var link = ""
    @ViewState private var problem = ""
    @ViewState private var connecting = false

    var body: some View {
        NavigationStack(path: $path) {
            List {
                Section {
                    SecureField("粘贴配对链接", text: $link).textInputAutocapitalization(.never)
                        .autocorrectionDisabled().accessibilityIdentifier("pairLink")
                    Button(connecting ? "正在连接…" : "连接会话") { Task { await connect() } }
                        .disabled(connecting || link.isEmpty).accessibilityIdentifier("connect")
                    if !problem.isEmpty { Text(problem).foregroundStyle(.red) }
                } header: { Text("配对新会话") } footer: {
                    Text("在同一 Wi-Fi 下，在电脑的 Pi 终端输入 /lan，把完整链接粘贴到这里。")
                }
                if !sessions.isEmpty {
                    Section("已配对会话") {
                        ForEach(sessions) { item in
                            NavigationLink(value: item.id) {
                                VStack(alignment: .leading) { Text(item.name); Text(item.address).font(.caption.monospacedDigit()).foregroundStyle(.secondary) }
                            }
                        }.onDelete { sessions.remove(atOffsets: $0) }
                    }
                }
            }.navigationTitle("Pi LAN")
            .navigationDestination(for: UUID.self) { sessionID in
                if let item = sessions.first(where: { $0.id == sessionID }) { SessionView(item: item).id(sessionID) }
            }
        }.onOpenURL { incoming in
            // Opening a link only fills the field. Connecting always requires a tap.
            guard !connecting, incoming.scheme == "pilan" else { return }
            path = []; link = incoming.absoluteString; problem = ""
        }
    }

    @MainActor private func connect() async {
        guard !connecting else { return }
        connecting = true; problem = ""
        defer { connecting = false }
        do {
            let pair = try Pairing(link)
            if let old = sessions.first(where: { $0.client.pair == pair }) { link = ""; path = [old.id]; return }
            let client = LANClient(pair)
            guard let state = try await client.snapshot().0 else { throw LANFailure("没有收到会话。") }
            let item = PairedSession(client: client, name: state.name)
            sessions.append(item); link = ""; path = [item.id]
        } catch { problem = "\(error.localizedDescription) 请确认电脑仍在共享，并已允许本地网络访问。" }
    }
}
