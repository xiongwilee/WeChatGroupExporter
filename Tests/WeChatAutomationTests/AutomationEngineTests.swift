import SQLite3
import XCTest
@testable import WeChatAutomation
@testable import WeChatExporterCore

/// A made-up, really encrypted WeChat account that new messages can be added to.
final class FakeWeChat: @unchecked Sendable {
    static let me = "wxid_me_0001", alice = "wxid_alice_01", bob = "wxid_bob_02"
    static let housing = "11111@chatroom", team = "22222@chatroom", twin = "33333@chatroom"
    let base: URL
    var storage: URL { base.appendingPathComponent("\(Self.me)_ab12/db_storage") }
    let keys: WeChatKeyBundle
    private var nextID: Int64 = 1
    private let lock = NSLock()

    init(twinName: String = "另一个群") throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent("FakeWeChat_\(UUID().uuidString.prefix(6))")
        keys = WeChatKeyBundle(passphrase: "fake")
        try FileManager.default.createDirectory(at: base.appendingPathComponent("plain"), withIntermediateDirectories: true)
        let contact = try DemoDatasetBuilder.createSQLCipherReadyDB(at: plain("contact"))
        DemoDatasetBuilder.exec(contact, "CREATE TABLE contact (username TEXT PRIMARY KEY, nick_name TEXT, remark TEXT, alias TEXT, small_head_url TEXT); CREATE TABLE chat_room (username TEXT PRIMARY KEY, owner TEXT, ext_buffer BLOB);")
        for (id, name) in [(Self.me, "小熊助手"), (Self.alice, "小林"), (Self.bob, "小王"), (Self.housing, "样例看房群"), (Self.team, "项目讨论组"), (Self.twin, twinName)] {
            DemoDatasetBuilder.insertRow(contact, sql: "INSERT INTO contact VALUES (?, ?, '', '', '')", strings: [id, name])
        }
        for room in [Self.housing, Self.team, Self.twin] {
            DemoDatasetBuilder.insertChatRoom(contact, username: room, owner: Self.alice, ext: ChatRoomProtobufParser.encodeExtBuffer(members: [Self.me, Self.alice, Self.bob].map { .init(wxid: $0, groupNickname: "") }))
        }
        sqlite3_close(contact)
        let messages = try DemoDatasetBuilder.createSQLCipherReadyDB(at: plain("message_0"))
        DemoDatasetBuilder.exec(messages, "CREATE TABLE Name2Id (user_name TEXT PRIMARY KEY);")
        for id in [Self.me, Self.alice, Self.bob] { DemoDatasetBuilder.insertRow(messages, sql: "INSERT INTO Name2Id VALUES (?)", strings: [id]) }
        for room in [Self.housing, Self.team, Self.twin] { DemoDatasetBuilder.createMsgTable(messages, name: "Msg_" + WeChatDatabaseReader.md5Hex(room)) }
        sqlite3_close(messages)
        try publish("contact", "contact/contact.db", 1)
        try publish("message_0", "message/message_0.db", 2)
    }

    deinit { try? FileManager.default.removeItem(at: base) }

    private func plain(_ name: String) -> URL { base.appendingPathComponent("plain/\(name).db") }
    private func publish(_ name: String, _ rel: String, _ salt: UInt8) throws {
        _ = try SQLCipherDecryptor.encryptDatabaseForTesting(plaintextURL: plain(name), encryptedURL: storage.appendingPathComponent(rel), passphrase: Data("fake".utf8), salt: Data(repeating: salt, count: 16))
    }

    /// `mentions` nil leaves the metadata out, as if WeChat had not recorded any.
    func post(_ text: String, in room: String, from sender: String = FakeWeChat.alice, at date: Date = Date(), mentions: [String]? = [], serverID: Int64? = nil, type: Int = 1) {
        lock.lock()
        defer { lock.unlock() }
        var db: OpaquePointer?
        sqlite3_open(plain("message_0").path, &db)
        let table = "Msg_" + WeChatDatabaseReader.md5Hex(room)
        let own = sender == Self.me
        let senderRow: Int64 = [Self.me: 1, Self.alice: 2, Self.bob: 3][sender]!
        DemoDatasetBuilder.insertMsg(db!, table: table, localID: nextID, serverID: serverID ?? 9000 + nextID, type: type, senderID: senderRow, ts: Int64(date.timeIntervalSince1970), status: own ? 2 : 4, text: own ? text : "\(sender):\n\(text)")
        if let mentions {
            let list = mentions.isEmpty ? "" : "<atuserlist><![CDATA[\(mentions.joined(separator: ","))]]></atuserlist>"
            DemoDatasetBuilder.exec(db!, "UPDATE \"\(table)\" SET source = '<msgsource>\(list)</msgsource>' WHERE local_id = \(nextID)")
        }
        sqlite3_close(db)
        nextID += 1
        try! publish("message_0", "message/message_0.db", 2)
    }
}

final class FakeServer: @unchecked Sendable {
    private let lock = NSLock()
    private var _requests: [URLRequest] = []
    private var responses: [String: [(Int, [String: String], String)]] = [:]
    var requests: [URLRequest] { lock.lock(); defer { lock.unlock() }; return _requests }
    func bodies(_ path: String) -> [[String: Any]] {
        requests.filter { $0.url!.path == path }.map { try! JSONSerialization.jsonObject(with: $0.httpBody!) as! [String: Any] }
    }
    /// Queued replies for a path; the last one repeats. "$EVENT" becomes the event id.
    func respond(_ path: String, _ list: (Int, [String: String], String)...) { lock.lock(); responses[path] = list; lock.unlock() }

