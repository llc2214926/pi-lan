import Foundation
import Security
import CryptoKit

struct LANFailure: LocalizedError {
    let message: String
    let refusal: Int?
    let retryable: Bool
    init(_ message: String, refusal: Int? = nil, retryable: Bool = false) {
        self.message = message; self.refusal = refusal; self.retryable = retryable
    }
    var errorDescription: String? { message }
}

enum DeliverMode: String, Decodable {
    case steer, followUp
    var label: String { self == .steer ? "⚡ Steer 插话" : "↳ Follow-up 排队" }
}

struct Pairing: Equatable {
    let base: URL
    let pin: String
    let token: String

    init(_ input: String) throws {
        let link = input.filter { !$0.isWhitespace }
        let invalid = LANFailure("链接无效。请复制电脑 /lan 显示的整行，包括 # 后的配对信息。")
        guard link.utf8.count < 256, let partsURL = URLComponents(string: link), partsURL.scheme == "pilan",
              partsURL.user == nil, partsURL.password == nil, partsURL.query == nil, ["", "/"].contains(partsURL.path),
              let host = partsURL.host, let port = partsURL.port, (1...65535).contains(port), let fragment = partsURL.fragment else { throw invalid }
        let ip = host.components(separatedBy: ".").compactMap(UInt8.init)
        guard ip.count == 4, ip.map(String.init).joined(separator: ".") == host,
              ip[0] == 10 || (ip[0] == 192 && ip[1] == 168) || (ip[0] == 172 && (16...31).contains(ip[1])) || (ip[0] == 169 && ip[1] == 254),
              let base = URL(string: "https://\(host):\(port)") else { throw invalid }
        let parts = fragment.components(separatedBy: ".")
        let alphabet = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")
        guard parts.count == 2, parts[0].utf8.count == 43, parts[1].utf8.count == 32,
              parts.allSatisfy({ $0.unicodeScalars.allSatisfy(alphabet.contains) }) else { throw invalid }
        self.base = base; pin = parts[0]; token = parts[1]
    }
}

struct QueuedInput: Decodable, Identifiable, Equatable {
    let id, text: String
    let deliverAs: DeliverMode
}
struct ChatLine: Decodable, Identifiable, Equatable {
    let id, role, text: String
    let time: Double?
    let tool, state: String?
}
struct DockLine: Decodable, Equatable { let cls: String?; let text: String }
struct DockSummary: Decodable {
    let chips: [DockLine]
    private enum Keys: String, CodingKey { case todos, workflow, diagnostics, statuses }
    init(from decoder: Decoder) throws {
        if var array = try? decoder.unkeyedContainer() {
            var legacy: [DockLine] = []
            while !array.isAtEnd { legacy.append(try array.decode(DockLine.self)) }
            chips = legacy; return
        }
        let values = try decoder.container(keyedBy: Keys.self)
        var result: [DockLine] = []
        if let todos = try values.decodeIfPresent(String.self, forKey: .todos) { result.append(DockLine(cls: "todo", text: "Todos \(todos)")) }
        if let workflow = try values.decodeIfPresent(String.self, forKey: .workflow) { result.append(DockLine(cls: "agent", text: workflow)) }
        if let diag = try values.decodeIfPresent(String.self, forKey: .diagnostics) {
            result.append(DockLine(cls: diag.contains("E") && !diag.hasPrefix("●0E") ? "err" : "warn", text: diag))
        }
        result += try (values.decodeIfPresent([String].self, forKey: .statuses) ?? []).map { DockLine(cls: nil, text: $0) }
        chips = result
    }
}
struct DockBlock: Decodable, Equatable { let key, title: String; let meta: String?; let lines: [DockLine]? }
struct Snapshot: Decodable {
    let id, name: String
    var instanceId: UUID?
    let busy: Bool
    let messages: [ChatLine]
    let before: String?
    var live: ChatLine?
    var activeTools: [ChatLine]?
    let host, cwd, branch, model: String?
    let tokens: Int?
    let percent: Double?
    var nativeInput: Bool?
    var modelPicker: ModelPickerState?
    var commandsRev: Int?
    var commandMenu: CommandMenu?
    var questionnairesRev: Int?
    var questionnaires: [Questionnaire]?
    var queuedInputs: [QueuedInput]?
    var dockRev: Int?
    var dockSummary: DockSummary?
    var dockBlocks: [DockBlock]?
    var dockFooter: [String]?

