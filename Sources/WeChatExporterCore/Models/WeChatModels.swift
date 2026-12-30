import Foundation

// MARK: - WeChat Version & Account Discovery

public enum WeChatStorageVersion: String, Codable, Sendable, CaseIterable {
    case v4 = "4.x (WCDB / SQLCipher 4)"
    case v3 = "3.x (SQLCipher 3)"
    case unknown = "Unknown"
}

public struct WeChatAccountDirectory: Identifiable, Hashable, Sendable {
    public let id: String
    public let accountHash: String
    public let version: WeChatStorageVersion
    public let rootURL: URL
    public let dbStorageURL: URL
    public let databaseFiles: [URL]

    public init(
        accountHash: String,
        version: WeChatStorageVersion,
        rootURL: URL,
        dbStorageURL: URL,
        databaseFiles: [URL]
    ) {
        self.id = dbStorageURL.path
        self.accountHash = accountHash
        self.version = version
        self.rootURL = rootURL
        self.dbStorageURL = dbStorageURL
        self.databaseFiles = databaseFiles
    }
}

public struct LocalWeChatEnvironment: Sendable {
    public let appInstalled: Bool
    public let appVersion: String?
    public let architecture: String
    public let macOSVersion: String
    public let hasFullDiskAccess: Bool
    public let accounts: [WeChatAccountDirectory]

    public init(
        appInstalled: Bool,
        appVersion: String?,
        architecture: String,
        macOSVersion: String,
        hasFullDiskAccess: Bool,
        accounts: [WeChatAccountDirectory]
    ) {
        self.appInstalled = appInstalled
        self.appVersion = appVersion
        self.architecture = architecture
        self.macOSVersion = macOSVersion
        self.hasFullDiskAccess = hasFullDiskAccess
        self.accounts = accounts
    }
}

// MARK: - Key Store (Compatible with community all_keys.json formats)

public struct DatabaseKeyEntry: Codable, Hashable, Sendable {
    public let dbPath: String?
    public let encKeyHex: String
    public let saltHex: String?
    public let cipherVersion: Int

    public init(dbPath: String? = nil, encKeyHex: String, saltHex: String? = nil, cipherVersion: Int = 4) {
        self.dbPath = dbPath
        self.encKeyHex = encKeyHex.lowercased()
        self.saltHex = saltHex?.lowercased()
        self.cipherVersion = cipherVersion
    }
}

public struct WeChatKeyBundle: Codable, Sendable {
    public var passphrase: String?
    public var defaultRawKeyHex: String?
    public var cipherVersion: Int
    /// Keys indexed by relative path (e.g. "contact/contact.db"), filename ("message_0.db"), or 32-char salt hex.
    public var keys: [String: DatabaseKeyEntry]

    public init(
        passphrase: String? = nil,
        defaultRawKeyHex: String? = nil,
        cipherVersion: Int = 4,
        keys: [String: DatabaseKeyEntry] = [:]
    ) {
        self.passphrase = passphrase
        self.defaultRawKeyHex = defaultRawKeyHex
        self.cipherVersion = cipherVersion
        self.keys = keys
    }
}

// MARK: - Contacts & Group Chats

public struct ContactRecord: Identifiable, Hashable, Codable, Sendable {
    public var id: String { username }
    public let username: String
    public let nickName: String
    public let remark: String
    public let alias: String
    public let avatarURL: String?

    public init(
        username: String,
        nickName: String = "",
        remark: String = "",
        alias: String = "",
        avatarURL: String? = nil
    ) {
        self.username = username
        self.nickName = nickName
        self.remark = remark
        self.alias = alias
        self.avatarURL = avatarURL
    }

    /// Standard display priority: remark > nickName > alias > username
    public var displayName: String {
        if !remark.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return remark
        }
        if !nickName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return nickName
        }
        if !alias.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return alias
        }
        return username
    }
}

public struct GroupMember: Identifiable, Hashable, Codable, Sendable {
    public var id: String { wxid }
    public let wxid: String
    public let remark: String
    public let nickName: String
    public let groupNickname: String
    public let alias: String

    public init(
        wxid: String,
        remark: String = "",
        nickName: String = "",
        groupNickname: String = "",
        alias: String = ""
    ) {
        self.wxid = wxid
        self.remark = remark
        self.nickName = nickName
        self.groupNickname = groupNickname
        self.alias = alias
    }

    public var displayName: String {
        for candidate in [remark, groupNickname, nickName, alias] {
            let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        return wxid
    }
}

public struct GroupChat: Identifiable, Hashable, Codable, Sendable {
    public var id: String { username }
    public let username: String
    public let name: String
    public let remark: String
    public let ownerWxid: String?
    public let memberCount: Int
    public let members: [GroupMember]
    public let messageCount: Int
    public let firstMessageTime: Int64?
    public let lastMessageTime: Int64?
    public let lastMessagePreview: String
    public let tableName: String
    public let shardFiles: [String]

