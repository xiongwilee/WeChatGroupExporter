import CryptoKit
import Foundation
import SQLite3

public enum WeChatReaderError: LocalizedError, Sendable {
    case invalidDirectory(String)
    case sqliteOpenFailed(path: String, message: String)
    case noDatabaseFound(String)

    public var errorDescription: String? {
        switch self {
        case .invalidDirectory(let path):
            return "目录不存在或无法读取：\(path)"
        case .sqliteOpenFailed(let path, let msg):
            return "无法打开 SQLite 数据库 \(path)：\(msg)"
        case .noDatabaseFound(let path):
            return "目录中未找到已解密的微信数据库（contact.db / message_*.db 或 msg_*.db）：\(path)"
        }
    }
}

/// Read-only SQLite3 helper & WeChat 4.x / 3.x group chat database reader.
public final class WeChatDatabaseReader: @unchecked Sendable {
    public let rootURL: URL
    public let storageVersion: WeChatStorageVersion
    public private(set) var contactsByWxid: [String: ContactRecord] = [:]
    public private(set) var groupMembersByChatroom: [String: [GroupMember]] = [:]
    public private(set) var groupOwnersByChatroom: [String: String] = [:]
    public private(set) var selfWxid: String?
    /// Only for working copies made by this app, never for a folder the person chose. Everything that still reads
    /// from this reader keeps it alive, so the files stay until the last one is done.
    public var deletesFolderWhenReleased = false

    deinit {
        if deletesFolderWhenReleased { try? FileManager.default.removeItem(at: rootURL) }
    }

    private let contactDBURL: URL?
    private let sessionDBURL: URL?
    private let groupDBURL: URL?
    private let messageShardURLs: [URL]

