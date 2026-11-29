import Foundation
import Security
import CryptoKit

struct LANFailure: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

enum DeliverMode: String {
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

struct ChatLine: Decodable, Identifiable, Equatable {
    let id, role, text: String
    let time: Double?
    let tool, state: String?
}
struct Snapshot: Decodable {
    let id, name: String
    let busy: Bool
    let messages: [ChatLine]
    let before: String?
    let live: ChatLine?
    let activeTools: [ChatLine]?
    let host, cwd, branch, model: String?
    let tokens: Int?
    let percent: Double?

    var contextLabel: String? {
        guard let tokens else { return nil }
        return [tokens.formatted(.number.notation(.compactName)), percent.map { "\($0.formatted(.number.precision(.fractionLength(0))))%" }]
            .compactMap { $0 }.joined(separator: " · ")
    }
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

final class LANClient {
    let pair: Pairing
    private let session: URLSession
    init(_ pair: Pairing) {
        self.pair = pair
        let config = URLSessionConfiguration.ephemeral
        config.allowsCellularAccess = false
        config.urlCache = nil; config.urlCredentialStorage = nil; config.httpShouldSetCookies = false
        config.timeoutIntervalForRequest = 7; config.timeoutIntervalForResource = 12
        session = URLSession(configuration: config, delegate: PinnedServer(pair), delegateQueue: nil)
    }
    func close() { session.invalidateAndCancel() }
    deinit { close() }

    private func request(_ path: String, method: String = "GET", before: String? = nil, tag: String? = nil,
                         body: Data? = nil) async throws -> (Data, HTTPURLResponse) {
        var url = pair.base.appendingPathComponent("v1").appendingPathComponent(path)
        if let before { url.append(queryItems: [URLQueryItem(name: "before", value: before)]) }
        var outgoing = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        outgoing.httpMethod = method; outgoing.httpBody = body
        outgoing.setValue("Bearer \(pair.token)", forHTTPHeaderField: "Authorization")
        outgoing.setValue(tag, forHTTPHeaderField: "If-None-Match")
        if body != nil { outgoing.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        let data: Data, response: URLResponse
        do { (data, response) = try await session.data(for: outgoing) }
        catch let error as URLError {
            switch error.code {
            case .cancelled where !Task.isCancelled,
                 .serverCertificateUntrusted, .serverCertificateHasBadDate, .serverCertificateNotYetValid,
                 .serverCertificateHasUnknownRoot, .secureConnectionFailed:
                throw LANFailure("TLS 指纹或证书校验失败，请重新扫码。")
            case .cannotConnectToHost:
                throw LANFailure("电脑未接受连接。请检查 Wi-Fi；若已执行 /lan off，请重新开启共享并扫码。")
            case .notConnectedToInternet, .networkConnectionLost, .timedOut:
                throw LANFailure("Wi-Fi 不可达或连接超时，恢复同一网络后可重连。")
            default: throw error
            }
        }
        guard let http = response as? HTTPURLResponse else { throw LANFailure("电脑没有返回会话数据。") }
        switch http.statusCode {
        case 200, 202, 304: return (data, http)
        case 401, 410: throw LANFailure("配对已失效，请在电脑重新执行 /lan 并扫码。")
        case 409: throw LANFailure("电脑已切换分支，请返回最新消息。")
        case 413: throw LANFailure("消息太长，请分开发送（每条最多 32 KiB）。")
        default: throw LANFailure("电脑拒绝了请求（HTTP \(http.statusCode)）。")
        }
    }
    func snapshot(before: String? = nil, tag: String? = nil) async throws -> (Snapshot?, String?) {
        let (data, http) = try await request("session", before: before, tag: tag)
        if http.statusCode == 304 { return (nil, tag) }
        return (try JSONDecoder().decode(Snapshot.self, from: data), http.value(forHTTPHeaderField: "ETag"))
    }
    func send(_ text: String, id: UUID, deliverAs: DeliverMode = .steer) async throws {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw LANFailure("不能发送空消息。") }
        guard text.utf8.count <= 32768 else { throw LANFailure("每条消息最多 32 KiB，请分开发送。") }
        let body = try JSONEncoder().encode(["text": text, "id": id.uuidString, "deliverAs": deliverAs.rawValue])
        _ = try await request("message", method: "POST", body: body)
    }
    func abort() async throws { _ = try await request("abort", method: "POST") }
}