    public init(
        username: String,
        name: String,
        remark: String = "",
        ownerWxid: String? = nil,
        memberCount: Int = 0,
        members: [GroupMember] = [],
        messageCount: Int = 0,
        firstMessageTime: Int64? = nil,
        lastMessageTime: Int64? = nil,
        lastMessagePreview: String = "",
        tableName: String = "",
        shardFiles: [String] = []
    ) {
        self.username = username
        self.name = name
        self.remark = remark
        self.ownerWxid = ownerWxid
        self.memberCount = memberCount
        self.members = members
        self.messageCount = messageCount
        self.firstMessageTime = firstMessageTime
        self.lastMessageTime = lastMessageTime
        self.lastMessagePreview = lastMessagePreview
        self.tableName = tableName
        self.shardFiles = shardFiles
    }

    /// True for a one-to-one chat with a person (as returned by `loadPrivateChats()`).
    public var isPrivateChat: Bool {
        !WeChatDatabaseReader.isGroupUsername(username)
    }

    public var displayName: String {
        let trimmedRemark = remark.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedRemark.isEmpty { return trimmedRemark }
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedName.isEmpty { return trimmedName }
        let memberNames = members.prefix(3).map(\.displayName).filter { !$0.isEmpty }
        if !memberNames.isEmpty {
            return memberNames.joined(separator: "、") + (members.count > 3 ? " 等\(members.count)人" : "")
        }
        return username
    }
}

// MARK: - Chat Message (Full Fidelity)

public struct SenderInfo: Hashable, Codable, Sendable {
    public let wxid: String
    public let displayName: String
    public let remark: String
    public let nickName: String
    public let groupNickname: String
    public let alias: String
    public let isSelf: Bool

    public init(
        wxid: String,
        displayName: String,
        remark: String = "",
        nickName: String = "",
        groupNickname: String = "",
        alias: String = "",
        isSelf: Bool = false
    ) {
        self.wxid = wxid
        self.displayName = displayName
        self.remark = remark
        self.nickName = nickName
        self.groupNickname = groupNickname
        self.alias = alias
        self.isSelf = isSelf
    }
}

public struct QuotedMessage: Hashable, Codable, Sendable {
    public let senderName: String
    public let senderWxid: String?
    public let content: String
    public let serverID: String?

    public init(senderName: String, senderWxid: String? = nil, content: String, serverID: String? = nil) {
        self.senderName = senderName
        self.senderWxid = senderWxid
        self.content = content
        self.serverID = serverID
    }
}

public struct LinkAttachment: Hashable, Codable, Sendable {
    public let title: String
    public let description: String?
    public let url: String?
    public let sourceName: String?

    public init(title: String, description: String? = nil, url: String? = nil, sourceName: String? = nil) {
        self.title = title
        self.description = description
        self.url = url
        self.sourceName = sourceName
    }
}

public struct FileAttachment: Hashable, Codable, Sendable {
    public let fileName: String
    public let fileSizeBytes: Int64?
    public let fileExt: String?

    public init(fileName: String, fileSizeBytes: Int64? = nil, fileExt: String? = nil) {
        self.fileName = fileName
        self.fileSizeBytes = fileSizeBytes
        self.fileExt = fileExt
    }
}

/// Mention data taken from the message's own metadata, never guessed from the text.
public enum MentionInfo: Hashable, Sendable {
    /// The metadata is missing, so nothing can be said.
    case unknown
    /// The accounts this message mentions (possibly none).
    case mentioned([String])

    /// Reads `<atuserlist>` from the `source` column of a WeChat 4.x message.
    public static func parse(source: String) -> MentionInfo {
        guard source.contains("<msgsource") else { return .unknown }
        guard let open = source.range(of: "<atuserlist>"),
              let close = source.range(of: "</atuserlist>", range: open.upperBound..<source.endIndex) else {
            return .mentioned([])
        }
        let list = source[open.upperBound..<close.lowerBound]
            .replacingOccurrences(of: "<![CDATA[", with: "")
            .replacingOccurrences(of: "]]>", with: "")
        return .mentioned(list.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
    }
}

public struct ChatMessage: Identifiable, Hashable, Codable, Sendable {
    public var id: String { "\(shardName)_\(localID)_\(serverID)_\(timestamp)" }
    public let localID: Int64
    public let serverID: Int64
    public let sortSeq: Int64
    public let timestamp: Int64
    public let isoTime: String
    public let localTime: String
    public let groupID: String
    public let groupName: String
    public let sender: SenderInfo
    public let messageType: Int
    public let subType: Int?
    public let messageTypeLabel: String
    public let content: String
    public let quoted: QuotedMessage?
    public let link: LinkAttachment?
    public let file: FileAttachment?
    public let rawXML: String?
    public let shardName: String
    /// What WeChat itself recorded about who was mentioned. Not part of exports.
    public var mentionInfo: MentionInfo = .unknown
    /// The name WeChat stored this message's video under. Not part of exports.
    public var mediaName: String?

