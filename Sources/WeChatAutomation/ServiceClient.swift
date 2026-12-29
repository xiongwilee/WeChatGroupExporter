import CryptoKit
import Foundation

/// Builds and sends the signed requests to external services.
public struct ServiceClient: Sendable {
    public typealias Transport = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

    enum Outcome: Sendable, Equatable {
        case ok
        case answer(String)
        case noAnswer
        case retry(String, after: TimeInterval?)
        case failed(String)
    }

    static let receiveTimeout: TimeInterval = 5
    static let answerTimeout: TimeInterval = 30
    static let maxAnswerLength = 500

    let transport: Transport

    public init(transport: @escaping Transport = ServiceClient.urlSession) {
        self.transport = transport
    }

    /// Never follows redirects, keeps no cookies or cache.
    public static let urlSession: Transport = { request in
        final class NoRedirect: NSObject, URLSessionTaskDelegate {
            func urlSession(_: URLSession, task _: URLSessionTask, willPerformHTTPRedirection _: HTTPURLResponse, newRequest _: URLRequest) async -> URLRequest? { nil }
        }
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCache = nil
        let session = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        return (data, http)
    }

    // MARK: Payload

    /// A stable stand-in for a WeChat id that differs for every service, so services cannot compare notes.
    public static func alias(_ prefix: String, _ wechatID: String, key: String) -> String {
        let mac = HMAC<SHA256>.authenticationCode(for: Data(wechatID.utf8), using: SymmetricKey(data: Data(key.utf8)))
        return prefix + "_" + mac.prefix(6).map { String(format: "%02x", $0) }.joined()
    }

    static func body(event: AutomationEvent, action: RuleAction, key: String) throws -> Data {
        var message: [String: Any] = ["id": alias("msg", event.messageKey, key: key), "type": event.kind, "mention_me": event.mention.rawValue]
        if action.kind == .ask {
            message["question"] = event.question ?? ""
        } else if action.includeText {
            message["text"] = event.body ?? event.text ?? ""
            if action.sendsEverything {
                if let url = event.url, !url.isEmpty { message["url"] = url }
                if let quote = event.quote { message["quote"] = quote }
            }
        }
        var payload: [String: Any] = [
            "schema_version": 1,
            "type": "message.created",
            "event_id": event.id,
            "occurred_at": timestamp(event.occurredAt),
            "group_id": alias("group", event.chatID, key: key),
            "message": message,
        ]
        if action.includeSender { payload["sender_id"] = alias("member", event.senderID, key: key) }
        return try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .withoutEscapingSlashes])
    }

    /// The body as shown in the history: the same fields, laid out for reading.
    static func readable(_ body: Data) -> String {
        guard let json = try? JSONSerialization.jsonObject(with: body),
              let data = try? JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) else { return String(decoding: body, as: UTF8.self) }
        return String(decoding: data, as: UTF8.self)
    }

    static func timestamp(_ unix: Int64) -> String {
        let f = ISO8601DateFormatter()
        f.timeZone = .current
        return f.string(from: Date(timeIntervalSince1970: TimeInterval(unix)))
    }

    public static func signature(key: String, timestamp: String, deliveryID: String, body: Data) -> String {
        var input = Data("\(timestamp)\n\(deliveryID)\n".utf8)
        input.append(body)
        let mac = HMAC<SHA256>.authenticationCode(for: input, using: SymmetricKey(data: Data(key.utf8)))
        return "sha256=" + mac.map { String(format: "%02x", $0) }.joined()
    }

    static func request(service: ExternalService, key: String, deliveryID: String, eventID: String, body: Data, now: Date) throws -> URLRequest {
        if let problem = ExternalService.urlProblem(service.url) { throw URLError(.badURL, userInfo: [NSLocalizedDescriptionKey: problem]) }
        guard let url = URL(string: service.url.trimmingCharacters(in: .whitespaces)) else { throw URLError(.badURL) }
        let stamp = String(Int(now.timeIntervalSince1970))
        var request = URLRequest(url: url, timeoutInterval: service.purpose == .answer ? answerTimeout : receiveTimeout)
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(deliveryID, forHTTPHeaderField: "Idempotency-Key")
        request.setValue(eventID, forHTTPHeaderField: "X-Event-Id")
        request.setValue(stamp, forHTTPHeaderField: "X-Timestamp")
        request.setValue(signature(key: key, timestamp: stamp, deliveryID: deliveryID, body: body), forHTTPHeaderField: "X-Signature")
        return request
    }

    // MARK: Sending

    func send(service: ExternalService, key: String, deliveryID: String, eventID: String, body: Data, now: Date) async -> Outcome {
        let data: Data, response: HTTPURLResponse
        do {
            (data, response) = try await transport(try Self.request(service: service, key: key, deliveryID: deliveryID, eventID: eventID, body: body, now: now))
        } catch {
            return .retry("连接失败：\(error.localizedDescription)", after: nil)
        }
        switch response.statusCode {
        case 200..<300:
            return service.purpose == .answer ? Self.answer(status: response.statusCode, data: data, eventID: eventID) : .ok
        case 300..<400:
            return .failed("服务返回了跳转（\(response.statusCode)），请直接填写最终地址")
        case 429, 500...:
            let after = response.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init).map { min(max($0, 0), 3600) }
            return .retry("服务返回 \(response.statusCode)", after: after)
        default:
            return .failed("服务返回 \(response.statusCode)")
        }
    }

    static func answer(status: Int, data: Data, eventID: String) -> Outcome {
        if status == 204 { return .noAnswer }
        guard status == 200 else { return .failed("提供回答时应返回 200 或 204，实际是 \(status)") }
        guard data.count <= 64 * 1024, let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return .failed("回答不是有效的 JSON") }
        guard json["event_id"] as? String == eventID else { return .failed("回答对应的不是这条消息（event_id 不一致）") }
        guard let reply = json["reply"] as? [String: Any], let text = (reply["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
            return .failed("回答是空的")
        }
        guard text.count <= maxAnswerLength else { return .failed("回答有 \(text.count) 字，超过 \(maxAnswerLength) 字上限") }
        return .answer(text)
    }

    /// Checks address, signature and reply format with a made-up message. Returns what to show the person.
    public func test(service: ExternalService, key: String) async -> (ok: Bool, message: String) {
        let eventID = "evt_test_\(UUID().uuidString.prefix(8).lowercased())"
        let event = AutomationEvent(id: eventID, sourceKey: "test", chatID: "test", chatName: "测试", messageKey: "test", senderID: "test", senderName: "测试",
                                    text: "这是一条测试消息", question: "这是一条测试消息", mention: service.purpose == .answer ? .yes : .no,
                                    occurredAt: Int64(Date().timeIntervalSince1970))
        guard let body = try? Self.body(event: event, action: RuleAction(kind: service.purpose == .answer ? .ask : .service), key: key) else { return (false, "无法生成测试消息") }
        switch await send(service: service, key: key, deliveryID: "test_\(eventID)", eventID: eventID, body: body, now: Date()) {
        case .ok: return (true, "连接正常，服务已收到测试消息")
        case .answer(let text): return (true, "连接正常，服务回答：\(text)")
        case .noAnswer: return (true, "连接正常，服务选择不回答")
        case .retry(let m, _), .failed(let m): return (false, m)
        }
    }
}
