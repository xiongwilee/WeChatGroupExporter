import Foundation
import WeChatExporterCore

public enum MentionState: String, Sendable {
    case yes, no, unknown
}

public enum MessageMatcher {
    /// The chats a rule looks at.
    public static func conversations(in chats: [GroupChat], rule: AutomationRule) -> [GroupChat] {
        switch rule.scope.mode {
        case .selected:
            let ids = Set(rule.scope.chats.map(\.id))
            return chats.filter { ids.contains($0.id) }
        case .all:
            let filters = clean(rule.scope.nameContains)
            return chats.filter { chat in
                if chat.isPrivateChat ? !rule.scope.includePrivateChats : !rule.scope.includeGroups { return false }
                guard !filters.isEmpty else { return true }
                let names = [chat.displayName, chat.name, chat.remark, chat.username].map { $0.lowercased() }
                return filters.contains { f in names.contains { $0.contains(f) } }
            }
        }
    }

    /// The whole message as it appears in mails, records and previews, with what it links to or quotes.
    public static func displayText(of msg: ChatMessage) -> String {
        [bodyText(of: msg), quoteText(of: msg)].compactMap { $0 }.joined(separator: "\n")
    }

    /// The message without what it quotes.
    static func bodyText(of msg: ChatMessage) -> String {
        switch msg.messageTypeLabel {
        case "图片", "表情":
            return "[\(msg.messageTypeLabel)]"
        case "链接", "小程序":
            return ([linkTitle(of: msg), msg.link?.description, msg.link?.url].compactMap { $0 }).filter { !$0.isEmpty }.joined(separator: "\n")
        default:
            // Everything else is already readable: places, contacts, files, forwarded chats and so on.
            return msg.content.isEmpty ? "[\(msg.messageTypeLabel)]" : msg.content
        }
    }

    static func quoteText(of msg: ChatMessage) -> String? {
        guard let quoted = msg.quoted, !quoted.content.isEmpty else { return nil }
        // The parser notes size and checksum of a quoted picture; neither helps a reader.
        return "引用 \(quoted.senderName)：\(quoted.content.hasPrefix("[图片]") ? "[图片]" : quoted.content)"
    }

    private static func linkTitle(of msg: ChatMessage) -> String {
        let source = msg.link?.sourceName.flatMap { $0.isEmpty ? nil : "·\($0)" } ?? ""
        return "[\(msg.messageTypeLabel)\(source)] \(msg.link?.title ?? "")".trimmingCharacters(in: .whitespaces)
    }

    /// What keywords are compared with. Addresses are left out: their letters and digits would match by accident.
    static func searchText(of msg: ChatMessage) -> String {
        let body = ["链接", "小程序"].contains(msg.messageTypeLabel) ? linkTitle(of: msg) : bodyText(of: msg)
        return [body, msg.quoted?.content, msg.link?.description].compactMap { $0 }.joined(separator: "\n")
    }

    /// The kind of message as services see it.
    static func kind(of msg: ChatMessage) -> String {
        let kinds = ["文本": "text", "引用回复": "text", "链接": "link", "小程序": "mini_program", "文件": "file", "图片": "image", "语音": "voice", "视频": "video",
                     "表情": "sticker", "位置": "location", "名片": "contact", "合并转发": "forwarded", "视频号": "channel", "视频号直播": "channel",
                     "群公告": "notice", "转账": "transfer", "红包": "red_packet"]
        return kinds[msg.messageTypeLabel] ?? "other"
    }

    /// Whether the message itself is typed text.
    public static func isText(_ msg: ChatMessage) -> Bool {
        msg.messageTypeLabel == "文本" || msg.messageTypeLabel == "引用回复"
    }

    /// Only WeChat's own metadata counts. A typed "@name", a quoted mention and @所有人 are not mentions of me.
    public static func mention(of msg: ChatMessage, selfWxid: String?) -> MentionState {
        guard let selfWxid, msg.messageType == 1, case .mentioned(let ids) = msg.mentionInfo else { return .unknown }
        return ids.contains(selfWxid) ? .yes : .no
    }

