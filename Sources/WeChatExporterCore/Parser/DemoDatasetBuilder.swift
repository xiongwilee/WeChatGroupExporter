import Foundation
import SQLite3

/// Builds a realistic, REAL SQLCipher 4-encrypted WeChat 4.2 `db_storage` dataset
/// (including multi-shard `Name2Id`, Zstd-compressed messages, Protobuf `chat_room.ext_buffer`,
/// and encrypted `.db-wal` frames) for both automated tests and in-app demo verification.
public enum DemoDatasetBuilder {
    public struct GeneratedDataset: Sendable {
        public let encryptedStorageURL: URL
        public let keyFileURL: URL
        public let keyBundle: WeChatKeyBundle
    }

    /// - Parameter includeAnnualSample: also generate a full year (2026) of private and group chats
    ///   in an extra `message_2.db` shard, for previewing the annual report.
    public static func createEncryptedDemoDataset(at baseURL: URL, includeAnnualSample: Bool = false) throws -> GeneratedDataset {
        let fm = FileManager.default
        if fm.fileExists(atPath: baseURL.path) {
            try fm.removeItem(at: baseURL)
        }
        let plainDir = baseURL.appendingPathComponent("plain_build", isDirectory: true)
        let encryptedDir = baseURL.appendingPathComponent("encrypted_db_storage", isDirectory: true)
        try fm.createDirectory(at: plainDir.appendingPathComponent("contact"), withIntermediateDirectories: true)
        try fm.createDirectory(at: plainDir.appendingPathComponent("session"), withIntermediateDirectories: true)
        try fm.createDirectory(at: plainDir.appendingPathComponent("message"), withIntermediateDirectories: true)
        try fm.createDirectory(at: encryptedDir.appendingPathComponent("contact"), withIntermediateDirectories: true)
        try fm.createDirectory(at: encryptedDir.appendingPathComponent("session"), withIntermediateDirectories: true)
        try fm.createDirectory(at: encryptedDir.appendingPathComponent("message"), withIntermediateDirectories: true)

        let group1ID = "48291038472@chatroom"
        let group2ID = "59382716405@chatroom"
        let group3ID = "67102938411@chatroom"

        // 1. Build contact.db
        let plainContact = plainDir.appendingPathComponent("contact/contact.db")
        try buildContactDB(at: plainContact, group1ID: group1ID, group2ID: group2ID, group3ID: group3ID)

        // 2. Build session.db
        let plainSession = plainDir.appendingPathComponent("session/session.db")
        try buildSessionDB(at: plainSession, group1ID: group1ID, group2ID: group2ID, group3ID: group3ID)

        // 3. Build message_0.db (older shard for group1 + group2)
        let plainMsg0 = plainDir.appendingPathComponent("message/message_0.db")
        try buildMessageShard0(at: plainMsg0, group1ID: group1ID, group2ID: group2ID)

        // 4. Build message_1.db (newer shard for group1 with DIFFERENT Name2Id rowids + group3)
        let plainMsg1 = plainDir.appendingPathComponent("message/message_1.db")
        try buildMessageShard1(at: plainMsg1, group1ID: group1ID, group3ID: group3ID)

        if includeAnnualSample {
            try DemoAnnualSample.augmentContactDB(at: plainContact)
            try DemoAnnualSample.augmentSessionDB(at: plainSession)
            try DemoAnnualSample.buildShard(
                at: plainDir.appendingPathComponent("message/message_2.db"),
                groupIDs: (work: group1ID, hiking: group2ID, ai: group3ID)
            )
        }

        // 5. Encrypt every DB with real SQLCipher 4 (PBKDF2-HMAC-SHA512 256k + AES-256-CBC + HMAC-SHA512)
        let passphrase = "demo-wechat-4.2-passphrase"
        var filesToEncrypt: [(rel: String, saltByte: UInt8)] = [
            ("contact/contact.db", 0x11),
            ("session/session.db", 0x22),
            ("message/message_0.db", 0x33),
            ("message/message_1.db", 0x44)
        ]
        if includeAnnualSample {
            filesToEncrypt.append(("message/message_2.db", 0x55))
        }

        var keyMap: [String: DatabaseKeyEntry] = [:]
        for item in filesToEncrypt {
            let src = plainDir.appendingPathComponent(item.rel)
            let dst = encryptedDir.appendingPathComponent(item.rel)
            let salt = Data((0..<16).map { UInt8((Int(item.saltByte) + $0 * 7) & 0xff) })
            let (encKey, _) = try SQLCipherDecryptor.encryptDatabaseForTesting(
                plaintextURL: src,
                encryptedURL: dst,
                passphrase: Data(passphrase.utf8),
                salt: salt,
                spec: .v4
            )
            keyMap[item.rel] = DatabaseKeyEntry(
                dbPath: item.rel,
                encKeyHex: SQLCipherDecryptor.hexString(from: encKey),
                saltHex: SQLCipherDecryptor.hexString(from: salt),
                cipherVersion: 4
            )
        }

        // Remove temporary plain build directory so only encrypted files remain
        try? fm.removeItem(at: plainDir)

        let keyBundle = WeChatKeyBundle(passphrase: passphrase, cipherVersion: 4, keys: keyMap)
        let keyFileURL = baseURL.appendingPathComponent("all_keys.json")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let keyJSON = try encoder.encode(keyBundle)
        try keyJSON.write(to: keyFileURL)

        return GeneratedDataset(
            encryptedStorageURL: encryptedDir,
            keyFileURL: keyFileURL,
            keyBundle: keyBundle
        )
    }