    func handle(_ r: URLRequest) -> (Data, HTTPURLResponse) {
        lock.lock()
        defer { lock.unlock() }
        _requests.append(r)
        let path = r.url!.path
        var next: (Int, [String: String], String) = (200, [:], "")
        if var list = responses[path], !list.isEmpty {
            next = list.count > 1 ? list.removeFirst() : list[0]
            responses[path] = list
        }
        let body = next.2.replacingOccurrences(of: "$EVENT", with: r.value(forHTTPHeaderField: "X-Event-Id") ?? "")
        return (Data(body.utf8), HTTPURLResponse(url: r.url!, statusCode: next.0, httpVersion: nil, headerFields: next.1)!)
    }
}

final class FakeReplies: ReplySending, @unchecked Sendable {
    private let lock = NSLock()
    private var _sent: [(String, ReplyTarget)] = []
    var sent: [(String, ReplyTarget)] { lock.lock(); defer { lock.unlock() }; return _sent }
    var blocked: String?
    var version = "4.2"
    var behaviour: @Sendable (String, ReplyTarget) -> ReplyResult
    init(_ behaviour: @escaping @Sendable (String, ReplyTarget) -> ReplyResult) { self.behaviour = behaviour }
    func obstacle() async -> String? { blocked }
    func clientVersion() async -> String { version }
    func record(_ text: String, _ target: ReplyTarget) { lock.lock(); _sent.append((text, target)); lock.unlock() }
    func send(_ text: String, to target: ReplyTarget) async -> ReplyResult {
        record(text, target)
        return behaviour(text, target)
    }
}

final class AutomationEngineTests: XCTestCase {
    var wechat: FakeWeChat!
    var server = FakeServer()
    var mails = SentBox()
    var replies: FakeReplies!
    var store: AutomationStore!
    var env: AutomationEnvironment!
    let housing = ExternalService(name: "房源服务", url: "http://127.0.0.1:8787/events/housing", purpose: .receive)
    let assistant = ExternalService(name: "值班助手", url: "http://127.0.0.1:8787/ask", purpose: .answer)

    override func setUpWithError() throws { prepare(try FakeWeChat()) }

    func prepare(_ w: FakeWeChat) {
        wechat = w
        server = FakeServer()
        mails = SentBox()
        replies = FakeReplies { text, target in w.post(text, in: target.chatID, from: FakeWeChat.me); return .handedOver }
        store = AutomationStore(directory: w.base.appendingPathComponent("store"))
        let server = server, mails = mails
        env = AutomationEnvironment(sendMail: { m, _, _ in mails.append(m) }, smtpPassword: { _ in "pw" }, keyBundle: { w.keys }, signingKey: { "key-\($0.uuidString.prefix(4))" },
                                    services: ServiceClient { server.handle($0) }, replies: replies)
        env.confirmAttempts = 2
        env.confirmInterval = 0.05
        env.replyInterval = 0.05
    }

    override func tearDown() { wechat = nil }

    func rule(_ actions: RuleAction..., name: String = "房源", chats: [String] = [FakeWeChat.housing], keywords: [String] = []) -> AutomationRule {
        AutomationRule(name: name, enabled: true, activeSince: Date().addingTimeInterval(-30), scope: ChatScope(chats: chats.map { ChatRef(id: $0, name: $0) }), keywords: keywords, actions: actions)
    }

    func askRule(chats: [String] = [FakeWeChat.team], auto: Bool = false) -> AutomationRule {
        var r = rule(RuleAction(kind: .ask, serviceID: assistant.id, autoReply: auto), name: "问答", chats: chats)
        r.onlyMentionsMe = true
        return r
    }

    @discardableResult
    func configure(_ rules: AutomationRule..., change: (inout AutomationConfig) -> Void = { _ in }) throws -> AutomationConfig {
        var c = AutomationConfig(source: DigestSource(kind: .account, path: wechat.storage.path, label: "测试"), smtp: SMTPSettings(username: "me@example.com"), services: [housing, assistant], rules: rules)
        change(&c)
        for r in c.rules where r.enabled { XCTAssertEqual(c.problems(of: r), []) }
        try store.saveConfig(c)
        return c
    }

    func makeEngine() throws -> AutomationEngine { try AutomationEngine(store: store, environment: env) }
    func round(_ e: AutomationEngine, at date: Date = Date()) async { await e.tick(now: date); await e.drain() }
    func states(_ kind: RuleAction.Kind) throws -> [Delivery.State] { try store.openDatabase().deliveries().filter { $0.kind == kind }.map(\.state).reversed() }

    // MARK: Milestone: read, match, deliver once

    func testMatchingMessageReachesServiceOnceAcrossRestart() async throws {
        wechat.post("昨天就降价了", in: FakeWeChat.housing, at: Date().addingTimeInterval(-3600))
        try configure(rule(RuleAction(kind: .service, serviceID: housing.id), keywords: ["降价"]))
        var engine = try makeEngine()
        await round(engine)
        XCTAssertEqual(server.requests.count, 0, "messages from before the rule was enabled stay private")

        wechat.post("样例房源降价 10 万", in: FakeWeChat.housing)
        wechat.post("今晚吃什么", in: FakeWeChat.housing)
        wechat.post("这里也降价", in: FakeWeChat.team)
        wechat.post("我自己说降价", in: FakeWeChat.housing, from: FakeWeChat.me)
        await round(engine)
        let body = try XCTUnwrap(server.bodies("/events/housing").first)
        XCTAssertEqual(server.requests.count, 1)
        XCTAssertEqual((body["message"] as? [String: Any])?["text"] as? String, "样例房源降价 10 万")
        XCTAssertEqual(body["type"] as? String, "message.created")
        XCTAssertNil(body["sender_id"])
        let raw = String(decoding: server.requests[0].httpBody!, as: UTF8.self)
        for secret in ["chatroom", "wxid", "看房群", "小林"] { XCTAssertFalse(raw.contains(secret), secret) }

        // Restart: nothing is sent again.
        await engine.stop()
        engine = try makeEngine()
        await round(engine)
        XCTAssertEqual(server.requests.count, 1)

        // Two identical messages are two events; one message stored twice is one.
        wechat.post("降价", in: FakeWeChat.housing, serverID: 501)
        wechat.post("降价", in: FakeWeChat.housing, serverID: 502)
        wechat.post("降价", in: FakeWeChat.housing, serverID: 502)
        await round(engine)
        XCTAssertEqual(server.requests.count, 3)
        XCTAssertEqual(Set(server.bodies("/events/housing").map { $0["event_id"] as! String }).count, 3)
    }

