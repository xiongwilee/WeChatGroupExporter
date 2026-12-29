import CryptoKit
import XCTest
@testable import WeChatAutomation
@testable import WeChatExporterCore

/// The mailbox, as growth-android/relay behaves.
final class FakeMailbox: @unchecked Sendable {
    struct Link { var sender: String; var receiver: String?; var state = "open"; var hello: String?; var profile: String? }
    private let lock = NSLock()
    var links: [String: Link] = [:]
    var items: [(id: String, body: String?, receipt: String?)] = []
    var down = false
    var posts = 0

    func handle(_ r: URLRequest) throws -> (Data, HTTPURLResponse) {
        lock.lock()
        defer { lock.unlock() }
        if down { throw URLError(.notConnectedToInternet) }
        func answer(_ code: Int, _ o: [String: Any]) -> (Data, HTTPURLResponse) { (try! JSONSerialization.data(withJSONObject: o), HTTPURLResponse(url: r.url!, statusCode: code, httpVersion: nil, headerFields: nil)!) }
        let parts = r.url!.path.split(separator: "/").map(String.init), id = parts[2], sub = parts.dropFirst(3).joined(separator: "/")
        let token = String(r.value(forHTTPHeaderField: "Authorization")!.dropFirst(7))
        let body = r.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        if r.httpMethod == "PUT", sub.isEmpty { links[id] = Link(sender: token); return answer(201, [:]) }
        guard let link = links[id], token == link.sender else { return answer(404, ["error": "gone"]) }
        switch "\(r.httpMethod!) \(sub)" {
        case "GET ": return answer(200, ["state": link.state, "hello": link.state == "claimed" ? link.hello as Any : NSNull(), "profile": link.profile as Any? ?? NSNull()])
        case "DELETE ": links[id] = nil; items = []
        case "POST confirm": links[id]!.state = "on"
        case "POST items":
            posts += 1
            for i in body["items"] as! [[String: String]] where !items.contains(where: { $0.id == i["id"]! }) { items.append((i["id"]!, i["body"], nil)) }
        case "GET receipts": return answer(200, ["receipts": items.filter { $0.receipt != nil }.map { ["id": $0.id, "receipt": $0.receipt!] }])
        case "POST receipts/ack": let ids = body["ids"] as! [String]; items.removeAll { ids.contains($0.id) && $0.receipt != nil }
        default: return answer(404, ["error": "not_found"])
        }
        return answer(200, ["ok": true])
    }
}

final class AppLinkTests: XCTestCase {
    static let babies = [AppUse.Choice(id: "b1", name: "小满"), AppUse.Choice(id: "b2", name: "小暑")]
    static func profile(_ babies: [AppUse.Choice]) -> AppProfile {
        AppProfile(app: "beibei-growth", name: "北北熊成长", device: "Pixel 9", uses: [AppUse(id: "growth_record", title: "成长记", kinds: ["text", "forwarded", "notice"], options: [
            .init(id: "baby", title: "宝宝", type: "choice", choices: babies), .init(id: "alias", title: "群里的称呼", type: "text"), .init(id: "later", title: "以后的", type: "color")])])
    }

    let mailbox = FakeMailbox()
    var client: AppLinkClient { let m = mailbox; return AppLinkClient(base: URL(string: "https://link.test")!) { try m.handle($0) } }

    /// What the phone does with a scanned code.
    func scan(_ code: String, as profile: AppProfile) throws -> Data {
        let q = URLComponents(string: "x:?" + code.components(separatedBy: "#")[1])!.queryItems!
        func f(_ n: String) -> String { q.first { $0.name == n }!.value! }
        let s = AppLinkCrypto.data(f("s"))!, mine = P256.KeyAgreement.PrivateKey(), id = AppLinkCrypto.linkID(s)
        let profileJSON = try JSONSerialization.jsonObject(with: JSONEncoder().encode(profile))
        let hello = try JSONSerialization.data(withJSONObject: ["v": 1, "pk": AppLinkCrypto.b64(mine.publicKey.x963Representation), "profile": profileJSON])
        mailbox.links[id]!.hello = try AppLinkCrypto.seal(hello, key: AppLinkCrypto.helloKey(s), link: id, what: "hello")
        mailbox.links[id]!.state = "claimed"
        return try AppLinkCrypto.sharedKey(mine, AppLinkCrypto.data(f("k"))!, secret: s)
    }

