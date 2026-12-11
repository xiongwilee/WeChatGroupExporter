import Foundation
import XCTest
@testable import WeChatExporterCore

final class AnnualReportTests: XCTestCase {
    private var tempRoot: URL!
    private var reader: WeChatDatabaseReader!

    override func setUpWithError() throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("AnnualReportTests_\(UUID().uuidString)", isDirectory: true)
        let generated = try DemoDatasetBuilder.createEncryptedDemoDataset(
            at: tempRoot.appendingPathComponent("demo", isDirectory: true),
            includeAnnualSample: true
        )
        let workspace = tempRoot.appendingPathComponent("workspace", isDirectory: true)
        let report = try KeyExtractionService.decryptAccountStorage(
            sourceStorageURL: generated.encryptedStorageURL,
            keyBundle: generated.keyBundle,
            workspaceURL: workspace
        )
        XCTAssertEqual(report.decryptedCount, 5)
        reader = try WeChatDatabaseReader(decryptedDirectoryURL: workspace)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempRoot)
    }

    func testPrivateChatsAreDiscoveredWithCorrectSenders() throws {
        // Loading groups first lets the reader learn who "me" is, as the app does.
        _ = try reader.loadGroupChats()
        let privateChats = try reader.loadPrivateChats()
        let names = Set(privateChats.map(\.displayName))
        XCTAssertTrue(names.isSuperset(of: ["产品-林夕", "老妈", "大学室友-许然", "Carol", "架构-张博"]))
        XCTAssertFalse(privateChats.contains { $0.username == "wxid_me_0001" }, "a chat with myself must not be listed")
        XCTAssertTrue(privateChats.allSatisfy(\.isPrivateChat))

        let mom = try XCTUnwrap(privateChats.first { $0.displayName == "老妈" })
        let messages = try reader.loadMessages(for: mom)
        XCTAssertFalse(messages.isEmpty)
        for msg in messages {
            if msg.sender.isSelf {
                XCTAssertEqual(msg.sender.wxid, "wxid_me_0001")
            } else {
                XCTAssertEqual(msg.sender.wxid, "wxid_mom_06")
                XCTAssertEqual(msg.sender.displayName, "老妈")
            }
        }
        XCTAssertTrue(messages.contains { $0.sender.isSelf && $0.content.contains("腊月二十六") })
        XCTAssertTrue(messages.contains { !$0.sender.isSelf && $0.content.contains("春节回家的车票") })
    }

    func testAnnualReportStatistics() async throws {
        _ = try reader.loadGroupChats()
        let report = try await AnnualReportBuilder.build(
            reader: reader,
            options: AnnualReportOptions(year: 2026, useOnDeviceAI: false),
            summarizer: nil
        )

        XCTAssertEqual(report.ownerName, "林远")
        XCTAssertEqual(report.monthly.count, 12)
        XCTAssertEqual(report.hourly.count, 24)
        XCTAssertEqual(report.daily.count, 365)
        XCTAssertEqual(report.monthly.reduce(0, +), report.totals.totalMessages)
        XCTAssertEqual(report.daily.reduce(0, +), report.totals.totalMessages)
        XCTAssertEqual(report.totals.sentMessages + report.totals.receivedMessages, report.totals.totalMessages)
        XCTAssertEqual(report.monthlySent.reduce(0, +), report.totals.sentMessages)
        XCTAssertGreaterThan(report.totals.totalMessages, 1000)
        XCTAssertEqual(report.totals.redPackets, 6)
        XCTAssertEqual(report.totals.activeGroups, 4)
        XCTAssertGreaterThanOrEqual(report.totals.activePrivateChats, 5)
        XCTAssertGreaterThan(report.totals.longestStreakDays, 0)
        XCTAssertNotNil(report.busiestDay)
        XCTAssertNotNil(report.firstMessage)

        // Top private chat is the most frequent one; its counts must add up.
        let top = try XCTUnwrap(report.topContacts.first)
        XCTAssertEqual(top.name, "产品-林夕")
        XCTAssertFalse(top.isGroup)
        XCTAssertEqual(top.sentByMe + top.receivedCount, top.messageCount)
        XCTAssertGreaterThan(top.sentByMe, 0)
        XCTAssertGreaterThan(top.receivedCount, 0)
        XCTAssertEqual(top.monthly.reduce(0, +), top.messageCount)
        XCTAssertEqual(top.summarySource, .extractive)
        XCTAssertTrue(top.summary.isEmpty, "no generated text without the on-device model")
        XCTAssertFalse(top.keywords.isEmpty)
        XCTAssertGreaterThan(top.conversations, 0)
        XCTAssertLessThanOrEqual(top.conversationsStartedByMe, top.conversations)
        XCTAssertNotNil(top.myReplySeconds)
        XCTAssertNotNil(top.theirReplySeconds)

        // One topic block per quarter with messages; their counts add up and quotes are verbatim, from that quarter.
        XCTAssertEqual(top.quarters.map(\.label), ["1–3 月", "4–6 月", "7–9 月", "10–12 月"])
        XCTAssertEqual(top.quarters.reduce(0) { $0 + $1.messageCount }, top.messageCount)
        let messages = try reader.loadMessages(for: try XCTUnwrap(reader.loadPrivateChats().first { $0.displayName == "产品-林夕" }))
        for (q, quarter) in top.quarters.enumerated() {
            XCTAssertFalse(quarter.keywords.isEmpty, quarter.label)
            XCTAssertNil(quarter.summary)
            let quote = try XCTUnwrap(quarter.quote, quarter.label)
            let month = Int(quote.date.split(separator: "-")[1])!
            XCTAssertEqual((month - 1) / 3, q, "quote must come from its own quarter")
            XCTAssertTrue(messages.contains { $0.content.hasPrefix(quote.text.replacingOccurrences(of: "…", with: "")) }, quote.text)
        }
        // Latin words keep their original spelling.
        let allKeywords = report.topContacts.flatMap { $0.keywords + $0.quarters.flatMap(\.keywords) }
        XCTAssertFalse(allKeywords.contains("csv"))
        XCTAssertFalse(report.observations.isEmpty)

        // Groups: my rank and speakers are consistent.
        let family = try XCTUnwrap(report.topGroups.first { $0.name == "相亲相爱一家人" })
        XCTAssertTrue(family.isGroup)
        XCTAssertGreaterThan(family.myRank, 0)
        XCTAssertTrue(family.topSpeakers.contains { $0.label == "我" })

        // Keyword extraction surfaces real topics of the year.
        let keywordSet = Set(report.keywords.map(\.term))
        XCTAssertFalse(keywordSet.isEmpty)
        XCTAssertTrue(keywordSet.isDisjoint(with: ChatTextAnalyzer.stopWords))
    }

    func testReportExcludesOtherYearsAndRespectsScope() async throws {
        _ = try reader.loadGroupChats()
        let groupsOnly = try await AnnualReportBuilder.build(
            reader: reader,
            options: AnnualReportOptions(year: 2026, includePrivateChats: false, useOnDeviceAI: false),
            summarizer: nil
        )
        XCTAssertTrue(groupsOnly.topContacts.isEmpty)
        XCTAssertEqual(groupsOnly.totals.activePrivateChats, 0)

        do {
            _ = try await AnnualReportBuilder.build(
                reader: reader,
                options: AnnualReportOptions(year: 2019, useOnDeviceAI: false),
                summarizer: nil
            )
            XCTFail("a year without messages must throw")
        } catch AnnualReportError.noMessages(let year) {
            XCTAssertEqual(year, 2019)
        }
    }

    func testRenderedPageIsSelfContainedAndEscapesChatText() async throws {
        _ = try reader.loadGroupChats()
        let report = try await AnnualReportBuilder.build(
            reader: reader,
            options: AnnualReportOptions(year: 2026, useOnDeviceAI: false),
            summarizer: nil
        )
        // Set ANNUAL_REPORT_PREVIEW_DIR to keep the generated demo page for a visual check.
        let previewDir = ProcessInfo.processInfo.environment["ANNUAL_REPORT_PREVIEW_DIR"].map { URL(fileURLWithPath: $0) }
        let output = try AnnualReportHTMLRenderer.write(report, to: previewDir ?? tempRoot.appendingPathComponent("out"))
        let html = try String(contentsOf: output.htmlURL, encoding: .utf8)
        XCTAssertTrue(html.hasPrefix("<!DOCTYPE html>"))
        XCTAssertFalse(html.contains("__REPORT_JSON__"))
        for remote in ["src=\"http", "href=\"http", "url(http", "@import", "fetch(", "XMLHttpRequest"] {
            XCTAssertFalse(html.contains(remote), "page must not load remote resources: \(remote)")
        }
        XCTAssertEqual(html.components(separatedBy: "</script>").count - 1, 2)

        let decoded = try JSONDecoder().decode(AnnualReport.self, from: Data(contentsOf: output.jsonURL))
        XCTAssertEqual(decoded.totals, report.totals)
    }

    func testTokenizerDropsFillerAndKeepsTopics() {
        let tokens = ChatTextAnalyzer.tokenize("哈哈哈好的[破涕为笑]，周六一起去香山拍照，记得带相机")
        XCTAssertFalse(tokens.contains("哈哈哈"))
        XCTAssertFalse(tokens.contains("好的"))
        XCTAssertTrue(tokens.contains("香山"))
        XCTAssertTrue(tokens.contains("相机"))
        XCTAssertEqual(ChatTextAnalyzer.emojis(in: "好的[破涕为笑]👍"), ["[破涕为笑]", "👍"])
    }

    func testBulletParsing() {
        let text = "以下是要点：\n- 三月完成需求评审\n2. 六月杭州客户演示\n• 九月修复 WAL 丢消息\n- 十二月年终复盘"
        XCTAssertEqual(
            ConversationSummarizerFactory.parseBullets(text, limit: 3),
            ["三月完成需求评审", "六月杭州客户演示", "九月修复 WAL 丢消息"]
        )
    }
}