    func testMessageArrivingLateWithOlderTimeIsStillFound() async throws {
        try configure(rule(RuleAction(kind: .service, serviceID: housing.id)))
        let engine = try makeEngine()
        wechat.post("后发先到", in: FakeWeChat.housing)
        await round(engine)
        wechat.post("先发后到", in: FakeWeChat.housing, at: Date().addingTimeInterval(-20))
        await round(engine)
        XCTAssertEqual(server.requests.count, 2)
    }

    func testRequestIsSignedAndRetriedWithSameID() async throws {
        server.respond("/events/housing", (500, [:], ""), (429, ["Retry-After": "90"], ""), (200, [:], ""))
        try configure(rule(RuleAction(kind: .service, serviceID: housing.id), RuleAction(kind: .email, recipients: ["me@example.com"])))
        let engine = try makeEngine()
        wechat.post("你好", in: FakeWeChat.housing)
        await round(engine)
        XCTAssertEqual(mails.count, 1, "a failing service does not hold up the mail")
        XCTAssertEqual(try states(.service), [.pending])
        await round(engine)
        XCTAssertEqual(server.requests.count, 1, "waits before retrying")
        await round(engine, at: Date().addingTimeInterval(11))
        XCTAssertEqual(server.requests.count, 2)
        await round(engine, at: Date().addingTimeInterval(70))
        XCTAssertEqual(server.requests.count, 2, "honours Retry-After")
        await round(engine, at: Date().addingTimeInterval(100))
        XCTAssertEqual(try states(.service), [.succeeded])
        XCTAssertEqual(mails.count, 1)

        let ids = Set(server.requests.map { $0.value(forHTTPHeaderField: "Idempotency-Key")! })
        XCTAssertEqual(ids.count, 1)
        for r in server.requests {
            let expected = ServiceClient.signature(key: "key-\(housing.id.uuidString.prefix(4))", timestamp: r.value(forHTTPHeaderField: "X-Timestamp")!, deliveryID: ids.first!, body: r.httpBody!)
            XCTAssertEqual(r.value(forHTTPHeaderField: "X-Signature"), expected)
        }
        // Known answer, so receivers in other languages can be checked against it.
        XCTAssertEqual(ServiceClient.signature(key: "k", timestamp: "1", deliveryID: "d", body: Data("{}".utf8)), "sha256=" + Self.knownSignature)
    }

    // printf '1\nd\n{}' | openssl dgst -sha256 -hmac k
    static let knownSignature = "fbc2fffd1303b400dfe43874ecbc8451420d493c20290f77bd1bd403c87435c0"

    func testRedirectAndClientErrorsAreNotRetried() async throws {
        server.respond("/events/housing", (302, ["Location": "https://elsewhere.example"], ""), (404, [:], ""))
        try configure(rule(RuleAction(kind: .service, serviceID: housing.id)))
        let engine = try makeEngine()
        wechat.post("一", in: FakeWeChat.housing)
        await round(engine)
        wechat.post("二", in: FakeWeChat.housing)
        await round(engine)
        XCTAssertEqual(try states(.service), [.failed, .failed])
    }

    func testChangedTargetAndDisabledRuleDropQueuedMessages() async throws {
        server.respond("/events/housing", (500, [:], ""))
        let r = rule(RuleAction(kind: .service, serviceID: housing.id))
        try configure(r)
        let engine = try makeEngine()
        wechat.post("一", in: FakeWeChat.housing)
        await round(engine)
        var moved = housing
        moved.url = "http://127.0.0.1:8787/new"
        try configure(r) { $0.services[0] = moved }
        await round(engine, at: Date().addingTimeInterval(20))
        XCTAssertEqual(try states(.service), [.skipped])
        XCTAssertEqual(server.bodies("/new").count, 0)
    }

    func testDisablingAndReenablingDoesNotReplayTheGap() async throws {
        var r = rule(RuleAction(kind: .service, serviceID: housing.id))
        try configure(r)
        let engine = try makeEngine()
        await round(engine)
        r.enabled = false
        try configure(r)
        await round(engine)
        wechat.post("停用期间", in: FakeWeChat.housing, at: Date().addingTimeInterval(-10))
        r.enabled = true
        r.activeSince = Date().addingTimeInterval(-5)
        try configure(r)
        await round(engine)
        XCTAssertEqual(server.requests.count, 0)
    }

    // MARK: Questions

