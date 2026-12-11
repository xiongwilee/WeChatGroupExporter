import Foundation

/// Builds a year-in-review report from the decrypted WeChat databases.
///
/// Pass 1 streams every active conversation of the year once to collect statistics and word counts.
/// Pass 2 reloads only the top private chats and groups to pick topics, verbatim quotes and summaries.
public enum AnnualReportBuilder {
    public typealias ProgressHandler = @Sendable (Double, String) -> Void

    static let quarterLabels = ["1–3 月", "4–6 月", "7–9 月", "10–12 月"]
    /// Silence longer than this starts a new conversation.
    static let conversationGap: Int64 = 2 * 3600
    /// Replies slower than this are not counted as replies.
    static let replyWindow: Int64 = 6 * 3600

    public static func build(
        reader: WeChatDatabaseReader,
        options: AnnualReportOptions,
        summarizer: (any ConversationSummarizing)?,
        progress: ProgressHandler = { _, _ in }
    ) async throws -> AnnualReport {
        let calendar = Calendar.current
        guard let yearStart = calendar.date(from: DateComponents(year: options.year, month: 1, day: 1)),
              let yearEnd = calendar.date(from: DateComponents(year: options.year + 1, month: 1, day: 1)) else {
            throw AnnualReportError.invalidYear(options.year)
        }
        let dayCount = calendar.dateComponents([.day], from: yearStart, to: yearEnd).day ?? 365
        let yearStartTs = Int64(yearStart.timeIntervalSince1970)
        let yearEndTs = Int64(yearEnd.timeIntervalSince1970)
        let monthOffsets: [Int] = (1...12).map { month in
            let start = calendar.date(from: DateComponents(year: options.year, month: month, day: 1)) ?? yearStart
            return calendar.dateComponents([.day], from: yearStart, to: start).day ?? 0
        }

        // MARK: Conversations active in the year
        progress(0.02, "正在找出 \(options.year) 年有消息的聊天…")
        var conversations: [GroupChat] = []
        if options.includeGroups { conversations += try reader.loadGroupChats() }
        if options.includePrivateChats { conversations += try reader.loadPrivateChats() }
        conversations = conversations.filter { chat in
            guard !options.excludedConversationIDs.contains(chat.id), chat.messageCount > 0 else { return false }
            if let last = chat.lastMessageTime, last < yearStartTs { return false }
            if let first = chat.firstMessageTime, first >= yearEndTs { return false }
            return true
        }

        // MARK: Pass 1 — statistics
        var totals = AnnualTotals()
        var monthly = Array(repeating: 0, count: 12)
        var monthlySent = Array(repeating: 0, count: 12)
        var hourlySent = Array(repeating: 0, count: 24)
        var hourlyAll = Array(repeating: 0, count: 24)
        var weekday = Array(repeating: 0, count: 7)
        var daily = Array(repeating: 0, count: dayCount)
        var dailySent = Array(repeating: 0, count: dayCount)
        var dailyByConversation: [Int: [String: Int]] = [:]
        var typeCounts: [String: Int] = [:]
        var myTermCounts: [String: Int] = [:]
        var spellings: [String: [String: Int]] = [:]
        var emojiCounts: [String: Int] = [:]
        var latestNight: (minutes: Int, message: ChatMessage, conversation: String)?
        var firstSent: (message: ChatMessage, conversation: String)?
        var stats: [String: ConversationStats] = [:]

        for (index, chat) in conversations.enumerated() {
            try Task.checkCancellation()
            if index % 5 == 0 {
                progress(0.05 + 0.55 * Double(index) / Double(max(1, conversations.count)),
                         "正在统计（\(index + 1)/\(conversations.count)）\(chat.displayName)")
            }
            let messages = try reader.loadMessages(
                for: chat,
                startDate: yearStart,
                endDate: yearEnd.addingTimeInterval(-1),
                includeSystemMessages: false
            )
            guard !messages.isEmpty else { continue }

            var conv = ConversationStats(chat: chat)
            for msg in messages {
                guard msg.timestamp >= yearStartTs, msg.timestamp < yearEndTs, msg.sender.wxid != "system" else { continue }
                guard let label = normalizedTypeLabel(msg.messageTypeLabel) else { continue }
                let date = Date(timeIntervalSince1970: TimeInterval(msg.timestamp))
                let c = calendar.dateComponents([.month, .day, .hour, .minute, .weekday], from: date)
                let month = (c.month ?? 1) - 1
                let hour = c.hour ?? 0
                let dayIndex = min(dayCount - 1, max(0, monthOffsets[month] + (c.day ?? 1) - 1))
                let weekdayIndex = ((c.weekday ?? 1) + 5) % 7 // Monday = 0

                totals.totalMessages += 1
                monthly[month] += 1
                hourlyAll[hour] += 1
                weekday[weekdayIndex] += 1
                daily[dayIndex] += 1
                dailyByConversation[dayIndex, default: [:]][chat.id, default: 0] += 1
                typeCounts[label, default: 0] += 1

                conv.count += 1
                conv.monthly[month] += 1
                conv.days.insert(dayIndex)
                let speakerKey = msg.sender.isSelf ? "__self__" : msg.sender.wxid
                conv.speakers[speakerKey, default: (msg.sender.isSelf ? "我" : msg.sender.displayName, 0)].1 += 1

                if let text = analysableText(of: msg) {
                    for token in ChatTextAnalyzer.tokenizeWithDisplay(text) {
                        conv.terms[token.key, default: 0] += 1
                        if msg.sender.isSelf { myTermCounts[token.key, default: 0] += 1 }
                        if token.display != token.key { spellings[token.key, default: [:]][token.display, default: 0] += 1 }
                    }
                }

                if msg.sender.isSelf {
                    totals.sentMessages += 1
                    conv.sent += 1
                    monthlySent[month] += 1
                    hourlySent[hour] += 1
                    dailySent[dayIndex] += 1
                    switch msg.messageTypeLabel {
                    case "文本", "引用回复":
                        totals.textCharsSent += msg.content.count
                        for emoji in ChatTextAnalyzer.emojis(in: msg.content) { emojiCounts[emoji, default: 0] += 1 }
                    case "图片": totals.imagesSent += 1
                    case "语音": totals.voicesSent += 1
                    case "表情": totals.stickersSent += 1
                    case "链接": totals.linksShared += 1
                    case "文件": totals.filesShared += 1
                    default: break
                    }
                    if hour < 5 {
                        totals.lateNightSent += 1
                        let minutes = hour * 60 + (c.minute ?? 0)
                        if latestNight == nil || minutes > latestNight!.minutes {
                            latestNight = (minutes, msg, chat.displayName)
                        }
                    }
                    if firstSent == nil || msg.timestamp < firstSent!.message.timestamp {
                        firstSent = (msg, chat.displayName)
                    }
                } else {
                    totals.receivedMessages += 1
                }
                if msg.messageTypeLabel == "红包" { totals.redPackets += 1 }
                if msg.messageTypeLabel == "转账" { totals.transfers += 1 }
            }
            if conv.count > 0 { stats[chat.id] = conv }
        }

        guard totals.totalMessages > 0 else { throw AnnualReportError.noMessages(options.year) }

        // MARK: Derived global figures
        totals.activeConversations = stats.count
        totals.activeGroups = stats.values.filter { !$0.chat.isPrivateChat }.count
        totals.activePrivateChats = stats.values.filter { $0.chat.isPrivateChat }.count
        let activitySeries = totals.sentMessages > 0 ? dailySent : daily
        totals.activeDays = activitySeries.filter { $0 > 0 }.count
        let streak = longestStreak(activitySeries)
        totals.longestStreakDays = streak.length
        if streak.length > 0 {
            totals.longestStreakStart = dayString(yearStart, offset: streak.start, calendar: calendar)
            totals.longestStreakEnd = dayString(yearStart, offset: streak.start + streak.length - 1, calendar: calendar)
        }

        let spellingTable = spellings
        let spell: @Sendable (String) -> String = { key in
            spellingTable[key]?.max { $0.value < $1.value }?.key ?? key
        }

        var documentFrequency: [String: Int] = [:]
        for conv in stats.values {
            for term in conv.terms.keys { documentFrequency[term, default: 0] += 1 }
        }
        let documentCount = max(stats.count, 1)
        let corpus = Corpus(documentFrequency: documentFrequency, documentCount: documentCount, spell: spell)
        let globalKeywords = ChatTextAnalyzer.tfidf(
            termCounts: myTermCounts.isEmpty ? stats.values.reduce(into: [:]) { acc, c in c.terms.forEach { acc[$0.key, default: 0] += $0.value } } : myTermCounts,
            documentFrequency: documentFrequency,
            documentCount: documentCount,
            limit: 30
        ).map { WeightedTerm(term: spell($0.term), weight: $0.weight, count: $0.count) }

        var busiest: BusiestDay?
        if let maxIndex = daily.indices.max(by: { daily[$0] < daily[$1] }), daily[maxIndex] > 0 {
            let top = (dailyByConversation[maxIndex] ?? [:]).max { $0.value < $1.value }
            busiest = BusiestDay(
                date: dayString(yearStart, offset: maxIndex, calendar: calendar),
                count: daily[maxIndex],
                topConversation: top.flatMap { stats[$0.key]?.chat.displayName } ?? "",
                topConversationCount: top?.value ?? 0
            )
        }

        // MARK: Pass 2 — top conversations in depth
        let topPrivate = stats.values.filter { $0.chat.isPrivateChat }
            .sorted { $0.count != $1.count ? $0.count > $1.count : $0.chat.displayName < $1.chat.displayName }
            .prefix(options.topContactCount)
        let topGroups = stats.values.filter { !$0.chat.isPrivateChat }
            .sorted { a, b in
                let sa = a.sent * 4 + a.count, sb = b.sent * 4 + b.count
                return sa != sb ? sa > sb : a.chat.displayName < b.chat.displayName
            }
            .prefix(options.topGroupCount)

        let deepDive = Array(topPrivate) + Array(topGroups)
        var highlights: [String: ConversationHighlight] = [:]
        for (index, conv) in deepDive.enumerated() {
            try Task.checkCancellation()
            let base = 0.6 + 0.38 * Double(index) / Double(max(1, deepDive.count))
            progress(base, summarizer == nil
                     ? "正在整理「\(conv.chat.displayName)」的话题（\(index + 1)/\(deepDive.count)）"
                     : "端侧模型正在总结「\(conv.chat.displayName)」（\(index + 1)/\(deepDive.count)）")
            highlights[conv.chat.id] = try await buildHighlight(
                conv,
                reader: reader,
                year: options.year,
                yearStart: yearStart,
                yearEnd: yearEnd,
                corpus: corpus,
                summarizer: summarizer,
                calendar: calendar
            )
        }

        // MARK: Assemble
        progress(0.99, "正在排版…")
        let typeBreakdown = typeCounts.map { LabelCount(label: $0.key, count: $0.value) }
            .sorted { $0.count != $1.count ? $0.count > $1.count : $0.label < $1.label }
        let emojis = emojiCounts.map { LabelCount(label: $0.key, count: $0.value) }
            .sorted { $0.count != $1.count ? $0.count > $1.count : $0.label < $1.label }
            .prefix(8)

        let topContactHighlights = topPrivate.compactMap { highlights[$0.chat.id] }
        let topGroupHighlights = topGroups.compactMap { highlights[$0.chat.id] }
        let hourly = totals.sentMessages > 0 ? hourlySent : hourlyAll
        let latestMoment = latestNight.map { moment(from: $0.message, conversation: $0.conversation) }

        let observations = makeObservations(
            totals: totals,
            daily: daily,
            yearStart: yearStart,
            calendar: calendar,
            latestNight: latestMoment,
            contacts: topContactHighlights,
            groups: topGroupHighlights
        )

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "yyyy-MM-dd HH:mm"

        let usedAI = deepDive.contains { highlights[$0.chat.id]?.summarySource == .onDeviceAI }
        return AnnualReport(
            year: options.year,
            generatedAt: formatter.string(from: Date()),
            ownerName: ownerName(reader: reader),
            summaryEngine: usedAI ? (summarizer?.engineName ?? "关键词与原话") : "关键词与原话",
            includesPrivateChats: options.includePrivateChats,
            includesGroups: options.includeGroups,
            totals: totals,
            monthly: monthly,
            monthlySent: monthlySent,
            hourly: hourly,
            weekday: weekday,
            daily: daily,
            typeBreakdown: typeBreakdown,
            busiestDay: busiest,
            latestNight: latestMoment,
            firstMessage: firstSent.map { moment(from: $0.message, conversation: $0.conversation) },
            topContacts: topContactHighlights,
            topGroups: topGroupHighlights,
            keywords: globalKeywords,
            emojis: Array(emojis),
            observations: observations
        )
    }

