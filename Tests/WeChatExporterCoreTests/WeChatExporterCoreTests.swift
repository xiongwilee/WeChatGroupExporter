import Foundation
import SQLite3
import XCTest
@testable import WeChatExporterCore

final class WeChatExporterCoreTests: XCTestCase {

    private var tempRoot: URL!

    override func setUpWithError() throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("WeChatExporterTests_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempRoot)
    }

    // MARK: - 1. Zstd Round-Trip Test

    func testZstdDecompression() throws {
        XCTAssertTrue(ZstdDecompressor.shared.isNativeLibraryLoaded, "libzstd should load dynamically on macOS")
        let original = "wxid_bob_02:\n这是一条使用 WCDB Zstd 压缩的微信 4.2 群聊测试消息 🚀 1234567890"
        let compressed = try ZstdDecompressor.shared.compress(Data(original.utf8))
        XCTAssertTrue(ZstdDecompressor.isZstdCompressed(compressed))
        let decompressed = try ZstdDecompressor.shared.decompress(compressed)
        XCTAssertEqual(String(data: decompressed, encoding: .utf8), original)
    }

    // MARK: - 2. Protobuf Group Nickname Round-Trip Test

    func testChatRoomProtobufParser() {
        let input: [ChatRoomProtobufParser.MemberEntry] = [
            .init(wxid: "wxid_alice_01", groupNickname: "产品-林夕"),
            .init(wxid: "wxid_bob_02", groupNickname: "架构-张博"),
            .init(wxid: "wxid_carol_03", groupNickname: "")
        ]
        let blob = ChatRoomProtobufParser.encodeExtBuffer(members: input)
        let decoded = ChatRoomProtobufParser.parseExtBuffer(blob)
        XCTAssertEqual(decoded, input)
    }

    // MARK: - 3. SQLCipher 4 Decryption + Wrong-Key Rejection + WAL Frame Patching

    func testSQLCipher4DecryptionAndWALPatching() throws {
        // Create a real plaintext SQLite DB with 4096 page size
        let plainDB = tempRoot.appendingPathComponent("plain.db")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(plainDB.path, &db), SQLITE_OK)
        sqlite3_exec(db, "PRAGMA page_size = 4096;", nil, nil, nil)
        var reserveBytes: Int32 = 80
        sqlite3_file_control(db, "main", SQLITE_FCNTL_RESERVE_BYTES, &reserveBytes)
        sqlite3_exec(db, "CREATE TABLE items (id INTEGER PRIMARY KEY, body TEXT);", nil, nil, nil)
        sqlite3_exec(db, "INSERT INTO items VALUES (1, 'initial-row');", nil, nil, nil)
        sqlite3_close(db)

        // Encrypt DB with SQLCipher 4
        let encryptedDB = tempRoot.appendingPathComponent("cipher.db")
        let passphrase = Data("my-secret-passphrase-4.2".utf8)
        let salt = Data((0..<16).map { UInt8(0xA0 + $0) })
        let (encKey, macKey) = try SQLCipherDecryptor.encryptDatabaseForTesting(
            plaintextURL: plainDB,
            encryptedURL: encryptedDB,
            passphrase: passphrase,
            salt: salt,
            spec: .v4
        )
        XCTAssertFalse(SQLCipherDecryptor.isPlaintextSQLite(at: encryptedDB))

        // Verify wrong key is strictly rejected via HMAC-SHA512
        let wrongKey = Data(repeating: 0xFF, count: 32)
        let badOut = tempRoot.appendingPathComponent("bad_out.db")
        XCTAssertThrowsError(
            try SQLCipherDecryptor.decryptDatabase(sourceURL: encryptedDB, destinationURL: badOut, encKey: wrongKey, spec: .v4)
        )

        // Now modify the plaintext DB to obtain an updated Page 2, wrap it in a REAL SQLCipher 4 WAL file!
        let updatedPlainDB = tempRoot.appendingPathComponent("plain_updated.db")
        try FileManager.default.copyItem(at: plainDB, to: updatedPlainDB)
        var db2: OpaquePointer?
        XCTAssertEqual(sqlite3_open(updatedPlainDB.path, &db2), SQLITE_OK)
        sqlite3_exec(db2, "INSERT INTO items VALUES (2, 'wal-patched-row');", nil, nil, nil)
        sqlite3_close(db2)

        let updatedData = try Data(contentsOf: updatedPlainDB)
        let totalPages = updatedData.count / 4096
        XCTAssertGreaterThanOrEqual(totalPages, 2)

        // Build WAL header (32B) + committed frames for every page in updatedPlainDB
        let walURL = URL(fileURLWithPath: encryptedDB.path + "-wal")
        var wal = Data()
        let walSalt1: UInt32 = 0x11223344
        let walSalt2: UInt32 = 0x55667788
        wal.appendUInt32BE(0x377f0682) // magic
        wal.appendUInt32BE(3007000)    // format version
        wal.appendUInt32BE(4096)       // page size
        wal.appendUInt32BE(1)          // checkpoint seq
        wal.appendUInt32BE(walSalt1)
        wal.appendUInt32BE(walSalt2)
        wal.appendUInt32BE(0)          // header cksum1
        wal.appendUInt32BE(0)          // header cksum2

