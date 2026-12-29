import CryptoKit
import Foundation

// Connecting an app on the phone. The phone says what it can do with messages (its "uses"); this Mac decides
// which messages it gets. Everything passes through a mailbox that only ever sees ciphertext.
// Protocol: growth-android/relay/PROTOCOL.md in the BeibeiBear repository.

/// Something an app can do with messages, as declared by the app.
public struct AppUse: Codable, Hashable, Identifiable, Sendable {
    public struct Choice: Codable, Hashable, Identifiable, Sendable {
        public var id: String
        public var name: String
        public init(id: String, name: String) { self.id = id; self.name = name }
    }

    public struct Option: Codable, Hashable, Identifiable, Sendable {
        public var id: String
        public var title: String
        /// "choice" must be picked, "text" may stay empty. Anything else is from the future and not shown.
        public var type: String
        public var choices: [Choice]?
        public var hint: String?
        public init(id: String, title: String, type: String, choices: [Choice]? = nil, hint: String? = nil) {
            self.id = id; self.title = title; self.type = type; self.choices = choices; self.hint = hint
        }
        public var isChoice: Bool { type == "choice" }
        public var isText: Bool { type == "text" }
    }

    public var id: String
    public var title: String
    public var summary: String?
    /// Kinds of message it wants, see `MessageMatcher.kind`.
    public var kinds: [String]
    public var options: [Option]?

    public init(id: String, title: String, summary: String? = nil, kinds: [String], options: [Option]? = nil) {
        self.id = id; self.title = title; self.summary = summary; self.kinds = kinds; self.options = options
    }
}

public struct AppProfile: Codable, Hashable, Sendable {
    public var v: Int
    public var app: String
    public var name: String
    public var device: String
    public var uses: [AppUse]

    public init(v: Int = 1, app: String, name: String, device: String, uses: [AppUse]) {
        self.v = v; self.app = app; self.name = name; self.device = device; self.uses = uses
    }
}

/// An app that can be connected. `expected` stands in for its uses until it is.
public struct ConnectableApp: Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let icon: String
    public let expected: [AppUse]
    /// Where to scan, shown next to the code.
    public let whereToScan: String

    public static let growth = ConnectableApp(id: "beibei-growth", name: "北北熊成长", icon: "figure.and.child.holdinghands",
                                              expected: [AppUse(id: "growth_record", title: "成长记", kinds: ["text"])], whereToScan: "我的 → 微信成长记 → 扫码连接")
    public static let all = [growth]
}

public struct AppConnection: Codable, Hashable, Identifiable, Sendable {
    /// One connection per app, so rules only name the app and survive connecting again.
    public var id: String { profile.app }
    public var linkID: String
    public var profile: AppProfile
    public var connectedAt: Date
    /// The phone has disconnected.
    public var gone: Bool

    public init(linkID: String, profile: AppProfile, connectedAt: Date = Date(), gone: Bool = false) {
        self.linkID = linkID; self.profile = profile; self.connectedAt = connectedAt; self.gone = gone
    }
}

/// Kept in the Keychain.
public struct AppLinkSecret: Codable, Sendable, Equatable {
    var token: String
    var key: Data
    public init(token: String, key: Data) { self.token = token; self.key = key }
}

enum AppLinkCrypto {
    static func b64(_ d: Data) -> String {
        d.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    static func data(_ s: String) -> Data? {
        let t = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        return Data(base64Encoded: t + String(repeating: "=", count: (4 - t.count % 4) % 4))
    }

    static func random(_ n: Int) -> Data { SymmetricKey(size: .init(bitCount: n * 8)).withUnsafeBytes { Data($0) } }

    static func derive(_ secret: Data, _ info: String, _ n: Int) -> Data {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: secret), info: Data(info.utf8), outputByteCount: n).withUnsafeBytes { Data($0) }
    }

    static func linkID(_ s: Data) -> String { derive(s, "app-link/id", 16).map { String(format: "%02x", $0) }.joined() }
    static func helloKey(_ s: Data) -> Data { derive(s, "app-link/hello", 32) }

    static func sharedKey(_ mine: P256.KeyAgreement.PrivateKey, _ theirs: Data, secret s: Data) throws -> Data {
        try mine.sharedSecretFromKeyAgreement(with: P256.KeyAgreement.PublicKey(x963Representation: theirs))
            .hkdfDerivedSymmetricKey(using: SHA256.self, salt: s, sharedInfo: Data("app-link/key".utf8), outputByteCount: 32).withUnsafeBytes { Data($0) }
    }

    private static func aad(_ link: String, _ what: String, _ item: String) -> Data { Data("\(link)|\(what)|\(item)".utf8) }

    static func seal(_ plain: Data, key: Data, link: String, what: String, item: String = "") throws -> String {
        let box = try AES.GCM.seal(plain, using: SymmetricKey(data: key), authenticating: aad(link, what, item))
        return b64(Data([1]) + Data(box.nonce) + box.ciphertext + box.tag)
    }

    static func open(_ sealed: String, key: Data, link: String, what: String, item: String = "") throws -> Data {
        guard let raw = data(sealed), raw.count > 29, raw.first == 1 else { throw AppLinkError.unreadable }
        return try AES.GCM.open(AES.GCM.SealedBox(combined: raw.dropFirst()), using: SymmetricKey(data: key), authenticating: aad(link, what, item))
    }
}

