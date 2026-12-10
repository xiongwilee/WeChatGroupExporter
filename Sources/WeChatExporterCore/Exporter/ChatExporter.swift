import Foundation

/// Exports selected WeChat group chats into 100% unencrypted, self-contained plaintext formats:
/// JSON, Markdown, offline interactive HTML (WeChat bubble layout), and UTF-8 BOM CSV.
public enum ChatExporter {

    private struct JSONExportEnvelope: Codable {
        let formatVersion: String
        let encrypted: Bool
        let exportedAt: String
        let group: JSONGroupMetadata
        let statistics: JSONStatistics
        let messages: [ChatMessage]
    }

    private struct JSONGroupMetadata: Codable {
        let username: String
        let displayName: String
        let nickName: String
        let remark: String
        let ownerWxid: String?
        let memberCount: Int
        let members: [GroupMember]
    }

    private struct JSONStatistics: Codable {
        let totalMessages: Int
        let activeSenders: Int
        let firstMessageTime: String?
        let lastMessageTime: String?
        let messageCountByType: [String: Int]
    }

    public static func exportGroups(
        _ groups: [GroupChat],
        using reader: WeChatDatabaseReader,
        options: ExportOptions,
        progress: (@Sendable (Double, String) -> Void)? = nil
    ) throws -> BatchExportResult {
        let fm = FileManager.default
        let timestampFolder = timestampFolderName()
        let batchRoot = options.outputDirectory.appendingPathComponent("WeChatExport_\(timestampFolder)", isDirectory: true)
        try fm.createDirectory(at: batchRoot, withIntermediateDirectories: true)

        let isoFormatter = ISO8601DateFormatter()
        isoFormatter.formatOptions = [.withInternetDateTime]
        isoFormatter.timeZone = TimeZone.current
        let exportedAt = isoFormatter.string(from: Date())

        var artifacts: [GroupExportArtifact] = []
        var totalMessages = 0

        for (index, group) in groups.enumerated() {
            let fraction = Double(index) / Double(max(1, groups.count))
            progress?(fraction, "正在导出群聊：\(group.displayName) (\(index + 1)/\(groups.count))")

            let loadedMessages = try reader.loadMessages(
                for: group,
                startDate: options.startDate,
                endDate: options.endDate,
                includeSystemMessages: options.includeSystemMessages
            )

            let messages: [ChatMessage]
            if let allowedIDs = options.selectedMessageIDsByGroup[group.username] {
                messages = loadedMessages.filter { allowedIDs.contains($0.id) }
            } else {
                messages = loadedMessages
            }

            let shortHash = String(WeChatDatabaseReader.md5Hex(group.username).prefix(6))
            let safeName = sanitizeFilename(group.displayName)
            let groupFolder = batchRoot.appendingPathComponent("\(safeName)_\(shortHash)", isDirectory: true)
            try fm.createDirectory(at: groupFolder, withIntermediateDirectories: true)

            var generatedFiles: [String] = []

            if options.formats.contains(.json) {
                let url = groupFolder.appendingPathComponent("chat.json")
                try writeJSON(group: group, messages: messages, exportedAt: exportedAt, includeRawXML: options.includeRawXMLInJSON, to: url)
                generatedFiles.append(url.path)
            }

            if options.formats.contains(.markdown) {
                let url = groupFolder.appendingPathComponent("chat.md")
                try writeMarkdown(group: group, messages: messages, exportedAt: exportedAt, to: url)
                generatedFiles.append(url.path)
            }

            if options.formats.contains(.html) {
                let url = groupFolder.appendingPathComponent("chat.html")
                try writeHTML(group: group, messages: messages, exportedAt: exportedAt, to: url)
                generatedFiles.append(url.path)
            }

            if options.formats.contains(.csv) {
                let url = groupFolder.appendingPathComponent("chat.csv")
                try writeCSV(messages: messages, to: url)
                generatedFiles.append(url.path)
            }

            totalMessages += messages.count
            artifacts.append(GroupExportArtifact(
                groupID: group.username,
                groupName: group.displayName,
                messageCount: messages.count,
                folderPath: groupFolder.path,
                generatedFiles: generatedFiles,
                firstMessageTime: messages.first?.localTime,
                lastMessageTime: messages.last?.localTime
            ))
        }

        let summaryURL = batchRoot.appendingPathComponent("export_summary.json")
        let result = BatchExportResult(
            exportedAt: exportedAt,
            outputRoot: batchRoot.path,
            totalGroups: artifacts.count,
            totalMessages: totalMessages,
            artifacts: artifacts,
            summaryFile: summaryURL.path
        )

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let summaryData = try encoder.encode(result)
        try summaryData.write(to: summaryURL)

        progress?(1.0, "全部导出完成：共 \(artifacts.count) 个群聊，\(totalMessages) 条消息")
        return result
    }

