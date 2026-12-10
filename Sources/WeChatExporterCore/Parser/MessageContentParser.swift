import Foundation

public struct ParsedMessagePayload: Sendable {
    public let messageTypeLabel: String
    public let subType: Int?
    public let displayText: String
    public let quoted: QuotedMessage?
    public let link: LinkAttachment?
    public let file: FileAttachment?
    public let rawXML: String?
}

public enum MessageContentParser {

    /// Splits a group chat message body formatted as `wxid_xxx:\n<content>` into `(senderWxid, body)`.
    public static func splitGroupSenderPrefix(_ raw: String) -> (senderWxid: String?, body: String) {
        guard let range = raw.range(of: ":\n") else {
            return (nil, raw)
        }
        let prefix = String(raw[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        // WeChat usernames do not contain whitespace, XML tags, or newlines, and are typically 3..64 chars
        let isValidWxid = !prefix.isEmpty
            && prefix.count <= 64
            && !prefix.contains(" ")
            && !prefix.contains("<")
            && !prefix.contains(">")
            && !prefix.contains("\n")
            && !prefix.contains("http")
        if isValidWxid {
            let body = String(raw[range.upperBound...])
            return (prefix, body)
        }
        return (nil, raw)
    }

    public static func parse(type: Int, rawContent: String) -> ParsedMessagePayload {
        let trimmed = rawContent.trimmingCharacters(in: .whitespacesAndNewlines)
        let looksLikeXML = trimmed.hasPrefix("<") && trimmed.contains(">")

        switch type {
        case 1:
            return ParsedMessagePayload(
                messageTypeLabel: "文本",
                subType: nil,
                displayText: rawContent,
                quoted: nil,
                link: nil,
                file: nil,
                rawXML: nil
            )

        case 3:
            let md5 = extractAttribute("md5", in: rawContent)
            let lengthStr = extractAttribute("length", in: rawContent) ?? extractAttribute("hdlength", in: rawContent)
            let sizeNote = lengthStr.flatMap(Int64.init).map { " (\(formatBytes($0)))" } ?? ""
            let md5Note = md5.map { " [md5:\($0.prefix(8))]" } ?? ""
            return ParsedMessagePayload(
                messageTypeLabel: "图片",
                subType: nil,
                displayText: "[图片]\(sizeNote)\(md5Note)",
                quoted: nil,
                link: nil,
                file: nil,
                rawXML: looksLikeXML ? rawContent : nil
            )

        case 34:
            let voiceLenMs = extractAttribute("voicelength", in: rawContent).flatMap(Int.init) ?? 0
            let seconds = max(1, Int(round(Double(voiceLenMs) / 1000.0)))
            let text = voiceLenMs > 0 ? "[语音 \(seconds)秒]" : "[语音]"
            return ParsedMessagePayload(
                messageTypeLabel: "语音",
                subType: nil,
                displayText: text,
                quoted: nil,
                link: nil,
                file: nil,
                rawXML: looksLikeXML ? rawContent : nil
            )

        case 42:
            let nick = extractAttribute("nickname", in: rawContent) ?? "未知联系人"
            return ParsedMessagePayload(
                messageTypeLabel: "名片",
                subType: nil,
                displayText: "[名片] \(unescapeXML(nick))",
                quoted: nil,
                link: nil,
                file: nil,
                rawXML: looksLikeXML ? rawContent : nil
            )

        case 43:
            let duration = extractAttribute("playlength", in: rawContent).flatMap(Int.init)
            let text = duration.map { "[视频 \($0)秒]" } ?? "[视频]"
            return ParsedMessagePayload(
                messageTypeLabel: "视频",
                subType: nil,
                displayText: text,
                quoted: nil,
                link: nil,
                file: nil,
                rawXML: looksLikeXML ? rawContent : nil
            )

        case 47:
            return ParsedMessagePayload(
                messageTypeLabel: "表情",
                subType: nil,
                displayText: "[动画表情]",
                quoted: nil,
                link: nil,
                file: nil,
                rawXML: looksLikeXML ? rawContent : nil
            )

        case 48:
            let poiname = unescapeXML(extractAttribute("poiname", in: rawContent) ?? "")
            let label = unescapeXML(extractAttribute("label", in: rawContent) ?? "")
            let lat = extractAttribute("x", in: rawContent)
            let lon = extractAttribute("y", in: rawContent)
            let place = [poiname, label].filter { !$0.isEmpty }.joined(separator: " - ")
            let coords = (lat != nil && lon != nil) ? " (\(lat!), \(lon!))" : ""
            return ParsedMessagePayload(
                messageTypeLabel: "位置",
                subType: nil,
                displayText: "[位置] \(place.isEmpty ? "共享位置" : place)\(coords)",
                quoted: nil,
                link: nil,
                file: nil,
                rawXML: looksLikeXML ? rawContent : nil
            )

        case 49:
            return parseAppMessage(rawContent)

        case 10000, 10002:
            return parseSystemMessage(type: type, rawContent: rawContent)

        default:
            let fallbackText: String
            if looksLikeXML {
                let title = extractTag("title", in: rawContent).map(unescapeXML)
                fallbackText = title.map { "[消息类型 \(type)] \($0)" } ?? "[消息类型 \(type)]"
            } else {
                fallbackText = rawContent
            }
            return ParsedMessagePayload(
                messageTypeLabel: "其他(\(type))",
                subType: nil,
                displayText: fallbackText,
                quoted: nil,
                link: nil,
                file: nil,
                rawXML: looksLikeXML ? rawContent : nil
            )
        }
    }

    // MARK: - AppMsg (Type 49)

    private static func parseAppMessage(_ rawXML: String) -> ParsedMessagePayload {
        let appBlock = extractTag("appmsg", in: rawXML) ?? rawXML
        let subType = extractTag("type", in: appBlock).flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        let title = unescapeXML(extractTag("title", in: appBlock) ?? "")
        let des = unescapeXML(extractTag("des", in: appBlock) ?? "")
        let url = unescapeXML(extractTag("url", in: appBlock) ?? "")
        let sourceName = unescapeXML(extractTag("sourcedisplayname", in: appBlock) ?? "")

        switch subType {
        case 57:
            // Quote Reply (引用回复)
            let referBlock = extractTag("refermsg", in: appBlock) ?? ""
            let referSender = unescapeXML(extractTag("displayname", in: referBlock) ?? "未知")
            let referWxid = extractTag("chatusr", in: referBlock).map(unescapeXML)
            let referSvrID = extractTag("svrid", in: referBlock)
            let referRawContent = unescapeXML(extractTag("content", in: referBlock) ?? "")
            let referType = extractTag("type", in: referBlock).flatMap(Int.init) ?? 1
            let cleanedReferContent: String
            if referType == 1 {
                cleanedReferContent = referRawContent
            } else {
                cleanedReferContent = parse(type: referType, rawContent: referRawContent).displayText
            }
            let quoted = QuotedMessage(
                senderName: referSender,
                senderWxid: referWxid,
                content: cleanedReferContent,
                serverID: referSvrID
            )
            return ParsedMessagePayload(
                messageTypeLabel: "引用回复",
                subType: 57,
                displayText: title.isEmpty ? rawXML : title,
                quoted: quoted,
                link: nil,
                file: nil,
                rawXML: rawXML
            )

        case 5:
            // Shared Link / Article
            let link = LinkAttachment(
                title: title.isEmpty ? "链接分享" : title,
                description: des.isEmpty ? nil : des,
                url: url.isEmpty ? nil : url,
                sourceName: sourceName.isEmpty ? nil : sourceName
            )
            let text = url.isEmpty ? "[链接] \(link.title)" : "[链接] \(link.title) (\(url))"
            return ParsedMessagePayload(
                messageTypeLabel: "链接",
                subType: 5,
                displayText: text,
                quoted: nil,
                link: link,
                file: nil,
                rawXML: rawXML
            )

        case 6:
            // File Attachment
            let attachBlock = extractTag("appattach", in: appBlock) ?? ""
            let totalLen = extractTag("totallen", in: attachBlock).flatMap(Int64.init)
            let fileExt = extractTag("fileext", in: attachBlock)
            let file = FileAttachment(
                fileName: title.isEmpty ? "未命名文件" : title,
                fileSizeBytes: totalLen,
                fileExt: fileExt
            )
            let sizePart = totalLen.map { " (\(formatBytes($0)))" } ?? ""
            return ParsedMessagePayload(
                messageTypeLabel: "文件",
                subType: 6,
                displayText: "[文件] \(file.fileName)\(sizePart)",
                quoted: nil,
                link: nil,
                file: file,
                rawXML: rawXML
            )

        case 19:
            // Merged Forwarded Chat History
            let summary = des.isEmpty ? "" : "\n\(des)"
            return ParsedMessagePayload(
                messageTypeLabel: "合并转发",
                subType: 19,
                displayText: "[聊天记录] \(title.isEmpty ? "合并转发消息" : title)\(summary)",
                quoted: nil,
                link: nil,
                file: nil,
                rawXML: rawXML
            )

        case 33, 36:
            let appLabel = sourceName.isEmpty ? "小程序" : "小程序·\(sourceName)"
            let link = LinkAttachment(title: title, description: des.isEmpty ? nil : des, url: url.isEmpty ? nil : url, sourceName: sourceName.isEmpty ? nil : sourceName)
            return ParsedMessagePayload(
                messageTypeLabel: "小程序",
                subType: subType,
                displayText: "[\(appLabel)] \(title)",
                quoted: nil,
                link: link,
                file: nil,
                rawXML: rawXML
            )

        case 2000:
            return ParsedMessagePayload(
                messageTypeLabel: "转账",
                subType: 2000,
                displayText: "[微信转账] \(des.isEmpty ? title : des)",
                quoted: nil,
                link: nil,
                file: nil,
                rawXML: rawXML
            )

        case 2001:
            return ParsedMessagePayload(
                messageTypeLabel: "红包",
                subType: 2001,
                displayText: "[微信红包] \(title.isEmpty ? des : title)",
                quoted: nil,
                link: nil,
                file: nil,
                rawXML: rawXML
            )

        default:
            let text = !title.isEmpty ? "[应用消息] \(title)" : (!des.isEmpty ? "[应用消息] \(des)" : "[应用消息]")
            return ParsedMessagePayload(
                messageTypeLabel: "应用消息",
                subType: subType,
                displayText: text,
                quoted: nil,
                link: url.isEmpty ? nil : LinkAttachment(title: title, description: des, url: url, sourceName: sourceName),
                file: nil,
                rawXML: rawXML
            )
        }
    }

    // MARK: - System Messages (10000 / 10002)

    private static func parseSystemMessage(type: Int, rawContent: String) -> ParsedMessagePayload {
        if let revokeBlock = extractTag("revokemsg", in: rawContent),
           let replaceMsg = extractTag("replacemsg", in: revokeBlock) {
            return ParsedMessagePayload(
                messageTypeLabel: "撤回提示",
                subType: type,
                displayText: unescapeXML(stripTags(replaceMsg)),
                quoted: nil,
                link: nil,
                file: nil,
                rawXML: rawContent
            )
        }
        if let template = extractTag("template", in: rawContent) {
            return ParsedMessagePayload(
                messageTypeLabel: "系统消息",
                subType: type,
                displayText: unescapeXML(stripTags(template)),
                quoted: nil,
                link: nil,
                file: nil,
                rawXML: rawContent
            )
        }
        let cleaned = unescapeXML(stripTags(rawContent)).trimmingCharacters(in: .whitespacesAndNewlines)
        return ParsedMessagePayload(
            messageTypeLabel: "系统消息",
            subType: type,
            displayText: cleaned.isEmpty ? "[系统消息]" : cleaned,
            quoted: nil,
            link: nil,
            file: nil,
            rawXML: rawContent.contains("<") ? rawContent : nil
        )
    }

    // MARK: - Resilient Lightweight XML Helpers

    public static func extractTag(_ tag: String, in text: String) -> String? {
        let openStart = "<\(tag)"
        let closeTag = "</\(tag)>"
        guard let startMatch = text.range(of: openStart) else { return nil }
        guard let openEnd = text[startMatch.upperBound...].firstIndex(of: ">") else { return nil }
        let contentStart = text.index(after: openEnd)
        guard let closeRange = text[contentStart...].range(of: closeTag) else { return nil }
        var inner = String(text[contentStart..<closeRange.lowerBound])
        if inner.hasPrefix("<![CDATA[") && inner.hasSuffix("]]>") {
            inner = String(inner.dropFirst(9).dropLast(3))
        }
        return inner
    }

    public static func extractAttribute(_ attr: String, in text: String) -> String? {
        let patterns = ["\(attr)=\"", "\(attr)='"]
        for pattern in patterns {
            guard let start = text.range(of: pattern) else { continue }
            let quoteChar = pattern.last!
            let valueStart = start.upperBound
            if let end = text[valueStart...].firstIndex(of: quoteChar) {
                return String(text[valueStart..<end])
            }
        }
        return nil
    }

    public static func stripTags(_ text: String) -> String {
        var result = ""
        var inTag = false
        for ch in text {
            if ch == "<" {
                inTag = true
            } else if ch == ">" {
                inTag = false
            } else if !inTag {
                result.append(ch)
            }
        }
        return result
    }

    public static func unescapeXML(_ text: String) -> String {
        var s = text
        if s.hasPrefix("<![CDATA[") && s.hasSuffix("]]>") {
            s = String(s.dropFirst(9).dropLast(3))
        }
        return s
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&#x20;", with: " ")
            .replacingOccurrences(of: "&#x0A;", with: "\n")
            .replacingOccurrences(of: "&#x0a;", with: "\n")
            .replacingOccurrences(of: "&amp;", with: "&")
    }

    public static func formatBytes(_ bytes: Int64) -> String {
        if bytes < 1024 { return "\(bytes) B" }
        let kb = Double(bytes) / 1024.0
        if kb < 1024 { return String(format: "%.1f KB", kb) }
        let mb = kb / 1024.0
        if mb < 1024 { return String(format: "%.2f MB", mb) }
        return String(format: "%.2f GB", mb / 1024.0)
    }
}