        for idx in 0..<totalPages {
            let pgno = UInt32(idx + 1)
            let isLast = (idx == totalPages - 1)
            let pageSlice = updatedData.subdata(in: (idx * 4096)..<((idx + 1) * 4096))
            let encPage = try SQLCipherDecryptor.encryptPageForTesting(
                plaintextPage: pageSlice,
                pageNumber: pgno,
                encKey: encKey,
                macKey: macKey,
                salt: salt,
                spec: .v4
            )
            wal.appendUInt32BE(pgno)
            wal.appendUInt32BE(isLast ? UInt32(totalPages) : 0) // commit marker on last frame
            wal.appendUInt32BE(walSalt1)
            wal.appendUInt32BE(walSalt2)
            wal.appendUInt32BE(0)
            wal.appendUInt32BE(0)
            wal.append(encPage)
        }
        try wal.write(to: walURL)

        // Decrypt DB + WAL using passphrase derivation!
        let bundle = WeChatKeyBundle(passphrase: "my-secret-passphrase-4.2", cipherVersion: 4)
        let (resolvedKey, spec) = try SQLCipherDecryptor.resolveEncKey(for: encryptedDB, relativePath: "cipher.db", bundle: bundle)
        XCTAssertEqual(resolvedKey, encKey)
        XCTAssertEqual(spec.version, 4)

        let decryptedDB = tempRoot.appendingPathComponent("decrypted.db")
        let stats = try SQLCipherDecryptor.decryptDatabase(sourceURL: encryptedDB, destinationURL: decryptedDB, encKey: resolvedKey, spec: spec)
        XCTAssertEqual(stats.walFramesApplied, totalPages)
        XCTAssertTrue(SQLCipherDecryptor.isPlaintextSQLite(at: decryptedDB))