    func answer(_ text: String) -> (Int, [String: String], String) { (200, [:], #"{"event_id":"$EVENT","reply":{"text":"\#(text)"}}"#) }

    func testOnlyRealMentionsAreAnsweredAndWaitForConfirmation() async throws {
        server.respond("/ask", answer("今天由小林值班。"))
        try configure(askRule())
        let engine = try makeEngine()
        await round(engine)
        wechat.post("@小熊助手\u{2005}今天谁值班？", in: FakeWeChat.team, mentions: [FakeWeChat.me])
        wechat.post("@小熊助手 手打的", in: FakeWeChat.team, mentions: [])
        wechat.post("@小熊助手 没有元数据", in: FakeWeChat.team, mentions: nil)
        wechat.post("@所有人 开会", in: FakeWeChat.team, mentions: ["notify@all"])
        wechat.post("@小熊助手\u{2005}", in: FakeWeChat.team, mentions: [FakeWeChat.me])
        await round(engine)
        let asked = server.bodies("/ask")
        XCTAssertEqual(asked.count, 1)
        let message = try XCTUnwrap(asked[0]["message"] as? [String: Any])
        XCTAssertEqual(message["question"] as? String, "今天谁值班？")
        XCTAssertNil(message["text"])
        XCTAssertEqual(try states(.ask), [.awaiting, .skipped, .skipped])
        XCTAssertEqual(replies.sent.count, 0)

        let waiting = try XCTUnwrap(try store.openDatabase().deliveries(states: [.awaiting]).first)
        try await engine.confirmReply(waiting.id)
        await engine.drain()
        XCTAssertEqual(replies.sent.map(\.0), ["今天由小林值班。"])
        XCTAssertEqual(replies.sent[0].1.chatID, FakeWeChat.team)
        XCTAssertEqual(try store.openDatabase().delivery(waiting.id)?.state, .succeeded)
        XCTAssertEqual(try store.openDatabase().passedChecks(chatID: FakeWeChat.team, client: "4.2"), 1)
        // Its own reply starts nothing, and confirming twice sends nothing.
        try await engine.confirmReply(waiting.id)
        await round(engine)
        XCTAssertEqual(replies.sent.count, 1)
        XCTAssertEqual(server.bodies("/ask").count, 1)
    }

    func testAutomaticReplyNeedsPassedChecksOnThisVersion() async throws {
        server.respond("/ask", answer("好"))
        try configure(askRule(auto: true))
        let engine = try makeEngine()
        await round(engine)
        wechat.post("@小熊助手 一", in: FakeWeChat.team, mentions: [FakeWeChat.me])
        await round(engine)
        XCTAssertEqual(try states(.ask), [.awaiting])

        let db = try store.openDatabase()
        for _ in 0..<AutomationDatabase.requiredChecks { try db.recordCheckPassed(chatID: FakeWeChat.team, client: "4.2") }
        wechat.post("@小熊助手 二", in: FakeWeChat.team, mentions: [FakeWeChat.me])
        await round(engine)
        XCTAssertEqual(replies.sent.count, 1)
        XCTAssertEqual(try states(.ask), [.awaiting, .succeeded])

        // Too old: not even asked.
        wechat.post("@小熊助手 三", in: FakeWeChat.team, at: Date().addingTimeInterval(-15), mentions: [FakeWeChat.me])
        replies.version = "4.3"
        await round(engine)
        XCTAssertEqual(try states(.ask), [.awaiting, .succeeded, .awaiting], "a WeChat update asks for confirmation again")
    }

    func testReplyLandingElsewhereIsReportedAndStopsAutomation() async throws {
        let w = wechat!
        replies.behaviour = { text, _ in w.post(text, in: FakeWeChat.twin, from: FakeWeChat.me); return .handedOver }
        server.respond("/ask", answer("机密"))
        try configure(askRule())
        let engine = try makeEngine()
        let db = try store.openDatabase()
        try db.recordCheckPassed(chatID: FakeWeChat.housing, client: "4.2")
        await round(engine)
        wechat.post("@小熊助手 一", in: FakeWeChat.team, mentions: [FakeWeChat.me])
        await round(engine)
        let id = try XCTUnwrap(try db.deliveries(states: [.awaiting]).first).id
        try await engine.confirmReply(id)
        await engine.drain()
        let result = try XCTUnwrap(try db.delivery(id))
        XCTAssertEqual(result.state, .failed)
        XCTAssertTrue(result.note?.contains("另一个群") ?? false, result.note ?? "")
        XCTAssertEqual(try db.passedChecks(chatID: FakeWeChat.housing, client: "4.2"), 0)
    }

    func testUnconfirmedReplyIsNeverResent() async throws {
        replies.behaviour = { _, _ in .handedOver }
        server.respond("/ask", answer("好"))
        try configure(askRule())
        let engine = try makeEngine()
        await round(engine)
        wechat.post("@小熊助手 一", in: FakeWeChat.team, mentions: [FakeWeChat.me])
        await round(engine)
        try await engine.confirmReply(try XCTUnwrap(try store.openDatabase().deliveries(states: [.awaiting]).first).id)
        await engine.drain()
        await round(engine)
        XCTAssertEqual(try states(.ask), [.uncertain])
        XCTAssertEqual(replies.sent.count, 1)
    }

    func testSameNamedGroupsPauseAndObstaclesNeverSend() async throws {
        prepare(try FakeWeChat(twinName: "项目讨论组"))
        server.respond("/ask", answer("好"))
        let r = askRule()
        try configure(r)
        let engine = try makeEngine()
        await round(engine)
        wechat.post("@小熊助手 一", in: FakeWeChat.team, mentions: [FakeWeChat.me])
        await round(engine)
        let db = try store.openDatabase()
        let id = try XCTUnwrap(try db.deliveries(states: [.awaiting]).first).id
        try await engine.confirmReply(id)
        await engine.drain()
        XCTAssertTrue(try db.delivery(id)?.note?.contains("同名") ?? false)
        replies.blocked = "屏幕已锁定"
        try await engine.confirmReply(id)
        await engine.drain()
        XCTAssertTrue(try db.delivery(id)?.note?.contains("锁定") ?? false)
        try configure(r) { $0.paused = true }
        try await engine.confirmReply(id)
        await engine.drain()
        XCTAssertTrue(try db.delivery(id)?.note?.contains("暂停") ?? false)
        XCTAssertEqual(try db.delivery(id)?.state, .awaiting)
        XCTAssertEqual(replies.sent.count, 0)
    }

    func testBadAnswersAreNotUsed() {
        func check(_ body: String, status: Int = 200) -> ServiceClient.Outcome { ServiceClient.answer(status: status, data: Data(body.utf8), eventID: "evt_1") }
        XCTAssertEqual(check(#"{"event_id":"evt_1","reply":{"text":" 好 "},"group_id":"other"}"#), .answer("好"))
        XCTAssertEqual(check("", status: 204), .noAnswer)
        for bad in [#"{"event_id":"evt_2","reply":{"text":"好"}}"#, #"{"event_id":"evt_1","reply":{"text":"  "}}"#, "你好", #"{"event_id":"evt_1"}"#,
                    #"{"event_id":"evt_1","reply":{"text":"\#(String(repeating: "长", count: 501))"}}"#] {
            guard case .failed = check(bad) else { return XCTFail(bad) }
        }
    }

    func testQuestionExtraction() {
        XCTAssertEqual(MessageMatcher.question(in: "@小熊助手\u{2005}今天谁值班？", myNames: ["小熊助手"]), "今天谁值班？")
        XCTAssertEqual(MessageMatcher.question(in: "请问 @小熊助手 @小王 谁值班", myNames: ["小熊", "小熊助手"]), "请问 @小王 谁值班")
        XCTAssertNil(MessageMatcher.question(in: "@小熊助手二号 你好", myNames: ["小熊助手"]))
        XCTAssertNil(MessageMatcher.question(in: "@小熊助手\u{2005}", myNames: ["小熊助手"]))
    }

    // MARK: Recovery, retention, scheduled mail, migration

    func testInterruptedWorkAndExpiredText() async throws {
        try configure(rule(RuleAction(kind: .service, serviceID: housing.id), RuleAction(kind: .email, recipients: ["me@example.com"])))
        server.respond("/events/housing", (500, [:], ""))
        var engine = try makeEngine()
        wechat.post("你好", in: FakeWeChat.housing)
        await round(engine)
        let db = try store.openDatabase()
        for d in try db.deliveries() { try db.move(d.id, from: [d.state], to: .running) }
        engine = try makeEngine()
        XCTAssertEqual(try states(.service), [.pending])
        XCTAssertEqual(try states(.email), [.uncertain])

        await round(engine, at: Date().addingTimeInterval(25 * 3600))
        XCTAssertEqual(try states(.service), [.skipped])
        XCTAssertEqual(try db.deliveries().first?.text, "你好", "the history keeps the message as long as the record")
        await round(engine, at: Date().addingTimeInterval(8 * 24 * 3600))
        XCTAssertEqual(try db.deliveries().count, 0)
    }

    // MARK: History

    func testHistoryShowsWhatWasSent() async throws {
        server.respond("/ask", answer("小林"))
        let r = rule(RuleAction(kind: .service, serviceID: housing.id), RuleAction(kind: .email, recipients: ["me@example.com"]))
        let q = askRule()
        try configure(r, q)
        let engine = try makeEngine()
        await round(engine)
        wechat.post("降价一", in: FakeWeChat.housing)
        wechat.post("降价二", in: FakeWeChat.housing)
        wechat.post("@小熊助手 谁值班", in: FakeWeChat.team, mentions: [FakeWeChat.me])
        await round(engine)

        let db = try store.openDatabase()
        let history = try db.deliveries(ruleID: r.id)
        XCTAssertEqual(history.count, 4)
        let mailed = history.filter { $0.kind == .email }
        XCTAssertEqual(Set(mailed.map(\.contentID)).count, 1, "one mail, one content")
        let mail = try XCTUnwrap(try db.content(try XCTUnwrap(mailed[0].contentID)))
        XCTAssertTrue(mail.contains("me@example.com") && mail.contains("降价一") && mail.contains("降价二"))
        let sent = try XCTUnwrap(try db.content(try XCTUnwrap(history.first { $0.kind == .service && $0.text == "降价一" }?.contentID)))
        XCTAssertTrue(sent.contains("降价一") && sent.contains("group_"))
        let asked = try XCTUnwrap(try db.deliveries(ruleID: q.id).first)
        XCTAssertTrue(try db.content(try XCTUnwrap(asked.contentID))?.contains("谁值班") ?? false)

        // Clearing one rule leaves the other, and never makes an old message new again.
        try db.clearHistory(ruleID: r.id)
        XCTAssertEqual(try db.deliveries(ruleID: r.id).count, 0)
        XCTAssertNil(try db.content(try XCTUnwrap(mailed[0].contentID)))
        XCTAssertEqual(try db.deliveries(ruleID: q.id).first?.question, "谁值班")
        XCTAssertEqual(try db.query("SELECT count(*) FROM events WHERE text LIKE '降价%'") { $0.int(0) }, [0])
        await engine.stop()
        await round(try makeEngine())
        XCTAssertEqual(server.bodies("/events/housing").count, 2)
        XCTAssertEqual(mails.count, 1)
    }

    func testShorterRetentionDeletesAtOnceButStillRemembersMessages() async throws {
        let r = rule(RuleAction(kind: .service, serviceID: housing.id))
        try configure(r)
        let engine = try makeEngine()
        wechat.post("你好", in: FakeWeChat.housing)
        await round(engine)
        let db = try store.openDatabase()
        let later = Date().addingTimeInterval(3 * 86_400)
        await round(engine, at: later)
        XCTAssertEqual(try db.deliveries().count, 1)
        try configure(r) { $0.keepsRecordsForDays = 1 }
        await round(engine, at: later.addingTimeInterval(5))
        XCTAssertEqual(try db.deliveries().count, 0)
        XCTAssertEqual(try db.query("SELECT count(*) FROM contents") { $0.int(0) }, [0])
        XCTAssertEqual(try db.query("SELECT text FROM events") { $0.text(0) }, [nil])
    }

    /// Settings and records written by 1.1.0.
    func testOpensFilesOfTheFirstVersion() throws {
        let c = try configure(rule(RuleAction(kind: .service, serviceID: housing.id)))
        XCTAssertFalse(String(decoding: try Data(contentsOf: store.configURL), as: UTF8.self).contains("drafts"))
        XCTAssertEqual(try store.loadConfig().rules.count, c.rules.count)
        var db: OpaquePointer?
        sqlite3_open(store.databaseURL.path, &db)
        sqlite3_exec(db, """
        CREATE TABLE events (id TEXT PRIMARY KEY, source TEXT, chat TEXT, chat_name TEXT, message_key TEXT, sender_id TEXT, sender_name TEXT,
            text TEXT, question TEXT, mention TEXT, occurred_at INTEGER, received_at REAL, UNIQUE (source, chat, message_key));
        INSERT INTO events VALUES ('e', 's', 'c', '群', 'k', 'a', '小林', '旧消息', NULL, 'no', 1, 1);
        CREATE TABLE deliveries (id TEXT PRIMARY KEY, event_id TEXT, rule_id TEXT, rule_name TEXT, action_id TEXT, kind TEXT, target_name TEXT, fingerprint TEXT,
            state TEXT, attempts INTEGER DEFAULT 0, next_at REAL, note TEXT, reply TEXT, auto INTEGER DEFAULT 0, created_at REAL, updated_at REAL, UNIQUE (event_id, rule_id, action_id));
        INSERT INTO deliveries VALUES ('d', 'e', '\(c.rules[0].id.uuidString)', '旧', '\(UUID().uuidString)', 'service', '服务', '', 'succeeded', 1, 0, NULL, NULL, 0, 1, 1);
        """, nil, nil, nil)
        sqlite3_close(db)
        for _ in 0..<2 {
            let old = try store.openDatabase().deliveries(ruleID: c.rules[0].id)
            XCTAssertEqual(old.map(\.ruleName), ["旧"])
            XCTAssertNil(old[0].contentID)
            XCTAssertEqual(old[0].text, "旧消息")
            let event = try XCTUnwrap(store.openDatabase().event("e"))
            XCTAssertEqual([event.kind, event.text, event.body], ["text", "旧消息", nil])
        }
    }

    // MARK: Drafts

    func testSavingAndRunningAreSeparate() {
        let r = rule(RuleAction(kind: .service, serviceID: housing.id))
        var c = AutomationConfig(services: [housing], rules: [r])
        let now = Date().addingTimeInterval(500)
        var edited = r
        edited.keywords = ["急售"]
        c.setDraft(edited)
        c.stop(r.id)
        XCTAssertTrue(c.hasDraft(r.id), "stopping keeps open changes")
        c.save(r.id, now: now)
        XCTAssertEqual(c.rules[0].keywords, ["急售"])
        XCTAssertFalse(c.rules[0].enabled, "saving does not start a rule")
        c.enable(r.id, now: now)
        XCTAssertTrue(c.rules[0].enabled)
        XCTAssertEqual(c.rules[0].activeSince, now, "nothing from while it was off")
        edited.keywords = ["降价"]
        c.setDraft(edited)
        c.save(r.id)
        XCTAssertTrue(c.rules[0].enabled, "saving does not stop a rule")
        c.stop(r.id)
        edited.keywords = ["出租"]
        c.setDraft(edited)
        c.enable(r.id)
        XCTAssertEqual(c.runnableRules.map(\.keywords), [["出租"]], "switching on takes open changes along")
        XCTAssertFalse(c.hasDraft(r.id))
    }

    // MARK: Whole messages

    static let link = "<msg><appmsg><title>样例房源降价</title><des>三室两厅</des><type>5</type><url>https://example.com/house?id=1&amp;from=group</url></appmsg></msg>"
    static let reply = "<msg><appmsg><title>这套降价了吗</title><type>57</type><refermsg><type>49</type><displayname>小王</displayname><content>\(link.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;"))</content></refermsg></appmsg></msg>"

    func testLinksAndQuotesArriveWhole() async throws {
        _ = try configure(rule(RuleAction(kind: .service, serviceID: housing.id), keywords: ["降价"]))
        let engine = try makeEngine()
        await round(engine)
        wechat.post(Self.link, in: FakeWeChat.housing, type: 49)
        await round(engine)
        wechat.post(Self.reply, in: FakeWeChat.housing, type: 49)
        await round(engine)
        let messages = server.bodies("/events/housing").map { $0["message"] as! [String: Any] }
        XCTAssertEqual(messages.count, 2)
        XCTAssertEqual(messages[0]["type"] as? String, "link")
        XCTAssertEqual(messages[0]["url"] as? String, "https://example.com/house?id=1&from=group")
        XCTAssertEqual(messages[0]["text"] as? String, "[链接] 样例房源降价\n三室两厅\nhttps://example.com/house?id=1&from=group")
        XCTAssertEqual(messages[1]["text"] as? String, "这套降价了吗")
        XCTAssertEqual(messages[1]["quote"] as? String, "引用 小王：[链接] 样例房源降价 (https://example.com/house?id=1&from=group)")
        let records = try store.openDatabase().deliveries()
        XCTAssertTrue(records.allSatisfy { $0.text!.contains("https://example.com/house?id=1&from=group") })
    }

    func testRulesFromBeforeSendNoMoreThanAgreed() async throws {
        var action = RuleAction(kind: .service, serviceID: housing.id)
        action.everything = nil
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(action), as: UTF8.self).contains("everything"), "same as a 1.1.1 file")
        _ = try configure(rule(action, keywords: ["降价"]))
        let engine = try makeEngine()
        await round(engine)
        wechat.post(Self.link, in: FakeWeChat.housing, type: 49)
        wechat.post(Self.reply, in: FakeWeChat.housing, type: 49)
        await round(engine)
        let messages = server.bodies("/events/housing").map { $0["message"] as! [String: Any] }
        XCTAssertEqual(messages.map { $0["text"] as? String }, ["这套降价了吗"])
        XCTAssertNil(messages[0]["quote"])
    }

