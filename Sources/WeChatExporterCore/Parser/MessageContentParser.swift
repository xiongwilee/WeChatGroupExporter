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
        // WeChat usernames are plain ASCII ids. Anything else before ":\n" was typed by the person ("通知:\n明天开会").
        let isValidWxid = !prefix.isEmpty
            && prefix.count <= 64
            && prefix.unicodeScalars.allSatisfy { $0.isASCII && ($0.properties.isAlphabetic || $0.properties.numericType != nil || "_-@.".unicodeScalars.contains($0)) }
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

        case 42, 66:
            let nick = extractAttribute("nickname", in: rawContent) ?? "未知联系人"
            // Work contacts carry their company, personal ones may carry a WeChat ID.
            let extra = [extractAttribute("openimdesc", in: rawContent), extractAttribute("alias", in: rawContent).map { $0.isEmpty ? "" : "微信号 \($0)" }]
                .compactMap { $0 }.map(unescapeXML).filter { !$0.isEmpty }.joined(separator: "，")
            return ParsedMessagePayload(
                messageTypeLabel: "名片",
                subType: nil,
                displayText: "[名片] \(unescapeXML(nick))\(extra.isEmpty ? "" : "（\(extra)）")",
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

        case 50:
            let note = unescapeXML(stripTags(extractTag("msg", in: rawContent) ?? "")).trimmingCharacters(in: .whitespacesAndNewlines)
            return ParsedMessagePayload(
                messageTypeLabel: "通话",
                subType: nil,
                displayText: note.isEmpty ? "[通话]" : "[通话] \(note)",
                quoted: nil,
                link: nil,
                file: nil,
                rawXML: looksLikeXML ? rawContent : nil
            )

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
                displayText: title.isEmpty ? "[引用回复]" : title,
                quoted: quoted,
                link: nil,
                file: nil,
                rawXML: rawXML
            )

        case 3, 4, 5:
            // Shared link or article, also music (3) and web video (4)
            let link = LinkAttachment(
                title: title.isEmpty ? "链接分享" : title,
                description: des.isEmpty ? nil : des,
                url: url.isEmpty ? nil : url,
                sourceName: sourceName.isEmpty ? nil : sourceName
            )
            let text = url.isEmpty ? "[链接] \(link.title)" : "[链接] \(link.title) (\(url))"
            return ParsedMessagePayload(
                messageTypeLabel: "链接",
                subType: subType,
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
            // The description only previews the first few lines; the record itself has all of them.
            let lines = forwardedLines(in: appBlock)
            let details = lines.isEmpty ? des : lines.joined(separator: "\n")
            let summary = details.isEmpty ? "" : "\n\(details)"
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

        case 51, 63:
            // Channels video or live. The title only says that this version cannot show it.
            let feed = extractTag(subType == 51 ? "finderFeed" : "finderLive", in: appBlock) ?? ""
            let author = unescapeXML(extractTag("nickname", in: feed) ?? "")
            let about = unescapeXML(extractTag("desc", in: feed) ?? "")
            let label = subType == 51 ? "视频号" : "视频号直播"
            let details = [author, about].filter { !$0.isEmpty }.joined(separator: "：")
            return ParsedMessagePayload(
                messageTypeLabel: label,
                subType: subType,
                displayText: details.isEmpty ? "[\(label)]" : "[\(label)] \(details)",
                quoted: nil,
                link: nil,
                file: nil,
                rawXML: rawXML
            )

        case 87:
            let notice = unescapeXML(extractTag("textannouncement", in: appBlock) ?? "")
            return ParsedMessagePayload(
                messageTypeLabel: "群公告",
                subType: subType,
                displayText: "[群公告] \(notice.isEmpty ? (des.isEmpty ? title : des) : notice)",
                quoted: nil,
                link: nil,
                file: nil,
                rawXML: rawXML
            )

        case 2000:
            let fee = unescapeXML(extractTag("feedesc", in: appBlock) ?? "")
            let amount = des.contains(fee.filter { $0.isNumber || $0 == "." }) ? "" : fee
            let memo = unescapeXML(extractTag("pay_memo", in: appBlock) ?? "")
            return ParsedMessagePayload(
                messageTypeLabel: "转账",
                subType: 2000,
                displayText: "[微信转账] \([amount, des.isEmpty ? title : des, memo].filter { !$0.isEmpty }.joined(separator: " "))",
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
            let parts = title == des ? [title] : [title, des]
            let text = (["[应用消息]"] + parts.filter { !$0.isEmpty }).joined(separator: " ")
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

    /// Every message of a merged forward as "name：content".
    private static func forwardedLines(in appBlock: String) -> [String] {
        guard var record = extractTag("recorditem", in: appBlock) else { return [] }
        if !record.contains("<dataitem") { record = unescapeXML(record) }
        return record.components(separatedBy: "<dataitem").dropFirst().compactMap { item in
            func value(_ tag: String) -> String { unescapeXML(extractTag(tag, in: item) ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
            let title = value("datatitle"), text = value("datadesc")
            let body: String
            switch extractAttribute("datatype", in: item) ?? "" {
            case "1": body = text
            case "2": body = "[图片]"
            case "3": body = "[语音]"
            case "4", "15": body = "[视频] \(title)"
            case "5":
                let url = [value("link"), value("streamweburl")].first { $0.hasPrefix("http") } ?? ""
                body = "[链接] \(title.isEmpty ? text : title) \(url)"
            case "6": body = "[位置] \([value("poiname"), value("label")].filter { !$0.isEmpty }.joined(separator: " - "))"
            case "8": body = "[文件] \(title)"
            case "17": body = "[聊天记录] \(title)"
            default: body = title.isEmpty ? text : title
            }
            let content = body.trimmingCharacters(in: .whitespacesAndNewlines)
            let name = value("sourcename")
            guard !content.isEmpty else { return nil }
            return name.isEmpty ? content : "\(name)：\(content)"
        }
    }

    /// Fills in the names that a system message keeps apart from its text ("$username$ 邀请 $names$ 加入了群聊").
    private static func fillTemplate(_ template: String, from xml: String) -> String {
        var result = template
        for link in xml.components(separatedBy: "<link ").dropFirst() {
            guard let name = extractAttribute("name", in: " " + link), result.contains("$\(name)$") else { continue }
            let block = link.components(separatedBy: "</link>")[0]
            let names = block.components(separatedBy: "<member>").dropFirst().compactMap { extractTag("nickname", in: $0) }.filter { !$0.isEmpty }
            let value = names.isEmpty ? (extractTag("plain", in: block) ?? extractTag("title", in: block) ?? "") : names.joined(separator: extractTag("separator", in: block) ?? "、")
            if !value.isEmpty { result = result.replacingOccurrences(of: "$\(name)$", with: value) }
        }
        return result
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
                displayText: unescapeXML(stripTags(fillTemplate(template, from: rawContent))),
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
        let closeTag = "</\(tag)>"
        var from = text.startIndex
        while let start = text.range(of: "<\(tag)", range: from..<text.endIndex) {
            from = start.upperBound
            // "<des" must not find "<description>".
            guard from < text.endIndex, text[from] == ">" || text[from] == "/" || text[from].isWhitespace else { continue }
            guard let openEnd = text[from...].firstIndex(of: ">") else { return nil }
            if text[text.index(before: openEnd)] == "/" { return "" }
            let contentStart = text.index(after: openEnd)
            guard let close = text.range(of: closeTag, range: contentStart..<text.endIndex) else { return nil }
            let inner = String(text[contentStart..<close.lowerBound])
            let trimmed = inner.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("<![CDATA["), trimmed.hasSuffix("]]>") { return String(trimmed.dropFirst(9).dropLast(3)) }
            return inner
        }
        return nil
    }

    public static func extractAttribute(_ attr: String, in text: String) -> String? {
        for quote in ["\"", "'"] {
            var from = text.startIndex
            while let start = text.range(of: "\(attr)=\(quote)", range: from..<text.endIndex) {
                from = start.upperBound
                // "length" must not find "hdlength".
                guard start.lowerBound == text.startIndex || text[text.index(before: start.lowerBound)].isWhitespace else { continue }
                if let end = text[from...].firstIndex(of: Character(quote)) { return String(text[from..<end]) }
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
        s = s
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&apos;", with: "'")
        // Numeric references such as "&#x0A;" or "&#128077;".
        while let r = s.range(of: "&#(x[0-9A-Fa-f]{1,6}|[0-9]{1,7});", options: .regularExpression) {
            let digits = s[r].dropFirst(2).dropLast()
            let code = digits.hasPrefix("x") ? UInt32(digits.dropFirst(), radix: 16) : UInt32(digits)
            s.replaceSubrange(r, with: code.flatMap(Unicode.Scalar.init).map { String(Character($0)) } ?? "")
        }
        return s.replacingOccurrences(of: "&amp;", with: "&")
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