    // MARK: - 1. JSON Exporter (Unencrypted, Full Metadata)

    private static func writeJSON(
        group: GroupChat,
        messages: [ChatMessage],
        exportedAt: String,
        includeRawXML: Bool,
        to url: URL
    ) throws {
        var typeCounts: [String: Int] = [:]
        var senders = Set<String>()
        for m in messages {
            typeCounts[m.messageTypeLabel, default: 0] += 1
            if m.sender.wxid != "system" {
                senders.insert(m.sender.wxid)
            }
        }

        let finalMessages: [ChatMessage] = includeRawXML ? messages : messages.map { m in
            ChatMessage(
                localID: m.localID,
                serverID: m.serverID,
                sortSeq: m.sortSeq,
                timestamp: m.timestamp,
                isoTime: m.isoTime,
                localTime: m.localTime,
                groupID: m.groupID,
                groupName: m.groupName,
                sender: m.sender,
                messageType: m.messageType,
                subType: m.subType,
                messageTypeLabel: m.messageTypeLabel,
                content: m.content,
                quoted: m.quoted,
                link: m.link,
                file: m.file,
                rawXML: nil,
                shardName: m.shardName
            )
        }

        let envelope = JSONExportEnvelope(
            formatVersion: "1.0",
            encrypted: false,
            exportedAt: exportedAt,
            group: JSONGroupMetadata(
                username: group.username,
                displayName: group.displayName,
                nickName: group.name,
                remark: group.remark,
                ownerWxid: group.ownerWxid,
                memberCount: group.memberCount,
                members: group.members
            ),
            statistics: JSONStatistics(
                totalMessages: messages.count,
                activeSenders: senders.count,
                firstMessageTime: messages.first?.localTime,
                lastMessageTime: messages.last?.localTime,
                messageCountByType: typeCounts
            ),
            messages: finalMessages
        )

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(envelope)
        try data.write(to: url)
    }

    // MARK: - 2. Markdown Exporter (Human-Readable, Grouped by Day)

    private static func writeMarkdown(
        group: GroupChat,
        messages: [ChatMessage],
        exportedAt: String,
        to url: URL
    ) throws {
        var lines: [String] = []
        lines.append("# \(group.displayName)")
        lines.append("")
        lines.append("- **群聊 ID**：`\(group.username)`")
        lines.append("- **导出时间**：\(exportedAt)")
        lines.append("- **消息总数**：\(messages.count)")
        lines.append("- **群成员数**：\(group.memberCount)")
        if let first = messages.first?.localTime, let last = messages.last?.localTime {
            lines.append("- **时间跨度**：\(first) ~ \(last)")
        }
        lines.append("- **内容加密**：否（纯明文 UTF-8）")
        lines.append("")
        lines.append("---")
        lines.append("")

        var currentDay = ""
        for msg in messages {
            let day = String(msg.localTime.prefix(10))
            if day != currentDay {
                currentDay = day
                lines.append("## \(day)")
                lines.append("")
            }

            let timeOnly = msg.localTime.count >= 19 ? String(msg.localTime.suffix(8)) : msg.localTime
            let senderMeta = buildSenderMetaLine(msg.sender)

            if msg.messageType == 10000 || msg.messageType == 10002 {
                lines.append("- *[\(timeOnly)] [\(msg.messageTypeLabel)] \(msg.content)*")
                lines.append("")
                continue
            }

            lines.append("### \(msg.sender.displayName) \(senderMeta) · `\(timeOnly)`")
            if let quoted = msg.quoted {
                let qText = quoted.content.replacingOccurrences(of: "\n", with: "\n> ")
                lines.append("> **引用 \(quoted.senderName)**：\(qText)")
                lines.append("")
            }
            lines.append(msg.content)
            if let link = msg.link, let linkURL = link.url, !linkURL.isEmpty {
                lines.append("")
                lines.append("🔗 [\(link.title)](\(linkURL))")
            }
            lines.append("")
        }

        try lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
    }