    // MARK: - Per-conversation deep dive

    struct Corpus: Sendable {
        let documentFrequency: [String: Int]
        let documentCount: Int
        let spell: @Sendable (String) -> String
    }

    private static func buildHighlight(
        _ conv: ConversationStats,
        reader: WeChatDatabaseReader,
        year: Int,
        yearStart: Date,
        yearEnd: Date,
        corpus: Corpus,
        summarizer: (any ConversationSummarizing)?,
        calendar: Calendar
    ) async throws -> ConversationHighlight {
        let chat = conv.chat
        let yearStartTs = Int64(yearStart.timeIntervalSince1970)
        let yearEndTs = Int64(yearEnd.timeIntervalSince1970)
        let messages = try reader.loadMessages(for: chat, startDate: yearStart, endDate: yearEnd.addingTimeInterval(-1), includeSystemMessages: false)
            .filter { $0.timestamp >= yearStartTs && $0.timestamp < yearEndTs && $0.sender.wxid != "system" && normalizedTypeLabel($0.messageTypeLabel) != nil }

        // Who starts conversations, and how long replies take.
        var conversations = 0
        var startedByMe = 0
        var myReplies: [Int64] = []
        var theirReplies: [Int64] = []
        var previous: ChatMessage?
        for msg in messages {
            if let prev = previous {
                let gap = msg.timestamp - prev.timestamp
                if gap >= conversationGap {
                    conversations += 1
                    if msg.sender.isSelf { startedByMe += 1 }
                } else if chat.isPrivateChat, prev.sender.isSelf != msg.sender.isSelf, gap <= replyWindow {
                    if msg.sender.isSelf { myReplies.append(gap) } else { theirReplies.append(gap) }
                }
            } else {
                conversations += 1
                if msg.sender.isSelf { startedByMe += 1 }
            }
            previous = msg
        }

        var analyzed: [AnalyzedMessage] = []
        for msg in messages {
            guard let text = analysableText(of: msg) else { continue }
            let month = calendar.component(.month, from: Date(timeIntervalSince1970: TimeInterval(msg.timestamp)))
            analyzed.append(AnalyzedMessage(
                id: msg.id,
                timestamp: msg.timestamp,
                month: month,
                senderName: msg.sender.isSelf ? "我" : msg.sender.displayName,
                isSelf: msg.sender.isSelf,
                text: text.replacingOccurrences(of: "\n", with: " "),
                tokens: ChatTextAnalyzer.tokenize(text)
            ))
        }

        let keywords = ChatTextAnalyzer.tfidf(
            termCounts: conv.terms,
            documentFrequency: corpus.documentFrequency,
            documentCount: corpus.documentCount,
            limit: 10,
            minCount: conv.terms.values.reduce(0, +) > 400 ? 3 : 1
        )

        // Per quarter: its own distinctive words and the one message that says them best.
        var quarters: [QuarterTopic] = []
        var chunks: [SummaryChunk] = []
        var seen = Set<String>()
        for q in 0..<4 {
            let inQuarter = analyzed.filter { ($0.month - 1) / 3 == q }
            let count = conv.monthly[(q * 3)..<(q * 3 + 3)].reduce(0, +)
            guard count > 0 else { continue }
            var counts: [String: Int] = [:]
            for m in inQuarter { for t in m.tokens { counts[t, default: 0] += 1 } }
            let ranked = ChatTextAnalyzer.tfidf(
                termCounts: counts,
                documentFrequency: corpus.documentFrequency,
                documentCount: corpus.documentCount,
                limit: 8,
                minCount: 1
            )
            let fresh = ranked.filter { !seen.contains($0.term) }
            let terms = Array((fresh.isEmpty ? ranked : fresh).prefix(4))
            seen.formUnion(terms.map(\.term))
            let quote = ChatTextAnalyzer.representativeMessages(inQuarter, keywords: terms, limit: 1).first
                ?? ChatTextAnalyzer.representativeMessages(inQuarter, keywords: ranked, limit: 1).first
            quarters.append(QuarterTopic(
                label: quarterLabels[q],
                messageCount: count,
                keywords: terms.map { corpus.spell($0.term) },
                quote: quote.map { momentFrom(analyzed: $0, conversation: chat.displayName) },
                summary: nil
            ))
            chunks.append(SummaryChunk(label: quarterLabels[q], lines: excerpt(inQuarter, keywords: keywords)))
        }

        var overall: [String] = []
        var source = SummarySource.extractive
        if let summarizer, !analyzed.isEmpty {
            let request = ConversationSummaryRequest(
                conversationName: chat.displayName,
                isGroup: !chat.isPrivateChat,
                year: year,
                keywords: keywords.map { corpus.spell($0.term) },
                chunks: chunks
            )
            if let result = try? await summarizer.summarize(request), !result.quarterLines.isEmpty {
                for i in quarters.indices {
                    quarters[i].summary = result.quarterLines[quarters[i].label]
                }
                overall = result.overall
                source = .onDeviceAI
            }
        }

        let peak = conv.monthly.indices.max { conv.monthly[$0] < conv.monthly[$1] } ?? 0
        let sortedDays = conv.days.sorted()
        let speakers = conv.speakers.map { (key: $0.key, name: $0.value.0, count: $0.value.1) }
            .sorted { $0.count != $1.count ? $0.count > $1.count : $0.name < $1.name }
        let myRank = (speakers.firstIndex { $0.key == "__self__" }).map { $0 + 1 } ?? 0

        return ConversationHighlight(
            id: chat.id,
            name: chat.displayName,
            isGroup: !chat.isPrivateChat,
            memberCount: chat.isPrivateChat ? 2 : max(chat.memberCount, speakers.count),
            messageCount: conv.count,
            sentByMe: conv.sent,
            receivedCount: conv.count - conv.sent,
            activeDays: conv.days.count,
            firstDate: sortedDays.first.map { dayString(yearStart, offset: $0, calendar: calendar) },
            lastDate: sortedDays.last.map { dayString(yearStart, offset: $0, calendar: calendar) },
            peakMonth: peak + 1,
            peakMonthCount: conv.monthly[peak],
            monthly: conv.monthly,
            myRank: chat.isPrivateChat ? 0 : myRank,
            topSpeakers: chat.isPrivateChat ? [] : speakers.prefix(5).map { LabelCount(label: $0.name, count: $0.count) },
            keywords: keywords.prefix(8).map { corpus.spell($0.term) },
            conversations: conversations,
            conversationsStartedByMe: startedByMe,
            myReplySeconds: median(myReplies),
            theirReplySeconds: median(theirReplies),
            quarters: quarters,
            summary: overall,
            summarySource: source
        )
    }