    func testAddressesDoNotTriggerKeywordsButOpen() throws {
        XCTAssertEqual(WebLinks.ranges(in: "看https://a.com/x_(1)，或(http://b.cn/?q=1)。javascript:alert(1)").map(\.url.absoluteString), ["https://a.com/x_(1)", "http://b.cn/?q=1"])
        XCTAssertEqual(MailComposer.richText("降价 https://a.com/降?a=1&b=\"x", keywords: ["降价", "a"]).components(separatedBy: "<a href=\"https://a.com/\"").count, 2)
        XCTAssertTrue(MailComposer.richText("https://a.com/?a=1&b=2", keywords: ["a"]).contains("href=\"https://a.com/?a=1&amp;b=2\""))
        let parsed = MessageContentParser.parse(type: 49, rawContent: Self.link)
        let message = ChatMessage(localID: 1, serverID: 1, sortSeq: 1, timestamp: 1, isoTime: "", localTime: "", groupID: FakeWeChat.housing, groupName: "",
                                  sender: SenderInfo(wxid: FakeWeChat.alice, displayName: "小林"), messageType: 49, messageTypeLabel: parsed.messageTypeLabel, content: parsed.displayText, link: parsed.link)
        var r = rule(RuleAction(kind: .email))
        r.keywords = ["example"]
        XCTAssertFalse(MessageMatcher.matches(message, rule: r, mention: .unknown))
        r.keywords = ["三室"]
        XCTAssertTrue(MessageMatcher.matches(message, rule: r, mention: .unknown))
    }