public enum AppLinkError: LocalizedError, Sendable, Equatable {
    /// Disconnected, or never existed.
    case gone
    case full, tooMany, unreadable, wrongApp(String), unreachable(String), refused(Int)

    public var errorDescription: String? {
        switch self {
        case .gone: "连接已断开"
        case .full: "手机太久没有收取，信箱已满"
        case .tooMany: "今天连接的次数太多了，请明天再试"
        case .unreadable: "内容无法解密"
        case .wrongApp(let name): "扫码的是「\(name)」，不是要连接的应用"
        case .unreachable(let why): "连不上中转服务：\(why)"
        case .refused(let code): "中转服务返回 \(code)"
        }
    }
}

public struct AppLinkClient: Sendable {
    public static var defaultBase: URL {
        #if DEBUG
        if let s = ProcessInfo.processInfo.environment["WCE_LINK_URL"], let u = URL(string: s) { return u }
        #endif
        return URL(string: "https://link.babybearai.com")!
    }

    let base: URL
    let transport: ServiceClient.Transport

    public init(base: URL = AppLinkClient.defaultBase, transport: @escaping ServiceClient.Transport = ServiceClient.urlSession) {
        self.base = base
        self.transport = transport
    }

    private struct Status: Decodable { var state: String; var hello: String?; var profile: String?; var seen: Double? }
    private struct Receipts: Decodable { struct Item: Decodable { var id: String; var receipt: String }; var receipts: [Item] }

    @discardableResult
    private func call(_ method: String, _ link: String, _ sub: String = "", token: String, body: [String: Any]? = nil) async throws -> Data {
        var request = URLRequest(url: base.appendingPathComponent("v1/links/\(link)\(sub.isEmpty ? "" : "/" + sub)"), timeoutInterval: 20)
        request.httpMethod = method
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let data: Data, response: HTTPURLResponse
        do { (data, response) = try await transport(request) } catch { throw AppLinkError.unreachable(error.localizedDescription) }
        guard !(200..<300).contains(response.statusCode) else { return data }
        let code = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["error"] as? String
        switch code {
        case "gone": throw AppLinkError.gone
        case "full": throw AppLinkError.full
        case "too_many": throw AppLinkError.tooMany
        default: throw AppLinkError.refused(response.statusCode)
        }
    }

    // MARK: Connecting

    /// Lives only while the code is on screen.
    public struct Pairing: Sendable {
        let app: ConnectableApp
        let secret: Data
        let token: String
        let privateKey: P256.KeyAgreement.PrivateKey
        public let linkID: String
        /// What the QR code says.
        public let code: String
        public let expires: Date
    }

    public func startPairing(app: ConnectableApp, computerName: String) async throws -> Pairing {
        let s = AppLinkCrypto.random(16), key = P256.KeyAgreement.PrivateKey(), token = AppLinkCrypto.b64(AppLinkCrypto.random(32)), id = AppLinkCrypto.linkID(s)
        try await call("PUT", id, token: token)
        var parts = URLComponents()
        parts.queryItems = [URLQueryItem(name: "v", value: "1"), URLQueryItem(name: "app", value: app.id), URLQueryItem(name: "s", value: AppLinkCrypto.b64(s)),
                            URLQueryItem(name: "k", value: AppLinkCrypto.b64(key.publicKey.x963Representation)), URLQueryItem(name: "n", value: String(computerName.prefix(30)))]
        let code = base.appendingPathComponent("c").absoluteString + "#" + (parts.percentEncodedQuery ?? "").replacingOccurrences(of: "+", with: "%2B")
        return Pairing(app: app, secret: s, token: token, privateKey: key, linkID: id, code: code, expires: Date().addingTimeInterval(590))
    }

