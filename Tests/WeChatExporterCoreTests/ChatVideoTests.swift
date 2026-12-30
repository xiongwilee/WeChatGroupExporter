import SQLite3
import XCTest
@testable import WeChatExporterCore

final class ChatVideoTests: XCTestCase {
    private var root: URL!
    private let stored = "0123456789abcdef0123456789abcdef"
    private let other = "fedcba9876543210fedcba9876543210"

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("ChatVideoTests_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    private func message(_ type: Int, _ xml: String, mediaName: String? = nil) -> ChatMessage {
        let parsed = MessageContentParser.parse(type: type, rawContent: xml)
        var message = ChatMessage(
            localID: 1, serverID: 1, sortSeq: 1, timestamp: 1, isoTime: "", localTime: "2026-12-29 20:15:30", groupID: "1@chatroom", groupName: "群",
            sender: SenderInfo(wxid: "a", displayName: "小林/../x"), messageType: type, subType: parsed.subType, messageTypeLabel: parsed.messageTypeLabel,
            content: parsed.displayText, file: parsed.file, rawXML: parsed.rawXML
        )
        message.mediaName = mediaName
        return message
    }

    private func cardXML(media: String = "", id: String = "14300000000000000001") -> String {
        "<msg><appmsg><title>当前版本不支持展示该内容</title><type>51</type><finderFeed><objectId>\(id)</objectId><objectNonceId><![CDATA[77_0_1]]></objectNonceId><nickname>样例号主</nickname><desc>带看新房源</desc><mediaList><media>\(media)</media></mediaList></finderFeed></appmsg></msg>"
    }

    @discardableResult
    private func write(_ path: String, _ data: Data) throws -> URL {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
        return url
    }

