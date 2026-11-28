import Foundation
import Security
import CryptoKit

struct LANFailure: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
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

struct ChatLine: Decodable, Identifiable {
    let id, role, text: String
    var label: String {
        switch role { case "user": return "你"; case "assistant": return "Pi"; case "tool": return "工具"; default: return "会话提示" }
    }
}
struct Snapshot: Decodable {
    let id, name: String
    let busy: Bool
    let messages: [ChatLine]
    let before: String?
    let live: ChatLine?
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
        guard digest == pair.pin, SecTrustSetAnchorCertificates(trust, [cert] as CFArray) == errSecSuccess,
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
    deinit { session.invalidateAndCancel() }

    private func request(_ path: String, method: String = "GET", before: String? = nil, tag: String? = nil,
                         body: Data? = nil) async throws -> (Data, HTTPURLResponse) {
        var url = pair.base.appendingPathComponent("v1").appendingPathComponent(path)
        if let before { url.append(queryItems: [URLQueryItem(name: "before", value: before)]) }
        var outgoing = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        outgoing.httpMethod = method; outgoing.httpBody = body
        outgoing.setValue("Bearer \(pair.token)", forHTTPHeaderField: "Authorization")
        outgoing.setValue(tag, forHTTPHeaderField: "If-None-Match")
        if body != nil { outgoing.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        let (data, response) = try await session.data(for: outgoing)
        guard let http = response as? HTTPURLResponse else { throw LANFailure("电脑没有返回会话数据。") }
        switch http.statusCode {
        case 200, 202, 304: return (data, http)
        case 401: throw LANFailure("配对已失效，请在电脑重新执行 /lan。")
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
    func send(_ text: String, id: UUID) async throws {
        let body = try JSONEncoder().encode(["text": text, "id": id.uuidString])
        _ = try await request("message", method: "POST", body: body)
    }
    func abort() async throws { _ = try await request("abort", method: "POST") }
}