    private static func buildSenderMetaLine(_ sender: SenderInfo) -> String {
        var parts: [String] = []
        if !sender.groupNickname.isEmpty && sender.groupNickname != sender.displayName {
            parts.append("群昵称:\(sender.groupNickname)")
        }
        if !sender.nickName.isEmpty && sender.nickName != sender.displayName {
            parts.append("昵称:\(sender.nickName)")
        }
        if !sender.wxid.isEmpty {
            parts.append("`\(sender.wxid)`")
        }
        return parts.isEmpty ? "" : "(\(parts.joined(separator: " · ")))"
    }

    // MARK: - 3. CSV Exporter (UTF-8 with BOM for Excel Compatibility)

    private static func writeCSV(messages: [ChatMessage], to url: URL) throws {
        var rows: [String] = []
        rows.append([
            "序号", "消息本地ID", "服务端消息ID", "发送时间", "ISO时间", "Unix时间戳",
            "群名称", "群ID", "发送者显示名", "发送者微信ID", "好友备注", "微信昵称",
            "群内昵称", "是否本人", "消息类型", "消息内容", "引用发送者", "引用内容", "链接URL"
        ].map(csvEscape).joined(separator: ","))

        for (idx, m) in messages.enumerated() {
            let row: [String] = [
                String(idx + 1),
                String(m.localID),
                String(m.serverID),
                m.localTime,
                m.isoTime,
                String(m.timestamp),
                m.groupName,
                m.groupID,
                m.sender.displayName,
                m.sender.wxid,
                m.sender.remark,
                m.sender.nickName,
                m.sender.groupNickname,
                m.sender.isSelf ? "是" : "否",
                m.messageTypeLabel,
                m.content,
                m.quoted?.senderName ?? "",
                m.quoted?.content ?? "",
                m.link?.url ?? ""
            ]
            rows.append(row.map(csvEscape).joined(separator: ","))
        }

        // Prepend UTF-8 BOM (\u{FEFF}) so Excel opens Chinese text cleanly
        let content = "\u{FEFF}" + rows.joined(separator: "\r\n")
        try content.write(to: url, atomically: true, encoding: .utf8)
    }

    private static func csvEscape(_ value: String) -> String {
        let needsQuoting = value.contains(",") || value.contains("\"") || value.contains("\n") || value.contains("\r")
        if !needsQuoting { return value }
        return "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    // MARK: - 4. Self-Contained Offline HTML Exporter (WeChat Bubble Layout + Live Search)

    private static func writeHTML(
        group: GroupChat,
        messages: [ChatMessage],
        exportedAt: String,
        to url: URL
    ) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]

        struct HTMLPayload: Codable {
            let groupName: String
            let groupID: String
            let exportedAt: String
            let memberCount: Int
            let messages: [ChatMessage]
        }

        let payload = HTMLPayload(
            groupName: group.displayName,
            groupID: group.username,
            exportedAt: exportedAt,
            memberCount: group.memberCount,
            messages: messages
        )
        let jsonData = try encoder.encode(payload)
        let rawJSON = String(data: jsonData, encoding: .utf8) ?? "{}"
        // Prevent </script> injection inside inline script block
        let safeJSON = rawJSON.replacingOccurrences(of: "</", with: "<\\/")

