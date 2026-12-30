import Foundation

/// Where a Channels video can be fetched from. The key is missing when the video is not encrypted.
public struct ChannelsMedia: Hashable, Sendable {
    public let url: URL
    public let key: UInt64?

    /// Cards are written by whoever sent them, so only Tencent's own servers are ever contacted, over HTTPS.
    public init?(address: String, key: String?) {
        guard var parts = URLComponents(string: address.trimmingCharacters(in: .whitespacesAndNewlines)),
              parts.scheme == "http" || parts.scheme == "https", parts.port == nil, parts.user == nil else { return nil }
        parts.scheme = "https"
        guard let url = parts.url, Self.isTrusted(url) else { return nil }
        self.url = url
        self.key = key.flatMap { UInt64($0.trimmingCharacters(in: .whitespacesAndNewlines)) }.flatMap { $0 == 0 ? nil : $0 }
    }

    static func isTrusted(_ url: URL) -> Bool {
        guard url.scheme == "https", let host = url.host?.lowercased() else { return false }
        return ["qq.com", "wechat.com"].contains { host == $0 || host.hasSuffix(".\($0)") }
    }
}

/// A shared Channels video, as described by its card in the chat.
public struct ChannelsCard: Hashable, Sendable {
    public let objectID: String
    public let nonceID: String
    public let author: String
    public let about: String
    /// The address on the card itself. It expires, and may lack the key.
    public let media: ChannelsMedia?

    public init?(xml: String) {
        guard let feed = MessageContentParser.extractTag("finderFeed", in: xml) else { return nil }
        func text(_ tag: String, in block: String) -> String {
            MessageContentParser.unescapeXML(MessageContentParser.extractTag(tag, in: block) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let id = text("objectId", in: feed)
        objectID = !id.isEmpty && id.allSatisfy { $0.isASCII && $0.isNumber } ? id : ""
        nonceID = text("objectNonceId", in: feed)
        author = text("nickname", in: feed)
        about = text("desc", in: feed)
        let item = MessageContentParser.extractTag("media", in: MessageContentParser.extractTag("mediaList", in: feed) ?? "") ?? ""
        media = ChannelsMedia(address: text("url", in: item) + text("urlToken", in: item), key: text("decodeKey", in: item))
        if objectID.isEmpty && media == nil { return nil }
    }
}

/// A message that has a video which can be saved.
public enum ChatVideo: Hashable, Sendable {
    /// Sent as a video. WeChat keeps it under one of these names.
    case message(names: [String])
    /// Sent as a file.
    case file(name: String, size: Int64?)
    case channels(ChannelsCard)

    static let fileExtensions: Set<String> = ["mp4", "mov", "m4v", "avi", "mkv", "webm", "flv", "wmv", "mpg", "mpeg", "3gp"]

    /// Quick check for lists; long chats have many messages and few videos.
    public static func isPossible(_ message: ChatMessage) -> Bool {
        switch (message.messageType, message.subType) {
        case (43, _), (62, _): return true
        case (49, 6), (49, 51): return ChatVideo(message) != nil
        default: return false
        }
    }

    public init?(_ message: ChatMessage) {
        switch (message.messageType, message.subType) {
        case (43, _), (62, _):
            let xml = message.rawXML ?? ""
            let hashes = ["md5", "newmd5", "rawmd5", "originsourcemd5"].compactMap { MessageContentParser.extractAttribute($0, in: xml)?.lowercased() }
            var names: [String] = []
            for name in [message.mediaName].compactMap({ $0 }) + hashes where name.count == 32 && name.allSatisfy(\.isHexDigit) && !names.contains(name) {
                names.append(name)
            }
            self = .message(names: names)
        case (49, 6):
            guard let file = message.file else { return nil }
            let ext = (file.fileName as NSString).pathExtension.lowercased()
            guard Self.fileExtensions.contains(ext.isEmpty ? (file.fileExt ?? "").lowercased() : ext) else { return nil }
            self = .file(name: file.fileName, size: file.fileSizeBytes)
        case (49, 51):
            guard let card = ChannelsCard(xml: message.rawXML ?? "") else { return nil }
            self = .channels(card)
        default:
            return nil
        }
    }
}

public enum ChatVideoError: LocalizedError, Equatable {
    case noAccountFolder
    case notOnThisMac
    case helperMissing
    case helperNotConnected
    case helperFailed(String)
    case setupFailed(String)
    case noVideoInCard
    case downloadFailed(String)
    case notAVideo

    public var errorDescription: String? {
        switch self {
        case .noAccountFolder: return "没有找到这个账号的微信文件夹，请用「一键解密」连接这台 Mac 上的微信"
        case .notOnThisMac: return "这台 Mac 上还没有这个视频，请先在电脑微信里点开它，等它加载完再下载"
        case .helperMissing: return "还没有连接视频号"
        case .helperNotConnected: return "还没有连接视频号，请在电脑微信里打开视频号播放一个视频"
        case .helperFailed(let reason): return "视频号没有返回这个视频：\(reason)"
        case .setupFailed(let reason): return reason
        case .noVideoInCard: return "这条视频号内容是图片，没有视频"
        case .downloadFailed(let reason): return "下载失败：\(reason)"
        case .notAVideo: return "拿到的文件不是可播放的视频"
        }
    }

    /// Whether the person has to set up or open the Channels helper first.
    public var needsHelper: Bool { self == .helperMissing || self == .helperNotConnected }
}