    private enum CodingKeys: String, CodingKey {
        case localID, serverID, sortSeq, timestamp, isoTime, localTime, groupID, groupName, sender, messageType
        case subType, messageTypeLabel, content, quoted, link, file, rawXML, shardName
    }

    public init(
        localID: Int64,
        serverID: Int64,
        sortSeq: Int64,
        timestamp: Int64,
        isoTime: String,
        localTime: String,
        groupID: String,
        groupName: String,
        sender: SenderInfo,
        messageType: Int,
        subType: Int? = nil,
        messageTypeLabel: String,
        content: String,
        quoted: QuotedMessage? = nil,
        link: LinkAttachment? = nil,
        file: FileAttachment? = nil,
        rawXML: String? = nil,
        shardName: String = ""
    ) {
        self.localID = localID
        self.serverID = serverID
        self.sortSeq = sortSeq
        self.timestamp = timestamp
        self.isoTime = isoTime
        self.localTime = localTime
        self.groupID = groupID
        self.groupName = groupName
        self.sender = sender
        self.messageType = messageType
        self.subType = subType
        self.messageTypeLabel = messageTypeLabel
        self.content = content
        self.quoted = quoted
        self.link = link
        self.file = file
        self.rawXML = rawXML
        self.shardName = shardName
    }
}

// MARK: - Export Configuration & Results

public enum ExportFormat: String, CaseIterable, Identifiable, Codable, Sendable {
    case json = "JSON"
    case markdown = "Markdown"
    case html = "HTML"
    case csv = "CSV"

    public var id: String { rawValue }

    public var fileExtension: String {
        switch self {
        case .json: return "json"
        case .markdown: return "md"
        case .html: return "html"
        case .csv: return "csv"
        }
    }

    public var subtitle: String {
        switch self {
        case .json: return "完整元数据，适合程序分析与 AI 处理"
        case .markdown: return "清晰可读文本，适合 Obsidian / 知识库"
        case .html: return "单文件离线微信气泡排版，自带搜索与筛选"
        case .csv: return "UTF-8 BOM 表格，Excel 直接打开无乱码"
        }
    }
}

public struct ExportOptions: Sendable {
    public var formats: Set<ExportFormat>
    public var startDate: Date?
    public var endDate: Date?
    public var includeSystemMessages: Bool
    public var includeRawXMLInJSON: Bool
    /// Optional per-group message ID allowlist (`group.username -> Set<ChatMessage.id>`).
    /// When a group is absent from this map, all messages of that group are exported.
    /// When present, ONLY messages whose `id` is in the set are exported.
    public var selectedMessageIDsByGroup: [String: Set<String>]
    public var outputDirectory: URL

    public init(
        formats: Set<ExportFormat> = Set(ExportFormat.allCases),
        startDate: Date? = nil,
        endDate: Date? = nil,
        includeSystemMessages: Bool = true,
        includeRawXMLInJSON: Bool = true,
        selectedMessageIDsByGroup: [String: Set<String>] = [:],
        outputDirectory: URL
    ) {
        self.formats = formats
        self.startDate = startDate
        self.endDate = endDate
        self.includeSystemMessages = includeSystemMessages
        self.includeRawXMLInJSON = includeRawXMLInJSON
        self.selectedMessageIDsByGroup = selectedMessageIDsByGroup
        self.outputDirectory = outputDirectory
    }
}

public struct GroupExportArtifact: Identifiable, Codable, Sendable {
    public var id: String { groupID }
    public let groupID: String
    public let groupName: String
    public let messageCount: Int
    public let folderPath: String
    public let generatedFiles: [String]
    public let firstMessageTime: String?
    public let lastMessageTime: String?

    public init(
        groupID: String,
        groupName: String,
        messageCount: Int,
        folderPath: String,
        generatedFiles: [String],
        firstMessageTime: String?,
        lastMessageTime: String?
    ) {
        self.groupID = groupID
        self.groupName = groupName
        self.messageCount = messageCount
        self.folderPath = folderPath
        self.generatedFiles = generatedFiles
        self.firstMessageTime = firstMessageTime
        self.lastMessageTime = lastMessageTime
    }
}

public struct BatchExportResult: Codable, Sendable {
    public let exportedAt: String
    public let outputRoot: String
    public let totalGroups: Int
    public let totalMessages: Int
    public let artifacts: [GroupExportArtifact]
    public let summaryFile: String

    public init(
        exportedAt: String,
        outputRoot: String,
        totalGroups: Int,
        totalMessages: Int,
        artifacts: [GroupExportArtifact],
        summaryFile: String
    ) {
        self.exportedAt = exportedAt
        self.outputRoot = outputRoot
        self.totalGroups = totalGroups
        self.totalMessages = totalMessages
        self.artifacts = artifacts
        self.summaryFile = summaryFile
    }
}