    /// The message without the "@me" part, or nil when that part cannot be located or nothing is left.
    public static func question(in text: String, myNames: [String]) -> String? {
        var rest = text
        var removed = false
        for name in Set(myNames.filter { !$0.isEmpty }).sorted(by: { $0.count > $1.count }) {
            var from = rest.startIndex
            while let r = rest.range(of: "@" + name, range: from..<rest.endIndex) {
                // WeChat ends a mention with U+2005; without a boundary this may be someone with a longer name.
                if r.upperBound == rest.endIndex || rest[r.upperBound].isWhitespace {
                    let end = r.upperBound == rest.endIndex ? r.upperBound : rest.index(after: r.upperBound)
                    let position = rest.distance(from: rest.startIndex, to: r.lowerBound)
                    rest.replaceSubrange(r.lowerBound..<end, with: "")
                    from = rest.index(rest.startIndex, offsetBy: position)
                    removed = true
                } else {
                    from = r.upperBound
                }
            }
        }
        let question = rest.trimmingCharacters(in: .whitespacesAndNewlines)
        return removed && !question.isEmpty ? question : nil
    }

    public static func matches(_ msg: ChatMessage, rule: AutomationRule, mention: MentionState) -> Bool {
        if msg.sender.wxid == "system" || msg.messageType == 10000 || msg.messageType == 10002 { return false }
        if rule.excludeSelf && msg.sender.isSelf { return false }
        if rule.onlyMentionsMe && mention != .yes { return false }

        let senders = clean(rule.senders)
        if !senders.isEmpty {
            let s = msg.sender
            let names = [s.displayName, s.remark, s.nickName, s.groupNickname, s.alias, s.wxid].map { $0.lowercased() }.filter { !$0.isEmpty }
            guard senders.contains(where: { f in names.contains { $0.contains(f) } }) else { return false }
        }
        return textMatches(searchText(of: msg), rule: rule)
    }

    /// The keyword part alone, also used to try a rule on typed text.
    public static func textMatches(_ text: String, rule: AutomationRule) -> Bool {
        let hay = text.lowercased()
        if clean(rule.excludeKeywords).contains(where: { hay.contains($0) }) { return false }
        let keywords = clean(rule.keywords)
        return keywords.isEmpty || keywords.contains { hay.contains($0) }
    }

    /// Matching messages with `from < timestamp <= to`, grouped by chat (most recent chat first).
    public static func collect(reader: WeChatDatabaseReader, chats: [GroupChat], rule: AutomationRule, from: Int64, to: Int64) throws -> [MailSection] {
        var sections: [(last: Int64, section: MailSection)] = []
        for chat in conversations(in: chats, rule: rule) {
            if let last = chat.lastMessageTime, last <= from { continue }
            let messages = try reader.loadMessages(
                for: chat,
                startDate: Date(timeIntervalSince1970: TimeInterval(from)),
                endDate: Date(timeIntervalSince1970: TimeInterval(to)),
                includeSystemMessages: false
            )
            let lines = messages
                .filter { $0.timestamp > from && $0.timestamp <= to && matches($0, rule: rule, mention: mention(of: $0, selfWxid: reader.selfWxid)) }
                .map { MailLine(timestamp: $0.timestamp, sender: $0.sender.isSelf ? "我" : $0.sender.displayName, text: displayText(of: $0)) }
            if let last = lines.last {
                sections.append((last.timestamp, MailSection(chatID: chat.id, chatName: chat.displayName, isGroup: !chat.isPrivateChat, lines: lines)))
            }
        }
        return sections.sorted { $0.last > $1.last }.map(\.section)
    }

    static func clean(_ list: [String]) -> [String] {
        list.map { $0.trimmingCharacters(in: .whitespaces).lowercased() }.filter { !$0.isEmpty }
    }
}

public struct MailLine: Sendable, Hashable {
    public let timestamp: Int64
    public let sender: String
    public let text: String
}

/// Messages from one chat, as listed in a mail or a preview.
public struct MailSection: Sendable, Hashable, Identifiable {
    public var id: String { chatID }
    public let chatID: String
    public let chatName: String
    public let isGroup: Bool
    public let lines: [MailLine]
}

/// Turns matches into an email.
public enum MailComposer {
    public static let maxMessages = 300