        // Open decrypted DB and verify the WAL-patched row is present!
        var checkDB: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(decryptedDB.path, &checkDB, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        defer { sqlite3_close(checkDB) }
        var stmt: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(checkDB, "SELECT body FROM items ORDER BY id ASC;", -1, &stmt, nil), SQLITE_OK)
        defer { sqlite3_finalize(stmt) }
        var rows: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            rows.append(String(cString: sqlite3_column_text(stmt, 0)))
        }
        XCTAssertEqual(rows, ["initial-row", "wal-patched-row"])
    }

    // MARK: - 4. End-to-End WeChat 4.2 Encrypted Dataset -> Decrypt -> Group Parse -> Multi-Format Unencrypted Export

    func testFullPipelineDecryptParseAndExport() throws {
        let demoDir = tempRoot.appendingPathComponent("demo", isDirectory: true)
        let generated = try DemoDatasetBuilder.createEncryptedDemoDataset(at: demoDir)

        // Confirm generated DBs are genuinely encrypted
        let encContact = generated.encryptedStorageURL.appendingPathComponent("contact/contact.db")
        XCTAssertFalse(SQLCipherDecryptor.isPlaintextSQLite(at: encContact))

        // Test loading key bundle from disk JSON
        let loadedBundle = try KeyExtractionService.loadKeyBundle(from: generated.keyFileURL)
        XCTAssertEqual(loadedBundle.keys.count, 4)

        // Decrypt entire db_storage into isolated workspace
        let workspace = tempRoot.appendingPathComponent("workspace", isDirectory: true)
        let report = try KeyExtractionService.decryptAccountStorage(
            sourceStorageURL: generated.encryptedStorageURL,
            keyBundle: loadedBundle,
            workspaceURL: workspace
        )
        XCTAssertEqual(report.decryptedCount, 4)
        XCTAssertEqual(report.skippedCount, 0)

        // Read groups
        let reader = try WeChatDatabaseReader(decryptedDirectoryURL: workspace)
        XCTAssertEqual(reader.storageVersion, .v4)
        let groups = try reader.loadGroupChats()
        XCTAssertEqual(groups.count, 3)

        // Verify primary multi-shard group
        let devGroup = try XCTUnwrap(groups.first { $0.username == "48291038472@chatroom" })
        XCTAssertEqual(devGroup.displayName, "2026 核心研发群")
        XCTAssertEqual(devGroup.memberCount, 5)
        XCTAssertEqual(devGroup.shardFiles.count, 2)
        XCTAssertEqual(devGroup.messageCount, 8)

        let messages = try reader.loadMessages(for: devGroup)
        XCTAssertEqual(messages.count, 8)

        // Verify Zstd-compressed message (msg 2) was decompressed cleanly
        XCTAssertTrue(messages[1].content.contains("SQLCipher 4"))
        XCTAssertEqual(messages[1].sender.wxid, "wxid_bob_02")
        XCTAssertEqual(messages[1].sender.displayName, "架构-张博")
        XCTAssertEqual(messages[1].sender.groupNickname, "张博@后端")

        // Verify self message resolved via Shard 0 Name2Id
        XCTAssertEqual(messages[2].sender.wxid, "wxid_me_0001")
        XCTAssertTrue(messages[2].sender.isSelf)

        // Verify quote reply (type 49 subtype 57)
        XCTAssertEqual(messages[3].messageTypeLabel, "引用回复")
        XCTAssertEqual(messages[3].quoted?.senderName, "林远")
        XCTAssertTrue(messages[3].content.contains("微信气泡样式"))

        // Verify file attachment (type 49 subtype 6)
        XCTAssertEqual(messages[4].messageTypeLabel, "文件")
        XCTAssertEqual(messages[4].file?.fileName, "WeChatExporter_PRD_v1.0.pdf")

        // Verify Shard 1 message sender isolation (real_sender_id = 1 in Shard 1 is dave, NOT alice!)
        XCTAssertEqual(messages[7].sender.wxid, "wxid_dave_04")
        XCTAssertEqual(messages[7].sender.displayName, "测试-老陈")
        XCTAssertEqual(messages[7].sender.groupNickname, "老陈QA")

        // Export 2 selected groups in all 4 unencrypted formats
        let exportOut = tempRoot.appendingPathComponent("exports", isDirectory: true)
        let options = ExportOptions(
            formats: [.json, .markdown, .html, .csv],
            outputDirectory: exportOut
        )
        let batch = try ChatExporter.exportGroups(Array(groups.prefix(2)), using: reader, options: options)
        XCTAssertEqual(batch.totalGroups, 2)
        XCTAssertEqual(batch.totalMessages, 13)
        XCTAssertTrue(FileManager.default.fileExists(atPath: batch.summaryFile))

        // Verify every generated file is unencrypted UTF-8 plaintext with complete sender/time info
        let firstArtifact = try XCTUnwrap(batch.artifacts.first)
        XCTAssertEqual(firstArtifact.generatedFiles.count, 4)

        let jsonText = try String(contentsOfFile: firstArtifact.folderPath + "/chat.json", encoding: .utf8)
        XCTAssertTrue(jsonText.contains("\"encrypted\" : false"))
        XCTAssertTrue(jsonText.contains("wxid_dave_04"))
        XCTAssertTrue(jsonText.contains("测试-老陈"))
        XCTAssertTrue(jsonText.contains("SQLCipher 4"))

        let mdText = try String(contentsOfFile: firstArtifact.folderPath + "/chat.md", encoding: .utf8)
        XCTAssertTrue(mdText.contains("# 2026 核心研发群"))
        XCTAssertTrue(mdText.contains("内容加密**：否"))
        XCTAssertTrue(mdText.contains("引用 林远"))

        let htmlText = try String(contentsOfFile: firstArtifact.folderPath + "/chat.html", encoding: .utf8)
        XCTAssertTrue(htmlText.contains("<!DOCTYPE html>"))
        XCTAssertTrue(htmlText.contains("2026 核心研发群"))
        XCTAssertTrue(htmlText.contains("WeChatExporter_PRD_v1.0.pdf"))

        let csvData = try Data(contentsOf: URL(fileURLWithPath: firstArtifact.folderPath + "/chat.csv"))
        // Verify UTF-8 BOM (EF BB BF) for Excel compatibility
        XCTAssertEqual(Array(csvData.prefix(3)), [0xEF, 0xBB, 0xBF])
        let csvText = try XCTUnwrap(String(data: csvData, encoding: .utf8))
        XCTAssertTrue(csvText.contains("发送者显示名,发送者微信ID"))
        XCTAssertTrue(csvText.contains("wxid_alice_01"))

        // Verify per-group partial message selection:
        // - devGroup selects ONLY 2 messages -> exports exactly 2 messages
        // - second group has no message selection -> exports ALL 5 messages
        let pickedIDs = Set([messages[1].id, messages[7].id])
        let partialOut = tempRoot.appendingPathComponent("exports_partial", isDirectory: true)
        let partialOptions = ExportOptions(
            formats: [.json, .markdown],
            selectedMessageIDsByGroup: [devGroup.username: pickedIDs],
            outputDirectory: partialOut
        )
        let partialBatch = try ChatExporter.exportGroups(Array(groups.prefix(2)), using: reader, options: partialOptions)
        XCTAssertEqual(partialBatch.totalGroups, 2)
        let devArtifact = try XCTUnwrap(partialBatch.artifacts.first { $0.groupID == devGroup.username })
        let otherArtifact = try XCTUnwrap(partialBatch.artifacts.first { $0.groupID != devGroup.username })
        XCTAssertEqual(devArtifact.messageCount, 2)
        XCTAssertEqual(otherArtifact.messageCount, 5)
        let partialJSON = try String(contentsOfFile: devArtifact.folderPath + "/chat.json", encoding: .utf8)
        XCTAssertTrue(partialJSON.contains("SQLCipher 4"))
        XCTAssertTrue(partialJSON.contains("wxid_dave_04"))
        XCTAssertFalse(partialJSON.contains("WeChatExporter_PRD_v1.0.pdf"))
    }
}

private extension Data {
    mutating func appendUInt32BE(_ value: UInt32) {
        var be = value.bigEndian
        Swift.withUnsafeBytes(of: &be) { append(contentsOf: $0) }
    }
}
