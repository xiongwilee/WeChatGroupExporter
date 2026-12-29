import SQLite3
import XCTest
@testable import WeChatExporterCore

final class DatabaseMirrorTests: XCTestCase {
    var base: URL!
    override func setUp() { base = FileManager.default.temporaryDirectory.appendingPathComponent("Mirror_\(UUID().uuidString.prefix(6))") }
    override func tearDown() { try? FileManager.default.removeItem(at: base) }

    let pass = Data("mirror-test".utf8)
    let salt = Data((0..<16).map { UInt8($0 * 3 + 1) })
    var plain: URL { base.appendingPathComponent("plain.db") }
    var source: URL { base.appendingPathComponent("src") }
    var encrypted: URL { source.appendingPathComponent("message/message_0.db") }

    func edit(_ sql: String) throws {
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        var db: OpaquePointer?
        sqlite3_open(plain.path, &db)
        sqlite3_exec(db, "PRAGMA page_size = 4096", nil, nil, nil)
        var reserve: Int32 = 80
        sqlite3_file_control(db, "main", SQLITE_FCNTL_RESERVE_BYTES, &reserve)
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK, String(cString: sqlite3_errmsg(db)))
        sqlite3_close(db)
    }

    @discardableResult
    func checkpoint() throws -> (encKey: Data, macKey: Data) {
        try? FileManager.default.removeItem(atPath: encrypted.path + "-wal")
        return try SQLCipherDecryptor.encryptDatabaseForTesting(plaintextURL: plain, encryptedURL: encrypted, passphrase: pass, salt: salt)
    }

    /// Writes the current plain database as one committed WAL transaction.
    func writeWAL(keys: (encKey: Data, macKey: Data), walSalt: UInt32, committed: Bool = true) throws {
        let data = try Data(contentsOf: plain)
        let pages = data.count / 4096
        func be(_ v: UInt32) -> Data { withUnsafeBytes(of: v.bigEndian) { Data($0) } }
        var wal = be(0x377f0682) + be(3007000) + be(4096) + be(1) + be(walSalt) + be(7) + be(0) + be(0)
        for i in 0..<pages {
            wal += be(UInt32(i + 1)) + be(committed && i == pages - 1 ? UInt32(pages) : 0) + be(walSalt) + be(7) + be(0) + be(0)
            wal += try SQLCipherDecryptor.encryptPageForTesting(plaintextPage: data.subdata(in: i * 4096..<(i + 1) * 4096), pageNumber: UInt32(i + 1), encKey: keys.encKey, macKey: keys.macKey, salt: salt)
        }
        try wal.write(to: URL(fileURLWithPath: encrypted.path + "-wal"))
    }

    func names(_ mirror: DatabaseMirror) -> [String] {
        var db: OpaquePointer?, stmt: OpaquePointer?, out: [String] = []
        sqlite3_open_v2(mirror.mirrorURL.appendingPathComponent("message/message_0.db").path, &db, SQLITE_OPEN_READONLY, nil)
        defer { sqlite3_finalize(stmt); sqlite3_close(db) }
        guard sqlite3_prepare_v2(db, "SELECT name FROM t ORDER BY id", -1, &stmt, nil) == SQLITE_OK else { return ["<error>"] }
        while sqlite3_step(stmt) == SQLITE_ROW { out.append(String(cString: sqlite3_column_text(stmt, 0))) }
        return out
    }

    func testMirrorFollowsChangesWithoutDecryptingEverythingAgain() throws {
        try edit("CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT, pad BLOB); CREATE TABLE big (b BLOB);")
        try edit("INSERT INTO t VALUES (1, 'one', NULL); INSERT INTO big VALUES (randomblob(800000));")
        let keys = try checkpoint()
        // Media and search databases are ignored.
        try Data("x".utf8).write(to: source.appendingPathComponent("message/media_0.db"))
        try Data("x".utf8).write(to: source.appendingPathComponent("message/message_fts.db"))

        let mirror = try DatabaseMirror(sourceURL: source, mirrorURL: base.appendingPathComponent("live"), keyBundle: WeChatKeyBundle(passphrase: "mirror-test"))
        let first = try mirror.refresh()
        XCTAssertEqual(first.changed, ["message/message_0.db"])
        XCTAssertGreaterThan(first.pagesDecrypted, 190)
        XCTAssertEqual(names(mirror), ["one"])

        // Nothing changed: nothing read.
        XCTAssertEqual(try mirror.refresh().changed, [])

        // A small change in the main file only touches a few pages.
        try edit("INSERT INTO t VALUES (2, 'two', NULL);")
        try checkpoint()
        let second = try mirror.refresh()
        XCTAssertLessThan(second.pagesDecrypted, 6)
        XCTAssertEqual(names(mirror), ["one", "two"])

        // New rows that only exist in the WAL.
        try edit("INSERT INTO t VALUES (3, 'three', NULL);")
        try writeWAL(keys: keys, walSalt: 100)
        XCTAssertEqual(try mirror.refresh().changed.count, 1)
        XCTAssertEqual(names(mirror), ["one", "two", "three"])

        // An uncommitted transaction is not shown, and pages laid over earlier fall back to the main file.
        try edit("INSERT INTO t VALUES (4, 'four', NULL);")
        try writeWAL(keys: keys, walSalt: 200, committed: false)
        _ = try mirror.refresh()
        XCTAssertEqual(names(mirror), ["one", "two"])

        try checkpoint()
        _ = try mirror.refresh()
        XCTAssertEqual(names(mirror), ["one", "two", "three", "four"])
    }

    func testMirrorRetriesWhenTheSourceMovesDuringARead() throws {
        try edit("CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT); INSERT INTO t VALUES (1, 'one');")
        try checkpoint()
        let mirror = try DatabaseMirror(sourceURL: source, mirrorURL: base.appendingPathComponent("live"), keyBundle: WeChatKeyBundle(passphrase: "mirror-test"))
        var calls = 0
        mirror.afterRead = { [self] in
            calls += 1
            if calls == 1 {
                try! edit("INSERT INTO t VALUES (2, 'two');")
                try! checkpoint()
            }
        }
        _ = try mirror.refresh()
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(names(mirror), ["one", "two"])
    }

    func testSnapshotsAreIndependentAndCleanedUp() async throws {
        try edit("CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT); INSERT INTO t VALUES (1, 'one');")
        try checkpoint()
        let snapshotter = ChatSnapshotter(sourceURL: source, keyBundle: WeChatKeyBundle(passphrase: "mirror-test"), mirrorURL: base.appendingPathComponent("live"))
        let first = base.appendingPathComponent("first"), second = base.appendingPathComponent("second")
        var old: WeChatDatabaseReader? = try await snapshotter.snapshot(at: first).reader
        let before = try Data(contentsOf: first.appendingPathComponent("message/message_0.db"))

        try edit("INSERT INTO t VALUES (2, 'two');")
        try checkpoint()
        let new = try await snapshotter.snapshot(at: second)
        XCTAssertEqual(new.unreadable, [])
        XCTAssertNotEqual(try Data(contentsOf: second.appendingPathComponent("message/message_0.db")), before)
        // Whoever still reads the older one sees no change.
        XCTAssertEqual(try Data(contentsOf: first.appendingPathComponent("message/message_0.db")), before)

        XCTAssertNotNil(old)
        old = nil
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: second.path))

        // A folder the person chose is never deleted.
        var chosen: WeChatDatabaseReader? = try WeChatDatabaseReader(decryptedDirectoryURL: second)
        XCTAssertNotNil(chosen)
        chosen = nil
        XCTAssertTrue(FileManager.default.fileExists(atPath: second.path))
        withExtendedLifetime(new) {}
    }

    func testMentionInfoComesFromMetadataOnly() {
        XCTAssertEqual(MentionInfo.parse(source: ""), .unknown)
        XCTAssertEqual(MentionInfo.parse(source: "<msgsource><silence>0</silence></msgsource>"), .mentioned([]))
        XCTAssertEqual(MentionInfo.parse(source: "<msgsource><atuserlist><![CDATA[wxid_a,wxid_b]]></atuserlist></msgsource>"), .mentioned(["wxid_a", "wxid_b"]))
        XCTAssertEqual(MentionInfo.parse(source: "<msgsource><atuserlist>,wxid_a</atuserlist></msgsource>"), .mentioned(["wxid_a"]))
    }
}