    /// The lines of a quarter that carry the most keyword weight (≈1,400 characters, so a slice fits a small model context).
    static func excerpt(_ messages: [AnalyzedMessage], keywords: [WeightedTerm], budget: Int = 1400) -> [String] {
        let weights = Dictionary(keywords.map { ($0.term, $0.weight) }, uniquingKeysWith: max)
        var localCounts: [String: Int] = [:]
        for m in messages { for t in Set(m.tokens) { localCounts[t, default: 0] += 1 } }
        let scored = messages.map { m -> (AnalyzedMessage, Double) in
            let score = Set(m.tokens).reduce(0.0) { acc, t in acc + (weights[t] ?? 0) * 50 + Double(min(localCounts[t] ?? 0, 6)) * 0.2 }
            let lengthFactor = m.text.count < 4 ? 0.1 : 1.0
            return (m, score * lengthFactor / sqrt(Double(max(m.text.count, 8))))
        }
        var chosen: [AnalyzedMessage] = []
        var used = 0
        for (m, _) in scored.sorted(by: { $0.1 > $1.1 }) {
            let length = min(m.text.count, 70) + 10
            if used + length > budget { continue }
            chosen.append(m)
            used += length
        }
        return chosen.sorted { $0.timestamp < $1.timestamp }.map { m in
            let date = Date(timeIntervalSince1970: TimeInterval(m.timestamp))
            return "\(monthDayFormatter.string(from: date)) \(m.senderName)：\(truncate(m.text, 70))"
        }
    }

