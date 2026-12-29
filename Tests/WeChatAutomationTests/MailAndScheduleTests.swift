import Foundation
import XCTest
@testable import WeChatAutomation
@testable import WeChatExporterCore

final class MailAndScheduleTests: XCTestCase {
    var calendar: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return c
    }()

    func date(_ y: Int, _ m: Int, _ d: Int, _ h: Int = 0, _ min: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: y, month: m, day: d, hour: h, minute: min))!
    }

    func testScheduleDue() {
        let daily = DigestSchedule(kind: .daily, hour: 9, minute: 0)
        XCTAssertFalse(daily.isDue(lastRun: date(2026, 12, 19, 9, 0), now: date(2026, 12, 19, 18, 0), calendar: calendar))
        XCTAssertTrue(daily.isDue(lastRun: date(2026, 12, 18, 9, 5), now: date(2026, 12, 19, 9, 10), calendar: calendar))
        XCTAssertFalse(daily.isDue(lastRun: date(2026, 12, 18, 9, 5), now: date(2026, 12, 19, 8, 59), calendar: calendar))
        // Missed while asleep: runs once on wake.
        XCTAssertTrue(daily.isDue(lastRun: date(2026, 12, 15, 9, 0), now: date(2026, 12, 19, 7, 0), calendar: calendar))

        let weekly = DigestSchedule(kind: .weekly, hour: 8, minute: 30, weekday: 2) // Monday
        // 2026-12-21 is a Monday.
        XCTAssertTrue(weekly.isDue(lastRun: date(2026, 12, 14, 8, 31), now: date(2026, 12, 21, 8, 45), calendar: calendar))
        XCTAssertFalse(weekly.isDue(lastRun: date(2026, 12, 14, 8, 31), now: date(2026, 12, 20, 23, 0), calendar: calendar))

        let hourly = DigestSchedule(kind: .hourly, intervalHours: 3)
        XCTAssertFalse(hourly.isDue(lastRun: date(2026, 12, 19, 9), now: date(2026, 12, 19, 11, 30), calendar: calendar))
        XCTAssertTrue(hourly.isDue(lastRun: date(2026, 12, 19, 9), now: date(2026, 12, 19, 11, 59, ), calendar: calendar))
    }

    func makeDemoReader() throws -> (WeChatDatabaseReader, URL) {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("DigestDemo_\(UUID().uuidString.prefix(6))")
        let generated = try DemoDatasetBuilder.createEncryptedDemoDataset(at: base, includeAnnualSample: true)
        let report = try KeyExtractionService.decryptAccountStorage(
            sourceStorageURL: generated.encryptedStorageURL,
            keyBundle: generated.keyBundle,
            workspaceURL: base.appendingPathComponent("ws")
        )
        return (try WeChatDatabaseReader(decryptedDirectoryURL: report.workspaceURL), base)
    }

    func testMatcherFiltersByChatKeywordSenderAndSelf() throws {
        let (reader, base) = try makeDemoReader()
        defer { try? FileManager.default.removeItem(at: base) }
        let chats = try reader.loadGroupChats() + reader.loadPrivateChats()
        let from = Int64(date(2026, 1, 1).timeIntervalSince1970), to = Int64(date(2027, 1, 1).timeIntervalSince1970)

        let rule = AutomationRule(name: "导出", scope: ChatScope(mode: .all, includePrivateChats: true), keywords: ["导出"])
        let hits = try MessageMatcher.collect(reader: reader, chats: chats, rule: rule, from: from, to: to)
        XCTAssertFalse(hits.isEmpty)
        for line in hits.flatMap(\.lines) { XCTAssertNotEqual(line.sender, "我") }

        // Exclusion wins over keywords.
        var excluding = rule
        excluding.excludeKeywords = ["导出"]
        XCTAssertTrue(try MessageMatcher.collect(reader: reader, chats: chats, rule: excluding, from: from, to: to).isEmpty)

        // Groups only, by name (rules carried over from the old reminders).
        var family = AutomationRule(name: "家", scope: ChatScope(mode: .all, nameContains: ["一家人"]))
        let familyHits = try MessageMatcher.collect(reader: reader, chats: chats, rule: family, from: from, to: to)
        XCTAssertEqual(familyHits.map(\.chatName), ["相亲相爱一家人"])
        XCTAssertTrue(familyHits[0].isGroup)

        // By id.
        let picked = AutomationRule(name: "家", scope: ChatScope(chats: [ChatRef(id: familyHits[0].chatID, name: "旧名字")]))
        XCTAssertEqual(try MessageMatcher.collect(reader: reader, chats: chats, rule: picked, from: from, to: to), familyHits)

        // Sender filter.
        family.senders = ["老爸"]
        let dadHits = try MessageMatcher.collect(reader: reader, chats: chats, rule: family, from: from, to: to)
        XCTAssertFalse(dadHits.isEmpty)
        XCTAssertTrue(dadHits.flatMap(\.lines).allSatisfy { $0.sender.contains("老爸") })

        // Window is exclusive at the start: nothing after the end of the demo year.
        let everything = AutomationRule(name: "全部", scope: ChatScope(mode: .all, includePrivateChats: true))
        XCTAssertTrue(try MessageMatcher.collect(reader: reader, chats: chats, rule: everything, from: to, to: to + 86_400).isEmpty)
    }

    func testMailComposeAndMIME() throws {
        let rule = AutomationRule(name: "导出相关", keywords: ["导出"])
        let action = RuleAction(kind: .email, recipients: ["a@example.com", "b@example.com"], schedule: DigestSchedule())
        let settings = SMTPSettings(host: "smtp.example.com", username: "me@example.com", fromName: "微信提醒")
        let section = MailSection(chatID: "g", chatName: "核心研发群", isGroup: true, lines: [MailLine(timestamp: 1_797_000_000, sender: "产品-林夕", text: "导出功能<b>上线</b>了 & 欢迎试用")])
        let mail = MailComposer.compose(rule: rule, action: action, sections: [section], settings: settings, from: 1_796_900_000, to: 1_797_100_000)
        XCTAssertEqual(mail.subject, "微信提醒 · 导出相关：1 条新消息")
        XCTAssertTrue(mail.text.contains("产品-林夕：导出功能<b>上线</b>了"))
        let html = try XCTUnwrap(mail.html)
        XCTAssertTrue(html.contains("<mark style=\"background:#fff3b0;padding:0 1px\">导出</mark>功能&lt;b&gt;上线&lt;/b&gt;了 &amp; 欢迎试用"))
        XCTAssertFalse(html.contains("<b>上线"))

        let raw = MIMEBuilder.render(mail, boundary: "BOUNDARY")
        XCTAssertTrue(raw.contains("To: a@example.com, b@example.com"))
        XCTAssertTrue(raw.contains("Content-Type: multipart/alternative; boundary=\"BOUNDARY\""))
        XCTAssertTrue(raw.allSatisfy { $0.isASCII }, "headers and bodies must be 7-bit")
        // Subject decodes back.
        let subjectLines = raw.components(separatedBy: "\r\n").drop { !$0.hasPrefix("Subject:") }.prefix { $0.hasPrefix("Subject:") || $0.hasPrefix(" ") }
        let decoded = subjectLines.map { line -> String in
            let token = line.replacingOccurrences(of: "Subject: ", with: "").trimmingCharacters(in: .whitespaces)
            let b64 = token.replacingOccurrences(of: "=?UTF-8?B?", with: "").replacingOccurrences(of: "?=", with: "")
            return String(decoding: Data(base64Encoded: b64)!, as: UTF8.self)
        }.joined()
        XCTAssertEqual(decoded, mail.subject)
        for line in raw.components(separatedBy: "\r\n") { XCTAssertLessThanOrEqual(line.count, 998) }

        XCTAssertEqual(MIMEBuilder.dotStuff(".a\r\nb\r\n..c"), "..a\r\nb\r\n...c")
        XCTAssertTrue(SMTPClient.isValidAddress("x.y@qq.com"))
        XCTAssertFalse(SMTPClient.isValidAddress("x y@qq.com"))
        XCTAssertFalse(SMTPClient.isValidAddress("x@qq"))
    }

    func testSMTPConversationWithLocalServer() throws {
        let server = try FakeSMTPServer()
        let settings = SMTPSettings(host: "127.0.0.1", port: Int(server.port), security: .none, username: "me@example.com", fromName: "微信提醒")
        let mail = MailMessage(fromName: "微信提醒", fromAddress: "me@example.com", to: ["you@example.com"], subject: "测试", text: ".以点开头的一行", html: nil)
        try SMTPClient.send(mail, settings: settings, password: "secret-code", timeout: 5)
        server.wait()
        let lines = server.received
        XCTAssertTrue(lines.contains { $0.hasPrefix("EHLO ") })
        let plain = Data("\u{0}me@example.com\u{0}secret-code".utf8).base64EncodedString()
        XCTAssertTrue(lines.contains("AUTH PLAIN \(plain)"))
        XCTAssertTrue(lines.contains("MAIL FROM:<me@example.com>"))
        XCTAssertTrue(lines.contains("RCPT TO:<you@example.com>"))
        XCTAssertTrue(lines.contains("QUIT"))
        let body = server.data.joined(separator: "\r\n")
        let b64 = body.components(separatedBy: "\r\n\r\n").last!.replacingOccurrences(of: "\r\n", with: "")
        XCTAssertEqual(String(decoding: Data(base64Encoded: b64)!, as: UTF8.self), ".以点开头的一行")

        // Wrong code → readable error.
        let rejecting = try FakeSMTPServer(rejectAuth: true)
        var s2 = settings
        s2.port = Int(rejecting.port)
        XCTAssertThrowsError(try SMTPClient.send(mail, settings: s2, password: "bad", timeout: 5)) { error in
            XCTAssertTrue(error.localizedDescription.contains("授权码"), error.localizedDescription)
        }
    }
}