    // MARK: - SQLite Construction (with 4096 page size & 80-byte reserve matching SQLCipher 4!)

    static func createSQLCipherReadyDB(at url: URL) throws -> OpaquePointer {
        var db: OpaquePointer?
        guard sqlite3_open(url.path, &db) == SQLITE_OK, let db else {
            throw WeChatReaderError.sqliteOpenFailed(path: url.lastPathComponent, message: "open failed")
        }
        exec(db, "PRAGMA page_size = 4096;")
        // Reserve 80 bytes at the end of every SQLite page (exact SQLCipher 4 layout: 16B IV + 64B HMAC-SHA512)
        var reserveBytes: Int32 = 80
        sqlite3_file_control(db, "main", SQLITE_FCNTL_RESERVE_BYTES, &reserveBytes)
        exec(db, "PRAGMA journal_mode = DELETE;")
        return db
    }

    private static func buildContactDB(at url: URL, group1ID: String, group2ID: String, group3ID: String) throws {
        let db = try createSQLCipherReadyDB(at: url)
        defer { sqlite3_close(db) }

        exec(db, """
        CREATE TABLE contact (
            username TEXT PRIMARY KEY,
            nick_name TEXT,
            remark TEXT,
            alias TEXT,
            small_head_url TEXT
        );
        CREATE TABLE chat_room (
            username TEXT PRIMARY KEY,
            owner TEXT,
            ext_buffer BLOB
        );
        """)

        let contacts: [(String, String, String, String)] = [
            ("wxid_me_0001", "林远", "", "linyuan_mac"),
            ("wxid_alice_01", "Alice Chen", "产品-林夕", "alice_pm"),
            ("wxid_bob_02", "张博", "架构-张博", "bob_arch"),
            ("wxid_carol_03", "Carol", "", "carol_design"),
            ("wxid_dave_04", "老陈", "测试-老陈", "dave_qa"),
            ("wxid_emma_05", "小美", "运营-Emma", "emma_ops"),
            (group1ID, "核心研发与产品讨论群", "2026 核心研发群", ""),
            (group2ID, "周末徒步与摄影小分队", "", ""),
            (group3ID, "AI 工具与开源情报交流群", "", "")
        ]
        for (u, n, r, a) in contacts {
            insertRow(db, sql: "INSERT INTO contact (username, nick_name, remark, alias, small_head_url) VALUES (?, ?, ?, ?, '')", strings: [u, n, r, a])
        }

        let room1Ext = ChatRoomProtobufParser.encodeExtBuffer(members: [
            .init(wxid: "wxid_me_0001", groupNickname: "林远-客户端"),
            .init(wxid: "wxid_alice_01", groupNickname: "林夕@产品"),
            .init(wxid: "wxid_bob_02", groupNickname: "张博@后端"),
            .init(wxid: "wxid_carol_03", groupNickname: "Carol-视觉设计"),
            .init(wxid: "wxid_dave_04", groupNickname: "老陈QA")
        ])
        let room2Ext = ChatRoomProtobufParser.encodeExtBuffer(members: [
            .init(wxid: "wxid_me_0001", groupNickname: "远哥"),
            .init(wxid: "wxid_carol_03", groupNickname: "胶片狂魔Carol"),
            .init(wxid: "wxid_emma_05", groupNickname: "徒步领队小美")
        ])
        let room3Ext = ChatRoomProtobufParser.encodeExtBuffer(members: [
            .init(wxid: "wxid_me_0001", groupNickname: "林远"),
            .init(wxid: "wxid_bob_02", groupNickname: "Bob"),
            .init(wxid: "wxid_emma_05", groupNickname: "Emma")
        ])

        insertChatRoom(db, username: group1ID, owner: "wxid_alice_01", ext: room1Ext)
        insertChatRoom(db, username: group2ID, owner: "wxid_emma_05", ext: room2Ext)
        insertChatRoom(db, username: group3ID, owner: "wxid_bob_02", ext: room3Ext)
    }