    func connect(_ babies: [AppUse.Choice] = babies) async throws -> (AppConnection, AppLinkSecret) {
        let p = try await client.startPairing(app: .growth, computerName: "小熊的 Mac + 1")
        XCTAssertTrue(p.code.hasPrefix("https://link.test/c#v=1&app=beibei-growth&s=") && p.code.contains("%20Mac%20%2B%201"), p.code)
        let early = try await client.finishPairing(p)
        XCTAssertNil(early)
        let phoneKey = try scan(p.code, as: Self.profile(babies))
        let done = try await client.finishPairing(p)
        let (connection, secret) = try XCTUnwrap(done)
        XCTAssertEqual(secret.key, phoneKey, "both ends derive the same key")
        XCTAssertEqual(mailbox.links[p.linkID]?.state, "on")
        return (connection, secret)
    }

    func testSharedVectors() throws {
        let v = try JSONSerialization.jsonObject(with: Data(Self.vectors.utf8)) as! [String: Any]
        let s = AppLinkCrypto.data(v["secret"] as! String)!, id = v["id"] as! String, mac = v["mac"] as! [String: String], phone = v["phone"] as! [String: String]
        XCTAssertEqual(AppLinkCrypto.linkID(s), id)
        XCTAssertEqual(AppLinkCrypto.b64(AppLinkCrypto.helloKey(s)), v["helloKey"] as? String)
        let key = try AppLinkCrypto.sharedKey(P256.KeyAgreement.PrivateKey(rawRepresentation: AppLinkCrypto.data(mac["private"]!)!), AppLinkCrypto.data(phone["public"]!)!, secret: s)
        XCTAssertEqual(AppLinkCrypto.b64(key), v["key"] as? String)
        for c in v["sealed"] as! [[String: String]] {
            let k = c["what"] == "hello" ? AppLinkCrypto.helloKey(s) : key
            XCTAssertEqual(String(decoding: try AppLinkCrypto.open(c["box"]!, key: k, link: id, what: c["what"]!, item: c["item"]!), as: UTF8.self), c["text"])
            XCTAssertThrowsError(try AppLinkCrypto.open(c["box"]!, key: k, link: id, what: c["what"]!, item: "dlv_other"))
        }
    }

    func testChoosingTheChild() async throws {
        let (two, _) = try await connect()
        let (one, _) = try await connect([Self.babies[0]])
        var rule = AutomationRule(name: "成长记", scope: ChatScope(chats: [ChatRef(id: "1@chatroom", name: "中一班")]), actions: [.app(.growth, use: "growth_record")])
        var config = AutomationConfig(source: DigestSource(kind: .account, path: "/x", label: ""), rules: [rule])
        XCTAssertEqual(config.problems(of: rule), ["连接手机上的「北北熊成长」"])
        config.connections = [two]
        XCTAssertEqual(config.withDefaults(rule.actions[0]).options, nil, "two children: the person decides")
        XCTAssertEqual(config.problems(of: rule), ["选择宝宝"])
        config.connections = [one]
        rule.actions[0] = config.withDefaults(rule.actions[0])
        XCTAssertEqual(rule.actions[0].options, ["baby": "b1"])
        XCTAssertEqual(config.problems(of: rule), [])
        XCTAssertEqual(config.appTarget(rule.actions[0]), "北北熊成长 · 成长记（小满）")
        // The child was deleted on the phone.
        config.connections[0].profile = Self.profile([Self.babies[1]])
        XCTAssertEqual(config.problems(of: rule), ["选择宝宝"])
        config.connections = [one]
        config.connections[0].gone = true
        XCTAssertEqual(config.problems(of: rule), ["重新连接「北北熊成长」"])
        rule.scope.mode = .all
        XCTAssertTrue(config.problems(of: rule).contains("逐个选择聊天"))
        XCTAssertEqual(try JSONDecoder().decode(AutomationConfig.self, from: JSONEncoder().encode(config)), config)
    }

    func testAnotherAppCannotTakeTheCode() async throws {
        let p = try await client.startPairing(app: .growth, computerName: "Mac")
        var other = Self.profile(Self.babies)
        other.app = "other"; other.name = "别的应用"
        _ = try scan(p.code, as: other)
        do { _ = try await client.finishPairing(p); XCTFail() } catch { XCTAssertEqual(error as? AppLinkError, .wrongApp("别的应用")) }
        XCTAssertEqual(mailbox.links[p.linkID]?.state, "claimed", "never confirmed")
    }