    public static func compose(rule: AutomationRule, action: RuleAction, sections: [MailSection], settings: SMTPSettings, from: Int64, to: Int64) -> MailMessage {
        let total = sections.reduce(0) { $0 + $1.lines.count }
        let summary = "\(rule.scopeSummary)里\(rule.conditionSummary)"
        let range = "\(stamp(from)) – \(stamp(to))"
        let subject = "微信提醒 · \(rule.name)：\(total) 条新消息"

        var text = "规则「\(rule.name)」：\(summary)\n时间范围：\(range)\n共 \(total) 条，来自 \(sections.count) 个聊天。\n"
        var html = """
        <div style="font-family:-apple-system,'PingFang SC','Microsoft YaHei',sans-serif;max-width:720px;color:#1a1a1a;line-height:1.6">
        <div style="background:#07c160;color:#fff;padding:18px 22px;border-radius:12px 12px 0 0">
        <div style="font-size:13px;opacity:.85">微信提醒 · \(esc(action.schedule?.summary ?? "即时"))</div>
        <div style="font-size:22px;font-weight:700;margin-top:2px">\(esc(rule.name))：\(total) 条新消息</div>
        <div style="font-size:13px;opacity:.85;margin-top:4px">\(esc(summary)) · \(esc(range))</div>
        </div>
        <div style="border:1px solid #e5e5e5;border-top:0;border-radius:0 0 12px 12px;padding:6px 22px 18px">
        """

        var shown = 0
        for hit in sections {
            guard shown < maxMessages else { break }
            let kind = hit.isGroup ? "群聊" : "私聊"
            text += "\n【\(hit.chatName)】\(kind) · \(hit.lines.count) 条\n"
            html += "<h3 style=\"font-size:16px;margin:20px 0 8px;padding-bottom:6px;border-bottom:1px solid #eee\">\(esc(hit.chatName)) <span style=\"font-size:12px;font-weight:400;color:#888\">\(kind) · \(hit.lines.count) 条</span></h3>"
            html += "<table style=\"border-collapse:collapse;width:100%;font-size:14px\">"
            for msg in hit.lines.prefix(maxMessages - shown) {
                let body = msg.text
                let who = msg.sender
                text += "\(stamp(msg.timestamp)) \(who)：\(body)\n"
                html += "<tr><td style=\"padding:6px 10px 6px 0;color:#999;white-space:nowrap;vertical-align:top;font-variant-numeric:tabular-nums\">\(esc(stamp(msg.timestamp)))</td>"
                html += "<td style=\"padding:6px 10px 6px 0;color:#576b95;white-space:nowrap;vertical-align:top\">\(esc(who))</td>"
                html += "<td style=\"padding:6px 0;vertical-align:top;word-break:break-word\">\(richText(body, keywords: rule.keywords))</td></tr>"
                shown += 1
            }
            html += "</table>"
        }
        if total > shown {
            text += "\n……还有 \(total - shown) 条未列出。\n"
            html += "<p style=\"color:#888;font-size:13px\">还有 \(total - shown) 条未列出。</p>"
        }
        text += "\n—— 由「微信聊天导出助手」在你的 Mac 上生成并发送。"
        html += "<p style=\"color:#aaa;font-size:12px;margin-top:20px\">由「微信聊天导出助手」在你的 Mac 上生成并发送。</p></div></div>"

        return MailMessage(fromName: settings.fromName, fromAddress: settings.username, to: action.recipients, subject: subject, text: text, html: html)
    }

    static func stamp(_ ts: Int64) -> String {
        formatter.string(from: Date(timeIntervalSince1970: TimeInterval(ts)))
    }

    static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "MM-dd HH:mm"
        return f
    }()

    static func esc(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(s.count)
        for ch in s {
            switch ch {
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            case "\"": out += "&quot;"
            case "'": out += "&#39;"
            case "\n": out += "<br>"
            default: out.append(ch)
            }
        }
        return out
    }

    /// Escapes the text, marks keywords and makes web addresses clickable.
    static func richText(_ text: String, keywords: [String]) -> String {
        var out = "", from = text.startIndex
        for (range, _) in WebLinks.ranges(in: text) {
            let address = esc(String(text[range]))
            out += highlight(String(text[from..<range.lowerBound]), keywords: keywords)
            out += "<a href=\"\(address)\" style=\"color:#576b95;word-break:break-all\">\(address)</a>"
            from = range.upperBound
        }
        return out + highlight(String(text[from...]), keywords: keywords)
    }

    /// Escapes the text and wraps each keyword occurrence in <mark>.
    static func highlight(_ text: String, keywords: [String]) -> String {
        let words = keywords.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard !words.isEmpty else { return esc(text) }
        var out = ""
        var rest = text[...]
        while !rest.isEmpty {
            var best: Range<Substring.Index>?
            for w in words {
                if let r = rest.range(of: w, options: .caseInsensitive), best == nil || r.lowerBound < best!.lowerBound || (r.lowerBound == best!.lowerBound && r.upperBound > best!.upperBound) {
                    best = r
                }
            }
            guard let r = best else { out += esc(String(rest)); break }
            out += esc(String(rest[rest.startIndex..<r.lowerBound]))
            out += "<mark style=\"background:#fff3b0;padding:0 1px\">\(esc(String(rest[r])))</mark>"
            rest = rest[r.upperBound...]
        }
        return out
    }
}