    func testDraftsNeverRunUntilSaved() async throws {
        let r = rule(RuleAction(kind: .service, serviceID: housing.id), keywords: ["降价"])
        var c = try configure(r)
        XCTAssertFalse(c.canSave(r.id), "nothing changed")
        var edited = r
        edited.keywords = ["急售"]
        c.setDraft(edited)
        XCTAssertTrue(c.canSave(r.id))
        try store.saveConfig(c)
        c = try store.loadConfig()
        XCTAssertEqual(c.editing(r.id)?.keywords, ["急售"], "a draft survives a restart")

        let engine = try makeEngine()
        await round(engine)
        wechat.post("急售", in: FakeWeChat.housing)
        await round(engine)
        XCTAssertEqual(server.requests.count, 0)
        wechat.post("降价", in: FakeWeChat.housing)
        await round(engine)
        XCTAssertEqual(server.requests.count, 1)

        c.save(r.id)
        XCTAssertFalse(c.hasDraft(r.id))
        XCTAssertFalse(c.canSave(r.id))
        try store.saveConfig(c)
        wechat.post("又一套急售", in: FakeWeChat.housing)
        await round(engine)
        XCTAssertEqual(server.requests.count, 2, "only messages after saving")
    }

    func testDraftBookkeeping() {
        let r = rule(RuleAction(kind: .service, serviceID: housing.id))
        var c = AutomationConfig(services: [housing], rules: [r])
        var edited = r
        edited.name = "新名字"
        c.setDraft(edited)
        let now = Date().addingTimeInterval(500)
        c.save(r.id, now: now)
        XCTAssertEqual(c.rules[0].name, "新名字")
        XCTAssertEqual(c.rules[0].activeSince, r.activeSince, "a new name does not restart the rule")
        edited.scope.chats.append(ChatRef(id: FakeWeChat.team, name: "项目讨论组"))
        c.setDraft(edited)
        c.save(r.id, now: now)
        XCTAssertEqual(c.rules[0].activeSince, now)

        // Typing something and taking it back is no change.
        edited = c.rules[0]
        edited.keywords = ["降"]
        c.setDraft(edited)
        edited.keywords = []
        c.setDraft(edited)
        XCTAssertFalse(c.hasDraft(r.id))

        // Incomplete edits can be kept as a draft but not saved; the running version is untouched.
        edited.actions = []
        c.setDraft(edited)
        XCTAssertFalse(c.canSave(r.id))
        c.save(r.id)
        XCTAssertEqual(c.runnableRules.map(\.actions.count), [1])

        c.discardDraft(r.id)
        c.stop(r.id)
        XCTAssertTrue(c.runnableRules.isEmpty)
        XCTAssertTrue(c.canEnable(r.id), "a stopped rule can be switched on again")
        c.setDraft(edited)
        XCTAssertFalse(c.canEnable(r.id), "incomplete")
        XCTAssertTrue(c.canSave(r.id), "a stopped rule may be saved half done")
        c.deleteRule(r.id)
        XCTAssertNil(c.drafts)
    }