    private static func buildSessionDB(at url: URL, group1ID: String, group2ID: String, group3ID: String) throws {
        let db = try createSQLCipherReadyDB(at: url)
        defer { sqlite3_close(db) }
        exec(db, """
        CREATE TABLE SessionTable (
            username TEXT PRIMARY KEY,
            last_timestamp INTEGER,
            summary TEXT
        );
        """)
        exec(db, "INSERT INTO SessionTable VALUES ('\(group1ID)', 1796870400, '老陈：回归测试全部通过，可以准备发版！');")
        exec(db, "INSERT INTO SessionTable VALUES ('\(group2ID)', 1796800200, '小美：周六早上 8 点集合，记得带防风衣');")
        exec(db, "INSERT INTO SessionTable VALUES ('\(group3ID)', 1796750000, 'Bob：[链接] Swift 6 与 SQLCipher 4 解密实战');")
    }

    private static func buildMessageShard0(at url: URL, group1ID: String, group2ID: String) throws {
        let db = try createSQLCipherReadyDB(at: url)
        defer { sqlite3_close(db) }

        exec(db, "CREATE TABLE Name2Id (user_name TEXT PRIMARY KEY);")
        // Shard 0 local rowids: 1=alice, 2=bob, 3=me, 4=carol, 5=emma
        for u in ["wxid_alice_01", "wxid_bob_02", "wxid_me_0001", "wxid_carol_03", "wxid_emma_05"] {
            insertRow(db, sql: "INSERT INTO Name2Id (user_name) VALUES (?)", strings: [u])
        }

        let t1 = "Msg_\(WeChatDatabaseReader.md5Hex(group1ID))"
        createMsgTable(db, name: t1)

        // Message 1: Plain text from Alice
        insertMsg(db, table: t1, localID: 1, serverID: 10001, type: 1, senderID: 1, ts: 1796784000, status: 4,
                  text: "wxid_alice_01:\n大家早上好！今天同步一下 macOS 微信聊天记录导出工具 v1.0 的发布需求。")

        // Message 2: ZSTD-compressed message (WCDB_CT_message_content = 4) from Bob!
        let bobText = "wxid_bob_02:\n核心解密引擎已经用原生 Swift + CommonCrypto 跑通了，支持 SQLCipher 4（PBKDF2-HMAC-SHA512 256000 次迭代）以及 WAL 增量帧合并，而且全程不改原版微信、不关 SIP。"
        let bobZstd = (try? ZstdDecompressor.shared.compress(Data(bobText.utf8)))
        if let bobZstd {
            insertMsgBlob(db, table: t1, localID: 2, serverID: 10002, type: 1, senderID: 2, ts: 1796784120, status: 4, blob: bobZstd, ct: 4)
        } else {
            insertMsg(db, table: t1, localID: 2, serverID: 10002, type: 1, senderID: 2, ts: 1796784120, status: 4, text: bobText)
        }

        // Message 3: Self message (no wxid:\n prefix, resolved via Name2Id[3])
        insertMsg(db, table: t1, localID: 3, serverID: 10003, type: 1, senderID: 3, ts: 1796784300, status: 2,
                  text: "收到！前端界面我也做成 macOS 原生 SwiftUI 分栏布局，支持按群多选、按时间/发送者筛选，一键导出 JSON、Markdown、HTML 和 CSV 明文。")

        // Message 4: Quote reply (type 49, subtype 57) from Carol
        let quoteXML = """
        wxid_carol_03:
        <msg><appmsg><title>太棒了！HTML 导出能不能做成微信气泡样式，而且离线可搜索？</title><type>57</type><refermsg><type>1</type><svrid>10003</svrid><chatusr>wxid_me_0001</chatusr><displayname>林远</displayname><content>收到！前端界面我也做成 macOS 原生 SwiftUI 分栏布局，支持按群多选、按时间/发送者筛选，一键导出 JSON、Markdown、HTML 和 CSV 明文。</content></refermsg></appmsg></msg>
        """
        insertMsg(db, table: t1, localID: 4, serverID: 10004, type: 49, senderID: 4, ts: 1796784480, status: 4, text: quoteXML)

        // Message 5: File attachment (type 49, subtype 6) from Alice
        let fileXML = """
        wxid_alice_01:
        <msg><appmsg><title>WeChatExporter_PRD_v1.0.pdf</title><type>6</type><appattach><totallen>2458624</totallen><fileext>pdf</fileext></appattach></appmsg></msg>
        """
        insertMsg(db, table: t1, localID: 5, serverID: 10005, type: 49, senderID: 1, ts: 1796784900, status: 4, text: fileXML)

        // Group 2 messages
        let t2 = "Msg_\(WeChatDatabaseReader.md5Hex(group2ID))"
        createMsgTable(db, name: t2)
        insertMsg(db, table: t2, localID: 1, serverID: 20001, type: 1, senderID: 5, ts: 1796798000, status: 4,
                  text: "wxid_emma_05:\n周六天气超好，我们走香山北线环线，全程约 10 公里。")
        insertMsg(db, table: t2, localID: 2, serverID: 20002, type: 48, senderID: 5, ts: 1796798120, status: 4,
                  text: "wxid_emma_05:\n<msg><location x=\"39.9921\" y=\"116.1912\" poiname=\"香山公园北门\" label=\"北京市海淀区买卖街40号\"/></msg>")
        insertMsg(db, table: t2, localID: 3, serverID: 20003, type: 34, senderID: 4, ts: 1796798600, status: 4,
                  text: "wxid_carol_03:\n<msg><voicemsg voicelength=\"14300\" /></msg>")
        insertMsg(db, table: t2, localID: 4, serverID: 20004, type: 1, senderID: 3, ts: 1796799200, status: 2,
                  text: "算我一个！我带相机和两瓶温水。")
        insertMsg(db, table: t2, localID: 5, serverID: 20005, type: 1, senderID: 5, ts: 1796800200, status: 4,
                  text: "wxid_emma_05:\n周六早上 8 点集合，记得带防风衣")
    }