    // MARK: - Findings

    /// Plain, checkable findings. Each one only appears when the data makes it worth saying.
    static func makeObservations(
        totals: AnnualTotals,
        daily: [Int],
        yearStart: Date,
        calendar: Calendar,
        latestNight: MessageMoment?,
        contacts: [ConversationHighlight],
        groups: [ConversationHighlight]
    ) -> [String] {
        var lines: [String] = []

        // Weekends vs weekdays, up to the last day with messages.
        if let last = daily.lastIndex(where: { $0 > 0 }) {
            var weekendSum = 0, weekendDays = 0, weekdaySum = 0, weekdayDays = 0
            for i in 0...last {
                let date = calendar.date(byAdding: .day, value: i, to: yearStart) ?? yearStart
                if calendar.isDateInWeekend(date) { weekendSum += daily[i]; weekendDays += 1 } else { weekdaySum += daily[i]; weekdayDays += 1 }
            }
            if weekendDays > 4, weekdayDays > 4 {
                let we = Double(weekendSum) / Double(weekendDays), wd = Double(weekdaySum) / Double(weekdayDays)
                let change = (we - wd) / max(wd, 1)
                if abs(change) >= 0.15 {
                    lines.append("周末平均每天 \(Int(we.rounded())) 条消息，工作日 \(Int(wd.rounded())) 条，周末\(change > 0 ? "多" : "少") \(Int((abs(change) * 100).rounded()))%。")
                }
            }
        }

        if let top = contacts.first, top.conversations >= 5 {
            lines.append("和「\(top.name)」的 \(n(top.conversations)) 次聊天里，有 \(n(top.conversationsStartedByMe)) 次是你先开口。")
        }

        // The most lopsided reply speed among top contacts.
        let replyPairs = contacts.compactMap { c -> (ConversationHighlight, Int, Int)? in
            guard let mine = c.myReplySeconds, let theirs = c.theirReplySeconds else { return nil }
            return (c, mine, theirs)
        }
        if let pick = replyPairs.max(by: { ratio($0.1, $0.2) < ratio($1.1, $1.2) }), ratio(pick.1, pick.2) >= 2 {
            let (c, mine, theirs) = pick
            lines.append(mine > theirs
                ? "「\(c.name)」的消息，你一般 \(duration(mine)) 后回；你的消息，对方 \(duration(theirs)) 就回了。"
                : "「\(c.name)」的消息你 \(duration(mine)) 就回；你的消息，对方通常要 \(duration(theirs))。")
        }

        // The biggest change between the first and second half of the year.
        let halves = (contacts + groups).filter { $0.messageCount >= 40 }.map { c -> (ConversationHighlight, Double) in
            let h1 = c.monthly[0..<6].reduce(0, +), h2 = c.monthly[6..<12].reduce(0, +)
            return (c, Double(h2 - h1) / Double(max(h1, 1)))
        }
        if let change = halves.max(by: { abs($0.1) < abs($1.1) }), abs(change.1) >= 0.4 {
            let (c, delta) = change
            let percent = Int((abs(delta) * 100).rounded())
            lines.append(c.isGroup
                ? "「\(c.name)」下半年的消息比上半年\(delta > 0 ? "多" : "少")了 \(percent)%。"
                : "下半年你和「\(c.name)」的消息比上半年\(delta > 0 ? "多" : "少")了 \(percent)%。")
        }

        if totals.lateNightSent > 0, let night = latestNight {
            lines.append("你有 \(n(totals.lateNightSent)) 条消息发在凌晨 0 点到 5 点，最晚一次是 \(monthDay(night.date)) \(night.time)，在「\(night.conversation)」。")
        }

        if let quiet = groups.filter({ $0.messageCount >= 100 && Double($0.sentByMe) / Double($0.messageCount) < 0.03 }).max(by: { $0.messageCount < $1.messageCount }) {
            lines.append("「\(quiet.name)」全年 \(n(quiet.messageCount)) 条消息，你只发了 \(n(quiet.sentByMe)) 条。")
        }

        return Array(lines.prefix(5))
    }