    /// nil while no phone has scanned the code yet.
    public func finishPairing(_ p: Pairing) async throws -> (AppConnection, AppLinkSecret)? {
        let status = try JSONDecoder().decode(Status.self, from: try await call("GET", p.linkID, token: p.token))
        guard status.state == "claimed", let sealed = status.hello else { return nil }
        struct Hello: Decodable { var pk: String; var profile: AppProfile }
        guard let hello = try? JSONDecoder().decode(Hello.self, from: AppLinkCrypto.open(sealed, key: AppLinkCrypto.helloKey(p.secret), link: p.linkID, what: "hello")),
              let theirs = AppLinkCrypto.data(hello.pk) else { throw AppLinkError.unreadable }
        guard hello.profile.app == p.app.id else { throw AppLinkError.wrongApp(String(hello.profile.name.prefix(20))) }
        let key = try AppLinkCrypto.sharedKey(p.privateKey, theirs, secret: p.secret)
        try await call("POST", p.linkID, "confirm", token: p.token)
        return (AppConnection(linkID: p.linkID, profile: hello.profile), AppLinkSecret(token: p.token, key: key))
    }

    public func disconnect(linkID: String, token: String) async throws { try await call("DELETE", linkID, token: token) }
    public func cancel(_ p: Pairing) async { try? await disconnect(linkID: p.linkID, token: p.token) }
    public func disconnect(_ c: AppConnection, _ s: AppLinkSecret) async throws { try await disconnect(linkID: c.linkID, token: s.token) }

    // MARK: Messages

    static let batch = 50
    static let maxText = 4000

    static func item(event: AutomationEvent, action: RuleAction) throws -> Data {
        var message: [String: Any] = ["at": event.occurredAt, "kind": event.kind, "chat": event.chatName, "sender": event.senderName, "text": String((event.body ?? event.text ?? "").prefix(maxText))]
        if let quote = event.quote, !quote.isEmpty { message["quote"] = String(quote.prefix(500)) }
        return try JSONSerialization.data(withJSONObject: ["v": 1, "use": action.useID ?? "", "options": action.options ?? [:], "message": message], options: [.sortedKeys])
    }

    /// Sending the same id again is harmless.
    func post(_ items: [(id: String, plain: Data)], _ c: AppConnection, _ s: AppLinkSecret) async throws {
        let sealed = try items.map { ["id": $0.id, "body": try AppLinkCrypto.seal($0.plain, key: s.key, link: c.linkID, what: "item", item: $0.id)] }
        try await call("POST", c.linkID, "items", token: s.token, body: ["items": sealed])
    }

    /// What the phone made of a message.
    struct Receipt: Decodable, Sendable { var id = ""; var result: String; var text: String
        enum CodingKeys: CodingKey { case result, text }
    }

    func receipts(_ c: AppConnection, _ s: AppLinkSecret) async throws -> [Receipt] {
        try JSONDecoder().decode(Receipts.self, from: try await call("GET", c.linkID, "receipts", token: s.token)).receipts.map { item in
            let plain = try? AppLinkCrypto.open(item.receipt, key: s.key, link: c.linkID, what: "receipt", item: item.id)
            var r = plain.flatMap { try? JSONDecoder().decode(Receipt.self, from: $0) } ?? Receipt(result: "failed", text: "手机返回的结果无法读取")
            r.id = item.id
            return r
        }
    }

    func acknowledge(_ ids: [String], _ c: AppConnection, _ s: AppLinkSecret) async throws {
        try await call("POST", c.linkID, "receipts/ack", token: s.token, body: ["ids": ids])
    }

    /// What the phone offers now, or nil when that has not changed since connecting.
    func profile(_ c: AppConnection, _ s: AppLinkSecret) async throws -> AppProfile? {
        let status = try JSONDecoder().decode(Status.self, from: try await call("GET", c.linkID, token: s.token))
        guard let sealed = status.profile, let plain = try? AppLinkCrypto.open(sealed, key: s.key, link: c.linkID, what: "profile"),
              let profile = try? JSONDecoder().decode(AppProfile.self, from: plain), profile.app == c.profile.app else { return nil }
        return profile
    }
}