    public init(decryptedDirectoryURL: URL) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: decryptedDirectoryURL.path) else {
            throw WeChatReaderError.invalidDirectory(decryptedDirectoryURL.path)
        }
        self.rootURL = decryptedDirectoryURL

        let allDBs = KeyExtractionService.findDatabaseFiles(under: decryptedDirectoryURL)
            .filter { SQLCipherDecryptor.isPlaintextSQLite(at: $0) }

        guard !allDBs.isEmpty else {
            throw WeChatReaderError.noDatabaseFound(decryptedDirectoryURL.path)
        }

        // Detect WeChat 4.x vs 3.x layout
        let v4Contact = allDBs.first { $0.lastPathComponent.lowercased() == "contact.db" }
        let v4Session = allDBs.first { $0.lastPathComponent.lowercased() == "session.db" }
        let v4Messages = allDBs.filter {
            let name = $0.lastPathComponent.lowercased()
            return name.hasPrefix("message_") && name.hasSuffix(".db") && !name.contains("biz_") && !name.contains("fts")
        }

        let v3Contact = allDBs.first { $0.lastPathComponent.lowercased().contains("wccontact") }
        let v3Group = allDBs.first {
            let name = $0.lastPathComponent.lowercased()
            return name.contains("group_new") || name.contains("chatroom_new")
        }
        let v3Messages = allDBs.filter {
            let name = $0.lastPathComponent.lowercased()
            return name.hasPrefix("msg_") && name.hasSuffix(".db")
        }

        if v4Contact != nil || !v4Messages.isEmpty {
            self.storageVersion = .v4
            self.contactDBURL = v4Contact
            self.sessionDBURL = v4Session
            self.groupDBURL = nil
            self.messageShardURLs = v4Messages.sorted { $0.lastPathComponent < $1.lastPathComponent }
        } else if v3Contact != nil || !v3Messages.isEmpty {
            self.storageVersion = .v3
            self.contactDBURL = v3Contact
            self.sessionDBURL = nil
            self.groupDBURL = v3Group
            self.messageShardURLs = v3Messages.sorted { $0.lastPathComponent < $1.lastPathComponent }
        } else {
            throw WeChatReaderError.noDatabaseFound(decryptedDirectoryURL.path)
        }

        try loadContactsAndChatrooms()
    }

    // MARK: - Public API

    /// Lists all group chats (`@chatroom` / `@im.chatroom`) along with message counts and latest timestamps.
    public func loadGroupChats() throws -> [GroupChat] {
        // 1. Collect all @chatroom IDs from contacts, chatrooms, session.db, and shard Name2Id tables
        var chatroomIDs = Set<String>()
        for username in contactsByWxid.keys where Self.isGroupUsername(username) {
            chatroomIDs.insert(username)
        }
        for username in groupMembersByChatroom.keys where Self.isGroupUsername(username) {
            chatroomIDs.insert(username)
        }

        var sessionLastTime: [String: Int64] = [:]
        var sessionSummary: [String: String] = [:]
        if let sessionDBURL {
            loadSessionMetadata(from: sessionDBURL, chatroomIDs: &chatroomIDs, lastTimes: &sessionLastTime, summaries: &sessionSummary)
        }

        // Also discover group IDs from each shard's Name2Id table (for 4.x)
        var shardTablesMap: [URL: Set<String>] = [:]
        for shardURL in messageShardURLs {
            if let db = try? openReadOnly(shardURL) {
                defer { sqlite3_close(db) }
                let tables = listTables(in: db)
                shardTablesMap[shardURL] = Set(tables)
                if storageVersion == .v4, tables.contains("Name2Id") {
                    for name in loadShardName2Id(in: db).values where Self.isGroupUsername(name) {
                        chatroomIDs.insert(name)
                    }
                }
            }
        }

        // 2. For each group chat, aggregate counts & time span across all message shards
        var groups: [GroupChat] = []
        for groupID in chatroomIDs {
            let md5 = Self.md5Hex(groupID)
            let candidateTableNames = ["Msg_\(md5)", "Chat_\(md5)", "Msg_\(md5.uppercased())", "Chat_\(md5.uppercased())"]

            var matchedShards: [String] = []
            var resolvedTableName = "Msg_\(md5)"
            var totalMessages = 0
            var minTime: Int64?
            var maxTime: Int64?
            var latestPreview = sessionSummary[groupID] ?? ""

            for shardURL in messageShardURLs {
                guard let tables = shardTablesMap[shardURL],
                      let actualTable = candidateTableNames.first(where: { tables.contains($0) }) else {
                    continue
                }
                resolvedTableName = actualTable
                matchedShards.append(shardURL.lastPathComponent)

                if let db = try? openReadOnly(shardURL) {
                    defer { sqlite3_close(db) }
                    let stats = queryTableStats(in: db, table: actualTable)
                    totalMessages += stats.count
                    if let tMin = stats.minTime {
                        minTime = minTime.map { min($0, tMin) } ?? tMin
                    }
                    if let tMax = stats.maxTime, (maxTime == nil || tMax >= maxTime!) {
                        maxTime = tMax
                        if let preview = stats.lastPreview, !preview.isEmpty {
                            latestPreview = preview
                        }
                    }
                }
            }

            let contact = contactsByWxid[groupID]
            let members = groupMembersByChatroom[groupID] ?? []
            let group = GroupChat(
                username: groupID,
                name: contact?.nickName ?? "",
                remark: contact?.remark ?? "",
                ownerWxid: groupOwnersByChatroom[groupID],
                memberCount: members.count,
                members: members,
                messageCount: totalMessages,
                firstMessageTime: minTime,
                lastMessageTime: maxTime ?? sessionLastTime[groupID],
                lastMessagePreview: latestPreview,
                tableName: resolvedTableName,
                shardFiles: matchedShards
            )
            groups.append(group)
        }

        return groups.sorted { a, b in
            let ta = a.lastMessageTime ?? 0
            let tb = b.lastMessageTime ?? 0
            if ta != tb { return ta > tb }
            if a.messageCount != b.messageCount { return a.messageCount > b.messageCount }
            return a.displayName < b.displayName
        }
    }

    /// Usernames that are WeChat system / service accounts rather than real people.
    static let nonPersonUsernames: Set<String> = [
        "filehelper", "weixin", "fmessage", "medianote", "floatbottle", "newsapp", "notifymessage",
        "brandsessionholder", "brandservicesessionholder", "qqmail", "tmessage", "qmessage", "qqsync",
        "blogapp", "notification_messages", "opencustomerservicemsg", "exmail_tool", "voipnotifymessage",
        "userexperience_alarm", "helper_entry", "mphelper", "pc_share", "@placeholder_foldgroup"
    ]

    /// Whether a username is a one-to-one chat with a real person (not a group, official account or system helper).
    public static func isPersonUsername(_ username: String) -> Bool {
        guard !username.isEmpty, !isGroupUsername(username) else { return false }
        if username.hasPrefix("gh_") || username.hasPrefix("@") { return false }
        return !nonPersonUsernames.contains(username)
    }

    /// Lists one-to-one chats with real people (private conversations) that have a message table.
    /// The result reuses `GroupChat`: `members` holds the other person, and `isPrivateChat` is true.
    public func loadPrivateChats() throws -> [GroupChat] {
        var candidates = Set<String>()
        for username in contactsByWxid.keys where Self.isPersonUsername(username) {
            candidates.insert(username)
        }

        var shardTables: [URL: Set<String>] = [:]
        for shardURL in messageShardURLs {
            guard let db = try? openReadOnly(shardURL) else { continue }
            defer { sqlite3_close(db) }
            let tables = listTables(in: db)
            shardTables[shardURL] = Set(tables)
            if storageVersion == .v4, tables.contains("Name2Id") {
                for name in loadShardName2Id(in: db).values where Self.isPersonUsername(name) {
                    candidates.insert(name)
                }
            }
        }
        if let selfWxid { candidates.remove(selfWxid) }

        var chats: [GroupChat] = []
        for username in candidates {
            let md5 = Self.md5Hex(username)
            let candidateTableNames = ["Msg_\(md5)", "Chat_\(md5)", "Msg_\(md5.uppercased())", "Chat_\(md5.uppercased())"]
            var matchedShards: [String] = []
            var resolvedTableName = "Msg_\(md5)"
            var total = 0
            var minTime: Int64?
            var maxTime: Int64?
            var preview = ""
            for shardURL in messageShardURLs {
                guard let tables = shardTables[shardURL],
                      let table = candidateTableNames.first(where: { tables.contains($0) }),
                      let db = try? openReadOnly(shardURL) else { continue }
                defer { sqlite3_close(db) }
                resolvedTableName = table
                matchedShards.append(shardURL.lastPathComponent)
                let stats = queryTableStats(in: db, table: table)
                total += stats.count
                if let tMin = stats.minTime { minTime = minTime.map { min($0, tMin) } ?? tMin }
                if let tMax = stats.maxTime, maxTime == nil || tMax >= maxTime! {
                    maxTime = tMax
                    preview = stats.lastPreview ?? preview
                }
            }
            guard !matchedShards.isEmpty, total > 0 else { continue }
            let contact = contactsByWxid[username]
            let person = GroupMember(
                wxid: username,
                remark: contact?.remark ?? "",
                nickName: contact?.nickName ?? "",
                alias: contact?.alias ?? ""
            )
            chats.append(GroupChat(
                username: username,
                name: contact?.nickName ?? "",
                remark: contact?.remark ?? "",
                memberCount: 1,
                members: [person],
                messageCount: total,
                firstMessageTime: minTime,
                lastMessageTime: maxTime,
                lastMessagePreview: preview,
                tableName: resolvedTableName,
                shardFiles: matchedShards
            ))
        }
        return chats.sorted { ($0.lastMessageTime ?? 0) > ($1.lastMessageTime ?? 0) }
    }

    /// Loads ALL messages for a specific group chat across every message shard, sorted chronologically.
    public func loadMessages(
        for group: GroupChat,
        startDate: Date? = nil,
        endDate: Date? = nil,
        includeSystemMessages: Bool = true
    ) throws -> [ChatMessage] {
        try loadMessages(for: group, startDate: startDate, endDate: endDate, includeSystemMessages: includeSystemMessages, afterLocalIDs: nil)
    }

    /// Messages stored after the given positions (`shard file name -> last local id`), in chronological order.
    /// A shard without a position is read from its beginning. Unlike a time window this also finds messages
    /// that arrive late with an older timestamp. Throws instead of returning a partial result.
    public func loadMessages(for group: GroupChat, afterLocalIDs cursors: [String: Int64]) throws -> [ChatMessage] {
        try loadMessages(for: group, startDate: nil, endDate: nil, includeSystemMessages: false, afterLocalIDs: cursors)
    }

    /// For each chat, the highest local id per shard, i.e. "everything up to now". Opens every shard once.
    public func latestLocalIDs(forChats usernames: [String]) throws -> [String: [String: Int64]] {
        let names = usernames.map { ($0, Self.tableNames(for: $0)) }
        var result: [String: [String: Int64]] = [:]
        for shardURL in messageShardURLs {
            let db = try openReadOnly(shardURL)
            defer { sqlite3_close(db) }
            let shard = shardURL.lastPathComponent
            let tables = Set(listTables(in: db))
            for (username, candidates) in names {
                guard let table = candidates.first(where: { tables.contains($0) }) else { continue }
                var stmt: OpaquePointer?
                defer { sqlite3_finalize(stmt) }
                let ok = ["local_id", "mesLocalID", "rowid"].contains { column in
                    sqlite3_finalize(stmt)
                    stmt = nil
                    return sqlite3_prepare_v2(db, "SELECT COALESCE(MAX(\(column)), 0) FROM \"\(table)\"", -1, &stmt, nil) == SQLITE_OK
                }
                guard ok, sqlite3_step(stmt) == SQLITE_ROW else {
                    throw WeChatReaderError.sqliteOpenFailed(path: shard, message: String(cString: sqlite3_errmsg(db)))
                }
                result[username, default: [:]][shard] = sqlite3_column_int64(stmt, 0)
            }
        }
        return result
    }

    static func tableNames(for username: String) -> [String] {
        let md5 = md5Hex(username)
        return ["Msg_\(md5)", "Chat_\(md5)", "Msg_\(md5.uppercased())", "Chat_\(md5.uppercased())"]
    }

    /// Settles which account this data belongs to, from the account folder name (`<wxid>_<4 hex>`) when it matches
    /// a known contact. Needed to tell our own messages and mentions apart; nil when it cannot be determined.
    @discardableResult
    public func identifySelf(accountFolderName: String?) -> String? {
        if let name = accountFolderName {
            var candidates = [name]
            if let cut = name.lastIndex(of: "_"), name.distance(from: cut, to: name.endIndex) == 5,
               name[name.index(after: cut)...].allSatisfy(\.isHexDigit) {
                candidates.insert(String(name[..<cut]), at: 0)
            }
            if let match = candidates.first(where: { contactsByWxid[$0] != nil }) { selfWxid = match }
        }
        return selfWxid
    }

    private func loadMessages(
        for group: GroupChat,
        startDate: Date?,
        endDate: Date?,
        includeSystemMessages: Bool,
        afterLocalIDs: [String: Int64]?
    ) throws -> [ChatMessage] {
        let md5 = Self.md5Hex(group.username)
        let candidateTableNames = ["Msg_\(md5)", "Chat_\(md5)", "Msg_\(md5.uppercased())", "Chat_\(md5.uppercased())"]
        let memberLookup = Dictionary(group.members.map { ($0.wxid, $0) }, uniquingKeysWith: { first, _ in first })

        let startTs = startDate.map { Int64($0.timeIntervalSince1970) }
        let endTs = endDate.map { Int64($0.timeIntervalSince1970) }

        let isoFormatter = ISO8601DateFormatter()
        isoFormatter.formatOptions = [.withInternetDateTime]
        isoFormatter.timeZone = TimeZone.current

        let localFormatter = DateFormatter()
        localFormatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        localFormatter.timeZone = TimeZone.current
        localFormatter.locale = Locale(identifier: "zh_CN")

        var allMessages: [ChatMessage] = []

        for shardURL in messageShardURLs {
            let db = try openReadOnly(shardURL)
            defer { sqlite3_close(db) }

            let tables = Set(listTables(in: db))
            guard let tableName = candidateTableNames.first(where: { tables.contains($0) }) else {
                continue
            }

            let columns = Set(listColumns(in: db, table: tableName))

            // CRITICAL: Load Name2Id strictly scoped to THIS shard DB!
            let shardName2Id = tables.contains("Name2Id") ? loadShardName2Id(in: db) : [:]

            if storageVersion == .v4 || columns.contains("message_content") {
                let messages = try queryMessagesV4(
                    db: db,
                    table: tableName,
                    columns: columns,
                    shardName: shardURL.lastPathComponent,
                    shardName2Id: shardName2Id,
                    group: group,
                    memberLookup: memberLookup,
                    startTs: startTs,
                    endTs: endTs,
                    afterLocalID: afterLocalIDs.map { $0[shardURL.lastPathComponent] ?? 0 },
                    includeSystemMessages: includeSystemMessages,
                    isoFormatter: isoFormatter,
                    localFormatter: localFormatter
                )
                allMessages.append(contentsOf: messages)
            } else {
                let messages = try queryMessagesV3(
                    db: db,
                    table: tableName,
                    columns: columns,
                    shardName: shardURL.lastPathComponent,
                    group: group,
                    memberLookup: memberLookup,
                    startTs: startTs,
                    endTs: endTs,
                    afterLocalID: afterLocalIDs.map { $0[shardURL.lastPathComponent] ?? 0 },
                    includeSystemMessages: includeSystemMessages,
                    isoFormatter: isoFormatter,
                    localFormatter: localFormatter
                )
                allMessages.append(contentsOf: messages)
            }
        }

        // Deduplicate by serverID (if non-zero) & sort chronologically
        var seenServerIDs = Set<Int64>()
        var deduped: [ChatMessage] = []
        deduped.reserveCapacity(allMessages.count)
        for msg in allMessages.sorted(by: { a, b in
            if a.timestamp != b.timestamp { return a.timestamp < b.timestamp }
            if a.sortSeq != b.sortSeq { return a.sortSeq < b.sortSeq }
            return a.localID < b.localID
        }) {
            if msg.serverID > 0 {
                if seenServerIDs.insert(msg.serverID).inserted {
                    deduped.append(msg)
                }
            } else {
                deduped.append(msg)
            }
        }
        return deduped
    }

    // MARK: - Contacts & Chatrooms Loading

    private func loadContactsAndChatrooms() throws {
        guard let contactDBURL else { return }
        let db = try openReadOnly(contactDBURL)
        defer { sqlite3_close(db) }

        let tables = Set(listTables(in: db))

        // 1. Load contacts (v4: `contact` table; v3: `WCContact` table)
        if tables.contains("contact") {
            let cols = Set(listColumns(in: db, table: "contact"))
            let sql = """
            SELECT
                username,
                \(cols.contains("nick_name") ? "nick_name" : "''"),
                \(cols.contains("remark") ? "remark" : "''"),
                \(cols.contains("alias") ? "alias" : "''"),
                \(cols.contains("small_head_url") ? "small_head_url" : "''")
            FROM contact
            """
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                defer { sqlite3_finalize(stmt) }
                while sqlite3_step(stmt) == SQLITE_ROW {
                    let username = columnText(stmt, 0)
                    guard !username.isEmpty else { continue }
                    contactsByWxid[username] = ContactRecord(
                        username: username,
                        nickName: columnText(stmt, 1),
                        remark: columnText(stmt, 2),
                        alias: columnText(stmt, 3),
                        avatarURL: columnOptionalText(stmt, 4)
                    )
                }
            }
        } else if tables.contains("WCContact") {
            let cols = Set(listColumns(in: db, table: "WCContact"))
            let userCol = cols.contains("m_nsUsrName") ? "m_nsUsrName" : "userName"
            let nickCol = cols.contains("nickname") ? "nickname" : (cols.contains("m_nsNickName") ? "m_nsNickName" : "''")
            let remarkCol = cols.contains("m_nsRemark") ? "m_nsRemark" : "''"
            let aliasCol = cols.contains("m_nsAliasName") ? "m_nsAliasName" : "''"
            let sql = "SELECT \(userCol), \(nickCol), \(remarkCol), \(aliasCol) FROM WCContact"
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                defer { sqlite3_finalize(stmt) }
                while sqlite3_step(stmt) == SQLITE_ROW {
                    let username = columnText(stmt, 0)
                    guard !username.isEmpty else { continue }
                    contactsByWxid[username] = ContactRecord(
                        username: username,
                        nickName: columnText(stmt, 1),
                        remark: columnText(stmt, 2),
                        alias: columnText(stmt, 3)
                    )
                }
            }
        }

        // 2. Load WeChat 4.x `chat_room` + Protobuf `ext_buffer` + `chatroom_member`
        if tables.contains("chat_room") {
            let cols = Set(listColumns(in: db, table: "chat_room"))
            let ownerCol = cols.contains("owner") ? "owner" : "''"
            let extCol = cols.contains("ext_buffer") ? "ext_buffer" : "NULL"
            let sql = "SELECT username, \(ownerCol), \(extCol) FROM chat_room"
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                defer { sqlite3_finalize(stmt) }
                while sqlite3_step(stmt) == SQLITE_ROW {
                    let roomID = columnText(stmt, 0)
                    guard !roomID.isEmpty else { continue }
                    let owner = columnText(stmt, 1)
                    if !owner.isEmpty {
                        groupOwnersByChatroom[roomID] = owner
                    }
                    if let extBlob = columnBlob(stmt, 2), !extBlob.isEmpty {
                        let parsedMembers = ChatRoomProtobufParser.parseExtBuffer(extBlob)
                        let members = parsedMembers.map { entry -> GroupMember in
                            let c = contactsByWxid[entry.wxid]
                            return GroupMember(
                                wxid: entry.wxid,
                                remark: c?.remark ?? "",
                                nickName: c?.nickName ?? "",
                                groupNickname: entry.groupNickname,
                                alias: c?.alias ?? ""
                            )
                        }
                        if !members.isEmpty {
                            groupMembersByChatroom[roomID] = members
                        }
                    }
                }
            }
        }

        // 3. Supplement from WeChat 4.x `chatroom_member` + `name2id` if present in contact.db
        if tables.contains("chatroom_member") && tables.contains("name2id") {
            let idMap = loadShardName2Id(in: db, tableName: "name2id")
            let sql = "SELECT room_id, member_id FROM chatroom_member"
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                defer { sqlite3_finalize(stmt) }
                var extraMembers: [String: Set<String>] = [:]
                while sqlite3_step(stmt) == SQLITE_ROW {
                    let roomIdInt = sqlite3_column_int64(stmt, 0)
                    let memberIdInt = sqlite3_column_int64(stmt, 1)
                    if let roomWxid = idMap[roomIdInt], let memberWxid = idMap[memberIdInt] {
                        extraMembers[roomWxid, default: []].insert(memberWxid)
                    }
                }
                for (roomID, wxids) in extraMembers {
                    var existing = groupMembersByChatroom[roomID] ?? []
                    let existingSet = Set(existing.map(\.wxid))
                    for wxid in wxids where !existingSet.contains(wxid) {
                        let c = contactsByWxid[wxid]
                        existing.append(GroupMember(
                            wxid: wxid,
                            remark: c?.remark ?? "",
                            nickName: c?.nickName ?? "",
                            groupNickname: "",
                            alias: c?.alias ?? ""
                        ))
                    }
                    groupMembersByChatroom[roomID] = existing
                }
            }
        }

        // 4. Load WeChat 3.x group_new.db if present
        if let groupDBURL, let gdb = try? openReadOnly(groupDBURL) {
            defer { sqlite3_close(gdb) }
            let gtables = Set(listTables(in: gdb))
            if gtables.contains("GroupContact") {
                let sql = "SELECT m_nsUsrName, nickname, m_nsRemark, m_nsChatRoomMemList FROM GroupContact"
                var stmt: OpaquePointer?
                if sqlite3_prepare_v2(gdb, sql, -1, &stmt, nil) == SQLITE_OK {
                    defer { sqlite3_finalize(stmt) }
                    while sqlite3_step(stmt) == SQLITE_ROW {
                        let roomID = columnText(stmt, 0)
                        let nick = columnText(stmt, 1)
                        let remark = columnText(stmt, 2)
                        let memList = columnText(stmt, 3)
                        if contactsByWxid[roomID] == nil {
                            contactsByWxid[roomID] = ContactRecord(username: roomID, nickName: nick, remark: remark)
                        }
                        let wxids = memList.split(separator: ";").map(String.init).filter { !$0.isEmpty }
                        if !wxids.isEmpty {
                            groupMembersByChatroom[roomID] = wxids.map { wxid in
                                let c = contactsByWxid[wxid]
                                return GroupMember(
                                    wxid: wxid,
                                    remark: c?.remark ?? "",
                                    nickName: c?.nickName ?? "",
                                    groupNickname: "",
                                    alias: c?.alias ?? ""
                                )
                            }
                        }
                    }
                }
            }
        }
    }

    private func loadSessionMetadata(
        from sessionDBURL: URL,
        chatroomIDs: inout Set<String>,
        lastTimes: inout [String: Int64],
        summaries: inout [String: String]
    ) {
        guard let db = try? openReadOnly(sessionDBURL) else { return }
        defer { sqlite3_close(db) }
        let tables = Set(listTables(in: db))
        guard tables.contains("SessionTable") else { return }
        let cols = Set(listColumns(in: db, table: "SessionTable"))
        let tsCol = cols.contains("last_timestamp") ? "last_timestamp" : (cols.contains("sort_timestamp") ? "sort_timestamp" : "0")
        let summaryCol = cols.contains("summary") ? "summary" : "''"
        let sql = "SELECT username, \(tsCol), \(summaryCol) FROM SessionTable"
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            defer { sqlite3_finalize(stmt) }
            while sqlite3_step(stmt) == SQLITE_ROW {
                let username = columnText(stmt, 0)
                if Self.isGroupUsername(username) {
                    chatroomIDs.insert(username)
                    lastTimes[username] = sqlite3_column_int64(stmt, 1)
                    summaries[username] = columnText(stmt, 2)
                }
            }
        }
    }

    // MARK: - V4 & V3 Message Queries

    private func queryMessagesV4(
        db: OpaquePointer,
        table: String,
        columns: Set<String>,
        shardName: String,
        shardName2Id: [Int64: String],
        group: GroupChat,
        memberLookup: [String: GroupMember],
        startTs: Int64?,
        endTs: Int64?,
        afterLocalID: Int64?,
        includeSystemMessages: Bool,
        isoFormatter: ISO8601DateFormatter,
        localFormatter: DateFormatter
    ) throws -> [ChatMessage] {
        let localIdCol = columns.contains("local_id") ? "local_id" : "rowid"
        let serverIdCol = columns.contains("server_id") ? "server_id" : "0"
        let typeCol = columns.contains("local_type") ? "local_type" : (columns.contains("type") ? "type" : "1")
        let sortSeqCol = columns.contains("sort_seq") ? "sort_seq" : "create_time"
        let senderIdCol = columns.contains("real_sender_id") ? "real_sender_id" : "0"
        let timeCol = columns.contains("create_time") ? "create_time" : "0"
        let statusCol = columns.contains("status") ? "status" : "0"
        let contentCol = columns.contains("message_content") ? "message_content" : "''"
        let ctCol = columns.contains("WCDB_CT_message_content") ? "WCDB_CT_message_content" : "0"
        let sourceCol = columns.contains("source") ? "source" : "NULL"
        let sourceCtCol = columns.contains("WCDB_CT_source") ? "WCDB_CT_source" : "0"
        let packedCol = columns.contains("packed_info_data") ? "packed_info_data" : "NULL"

        var clauses: [String] = []
        if let startTs { clauses.append("\(timeCol) >= \(startTs)") }
        if let endTs { clauses.append("\(timeCol) <= \(endTs)") }
        if let afterLocalID { clauses.append("\(localIdCol) > \(afterLocalID)") }
        let whereSQL = clauses.isEmpty ? "" : "WHERE " + clauses.joined(separator: " AND ")

        let sql = """
        SELECT \(localIdCol), \(serverIdCol), \(typeCol), \(sortSeqCol), \(senderIdCol),
               \(timeCol), \(statusCol), \(contentCol), \(ctCol), \(sourceCol), \(sourceCtCol), \(packedCol)
        FROM "\(table)"
        \(whereSQL)
        ORDER BY \(timeCol) ASC, \(sortSeqCol) ASC, \(localIdCol) ASC
        """

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            if afterLocalID != nil { throw WeChatReaderError.sqliteOpenFailed(path: shardName, message: String(cString: sqlite3_errmsg(db))) }
            return []
        }
        defer { sqlite3_finalize(stmt) }

        var results: [ChatMessage] = []
        var lastStep = sqlite3_step(stmt)
        while lastStep == SQLITE_ROW {
            defer { lastStep = sqlite3_step(stmt) }
            let localID = sqlite3_column_int64(stmt, 0)
            let serverID = sqlite3_column_int64(stmt, 1)
            let rawType = Int(sqlite3_column_int(stmt, 2))
            let sortSeq = sqlite3_column_int64(stmt, 3)
            let realSenderID = sqlite3_column_int64(stmt, 4)
            let timestamp = sqlite3_column_int64(stmt, 5)
            let status = Int(sqlite3_column_int(stmt, 6))
            let compressionType = Int(sqlite3_column_int(stmt, 8))

            // In WeChat 4.x, local_type may pack subtype in upper 32 bits or stay standard int
            let baseType = rawType & 0xFFFF
            if !includeSystemMessages && (baseType == 10000 || baseType == 10002) {
                continue
            }

            let rawText = decodeWCDBContent(stmt: stmt, column: 7, compressionType: compressionType)
            // Resolve sender wxid: prefer content prefix, cross-verify with local shard Name2Id[real_sender_id]
            let mappedWxid = shardName2Id[realSenderID]
            // Private chats and my own messages have no sender prefix; a first line like "TODO:" is part of the text.
            let isMine = selfWxid != nil && mappedWxid == selfWxid
            var (prefixWxid, bodyWithoutPrefix) = MessageContentParser.splitGroupSenderPrefix(rawText)
            if prefixWxid != nil, group.isPrivateChat || (isMine && prefixWxid != selfWxid) { (prefixWxid, bodyWithoutPrefix) = (nil, rawText) }
            let resolvedWxid: String
            let isSelf: Bool

            if baseType == 10000 || baseType == 10002 {
                resolvedWxid = "system"
                isSelf = false
            } else if group.isPrivateChat {
                // One-to-one chat: the sender is either the other person or me.
                if let mappedWxid, !mappedWxid.isEmpty {
                    isSelf = mappedWxid != group.username
                } else {
                    isSelf = (status == 2 || status == 3)
                }
                if isSelf {
                    if selfWxid == nil, let mappedWxid, !mappedWxid.isEmpty { selfWxid = mappedWxid }
                    resolvedWxid = selfWxid ?? mappedWxid ?? "self"
                } else {
                    resolvedWxid = group.username
                }
            } else if let prefixWxid, !prefixWxid.isEmpty {
                resolvedWxid = prefixWxid
                isSelf = (selfWxid != nil && prefixWxid == selfWxid)
            } else if let mappedWxid, !mappedWxid.isEmpty, !Self.isGroupUsername(mappedWxid) {
                resolvedWxid = mappedWxid
                // If there was no `wxid:\n` prefix in a group chat and mappedWxid is an individual, it's typically self
                isSelf = (status == 2 || status == 3) || (selfWxid == mappedWxid)
                if selfWxid == nil && isSelf {
                    selfWxid = mappedWxid
                }
            } else {
                resolvedWxid = selfWxid ?? "self"
                isSelf = true
            }

            let senderInfo = buildSenderInfo(wxid: resolvedWxid, isSelf: isSelf, memberLookup: memberLookup)
            let parsed = MessageContentParser.parse(type: baseType, rawContent: bodyWithoutPrefix)
            let date = Date(timeIntervalSince1970: TimeInterval(timestamp))

            var message = ChatMessage(
                localID: localID,
                serverID: serverID,
                sortSeq: sortSeq,
                timestamp: timestamp,
                isoTime: isoFormatter.string(from: date),
                localTime: localFormatter.string(from: date),
                groupID: group.username,
                groupName: group.displayName,
                sender: senderInfo,
                messageType: baseType,
                subType: parsed.subType,
                messageTypeLabel: parsed.messageTypeLabel,
                content: parsed.displayText,
                quoted: parsed.quoted,
                link: parsed.link,
                file: parsed.file,
                rawXML: parsed.rawXML,
                shardName: shardName
            )
            message.mentionInfo = .parse(source: decodeWCDBContent(stmt: stmt, column: 9, compressionType: Int(sqlite3_column_int(stmt, 10))))
            if baseType == 43 || baseType == 62 { message.mediaName = columnBlob(stmt, 11).flatMap(Self.mediaName) }
            results.append(message)
        }
        if afterLocalID != nil, lastStep != SQLITE_DONE {
            throw WeChatReaderError.sqliteOpenFailed(path: shardName, message: String(cString: sqlite3_errmsg(db)))
        }
        return results
    }

    private func queryMessagesV3(
        db: OpaquePointer,
        table: String,
        columns: Set<String>,
        shardName: String,
        group: GroupChat,
        memberLookup: [String: GroupMember],
        startTs: Int64?,
        endTs: Int64?,
        afterLocalID: Int64?,
        includeSystemMessages: Bool,
        isoFormatter: ISO8601DateFormatter,
        localFormatter: DateFormatter
    ) throws -> [ChatMessage] {
        let localIdCol = columns.contains("mesLocalID") ? "mesLocalID" : "rowid"
        let serverIdCol = columns.contains("mesSvrID") ? "mesSvrID" : "0"
        let timeCol = columns.contains("msgCreateTime") ? "msgCreateTime" : "0"
        let contentCol = columns.contains("msgContent") ? "msgContent" : "''"
        let typeCol = columns.contains("messageType") ? "messageType" : "1"
        let desCol = columns.contains("mesDes") ? "mesDes" : "1"

        var clauses: [String] = []
        if let startTs { clauses.append("\(timeCol) >= \(startTs)") }
        if let endTs { clauses.append("\(timeCol) <= \(endTs)") }
        if let afterLocalID { clauses.append("\(localIdCol) > \(afterLocalID)") }
        let whereSQL = clauses.isEmpty ? "" : "WHERE " + clauses.joined(separator: " AND ")

        let sql = """
        SELECT \(localIdCol), \(serverIdCol), \(timeCol), \(contentCol), \(typeCol), \(desCol)
        FROM "\(table)"
        \(whereSQL)
        ORDER BY \(timeCol) ASC, \(localIdCol) ASC
        """

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            if afterLocalID != nil { throw WeChatReaderError.sqliteOpenFailed(path: shardName, message: String(cString: sqlite3_errmsg(db))) }
            return []
        }
        defer { sqlite3_finalize(stmt) }

        var results: [ChatMessage] = []
        var lastStep = sqlite3_step(stmt)
        while lastStep == SQLITE_ROW {
            defer { lastStep = sqlite3_step(stmt) }
            let localID = sqlite3_column_int64(stmt, 0)
            let serverID = sqlite3_column_int64(stmt, 1)
            let timestamp = sqlite3_column_int64(stmt, 2)
            let rawText = columnText(stmt, 3)
            let msgType = Int(sqlite3_column_int(stmt, 4))
            let mesDes = Int(sqlite3_column_int(stmt, 5))

            if !includeSystemMessages && (msgType == 10000 || msgType == 10002) {
                continue
            }

            let isSelf = (mesDes == 0)
            let (prefixWxid, body) = isSelf || group.isPrivateChat ? (nil, rawText) : MessageContentParser.splitGroupSenderPrefix(rawText)
            let wxid: String
            if msgType == 10000 || msgType == 10002 {
                wxid = "system"
            } else if isSelf {
                wxid = selfWxid ?? "self"
            } else if group.isPrivateChat {
                wxid = group.username
            } else {
                wxid = prefixWxid ?? "unknown"
            }

            let senderInfo = buildSenderInfo(wxid: wxid, isSelf: isSelf, memberLookup: memberLookup)
            let parsed = MessageContentParser.parse(type: msgType, rawContent: body)
            let date = Date(timeIntervalSince1970: TimeInterval(timestamp))

            results.append(ChatMessage(
                localID: localID,
                serverID: serverID,
                sortSeq: timestamp,
                timestamp: timestamp,
                isoTime: isoFormatter.string(from: date),
                localTime: localFormatter.string(from: date),
                groupID: group.username,
                groupName: group.displayName,
                sender: senderInfo,
                messageType: msgType,
                subType: parsed.subType,
                messageTypeLabel: parsed.messageTypeLabel,
                content: parsed.displayText,
                quoted: parsed.quoted,
                link: parsed.link,
                file: parsed.file,
                rawXML: parsed.rawXML,
                shardName: shardName
            ))
        }
        if afterLocalID != nil, lastStep != SQLITE_DONE {
            throw WeChatReaderError.sqliteOpenFailed(path: shardName, message: String(cString: sqlite3_errmsg(db)))
        }
        return results
    }

    private func buildSenderInfo(wxid: String, isSelf: Bool, memberLookup: [String: GroupMember]) -> SenderInfo {
        if wxid == "system" {
            return SenderInfo(wxid: "system", displayName: "系统消息", isSelf: false)
        }
        let contact = contactsByWxid[wxid]
        let member = memberLookup[wxid]
        let remark = contact?.remark ?? member?.remark ?? ""
        let nickName = contact?.nickName ?? member?.nickName ?? ""
        let groupNick = member?.groupNickname ?? ""
        let alias = contact?.alias ?? member?.alias ?? ""

        let displayName: String = {
            for candidate in [remark, groupNick, nickName, alias] {
                let t = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
                if !t.isEmpty { return t }
            }
            return isSelf && wxid == "self" ? "我" : wxid
        }()

        return SenderInfo(
            wxid: wxid,
            displayName: displayName,
            remark: remark,
            nickName: nickName,
            groupNickname: groupNick,
            alias: alias,
            isSelf: isSelf
        )
    }

    // MARK: - WCDB Zstd Content Decoding

    private func decodeWCDBContent(stmt: OpaquePointer?, column: Int32, compressionType: Int) -> String {
        let colType = sqlite3_column_type(stmt, column)
        if colType == SQLITE_NULL { return "" }

        if colType == SQLITE_BLOB || compressionType == 4 {
            if let blob = columnBlob(stmt, column), !blob.isEmpty {
                if compressionType == 4 || ZstdDecompressor.isZstdCompressed(blob) {
                    if let decompressed = try? ZstdDecompressor.shared.decompress(blob),
                       let text = String(data: decompressed, encoding: .utf8) {
                        return text
                    }
                }
                if let directText = String(data: blob, encoding: .utf8) {
                    return directText
                }
            }
        }
        return columnText(stmt, column)
    }

    /// The 32 hex digits WeChat keeps in a message's packed info: the name of its media file.
    static func mediaName(inPackedInfo data: Data) -> String? {
        for run in data.split(whereSeparator: { !Character(UnicodeScalar($0)).isHexDigit }) where run.count == 32 {
            return String(decoding: run, as: UTF8.self).lowercased()
        }
        return nil
    }

    // MARK: - SQLite Introspection Helpers

    private func openReadOnly(_ url: URL) throws -> OpaquePointer {
        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX
        if sqlite3_open_v2(url.path, &db, flags, nil) != SQLITE_OK {
            let msg = db.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "unknown error"
            if let db { sqlite3_close(db) }
            throw WeChatReaderError.sqliteOpenFailed(path: url.lastPathComponent, message: msg)
        }
        return db!
    }

    private func listTables(in db: OpaquePointer) -> [String] {
        var tables: [String] = []
        var stmt: OpaquePointer?
        let sql = "SELECT name FROM sqlite_master WHERE type='table'"
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            defer { sqlite3_finalize(stmt) }
            while sqlite3_step(stmt) == SQLITE_ROW {
                tables.append(columnText(stmt, 0))
            }
        }
        return tables
    }

    private func listColumns(in db: OpaquePointer, table: String) -> [String] {
        var cols: [String] = []
        var stmt: OpaquePointer?
        let sql = "PRAGMA table_info(\"\(table)\")"
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            defer { sqlite3_finalize(stmt) }
            while sqlite3_step(stmt) == SQLITE_ROW {
                cols.append(columnText(stmt, 1))
            }
        }
        return cols
    }

    private func loadShardName2Id(in db: OpaquePointer, tableName: String = "Name2Id") -> [Int64: String] {
        var map: [Int64: String] = [:]
        let cols = Set(listColumns(in: db, table: tableName))
        let nameCol = cols.contains("user_name") ? "user_name" : (cols.contains("username") ? "username" : "user_name")
        var stmt: OpaquePointer?
        let sql = "SELECT rowid, \(nameCol) FROM \"\(tableName)\""
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            defer { sqlite3_finalize(stmt) }
            while sqlite3_step(stmt) == SQLITE_ROW {
                let rowid = sqlite3_column_int64(stmt, 0)
                let userName = columnText(stmt, 1)
                if !userName.isEmpty {
                    map[rowid] = userName
                }
            }
        }
        return map
    }

    private func queryTableStats(in db: OpaquePointer, table: String) -> (count: Int, minTime: Int64?, maxTime: Int64?, lastPreview: String?) {
        let cols = Set(listColumns(in: db, table: table))
        let timeCol = cols.contains("create_time") ? "create_time" : (cols.contains("msgCreateTime") ? "msgCreateTime" : nil)
        guard let timeCol else { return (0, nil, nil, nil) }

        var count = 0
        var minT: Int64?
        var maxT: Int64?
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT COUNT(*), MIN(\(timeCol)), MAX(\(timeCol)) FROM \"\(table)\"", -1, &stmt, nil) == SQLITE_OK {
            defer { sqlite3_finalize(stmt) }
            if sqlite3_step(stmt) == SQLITE_ROW {
                count = Int(sqlite3_column_int64(stmt, 0))
                if sqlite3_column_type(stmt, 1) != SQLITE_NULL { minT = sqlite3_column_int64(stmt, 1) }
                if sqlite3_column_type(stmt, 2) != SQLITE_NULL { maxT = sqlite3_column_int64(stmt, 2) }
            }
        }

        // Grab latest message preview
        var preview: String?
        let contentCol = cols.contains("message_content") ? "message_content" : (cols.contains("msgContent") ? "msgContent" : nil)
        let typeCol = cols.contains("local_type") ? "local_type" : (cols.contains("messageType") ? "messageType" : "1")
        let ctCol = cols.contains("WCDB_CT_message_content") ? "WCDB_CT_message_content" : "0"
        if let contentCol {
            var pStmt: OpaquePointer?
            let pSQL = "SELECT \(typeCol), \(contentCol), \(ctCol) FROM \"\(table)\" ORDER BY \(timeCol) DESC LIMIT 1"
            if sqlite3_prepare_v2(db, pSQL, -1, &pStmt, nil) == SQLITE_OK {
                defer { sqlite3_finalize(pStmt) }
                if sqlite3_step(pStmt) == SQLITE_ROW {
                    let msgType = Int(sqlite3_column_int(pStmt, 0)) & 0xFFFF
                    let ct = Int(sqlite3_column_int(pStmt, 2))
                    let raw = decodeWCDBContent(stmt: pStmt, column: 1, compressionType: ct)
                    let (_, body) = MessageContentParser.splitGroupSenderPrefix(raw)
                    let parsed = MessageContentParser.parse(type: msgType, rawContent: body)
                    preview = parsed.displayText.replacingOccurrences(of: "\n", with: " ")
                }
            }
        }
        return (count, minT, maxT, preview)
    }

    private func columnText(_ stmt: OpaquePointer?, _ index: Int32) -> String {
        guard let cStr = sqlite3_column_text(stmt, index) else { return "" }
        return String(cString: cStr)
    }

    private func columnOptionalText(_ stmt: OpaquePointer?, _ index: Int32) -> String? {
        let s = columnText(stmt, index)
        return s.isEmpty ? nil : s
    }

    private func columnBlob(_ stmt: OpaquePointer?, _ index: Int32) -> Data? {
        let count = Int(sqlite3_column_bytes(stmt, index))
        guard count > 0, let ptr = sqlite3_column_blob(stmt, index) else { return nil }
        return Data(bytes: ptr, count: count)
    }

    // MARK: - Helpers

    public static func isGroupUsername(_ username: String) -> Bool {
        username.hasSuffix("@chatroom") || username.hasSuffix("@im.chatroom")
    }

    public static func md5Hex(_ string: String) -> String {
        let digest = Insecure.MD5.hash(data: Data(string.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}