    func sameSession(as other: Snapshot) -> Bool { id == other.id && instanceId == other.instanceId }

    var contextLabel: String? {
        guard let tokens else { return nil }
        return [tokens.formatted(.number.notation(.compactName)), percent.map { "\($0.formatted(.number.precision(.fractionLength(0))))%" }]
            .compactMap { $0 }.joined(separator: " · ")
    }
}

struct DockDetails: Decodable {
    let id: String
    let dockRev: Int?
    let dockSummary: DockSummary?
    let dockBlocks: [DockBlock]?
    let dockFooter: [String]?
}

private struct StreamDelta: Decodable {
    let id: String
    let instanceId: UUID
    let live: ChatLine?
    let activeTools: [ChatLine]
    let dock: DockDetails?
}

private final class PinnedServer: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    let pair: Pairing
    init(_ pair: Pairing) { self.pair = pair }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        guard space.authenticationMethod == NSURLAuthenticationMethodServerTrust, space.host == pair.base.host,
              space.port == pair.base.port, let trust = space.serverTrust,
              let cert = (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first else {
            completionHandler(.cancelAuthenticationChallenge, nil); return
        }
        let digest = Data(SHA256.hash(data: SecCertificateCopyData(cert) as Data)).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        // The link from the terminal is the trust anchor, never an arbitrary self-signed certificate.
        guard digest == pair.pin,
              SecTrustSetAnchorCertificates(trust, [cert] as CFArray) == errSecSuccess,
              SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess,
              SecTrustEvaluateWithError(trust, nil) else { completionHandler(.cancelAuthenticationChallenge, nil); return }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}

// Mutable request state is protected by lifecycle; the session and pairing are immutable.
final class LANClient: @unchecked Sendable {
    let pair: Pairing
    private let session: URLSession
    private let lifecycle = NSLock()
    private var closed = false
    private var tasks: [UUID: URLSessionDataTask] = [:]
    private final class TransferCancellation: @unchecked Sendable { var cancelled = false }
    init(_ pair: Pairing, configuration: URLSessionConfiguration = .ephemeral) {
        self.pair = pair
        let config = configuration
        config.allowsCellularAccess = false
        config.urlCache = nil; config.urlCredentialStorage = nil; config.httpShouldSetCookies = false
        config.timeoutIntervalForRequest = 4; config.timeoutIntervalForResource = 7
        session = URLSession(configuration: config, delegate: PinnedServer(pair), delegateQueue: nil)
    }
    func close() {
        let active = lifecycle.withLock { () -> [URLSessionDataTask]? in
            guard !closed else { return nil }
            closed = true
            return Array(tasks.values)
        }
        guard let active else { return }
        if active.isEmpty { session.invalidateAndCancel() }
        else { active.forEach { $0.cancel() } }
    }
    deinit { close() }