    static func ratio(_ a: Int, _ b: Int) -> Double {
        Double(max(a, b)) / Double(max(1, min(a, b)))
    }

    static func duration(_ seconds: Int) -> String {
        if seconds < 60 { return "不到 1 分钟" }
        if seconds < 3600 { return "\(seconds / 60) 分钟" }
        let hours = Double(seconds) / 3600
        return hours < 10 ? String(format: "%.1f 小时", hours) : "\(Int(hours.rounded())) 小时"
    }

    static func median(_ values: [Int64]) -> Int? {
        guard values.count >= 3 else { return nil }
        let sorted = values.sorted()
        return Int(sorted[sorted.count / 2])
    }

    static func n(_ value: Int) -> String {
        value.formatted(.number.locale(Locale(identifier: "zh_CN")))
    }

    static func monthDay(_ date: String) -> String {
        let parts = date.split(separator: "-").compactMap { Int($0) }
        return parts.count == 3 ? "\(parts[1]) 月 \(parts[2]) 日" : date
    }

    // MARK: - Helpers

    struct ConversationStats {
        let chat: GroupChat
        var count = 0
        var sent = 0
        var monthly = Array(repeating: 0, count: 12)
        var days = Set<Int>()
        var speakers: [String: (String, Int)] = [:]
        var terms: [String: Int] = [:]

