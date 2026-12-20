import Foundation

/// Messages from one chat that matched a rule.
public struct DigestHit: Sendable, Hashable, Identifiable {
    public var id: String { conversationID }
    public let conversationID: String
    public let conversationName: String
    public let isGroup: Bool
    public let messages: [ChatMessage]
}

public enum DigestMatcher {
    /// The chats a rule looks at.
    public static func conversations(in chats: [GroupChat], rule: DigestRule) -> [GroupChat] {
        let filters = rule.conversationFilter.map { $0.trimmingCharacters(in: .whitespaces).lowercased() }.filter { !$0.isEmpty }
        return chats.filter { chat in
            if chat.isPrivateChat ? !rule.includePrivateChats : !rule.includeGroups { return false }
            guard !filters.isEmpty else { return true }
            let names = [chat.displayName, chat.name, chat.remark, chat.username].map { $0.lowercased() }
            return filters.contains { f in names.contains { $0.contains(f) } }
        }
    }

    /// The text of a message as it appears in a digest.
    public static func displayText(of msg: ChatMessage) -> String {
        switch msg.messageTypeLabel {
        case "文本", "引用回复":
            return msg.content
        case "链接":
            let title = msg.link?.title ?? ""
            return title.isEmpty ? "[链接]" : "[链接] \(title)"
        case "文件":
            let name = msg.file?.fileName ?? ""
            return name.isEmpty ? "[文件]" : "[文件] \(name)"
        default:
            return "[\(msg.messageTypeLabel)]"
        }
    }

    public static func matches(_ msg: ChatMessage, rule: DigestRule) -> Bool {
        if msg.sender.wxid == "system" || msg.messageType == 10000 || msg.messageType == 10002 { return false }
        if rule.excludeSelf && msg.sender.isSelf { return false }

        let senders = rule.senders.map { $0.trimmingCharacters(in: .whitespaces).lowercased() }.filter { !$0.isEmpty }
        if !senders.isEmpty {
            let s = msg.sender
            let names = [s.displayName, s.remark, s.nickName, s.groupNickname, s.alias, s.wxid].map { $0.lowercased() }.filter { !$0.isEmpty }
            guard senders.contains(where: { f in names.contains { $0.contains(f) } }) else { return false }
        }

        let keywords = rule.keywords.map { $0.trimmingCharacters(in: .whitespaces).lowercased() }.filter { !$0.isEmpty }
        if !keywords.isEmpty {
            let hay = [displayText(of: msg), msg.quoted?.content ?? "", msg.link?.description ?? ""].joined(separator: "\n").lowercased()
            guard keywords.contains(where: { hay.contains($0) }) else { return false }
        }
        return true
    }

    /// Matching messages with `from < timestamp <= to`, grouped by chat (most recent chat first).
    public static func collect(reader: WeChatDatabaseReader, chats: [GroupChat], rule: DigestRule, from: Int64, to: Int64) throws -> [DigestHit] {
        var hits: [DigestHit] = []
        for chat in conversations(in: chats, rule: rule) {
            if let last = chat.lastMessageTime, last <= from { continue }
            let messages = try reader.loadMessages(
                for: chat,
                startDate: Date(timeIntervalSince1970: TimeInterval(from)),
                endDate: Date(timeIntervalSince1970: TimeInterval(to)),
                includeSystemMessages: false
            )
            let matched = messages.filter { $0.timestamp > from && $0.timestamp <= to && matches($0, rule: rule) }
            if !matched.isEmpty {
                hits.append(DigestHit(conversationID: chat.id, conversationName: chat.displayName, isGroup: !chat.isPrivateChat, messages: matched))
            }
        }
        return hits.sorted { ($0.messages.last?.timestamp ?? 0) > ($1.messages.last?.timestamp ?? 0) }
    }
}

/// Turns matches into an email.
public enum DigestMailComposer {
    public static let maxMessages = 300

    public static func compose(rule: DigestRule, hits: [DigestHit], settings: SMTPSettings, from: Int64, to: Int64) -> MailMessage {
        let total = hits.reduce(0) { $0 + $1.messages.count }
        let range = "\(stamp(from)) – \(stamp(to))"
        let subject = "微信提醒 · \(rule.name)：\(total) 条新消息"

        var text = "规则「\(rule.name)」：\(rule.conditionSummary)\n时间范围：\(range)\n共 \(total) 条，来自 \(hits.count) 个聊天。\n"
        var html = """
        <div style="font-family:-apple-system,'PingFang SC','Microsoft YaHei',sans-serif;max-width:720px;color:#1a1a1a;line-height:1.6">
        <div style="background:#07c160;color:#fff;padding:18px 22px;border-radius:12px 12px 0 0">
        <div style="font-size:13px;opacity:.85">微信提醒 · \(esc(rule.schedule.summary))</div>
        <div style="font-size:22px;font-weight:700;margin-top:2px">\(esc(rule.name))：\(total) 条新消息</div>
        <div style="font-size:13px;opacity:.85;margin-top:4px">\(esc(rule.conditionSummary)) · \(esc(range))</div>
        </div>
        <div style="border:1px solid #e5e5e5;border-top:0;border-radius:0 0 12px 12px;padding:6px 22px 18px">
        """

        var shown = 0
        for hit in hits {
            guard shown < maxMessages else { break }
            let kind = hit.isGroup ? "群聊" : "私聊"
            text += "\n【\(hit.conversationName)】\(kind) · \(hit.messages.count) 条\n"
            html += "<h3 style=\"font-size:16px;margin:20px 0 8px;padding-bottom:6px;border-bottom:1px solid #eee\">\(esc(hit.conversationName)) <span style=\"font-size:12px;font-weight:400;color:#888\">\(kind) · \(hit.messages.count) 条</span></h3>"
            html += "<table style=\"border-collapse:collapse;width:100%;font-size:14px\">"
            for msg in hit.messages.prefix(maxMessages - shown) {
                let body = DigestMatcher.displayText(of: msg)
                let who = msg.sender.isSelf ? "我" : msg.sender.displayName
                text += "\(stamp(msg.timestamp)) \(who)：\(body)\n"
                html += "<tr><td style=\"padding:6px 10px 6px 0;color:#999;white-space:nowrap;vertical-align:top;font-variant-numeric:tabular-nums\">\(esc(stamp(msg.timestamp)))</td>"
                html += "<td style=\"padding:6px 10px 6px 0;color:#576b95;white-space:nowrap;vertical-align:top\">\(esc(who))</td>"
                html += "<td style=\"padding:6px 0;vertical-align:top;word-break:break-word\">\(highlight(body, keywords: rule.keywords))</td></tr>"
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

        return MailMessage(fromName: settings.fromName, fromAddress: settings.username, to: rule.recipients, subject: subject, text: text, html: html)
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