final class SentBox: @unchecked Sendable {
    private let lock = NSLock()
    private var mails: [MailMessage] = []
    func append(_ m: MailMessage) { lock.lock(); mails.append(m); lock.unlock() }
    var count: Int { lock.lock(); defer { lock.unlock() }; return mails.count }
    var all: [MailMessage] { lock.lock(); defer { lock.unlock() }; return mails }
    var first: MailMessage? { lock.lock(); defer { lock.unlock() }; return mails.first }
}

/// A one-connection SMTP server on 127.0.0.1 for tests.
final class FakeSMTPServer: @unchecked Sendable {
    let port: UInt16
    private let fd: Int32
    private let done = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var _received: [String] = []
    private var _data: [String] = []
    var received: [String] { lock.lock(); defer { lock.unlock() }; return _received }
    var data: [String] { lock.lock(); defer { lock.unlock() }; return _data }

    init(rejectAuth: Bool = false) throws {
        let s = socket(AF_INET, SOCK_STREAM, 0)
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = 0
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(s, $0, len) } }
        listen(s, 1)
        _ = withUnsafeMutablePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(s, $0, &len) } }
        fd = s
        port = UInt16(bigEndian: addr.sin_port)
        let listener = s
        Thread.detachNewThread { [self] in
            let c = accept(listener, nil, nil)
            defer { close(c); close(listener); done.signal() }
            func send(_ s: String) { _ = s.withCString { Darwin.write(c, $0, strlen($0)) } }
            var buffer = Data()
            func readLine() -> String? {
                while true {
                    if let r = buffer.range(of: Data("\r\n".utf8)) {
                        let line = String(decoding: buffer[..<r.lowerBound], as: UTF8.self)
                        buffer.removeSubrange(..<r.upperBound)
                        return line
                    }
                    var chunk = [UInt8](repeating: 0, count: 2048)
                    let n = Darwin.read(c, &chunk, chunk.count)
                    if n <= 0 { return nil }
                    buffer.append(contentsOf: chunk[0..<n])
                }
            }
            send("220 fake ESMTP\r\n")
            var inData = false
            while let line = readLine() {
                if inData {
                    if line == "." { inData = false; send("250 queued\r\n") } else { lock.lock(); _data.append(line); lock.unlock() }
                    continue
                }
                lock.lock(); _received.append(line); lock.unlock()
                if line.hasPrefix("EHLO") { send("250-fake\r\n250-AUTH LOGIN PLAIN\r\n250 8BITMIME\r\n") }
                else if line.hasPrefix("AUTH") { send(rejectAuth ? "535 5.7.8 authentication failed\r\n" : "235 ok\r\n") }
                else if line == "DATA" { inData = true; send("354 go\r\n") }
                else if line == "QUIT" { send("221 bye\r\n"); return }
                else { send("250 ok\r\n") }
            }
        }
    }

    func wait() { _ = done.wait(timeout: .now() + 5) }
}