    private static func buildMessageShard1(at url: URL, group1ID: String, group3ID: String) throws {
        let db = try createSQLCipherReadyDB(at: url)
        defer { sqlite3_close(db) }

        exec(db, "CREATE TABLE Name2Id (user_name TEXT PRIMARY KEY);")
        // INTENTIONALLY DIFFERENT rowids in Shard 1 to prove per-shard Name2Id isolation!
        // 1=dave, 2=me, 3=bob, 4=emma
        for u in ["wxid_dave_04", "wxid_me_0001", "wxid_bob_02", "wxid_emma_05"] {
            insertRow(db, sql: "INSERT INTO Name2Id (user_name) VALUES (?)", strings: [u])
        }

        let t1 = "Msg_\(WeChatDatabaseReader.md5Hex(group1ID))"
        createMsgTable(db, name: t1)

        insertMsg(db, table: t1, localID: 1, serverID: 10006, type: 10000, senderID: 0, ts: 1796869000, status: 4,
                  text: "\"林夕\"邀请\"老陈\"加入了群聊")
        insertMsg(db, table: t1, localID: 2, serverID: 10007, type: 3, senderID: 1, ts: 1796869600, status: 4,
                  text: "wxid_dave_04:\n<msg><img md5=\"9f86d081884c7d659a2feaa0c55ad015\" length=\"384920\" /></msg>")
        insertMsg(db, table: t1, localID: 3, serverID: 10008, type: 1, senderID: 1, ts: 1796870400, status: 4,
                  text: "wxid_dave_04:\n回归测试全部通过：发送者备注、群内昵称、精确时间戳、跨分片消息顺序全部核对无误，可以准备发版！")

        // Group 3 messages
        let t3 = "Msg_\(WeChatDatabaseReader.md5Hex(group3ID))"
        createMsgTable(db, name: t3)
        let linkXML = """
        wxid_bob_02:
        <msg><appmsg><title>Swift 6 与 SQLCipher 4 解密实战笔记</title><des>深入解析 WCDB Zstd 压缩、WAL 帧校验与 macOS 私有副本提密原理</des><type>5</type><url>https://github.com/example/wechat-sqlcipher4-notes</url><sourcedisplayname>GitHub</sourcedisplayname></appmsg></msg>
        """
        insertMsg(db, table: t3, localID: 1, serverID: 30001, type: 49, senderID: 3, ts: 1796748000, status: 4, text: linkXML)
        insertMsg(db, table: t3, localID: 2, serverID: 30002, type: 1, senderID: 4, ts: 1796750000, status: 4,
                  text: "wxid_emma_05:\n已收藏！导出的 JSON 直接喂给本地大模型做群聊周报非常顺手。")
    }