        init(chat: GroupChat) { self.chat = chat }
    }

    /// Maps parser labels to report categories; nil for messages that should not count (system notices, recalls).
    static func normalizedTypeLabel(_ label: String) -> String? {
        switch label {
        case "文本", "引用回复": return "文字"
        case "系统消息", "撤回提示": return nil
        case "图片", "语音", "视频", "表情", "链接", "文件", "红包", "转账", "位置", "名片", "小程序", "合并转发": return label
        default: return "其他"
        }
    }

    /// Text that represents what was actually said (typed text, replies, titles of shared links).
    static func analysableText(of msg: ChatMessage) -> String? {
        switch msg.messageTypeLabel {
        case "文本", "引用回复":
            let text = msg.content.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, !text.hasPrefix("<") else { return nil }
            return truncate(text, 300)
        case "链接":
            guard let title = msg.link?.title, !title.isEmpty else { return nil }
            return truncate(title, 120)
        default:
            return nil
        }
    }

    static func longestStreak(_ series: [Int]) -> (start: Int, length: Int) {
        var best = (start: 0, length: 0)
        var currentStart = 0
        var current = 0
        for (i, v) in series.enumerated() {
            if v > 0 {
                if current == 0 { currentStart = i }
                current += 1
                if current > best.length { best = (currentStart, current) }
            } else {
                current = 0
            }
        }
        return best
    }