    func testScheduledMailSendsOnlyNewMatchesAndKeepsPositionOnFailure() async throws {
        let action = RuleAction(kind: .email, recipients: ["me@example.com"], schedule: DigestSchedule(kind: .hourly, intervalHours: 1))
        try configure(rule(action, keywords: ["降价"]))
        wechat.post("降价一", in: FakeWeChat.housing, at: Date().addingTimeInterval(-10))
        let engine = try makeEngine()
        await round(engine)
        XCTAssertEqual(mails.count, 0, "waits for its time")
        let later = Date().addingTimeInterval(3600)
        await round(engine, at: later)
        XCTAssertEqual(mails.count, 1)
        XCTAssertTrue(mails.first!.text.contains("降价一"))
        let record = try XCTUnwrap(try store.openDatabase().deliveries(ruleID: try store.loadConfig().rules[0].id).first?.contentID)
        XCTAssertTrue(try store.openDatabase().content(record)?.contains("降价一") ?? false)
        await round(engine, at: later.addingTimeInterval(3700))
        XCTAssertEqual(mails.count, 1, "nothing new, no mail")

        // The engine still has the chat list from before this message.
        wechat.post("降价二", in: FakeWeChat.housing, at: later.addingTimeInterval(4000))
        env.sendMail = { _, _, _ in throw SMTPError.timeout("测试") }
        let failing = try makeEngine()
        await round(failing, at: later.addingTimeInterval(7600))
        await failing.stop()
        XCTAssertTrue(try store.openDatabase().lastRun(actionID: action.id).result?.hasPrefix("失败") ?? false)
        await round(engine, at: later.addingTimeInterval(11400))
        XCTAssertEqual(mails.count, 2)
        XCTAssertTrue(mails.all[1].text.contains("降价二"))
        XCTAssertFalse(mails.all[1].text.contains("降价一"))
    }