    private func request(_ path: String, method: String = "GET", before: String? = nil, dock: String? = nil,
                         commands: String? = nil, watching: Bool = false, tag: String? = nil, body: Data? = nil) async throws -> (Data, HTTPURLResponse) {
        var url = pair.base.appendingPathComponent("v1").appendingPathComponent(path)
        if let before { url.append(queryItems: [URLQueryItem(name: "before", value: before)]) }
        if let dock { url.append(queryItems: [URLQueryItem(name: "dock", value: dock)]) }
        if let commands { url.append(queryItems: [URLQueryItem(name: "commands", value: commands)]) }
        var outgoing = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        outgoing.httpMethod = method; outgoing.httpBody = body
        outgoing.setValue("Bearer \(pair.token)", forHTTPHeaderField: "Authorization")
        outgoing.setValue(tag, forHTTPHeaderField: "If-None-Match")
        if path == "session", before == nil {
            outgoing.setValue(watching ? "2-open" : "2", forHTTPHeaderField: "X-PiLAN-Dock")
            if commands == nil && dock != "full" {
                outgoing.setValue("1", forHTTPHeaderField: "X-PiLAN-Questions")
                outgoing.setValue("1", forHTTPHeaderField: "X-PiLAN-Stream")
            }
        }
        if body != nil { outgoing.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        let (data, response) = try await transfer(outgoing)
        guard let http = response as? HTTPURLResponse else { throw LANFailure("电脑没有返回会话数据。") }
        try checkStatus(http.statusCode, path: path, data: data)
        return (data, http)
    }

    private func transfer(_ outgoing: URLRequest) async throws -> (Data, URLResponse) {
        let id = UUID(), cancellation = TransferCancellation()
        do {
            return try await withTaskCancellationHandler {
                try Task.checkCancellation()
                return try await withCheckedThrowingContinuation { continuation in
                    lifecycle.withLock {
                        guard !closed, !cancellation.cancelled, !Task.isCancelled else {
                            continuation.resume(throwing: CancellationError()); return
                        }
                        // Creation, registration, and resume must share close()'s lifecycle lock.
                        let task = session.dataTask(with: outgoing) { data, response, error in
                            let invalidate = self.lifecycle.withLock { () -> Bool? in
                                guard self.tasks.removeValue(forKey: id) != nil else { return nil }
                                return self.closed && self.tasks.isEmpty
                            }
                            guard let invalidate else { return }
                            if invalidate { self.session.invalidateAndCancel() }
                            if let error { continuation.resume(throwing: error) }
                            else if let response { continuation.resume(returning: (data ?? Data(), response)) }
                            else { continuation.resume(throwing: URLError(.badServerResponse)) }
                        }
                        tasks[id] = task
                        task.resume()
                    }
                }
            } onCancel: {
                let task = self.lifecycle.withLock {
                    cancellation.cancelled = true
                    return self.tasks[id]
                }
                task?.cancel()
            }
        }
        catch let error as URLError {
            if Task.isCancelled || lifecycle.withLock({ closed }) { throw CancellationError() }
            switch error.code {
            case .cancelled where !Task.isCancelled,
                 .serverCertificateUntrusted, .serverCertificateHasBadDate, .serverCertificateNotYetValid,
                 .serverCertificateHasUnknownRoot, .secureConnectionFailed:
                throw LANFailure("TLS 指纹或证书校验失败，请重新扫码。")
            case .cannotConnectToHost:
                throw LANFailure("电脑未接受连接。请检查 Wi-Fi；若已执行 /lan off，请重新开启共享并扫码。", retryable: true)
            case .notConnectedToInternet, .networkConnectionLost, .timedOut:
                throw LANFailure("Wi-Fi 不可达或连接超时，恢复同一网络后可重连。", retryable: true)
            default: throw LANFailure(error.localizedDescription, retryable: true)
            }
        }
    }

    private func checkStatus(_ status: Int, path: String, data: Data) throws {
        if path == "question-answer", [400, 401, 403, 404, 409, 410, 413, 415, 422, 429].contains(status) {
            let reason = try? JSONDecoder().decode([String: String].self, from: data)
            throw LANFailure(reason?["error"] ?? "电脑已拒绝本次答复（HTTP \(status)）。", refusal: status)
        }
        switch status {
        case 200, 202, 304: return
        case 401, 410: throw LANFailure("配对已失效，请在电脑重新执行 /lan 并扫码。")
        case 404 where path == "input": throw LANFailure("电脑扩展不支持命令提交，请更新扩展并重新配对。")
        case 409 where path == "input", 422 where path == "input":
            let reason = try? JSONDecoder().decode([String: String].self, from: data)
            throw LANFailure(reason?["error"] ?? "未能提交命令。")
        case 409 where path == "model": throw LANFailure("原会话已更换，请重新扫码。")
        case 422 where path == "model":
            let reason = try? JSONDecoder().decode([String: String].self, from: data)
            throw LANFailure(reason?["error"] ?? "模型不可用，请刷新列表。")

        case 409: throw LANFailure("电脑已切换分支，请返回最新消息。")
        case 413: throw LANFailure("消息太长，请分开发送（每条最多 32 KiB）。")
        default: throw LANFailure("电脑拒绝了请求（HTTP \(status)）。", retryable: status == 408 || status == 429 || (500...599).contains(status))
        }
    }
    func models(for sessionID: String) async throws -> [ModelItem] {
        let (data, _) = try await request("models")
        let directory = try JSONDecoder().decode(ModelDirectory.self, from: data)
        guard directory.id == sessionID else { throw LANFailure("原会话已更换，请重新扫码。") }
        return directory.models
    }
    func selectModel(_ model: ModelItem, for sessionID: String) async throws {
        let body = try JSONEncoder().encode(["sessionId": sessionID, "provider": model.provider, "id": model.id])
        _ = try await request("model", method: "POST", body: body)
    }
    func answerQuestion(_ questionnaire: Questionnaire, requestID: String, answers: [QuestionAnswerEntry], sessionID: String) async throws -> QuestionReceipt {
        let body = try JSONEncoder().encode(QuestionAnswerRequest(sessionId: sessionID, toolCallId: questionnaire.toolCallId,
                                                                  requestId: requestID, answers: answers))
        let (data, _) = try await request("question-answer", method: "POST", body: body)
        return try JSONDecoder().decode(QuestionReceipt.self, from: data)
    }
    func questionReceipt(_ requestID: String) async throws -> QuestionReceipt {
        let (data, _) = try await request("question-answer/\(requestID)")
        return try JSONDecoder().decode(QuestionReceipt.self, from: data)
    }
    func commandDirectory() async throws -> CommandDirectory {
        let (data, _) = try await request("session", commands: "full")
        return try JSONDecoder().decode(CommandDirectory.self, from: data)
    }
    func dockDetails() async throws -> DockDetails {
        let (data, _) = try await request("session", dock: "full")
        return try JSONDecoder().decode(DockDetails.self, from: data)
    }
    func snapshot(before: String? = nil, tag: String? = nil, previous: Snapshot? = nil, watching: Bool = false) async throws -> (Snapshot?, String?) {
        let wantsDelta = before == nil && tag != nil && previous != nil
        let (data, http) = try await request("session", before: before, dock: wantsDelta ? "summary" : nil, watching: watching, tag: tag)
        if http.statusCode == 304 { return (nil, tag) }
        let nextTag = http.value(forHTTPHeaderField: "ETag")
        if let kind = http.value(forHTTPHeaderField: "X-PiLAN-Delta") {
            guard wantsDelta, var cached = previous else { throw LANFailure("缺少增量所需的会话记录。") }
            let dock: DockDetails?
            switch kind {
            case "dock": dock = try JSONDecoder().decode(DockDetails.self, from: data)
            case "stream":
                let stream = try JSONDecoder().decode(StreamDelta.self, from: data)
                guard stream.id == cached.id, stream.instanceId == cached.instanceId else { throw LANFailure("原会话已更换，请重新扫码。") }
                cached.live = stream.live; cached.activeTools = stream.activeTools; dock = stream.dock
            default: throw LANFailure("无法读取此增量，请更新 App。")
            }
            if let dock, dock.id != cached.id { throw LANFailure("原会话已更换，请重新扫码。") }
            if cached.dockRev != dock?.dockRev { cached.dockBlocks = nil; cached.dockFooter = nil }
            cached.dockRev = dock?.dockRev; cached.dockSummary = dock?.dockSummary
            return (cached, nextTag)
        }
        return (try JSONDecoder().decode(Snapshot.self, from: data), nextTag)
    }
    @discardableResult
    func send(_ text: String, id: UUID, to snapshot: Snapshot, deliverAs: DeliverMode, commandOnly: Bool = false) async throws -> InputKind {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw LANFailure("不能发送空消息。") }
        guard text.utf8.count <= 32768 else { throw LANFailure("每条消息最多 32 KiB，请分开发送。") }
        guard snapshot.nativeInput == true else {
            guard !commandOnly, !trimmed.hasPrefix("/") else { throw LANFailure("电脑扩展不支持命令提交，请更新扩展并重新配对；未作为消息发送。") }
            let body = try JSONEncoder().encode(["text": text, "id": id.uuidString, "deliverAs": deliverAs.rawValue])
            _ = try await request("message", method: "POST", body: body)
            return .message
        }
        struct Input: Encodable { let id, sessionId, text, deliverAs: String; let commandOnly: Bool }
        let body = try JSONEncoder().encode(Input(id: id.uuidString, sessionId: snapshot.id, text: text,
                                                  deliverAs: deliverAs.rawValue, commandOnly: commandOnly))
        let (data, _) = try await request("input", method: "POST", body: body)
        return try JSONDecoder().decode(InputReceipt.self, from: data).kind
    }
    func abort() async throws { _ = try await request("abort", method: "POST") }
}