    private func movie(_ size: Int) -> Data {
        var data = Data([0, 0, 0, 24]) + Data("ftypisom".utf8)
        data.append(contentsOf: (data.count..<size).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        return data
    }

    // MARK: Cipher

    /// The seeded generator with seed 0 produces the public Polyglot opening book table (781 numbers; checked in full once).
    func testKeyStreamMatchesPublishedNumbers() {
        var generator = ISAAC64(seed: 0)
        XCTAssertEqual((0..<4).map { _ in generator.next() }, [0x9d39_247e_3377_6d41, 0x2af7_3980_05aa_a5c7, 0x44db_0150_2462_3547, 0x9c15_f73e_62a7_6ae2])
        // Across the first refill.
        for _ in 4..<511 { _ = generator.next() }
        XCTAssertEqual(generator.next(), 0x12a8_f216_af94_18c2)
    }

    func testCipherTouchesOnlyTheStart() {
        let plain = movie(ChannelsCipher.encryptedLength + 100)
        var data = plain
        ChannelsCipher.apply(to: &data, key: 123_456_789)
        XCTAssertNotEqual(data.prefix(16), plain.prefix(16))
        XCTAssertNotEqual(data[ChannelsCipher.encryptedLength - 1], plain[ChannelsCipher.encryptedLength - 1])
        XCTAssertEqual(data.suffix(100), plain.suffix(100))
        ChannelsCipher.apply(to: &data, key: 123_456_789)
        XCTAssertEqual(data, plain)
        var short = Data([1, 2, 3])
        ChannelsCipher.apply(to: &short, key: 5)
        ChannelsCipher.apply(to: &short, key: 5)
        XCTAssertEqual(short, Data([1, 2, 3]))
    }

    // MARK: Recognizing videos

    func testRecognizesVideoMessages() {
        XCTAssertEqual(ChatVideo(message(43, "<msg><videomsg md5=\"\(stored.uppercased())\" newmd5=\"\(other)\" playlength=\"8\" /></msg>", mediaName: other)), .message(names: [other, stored]))
        XCTAssertEqual(ChatVideo(message(49, "<msg><appmsg><title>带看.MP4</title><type>6</type><appattach><totallen>9</totallen><fileext>MP4</fileext></appattach></appmsg></msg>")), .file(name: "带看.MP4", size: 9))
        XCTAssertNil(ChatVideo(message(49, "<msg><appmsg><title>合同.pdf</title><type>6</type></appmsg></msg>")))
        XCTAssertNil(ChatVideo(message(1, "你好")))
        XCTAssertFalse(ChatVideo.isPossible(message(49, "<msg><appmsg><title>x</title><type>5</type></appmsg></msg>")))
        guard case .channels(let card)? = ChatVideo(message(49, cardXML())) else { return XCTFail("card") }
        XCTAssertEqual([card.objectID, card.nonceID, card.author, card.about], ["14300000000000000001", "77_0_1", "样例号主", "带看新房源"])
        XCTAssertNil(card.media)
        XCTAssertNil(ChatVideo(message(49, cardXML(id: "../x"))))
    }

    func testOnlyTencentAddressesAreUsed() {
        XCTAssertEqual(ChannelsMedia(address: "http://wxapp.tc.qq.com/a?x=1&amp=2", key: "12")?.url.scheme, "https")
        for bad in ["https://evil.example/qq.com", "https://qq.com.evil.example/a", "https://evilqq.com/a", "file:///etc/passwd", "https://finder.video.qq.com:8080/a", "https://qq.com@evil.example/a", "", "https://127.0.0.1/a"] {
            XCTAssertNil(ChannelsMedia(address: bad, key: nil), bad)
        }
    }

    func testFileNamesAreSafe() {
        let card = message(49, cardXML())
        XCTAssertEqual(VideoFile.name(for: card, video: ChatVideo(card)!), "20261229_201530_样例号主_带看新房源.mp4")
        let video = message(43, "<msg><videomsg /></msg>")
        XCTAssertEqual(VideoFile.name(for: video, video: .message(names: [])), "20261229_201530_小林 .. x.mp4")
        XCTAssertEqual(VideoFile.clean("../../a:b\nc"), "a b c")
    }

    // MARK: Videos on this Mac

    func testFindsLocalVideos() throws {
        try write("msg/video/2026-12/\(stored).mp4", movie(50))
        let original = try write("msg/video/2026-12/\(stored)_raw.mp4", movie(90))
        try write("msg/video/2026-12/\(other)_thumb.jpg", Data([1]))
        try write("msg/file/2026-12/带看.mp4", movie(40))
        let second = try write("msg/file/2026-12/带看(1).mp4", movie(60))
        try write("msg/file/2026-12/带看(别的).mp4", movie(70))
        let finder = LocalVideoFinder(accountFolder: root, keyBundle: nil)
        func same(_ a: URL?, _ b: URL?) { XCTAssertEqual(a?.resolvingSymlinksInPath().path, b?.resolvingSymlinksInPath().path) }
        same(finder.find(names: [stored]), original)
        XCTAssertNil(finder.find(names: [other]), "a thumbnail is not the video")
        same(finder.find(fileName: "带看.mp4", size: 60), second)
        XCTAssertNil(finder.find(fileName: "带看.mp4", size: 70))
        XCTAssertNil(finder.find(fileName: "带看.mp4", size: nil), "two candidates and nothing to tell them apart")
    }

    func testUsesWeChatsIndexWhenTheNameDiffers() throws {
        let file = try write("msg/video/2026-11/\(other).mp4", movie(50))
        let storage = root.appendingPathComponent("db_storage/hardlink", isDirectory: true)
        try FileManager.default.createDirectory(at: storage, withIntermediateDirectories: true)
        let plain = root.appendingPathComponent("plain.db")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(plain.path, &db), SQLITE_OK)
        sqlite3_exec(db, "PRAGMA page_size = 4096;", nil, nil, nil)
        var reserve: Int32 = 80
        sqlite3_file_control(db, "main", SQLITE_FCNTL_RESERVE_BYTES, &reserve)
        XCTAssertEqual(sqlite3_exec(db, "CREATE TABLE video_hardlink_info_v4 (md5 TEXT, file_name TEXT); INSERT INTO video_hardlink_info_v4 VALUES ('\(stored)', '\(other).mp4');", nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)
        _ = try SQLCipherDecryptor.encryptDatabaseForTesting(
            plaintextURL: plain, encryptedURL: storage.appendingPathComponent("hardlink.db"), passphrase: Data("secret".utf8), salt: Data((0..<16).map { UInt8($0) }), spec: .v4
        )
        let finder = LocalVideoFinder(accountFolder: root, keyBundle: WeChatKeyBundle(passphrase: "secret"))
        XCTAssertEqual(finder.find(names: [stored])?.lastPathComponent, file.lastPathComponent)
        XCTAssertNil(LocalVideoFinder(accountFolder: root, keyBundle: nil).find(names: [stored]))
    }

    func testReaderTakesTheNameFromPackedInfo() throws {
        let demo = try DemoDatasetBuilder.createEncryptedDemoDataset(at: root.appendingPathComponent("demo"))
        let report = try KeyExtractionService.decryptAccountStorage(sourceStorageURL: demo.encryptedStorageURL, keyBundle: demo.keyBundle, workspaceURL: root.appendingPathComponent("plain"))
        let group = try XCTUnwrap(try WeChatDatabaseReader(decryptedDirectoryURL: report.workspaceURL).loadGroupChats().first { $0.messageCount > 0 })
        let shard = try XCTUnwrap(FileManager.default.enumerator(at: report.workspaceURL, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL }.first { $0.lastPathComponent == group.shardFiles.first })
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(shard.path, &db), SQLITE_OK)
        let table = "Msg_" + WeChatDatabaseReader.md5Hex(group.username)
        sqlite3_exec(db, "ALTER TABLE \"\(table)\" ADD COLUMN packed_info_data BLOB;", nil, nil, nil)
        let blob = "0a24" + Data(stored.utf8).map { String(format: "%02x", $0) }.joined() + "1001"
        let sql = "INSERT INTO \"\(table)\" (local_id, server_id, local_type, create_time, message_content, packed_info_data) VALUES (900, 900, 43, 1796784999, '<msg><videomsg playlength=\"8\" /></msg>', x'\(blob)');"
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK, String(cString: sqlite3_errmsg(db)))
        sqlite3_close(db)
        let messages = try WeChatDatabaseReader(decryptedDirectoryURL: report.workspaceURL).loadMessages(for: group)
        XCTAssertEqual(messages.first { $0.localID == 900 }.flatMap(ChatVideo.init), .message(names: [stored]))
    }

    func testNeverReplacesFiles() throws {
        let source = try write("a.mp4", movie(20))
        let folder = root.appendingPathComponent("out")
        XCTAssertEqual(try VideoFile.place(source, in: folder, name: "v.mp4", moving: false).lastPathComponent, "v.mp4")
        XCTAssertEqual(try VideoFile.place(source, in: folder, name: "v.mp4", moving: true).lastPathComponent, "v 2.mp4")
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
    }

    // MARK: Channels

    private func helper(_ answers: [String: String]) -> ChannelsHelper {
        StubProtocol.answers = answers
        StubProtocol.requests = []
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubProtocol.self]
        return ChannelsHelper(baseURL: URL(string: "http://127.0.0.1:2022")!, session: URLSession(configuration: configuration))
    }

    private let connected = "{\"code\":0,\"msg\":\"成功\",\"data\":{\"available\":true}}"

    private func card(media: String = "") -> ChannelsCard { ChannelsCard(xml: cardXML(media: media))! }

    private func failure(_ helper: ChannelsHelper) async -> ChatVideoError? {
        do { _ = try await helper.media(for: card()); return nil } catch { return error as? ChatVideoError }
    }

    func testDownloadsAndUnlocksThroughTheHelper() async throws {
        let plain = movie(200_000)
        let folder = root!
        let helper = helper([
            "/api/channels/status": connected,
            "/api/channels/feed/profile": "{\"code\":0,\"data\":{\"errCode\":0,\"data\":{\"object\":{\"id\":\"1\",\"objectDesc\":{\"mediaType\":4,\"media\":[{\"url\":\"https://finder.video.qq.com/251/20302/stodownload?encfilekey=a\",\"urlToken\":\"&token=b\",\"mediaType\":4,\"decodeKey\":\"987654321\"}]}}}}}",
        ])
        let downloader = ChannelsDownloader(helper: helper) { url, progress in
            XCTAssertEqual(url.absoluteString, "https://finder.video.qq.com/251/20302/stodownload?encfilekey=a&token=b")
            var data = plain
            ChannelsCipher.apply(to: &data, key: 987_654_321)
            let file = folder.appendingPathComponent("tmp.mp4")
            try data.write(to: file)
            progress(1)
            return file
        }
        let file = try await downloader.download(card(), progress: { _ in })
        XCTAssertEqual(try Data(contentsOf: file), plain)
        XCTAssertEqual(StubProtocol.requests.last?.query, "nid=77_0_1&oid=14300000000000000001")
    }

    func testUsesTheCardItselfWhenItHasEverything() async throws {
        let plain = movie(1000), folder = root!
        let downloader = ChannelsDownloader(helper: helper([:])) { _, _ in
            let file = folder.appendingPathComponent("tmp.mp4")
            try plain.write(to: file)
            return file
        }
        let file = try await downloader.download(card(media: "<url><![CDATA[http://wxapp.tc.qq.com/a]]></url><decodeKey>5</decodeKey>"), progress: { _ in })
        XCTAssertEqual(try Data(contentsOf: file), plain)
        XCTAssertTrue(StubProtocol.requests.isEmpty)
    }

    func testWrongKeyLeavesNothingBehind() async throws {
        let file = root.appendingPathComponent("tmp.mp4")
        let downloader = ChannelsDownloader(helper: helper([
            "/api/channels/status": connected,
            "/api/channels/feed/profile": "{\"code\":0,\"data\":{\"data\":{\"object\":{\"objectDesc\":{\"media\":[{\"url\":\"https://finder.video.qq.com/a\",\"decodeKey\":7}]}}}}}",
        ])) { _, _ in
            try Data(repeating: 9, count: 5000).write(to: file)
            return file
        }
        do { _ = try await downloader.download(card(), progress: { _ in }); XCTFail("should fail") } catch { XCTAssertEqual(error as? ChatVideoError, .notAVideo) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testHelperProblemsAreToldApart() async {
        var problem = await failure(helper([:]))
        XCTAssertEqual(problem, .helperMissing)
        problem = await failure(helper(["/api/channels/status": "<html>别的程序</html>"]))
        XCTAssertEqual(problem, .helperMissing)
        problem = await failure(helper(["/api/channels/status": connected.replacingOccurrences(of: "true", with: "false")]))
        XCTAssertEqual(problem, .helperNotConnected)
        func profile(_ json: String) -> ChannelsHelper { helper(["/api/channels/status": connected, "/api/channels/feed/profile": json]) }
        problem = await failure(profile("{\"code\":400,\"msg\":\"request timed out\"}"))
        XCTAssertEqual(problem, .helperFailed("request timed out"))
        problem = await failure(profile("{\"code\":0,\"data\":{\"errCode\":0,\"data\":{}}}"))
        XCTAssertEqual(problem, .helperFailed("可能已被删除或设为私密"))
        problem = await failure(profile("{\"code\":0,\"data\":{\"data\":{\"object\":{\"objectDesc\":{\"media\":[{\"url\":\"https://finder.video.qq.com/a\",\"mediaType\":2}]}}}}}"))
        XCTAssertEqual(problem, .noVideoInCard)
        problem = await failure(profile("{\"code\":0,\"data\":{\"data\":{\"object\":{\"objectDesc\":{\"media\":[{\"url\":\"https://evil.example/a\",\"decodeKey\":\"1\"}]}}}}}"))
        XCTAssertEqual(problem, .helperFailed("没有视频地址"))
    }

    func testChannelsVideoWithoutHelperAsksToConnect() async {
        let card = ChannelsCard(xml: "<msg><finderFeed><objectId>1</objectId><objectNonceId>2</objectNonceId></finderFeed></msg>")!
        do {
            _ = try await ChannelsDownloader(helper: nil).download(card) { _ in }
            XCTFail("must not succeed")
        } catch { XCTAssertEqual(error as? ChatVideoError, .helperMissing) }
    }

    func testOtherTrafficKeepsItsProxy() {
        XCTAssertEqual(SystemProxy.existing([:]).pac, "DIRECT")
        XCTAssertNil(SystemProxy.existing([:]).upstream)
        let web = SystemProxy.existing(["HTTPSEnable": 1, "HTTPSProxy": "127.0.0.1", "HTTPSPort": 7890])
        XCTAssertEqual(web.pac, "PROXY 127.0.0.1:7890; DIRECT")
        XCTAssertEqual(web.upstream, "http://127.0.0.1:7890")
        XCTAssertEqual(SystemProxy.existing(["SOCKSEnable": 1, "SOCKSProxy": "127.0.0.1", "SOCKSPort": 1080]).upstream, "socks5://127.0.0.1:1080")
        // Goes into a script, so nothing but a plain host is accepted.
        XCTAssertEqual(SystemProxy.existing(["HTTPSEnable": 1, "HTTPSProxy": "a\"; alert(1)", "HTTPSPort": 1]).pac, "DIRECT")
        XCTAssertEqual(SystemProxy.existing(["HTTPSEnable": 0, "HTTPSProxy": "127.0.0.1", "HTTPSPort": 7890]).pac, "DIRECT")
    }

    func testReadsAutomaticProxySetting() {
        XCTAssertEqual(SystemProxy.parse("URL: (null)\nEnabled: No\n", service: "Wi-Fi"), .init(service: "Wi-Fi", url: "", enabled: false))
        XCTAssertEqual(SystemProxy.parse("URL: http://a.b/p.pac\nEnabled: Yes\n", service: "Wi-Fi"), .init(service: "Wi-Fi", url: "http://a.b/p.pac", enabled: true))
    }

    func testServiceNamesCannotLeaveTheirQuotes() {
        XCTAssertEqual(SystemProxy.script([["-x", "Bob's \"Net\""]]), #"'/usr/sbin/networksetup' '-x' 'Bob'\\''s \"Net\"'"#)
    }
}

private final class StubProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var answers: [String: String] = [:]
    nonisolated(unsafe) static var requests: [URL] = []

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let url = request.url!
        Self.requests.append(url)
        guard let answer = Self.answers[url.path] else { client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost)); return }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(answer.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}