    func testMigratesOldRemindersWithoutTouchingTheirFile() throws {
        try FileManager.default.createDirectory(at: store.directory, withIntermediateDirectories: true)
        let id = UUID()
        let old = """
        {"backgroundEnabled":true,"smtp":{"fromName":"微信提醒","host":"smtp.qq.com","port":465,"security":"tls","username":"me@example.com"},
         "source":{"kind":"account","label":"我","path":"/x"},
         "rules":[{"id":"\(id.uuidString)","name":"发布","enabled":true,"includeGroups":true,"includePrivateChats":false,"conversationFilter":["研发"],"keywords":["发布"],
          "senders":["老陈"],"excludeSelf":true,"schedule":{"kind":"daily","hour":9,"minute":0,"weekday":2,"intervalHours":4},"recipients":["me@example.com"],
          "createdAt":"2026-12-01T00:00:00Z","lastRunAt":"2026-12-19T01:00:00Z","checkedUntil":1797642000}]}
        """
        let url = store.directory.appendingPathComponent("digest.json")
        try Data(old.utf8).write(to: url)
        let c = try store.loadConfig()
        XCTAssertEqual(try Data(contentsOf: url), Data(old.utf8))
        XCTAssertEqual(c.rules.count, 1)
        XCTAssertEqual(c.problems(of: c.rules[0]), [])
        XCTAssertEqual(c.rules[0].scope.nameContains, ["研发"])
        XCTAssertEqual(c.rules[0].actions[0].schedule?.hour, 9)
        XCTAssertTrue(c.backgroundEnabled)
        XCTAssertEqual(try store.openDatabase().lastRun(actionID: id).checkedUntil, 1_797_642_000)
        XCTAssertEqual(try store.loadConfig(), c)

        // Unreadable settings are an error, never silently empty.
        try Data("{".utf8).write(to: store.configURL)
        XCTAssertThrowsError(try store.loadConfig())
    }

    func testValidation() {
        var c = AutomationConfig(smtp: SMTPSettings(username: "me@example.com"), services: [housing, assistant])
        var r = rule(RuleAction(kind: .service, serviceID: housing.id))
        XCTAssertEqual(c.problems(of: r), [])
        r.scope.mode = .all
        XCTAssertFalse(c.problems(of: r).isEmpty, "services need explicitly chosen groups")
        r.scope = ChatScope(chats: [ChatRef(id: FakeWeChat.alice, name: "小林")])
        XCTAssertFalse(c.problems(of: r).isEmpty, "private chats never go to services")
        XCTAssertFalse(c.problems(of: rule(RuleAction(kind: .service, serviceID: assistant.id))).isEmpty)
        var notMention = askRule()
        notMention.onlyMentionsMe = false
        XCTAssertFalse(c.problems(of: notMention).isEmpty)
        let a = askRule(), b = askRule()
        c.rules = [a, b]
        XCTAssertTrue(c.runnableRules.isEmpty, "two rules must not both answer in one group")
        XCTAssertNil(ExternalService.urlProblem("https://example.com/x"))
        XCTAssertNil(ExternalService.urlProblem("http://localhost:1/x"))
        for bad in ["http://example.com", "http://127.0.0.1.evil.com/", "ftp://example.com", "https://u:p@example.com", "example.com"] { XCTAssertNotNil(ExternalService.urlProblem(bad), bad) }
    }

    func testLockIsExclusive() throws {
        let first = store.acquireLock()
        XCTAssertNotNil(first)
        XCTAssertNil(store.acquireLock())
        withExtendedLifetime(first) {}
    }
}

@MainActor
final class GuardedReplyTests: XCTestCase {
    final class FakeWindow: ChatWindow {
        var title: String? = "项目讨论组 (3)"
        var chats: Set<String> = ["项目讨论组"]
        var text: String? = ""
        var messages = ["@小熊助手 今天谁值班？"]
        var focused = true
        var sent: [String] = []
        var returnSends = true
        var onSetDraft: (() -> Void)?
        func openChatTitle() -> String? { title }
        func selectChat(named name: String) -> Bool { if chats.contains(name) { title = name; return true }; return false }
        func draft() -> String? { text }
        func setDraft(_ t: String) -> Bool { text = t; onSetDraft?(); return true }
        func inputIsFocused() -> Bool { focused }
        func focusInput() -> Bool { true }
        func showsMessage(containing t: String) -> Bool { messages.contains { $0.contains(t) } }
        func pressReturn() { if returnSends { sent.append(text ?? ""); text = "" } else { text! += "\n" } }
    }

    let target = ReplyTarget(chatID: "x", chatName: "项目讨论组", anchorText: "今天谁值班？")
    func send(_ w: FakeWindow) async -> ReplyResult { await GuardedReply(window: w, pause: { _ in }).send("小林", to: target) }

    func testSendsOnlyWhenEverythingChecksOut() async {
        let ok = FakeWindow()
        let result = await send(ok)
        XCTAssertEqual(result, .handedOver)
        XCTAssertEqual(ok.sent, ["小林"])

        let elsewhere = FakeWindow()
        elsewhere.title = "一家人"
        let switched = await send(elsewhere)
        XCTAssertEqual(switched, .handedOver)

        let setups: [(String, (FakeWindow) -> Void)] = [
            ("draft", { $0.text = "写了一半" }),
            ("draft elsewhere", { $0.title = "一家人"; $0.text = "写了一半" }),
            ("not in list", { $0.title = "一家人"; $0.chats = [] }),
            ("question not visible", { $0.messages = ["别的"] }),
            ("no input", { $0.text = nil }),
            ("focus lost", { $0.focused = false }),
            ("switched while typing", { w in w.onSetDraft = { w.title = "一家人"; w.onSetDraft = nil } }),
            ("return is newline", { $0.returnSends = false }),
        ]
        for (name, setup) in setups {
            let w = FakeWindow()
            setup(w)
            let before = w.text
            guard case .notSent = await send(w) else { XCTFail(name); continue }
            XCTAssertEqual(w.sent, [], name)
            XCTAssertEqual(w.text, before, "\(name): the input box is left as it was")
        }
    }
}