    func testTeachersWordsReachThePhoneAndTheResultComesBack() async throws {
        let (connection, secret) = try await connect()
        let wechat = try FakeWeChat(), store = AutomationStore(directory: wechat.base.appendingPathComponent("store")), client = client
        var env = AutomationEnvironment(sendMail: { _, _, _ in }, smtpPassword: { _ in nil }, keyBundle: { wechat.keys }, signingKey: { _ in nil }, services: ServiceClient { _ in throw URLError(.badURL) },
                                        replies: FakeReplies { _, _ in .handedOver })
        env.appLinks = client
        env.appSecret = { $0.linkID == connection.linkID ? secret : nil }
        var action = RuleAction.app(.growth, use: "growth_record")
        action.options = ["baby": "b1", "alias": "满满"]
        var rule = AutomationRule(name: "成长记", enabled: true, activeSince: Date().addingTimeInterval(-30), scope: ChatScope(chats: [ChatRef(id: FakeWeChat.team, name: "中一班")]), actions: [action])
        rule.senders = ["小林"]
        var config = AutomationConfig(source: DigestSource(kind: .account, path: wechat.storage.path, label: "测试"), rules: [rule])
        config.connections = [connection]
        XCTAssertEqual(config.problems(of: rule), [])
        try store.saveConfig(config)
        let engine = try AutomationEngine(store: store, environment: env)
        func round(_ after: TimeInterval = 0) async { await engine.tick(now: Date().addingTimeInterval(after)); await engine.drain() }
        func deliveries() throws -> [Delivery] { try store.openDatabase().deliveries().reversed() }
        await round()

        wechat.post("满满今天自己穿好了鞋", in: FakeWeChat.team)
        wechat.post("收到，谢谢老师", in: FakeWeChat.team, from: FakeWeChat.bob)
        wechat.post("别的群", in: FakeWeChat.housing)
        mailbox.down = true
        await round()
        XCTAssertEqual(try deliveries().map(\.state), [.pending], "waits while the mailbox cannot be reached")
        mailbox.down = false
        await round(20)
        XCTAssertEqual(try deliveries().map(\.state), [.succeeded])
        XCTAssertNil(try deliveries()[0].reply)
        XCTAssertEqual(mailbox.items.count, 1)

        // Only the phone can read it.
        let sealed = mailbox.items[0]
        XCTAssertNil(sealed.body!.range(of: "满"))
        let plain = try JSONSerialization.jsonObject(with: AppLinkCrypto.open(sealed.body!, key: secret.key, link: connection.linkID, what: "item", item: sealed.id)) as! [String: Any]
        XCTAssertEqual(plain["use"] as? String, "growth_record")
        XCTAssertEqual(plain["options"] as? [String: String], ["baby": "b1", "alias": "满满"])
        let message = plain["message"] as! [String: Any]
        XCTAssertEqual(message["text"] as? String, "满满今天自己穿好了鞋")
        XCTAssertEqual(message["sender"] as? String, "小林")

        mailbox.items[0].receipt = try AppLinkCrypto.seal(Data(#"{"v":1,"result":"saved","text":"已记录：自己穿鞋"}"#.utf8), key: secret.key, link: connection.linkID, what: "receipt", item: sealed.id)
        await engine.syncAppsNow()
        XCTAssertEqual(try deliveries()[0].reply, "已记录：自己穿鞋")
        XCTAssertTrue(mailbox.items.isEmpty)

        // A second child on the phone shows up here; a failure can be tried again.
        mailbox.links[connection.linkID]!.profile = try AppLinkCrypto.seal(JSONEncoder().encode(Self.profile([Self.babies[1]])), key: secret.key, link: connection.linkID, what: "profile")
        wechat.post("满满午饭吃光了", in: FakeWeChat.team)
        await round(40)
        mailbox.items[0].receipt = try AppLinkCrypto.seal(Data(#"{"v":1,"result":"failed","text":"没能整理出来"}"#.utf8), key: secret.key, link: connection.linkID, what: "receipt", item: mailbox.items[0].id)
        await engine.syncAppsNow()
        XCTAssertEqual(try deliveries()[1].state, .failed)
        XCTAssertEqual(try deliveries()[1].note, "没能整理出来")
        XCTAssertEqual(try store.openDatabase().appStatus(link: connection.linkID)?.profile?.uses[0].options?[0].choices?.map(\.name), ["小暑"])

        // The phone disconnects.
        mailbox.links = [:]
        wechat.post("满满会跳绳了", in: FakeWeChat.team)
        await round(60)
        XCTAssertEqual(try deliveries()[2].state, .failed)
        XCTAssertEqual(try store.openDatabase().appStatus(link: connection.linkID)?.gone, true)
    }

    func testAnotherChildIsAnotherRecipient() async throws {
        let (connection, secret) = try await connect()
        let wechat = try FakeWeChat(), store = AutomationStore(directory: wechat.base.appendingPathComponent("store"))
        var env = AutomationEnvironment(sendMail: { _, _, _ in }, smtpPassword: { _ in nil }, keyBundle: { wechat.keys }, signingKey: { _ in nil }, services: ServiceClient { _ in throw URLError(.badURL) },
                                        replies: FakeReplies { _, _ in .handedOver })
        env.appLinks = client
        env.appSecret = { _ in secret }
        var action = RuleAction.app(.growth, use: "growth_record")
        action.options = ["baby": "b1"]
        let rule = AutomationRule(name: "成长记", enabled: true, activeSince: Date().addingTimeInterval(-30), scope: ChatScope(chats: [ChatRef(id: FakeWeChat.team, name: "中一班")]), actions: [action])
        var config = AutomationConfig(source: DigestSource(kind: .account, path: wechat.storage.path, label: "测试"), rules: [rule])
        config.connections = [connection]
        try store.saveConfig(config)
        let engine = try AutomationEngine(store: store, environment: env)
        await engine.tick(now: Date()); await engine.drain()
        mailbox.down = true
        wechat.post("小满今天画了一只熊", in: FakeWeChat.team)
        await engine.tick(now: Date()); await engine.drain()
        config.rules[0].actions[0].options = ["baby": "b2"]
        try store.saveConfig(config)
        mailbox.down = false
        await engine.tick(now: Date().addingTimeInterval(20)); await engine.drain()
        XCTAssertEqual(try store.openDatabase().deliveries().map(\.state), [.skipped])
        XCTAssertEqual(mailbox.posts, 0)
    }

    static let vectors = #"""
{
  "secret": "e7VAxFGWtwBxfTyRrwZBRA",
  "id": "490d95cf9bc189686a2c48084f5c3a91",
  "helloKey": "dDGBQdJMboy5DClz2pmcoqgz5MPxy5uQj9KjOpBauok",
  "key": "QHhwv4KbvgCSPBOdzW4Fn-QqcH_eB2--ezIluX3pwQE",
  "mac": {
    "private": "NGCn_CxrB1viRkcw9gDl58wb-NJ0hIEXAbCvth5q_zM",
    "public": "BESkF9j8_StowvEmqNTBAzuSuZ78CKHikZZheDXtd6lZq_AqNIaHJ61gFu2M07s2ZpwXwk5sUQoFmwtjCU8r6BQ"
  },
  "phone": {
    "private": "zlwzPcFZIhwrz-HNHjR0r3dDkfrAZQtUEaJ1vnIDzbk",
    "public": "BK4Ty0BG3-zz8L7RqxBvqBp7SboLK6N00fm_Vkve37rSdEb64xL1_fdhK70ldNPnW7gzo8UhjDv_LpxEFHHJJO4"
  },
  "sealed": [
    {
      "what": "hello",
      "item": "",
      "text": "你好",
      "box": "AfDslKGpOc6Gf-j4sBpkCObSYkGM0zuIAhmzdx6yRqgsTX0"
    },
    {
      "what": "profile",
      "item": "",
      "text": "{}",
      "box": "AcWB_TvCNyNM2a7yrT-GfO-HbDevofG-YkqrHkTSvQ"
    },
    {
      "what": "item",
      "item": "dlv_0001",
      "text": "小满今天自己穿好了鞋",
      "box": "AesniNHusdOCObgQ7W4nx6y0sRHYqqQ5Szbx3Y-9Gsg-WQp4kdD1JiWRb2qoWIhSX1IgDONZ8ErVktA"
    },
    {
      "what": "receipt",
      "item": "dlv_0001",
      "text": "已记录",
      "box": "AcFUgWJy53u1bgmoA0wgpc4nEsiTCmIQYYqNFfyz7wWLHOMzV3w"
    }
  ]
}
"""#
}