    static func ownerName(reader: WeChatDatabaseReader) -> String {
        guard let wxid = reader.selfWxid, let contact = reader.contactsByWxid[wxid] else { return "我" }
        let nick = contact.nickName.trimmingCharacters(in: .whitespacesAndNewlines)
        return nick.isEmpty ? contact.displayName : nick
    }

    static func moment(from msg: ChatMessage, conversation: String) -> MessageMoment {
        let date = Date(timeIntervalSince1970: TimeInterval(msg.timestamp))
        let text: String
        switch msg.messageTypeLabel {
        case "文本", "引用回复": text = truncate(msg.content.replacingOccurrences(of: "\n", with: " "), 60)
        default: text = "[\(msg.messageTypeLabel)]"
        }
        return MessageMoment(
            date: dayFormatter.string(from: date),
            time: timeFormatter.string(from: date),
            conversation: conversation,
            sender: msg.sender.isSelf ? "我" : msg.sender.displayName,
            text: text
        )
    }

    static func momentFrom(analyzed msg: AnalyzedMessage, conversation: String) -> MessageMoment {
        let date = Date(timeIntervalSince1970: TimeInterval(msg.timestamp))
        return MessageMoment(
            date: dayFormatter.string(from: date),
            time: timeFormatter.string(from: date),
            conversation: conversation,
            sender: msg.senderName,
            text: truncate(msg.text, 80)
        )
    }

    static func dayString(_ yearStart: Date, offset: Int, calendar: Calendar) -> String {
        dayFormatter.string(from: calendar.date(byAdding: .day, value: offset, to: yearStart) ?? yearStart)
    }

    static func truncate(_ text: String, _ limit: Int) -> String {
        text.count > limit ? String(text.prefix(limit - 1)) + "…" : text
    }

    static let dayFormatter: DateFormatter = makeFormatter("yyyy-MM-dd")
    static let timeFormatter: DateFormatter = makeFormatter("HH:mm")
    static let monthDayFormatter: DateFormatter = makeFormatter("MM-dd")

    private static func makeFormatter(_ format: String) -> DateFormatter {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.timeZone = TimeZone.current
        f.dateFormat = format
        return f
    }
}

public enum AnnualReportError: LocalizedError, Sendable {
    case invalidYear(Int)
    case noMessages(Int)

    public var errorDescription: String? {
        switch self {
        case .invalidYear(let y): return "无效的年份：\(y)"
        case .noMessages(let y): return "\(y) 年没有找到任何聊天消息"
        }
    }
}