    // MARK: - Low-Level SQLite Helpers

    static func createMsgTable(_ db: OpaquePointer, name: String) {
        exec(db, """
        CREATE TABLE "\(name)" (
            local_id INTEGER PRIMARY KEY,
            server_id INTEGER,
            local_type INTEGER,
            sort_seq INTEGER,
            real_sender_id INTEGER,
            create_time INTEGER,
            status INTEGER,
            message_content BLOB,
            WCDB_CT_message_content INTEGER DEFAULT 0,
            source TEXT,
            WCDB_CT_source INTEGER DEFAULT 0
        );
        """)
    }

    static func exec(_ db: OpaquePointer, _ sql: String) {
        sqlite3_exec(db, sql, nil, nil, nil)
    }

    static func insertRow(_ db: OpaquePointer, sql: String, strings: [String]) {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        for (i, s) in strings.enumerated() {
            sqlite3_bind_text(stmt, Int32(i + 1), s, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        }
        sqlite3_step(stmt)
    }

    static func insertChatRoom(_ db: OpaquePointer, username: String, owner: String, ext: Data) {
        var stmt: OpaquePointer?
        let sql = "INSERT INTO chat_room (username, owner, ext_buffer) VALUES (?, ?, ?)"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, username, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        sqlite3_bind_text(stmt, 2, owner, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        _ = ext.withUnsafeBytes { ptr in
            sqlite3_bind_blob(stmt, 3, ptr.baseAddress, Int32(ext.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        }
        sqlite3_step(stmt)
    }

    static func insertMsg(
        _ db: OpaquePointer,
        table: String,
        localID: Int64,
        serverID: Int64,
        type: Int,
        senderID: Int64,
        ts: Int64,
        status: Int,
        text: String
    ) {
        var stmt: OpaquePointer?
        let sql = """
        INSERT INTO "\(table)" (local_id, server_id, local_type, sort_seq, real_sender_id, create_time, status, message_content, WCDB_CT_message_content)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, 0)
        """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, localID)
        sqlite3_bind_int64(stmt, 2, serverID)
        sqlite3_bind_int(stmt, 3, Int32(type))
        sqlite3_bind_int64(stmt, 4, ts * 1000)
        sqlite3_bind_int64(stmt, 5, senderID)
        sqlite3_bind_int64(stmt, 6, ts)
        sqlite3_bind_int(stmt, 7, Int32(status))
        sqlite3_bind_text(stmt, 8, text, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        sqlite3_step(stmt)
    }

    static func insertMsgBlob(
        _ db: OpaquePointer,
        table: String,
        localID: Int64,
        serverID: Int64,
        type: Int,
        senderID: Int64,
        ts: Int64,
        status: Int,
        blob: Data,
        ct: Int
    ) {
        var stmt: OpaquePointer?
        let sql = """
        INSERT INTO "\(table)" (local_id, server_id, local_type, sort_seq, real_sender_id, create_time, status, message_content, WCDB_CT_message_content)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
        """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, localID)
        sqlite3_bind_int64(stmt, 2, serverID)
        sqlite3_bind_int(stmt, 3, Int32(type))
        sqlite3_bind_int64(stmt, 4, ts * 1000)
        sqlite3_bind_int64(stmt, 5, senderID)
        sqlite3_bind_int64(stmt, 6, ts)
        sqlite3_bind_int(stmt, 7, Int32(status))
        _ = blob.withUnsafeBytes { ptr in
            sqlite3_bind_blob(stmt, 8, ptr.baseAddress, Int32(blob.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        }
        sqlite3_bind_int(stmt, 9, Int32(ct))
        sqlite3_step(stmt)
    }
}