        let html = """
        <!DOCTYPE html>
        <html lang="zh-CN">
        <head>
        <meta charset="UTF-8" />
        <meta name="viewport" content="width=device-width, initial-scale=1.0" />
        <title>\(htmlEscape(group.displayName)) - 微信群聊记录归档</title>
        <style>
          :root {
            --bg: #ededed;
            --panel: #ffffff;
            --border: #dcdcdc;
            --text: #191919;
            --muted: #7f7f7f;
            --bubble-other: #ffffff;
            --bubble-self: #95ec69;
            --accent: #07c160;
            --quote-bg: rgba(0,0,0,0.05);
          }
          @media (prefers-color-scheme: dark) {
            :root {
              --bg: #111111;
              --panel: #1e1e1e;
              --border: #2e2e2e;
              --text: #e8e8e8;
              --muted: #9a9a9a;
              --bubble-other: #262626;
              --bubble-self: #2b7a4b;
              --accent: #07c160;
              --quote-bg: rgba(255,255,255,0.08);
            }
          }
          * { box-sizing: border-box; }
          body { margin: 0; font-family: -apple-system, BlinkMacSystemFont, "PingFang SC", "Helvetica Neue", sans-serif; background: var(--bg); color: var(--text); }
          header { position: sticky; top: 0; z-index: 10; background: var(--panel); border-bottom: 1px solid var(--border); padding: 14px 20px; display: flex; flex-wrap: wrap; gap: 12px; align-items: center; justify-content: space-between; }
          .title-wrap h1 { margin: 0; font-size: 18px; }
          .meta { font-size: 12px; color: var(--muted); margin-top: 3px; }
          .controls { display: flex; flex-wrap: wrap; gap: 8px; align-items: center; }
          input, select { padding: 7px 10px; border: 1px solid var(--border); border-radius: 8px; background: var(--bg); color: var(--text); font-size: 13px; }
          .stats-pill { font-size: 12px; color: var(--muted); padding: 4px 10px; background: var(--bg); border-radius: 999px; }
          main { max-width: 920px; margin: 0 auto; padding: 20px 16px 60px; }
          .day-divider { text-align: center; margin: 22px 0 14px; }
          .day-divider span { font-size: 12px; color: var(--muted); background: rgba(128,128,128,0.14); padding: 4px 12px; border-radius: 999px; }
          .sys-msg { text-align: center; font-size: 12px; color: var(--muted); margin: 10px 0; }
          .row { display: flex; gap: 10px; margin-bottom: 14px; align-items: flex-start; }
          .row.self { flex-direction: row-reverse; }
          .avatar { width: 38px; height: 38px; border-radius: 8px; display: flex; align-items: center; justify-content: center; font-weight: 600; color: #fff; font-size: 14px; flex-shrink: 0; }
          .msg-col { max-width: 74%; display: flex; flex-direction: column; }
          .row.self .msg-col { align-items: flex-end; }
          .sender-line { font-size: 12px; color: var(--muted); margin-bottom: 4px; display: flex; gap: 6px; align-items: baseline; flex-wrap: wrap; }
          .sender-name { font-weight: 600; color: var(--text); opacity: 0.85; }
          .wxid { font-family: ui-monospace, Menlo, monospace; font-size: 11px; opacity: 0.7; }
          .bubble { padding: 10px 13px; border-radius: 10px; background: var(--bubble-other); line-height: 1.55; white-space: pre-wrap; word-break: break-word; font-size: 14px; box-shadow: 0 1px 2px rgba(0,0,0,0.06); }
          .row.self .bubble { background: var(--bubble-self); }
          .quote { background: var(--quote-bg); border-left: 3px solid var(--accent); padding: 6px 9px; border-radius: 5px; margin-bottom: 8px; font-size: 12px; color: var(--muted); }
          .badge { display: inline-block; font-size: 10px; padding: 1px 6px; border-radius: 4px; background: rgba(7,193,96,0.14); color: var(--accent); margin-right: 4px; }
          a.ext-link { display: inline-block; margin-top: 6px; font-size: 12px; color: #1677ff; text-decoration: none; word-break: break-all; }
          a.ext-link:hover { text-decoration: underline; }
        </style>
        </head>
        <body>
        <header>
          <div class="title-wrap">
            <h1 id="groupTitle"></h1>
            <div class="meta" id="groupMeta"></div>
          </div>
          <div class="controls">
            <input id="searchInput" type="search" placeholder="搜索聊天内容 / 发送者..." />
            <select id="senderSelect"><option value="">全部发送者</option></select>
            <select id="typeSelect"><option value="">全部类型</option></select>
            <span class="stats-pill" id="matchCount"></span>
          </div>
        </header>
        <main id="chatContainer"></main>
        <script id="chat-data" type="application/json">\(safeJSON)</script>
        <script>
        const DATA = JSON.parse(document.getElementById('chat-data').textContent);
        const colors = ['#2f80ed','#27ae60','#eb5757','#f2994a','#9b51e0','#16a085','#d35400','#2980b9'];
        function colorFor(str) {
          let h = 0; for (let i = 0; i < str.length; i++) h = (h * 31 + str.charCodeAt(i)) >>> 0;
          return colors[h % colors.length];
        }
        function esc(s) {
          return String(s ?? '').replace(/&/g,'&amp;').replace(/</g,'&lt;').replace(/>/g,'&gt;').replace(/"/g,'&quot;');
        }
        document.getElementById('groupTitle').textContent = DATA.groupName;
        document.getElementById('groupMeta').textContent =
          `群ID: ${DATA.groupID} · 成员 ${DATA.memberCount} 人 · 共 ${DATA.messages.length} 条消息 · 导出于 ${DATA.exportedAt}（明文离线归档）`;

        const senders = new Map();
        const types = new Set();
        DATA.messages.forEach(m => {
          if (m.sender && m.sender.wxid !== 'system') senders.set(m.sender.wxid, m.sender.displayName);
          types.add(m.messageTypeLabel);
        });
        const senderSelect = document.getElementById('senderSelect');
        [...senders.entries()].sort((a,b) => a[1].localeCompare(b[1])).forEach(([id, name]) => {
          const opt = document.createElement('option');
          opt.value = id; opt.textContent = `${name} (${id})`;
          senderSelect.appendChild(opt);
        });
        const typeSelect = document.getElementById('typeSelect');
        [...types].sort().forEach(t => {
          const opt = document.createElement('option');
          opt.value = t; opt.textContent = t;
          typeSelect.appendChild(opt);
        });

        function render() {
          const q = document.getElementById('searchInput').value.trim().toLowerCase();
          const sf = senderSelect.value;
          const tf = typeSelect.value;
          const filtered = DATA.messages.filter(m => {
            if (sf && m.sender.wxid !== sf) return false;
            if (tf && m.messageTypeLabel !== tf) return false;
            if (q) {
              const hay = `${m.content} ${m.sender.displayName} ${m.sender.wxid} ${m.sender.remark} ${m.sender.nickName} ${m.quoted ? m.quoted.content : ''}`.toLowerCase();
              if (!hay.includes(q)) return false;
            }
            return true;
          });
          document.getElementById('matchCount').textContent = `显示 ${filtered.length} / ${DATA.messages.length} 条`;

          let html = '';
          let lastDay = '';
          for (const m of filtered) {
            const day = (m.localTime || '').slice(0, 10);
            if (day && day !== lastDay) {
              lastDay = day;
              html += `<div class="day-divider"><span>${esc(day)}</span></div>`;
            }
            if (m.messageType === 10000 || m.messageType === 10002) {
              html += `<div class="sys-msg">${esc(m.localTime)} · ${esc(m.content)}</div>`;
              continue;
            }
            const selfCls = m.sender.isSelf ? 'self' : '';
            const initial = (m.sender.displayName || '?').slice(0, 1).toUpperCase();
            const bg = colorFor(m.sender.wxid || m.sender.displayName);
            const quoteHtml = m.quoted
              ? `<div class="quote"><strong>引用 ${esc(m.quoted.senderName)}：</strong>${esc(m.quoted.content)}</div>`
              : '';
            const linkHtml = (m.link && m.link.url)
              ? `<a class="ext-link" href="${esc(m.link.url)}" target="_blank" rel="noopener">🔗 ${esc(m.link.title || m.link.url)}</a>`
              : '';
            const typeBadge = m.messageType !== 1 ? `<span class="badge">${esc(m.messageTypeLabel)}</span>` : '';
            html += `
              <div class="row ${selfCls}">
                <div class="avatar" style="background:${bg}">${esc(initial)}</div>
                <div class="msg-col">
                  <div class="sender-line">
                    <span class="sender-name">${esc(m.sender.displayName)}</span>
                    <span class="wxid">${esc(m.sender.wxid)}</span>
                    <span>${esc(m.localTime)}</span>
                  </div>
                  <div class="bubble">${quoteHtml}${typeBadge}${esc(m.content)}${linkHtml}</div>
                </div>
              </div>`;
          }
          document.getElementById('chatContainer').innerHTML = html || '<div class="sys-msg">没有匹配的聊天记录</div>';
        }
        document.getElementById('searchInput').addEventListener('input', render);
        senderSelect.addEventListener('change', render);
        typeSelect.addEventListener('change', render);
        render();
        </script>
        </body>
        </html>
        """
        try html.write(to: url, atomically: true, encoding: .utf8)
    }

    // MARK: - Helpers

    private static func htmlEscape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    private static func sanitizeFilename(_ name: String) -> String {
        let invalid = CharacterSet(charactersIn: "/:\\?%*|\"<>")
        let cleaned = name.components(separatedBy: invalid).joined(separator: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.isEmpty { return "UnnamedGroup" }
        return String(cleaned.prefix(48))
    }

    private static func timestampFolderName() -> String {
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyyMMdd_HHmmss"
        fmt.timeZone = TimeZone.current
        return fmt.string(from: Date())
    }
}
