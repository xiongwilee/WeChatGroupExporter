import Foundation
import NaturalLanguage

/// Local, deterministic text analysis for chat messages: Chinese/English word segmentation,
/// stop-word filtering, TF-IDF keywords, emoji counting and representative-message selection.
public enum ChatTextAnalyzer {
    /// Common Chinese function words and chat filler that carry no topic.
    static let stopWords: Set<String> = [
        "我们", "你们", "他们", "她们", "它们", "咱们", "大家", "自己", "别人", "人家",
        "这个", "那个", "这些", "那些", "这样", "那样", "这么", "那么", "这里", "那里", "这边", "那边", "哪里", "哪个",
        "什么", "怎么", "怎么样", "为什么", "为啥", "多少", "是不是", "有没有", "要不要", "能不能", "可不可以",
        "就是", "还是", "但是", "可是", "不过", "而且", "或者", "因为", "所以", "如果", "虽然", "然后", "然而", "于是",
        "已经", "现在", "刚才", "刚刚", "马上", "一直", "一下", "一起", "一点", "一些", "一个", "一样", "一般", "一定",
        "可以", "可能", "应该", "需要", "必须", "能够", "没有", "不是", "不会", "不要", "不能", "不用", "没事", "没关系",
        "知道", "觉得", "感觉", "认为", "看看", "看到", "听说", "以为", "希望", "其实", "真的", "确实", "当然", "还有",
        "时候", "今天", "明天", "昨天", "后天", "今年", "明年", "去年", "最近", "以后", "之前", "之后", "现在", "晚上", "早上", "下午", "上午", "中午",
        "哈哈", "哈哈哈", "哈哈哈哈", "呵呵", "嘿嘿", "嘻嘻", "嗯嗯", "好的", "好吧", "好滴", "好哒", "收到", "谢谢", "感谢", "辛苦", "辛苦了",
        "比较", "非常", "特别", "有点", "有些", "稍微", "这种", "那种", "东西", "事情", "地方", "的话", "起来", "出来", "下来", "过来", "过去",
        "我的", "你的", "他的", "她的", "我们的", "就好", "就行", "可以的", "没问题", "对的", "是的", "不错", "好像", "估计",
        "ok", "okay", "the", "and", "you", "for", "that", "this", "with", "are", "have", "but", "not", "was", "just",
        "http", "https", "www", "com", "html", "name", "yes", "lol",
        // Generic chat verbs, adjectives and nouns that say nothing about the topic.
        "回去", "回来", "出去", "进去", "上去", "下去", "欢迎", "负责", "继续", "遇到", "准备", "安排", "开始", "结束", "完成",
        "喜欢", "打算", "记得", "注意", "帮忙", "处理", "解决", "发现", "了解", "讨论", "确认", "同步", "联系", "参加", "支持",
        "发送", "发给", "回复", "告诉", "说话", "试试", "想想", "等等", "怎么办", "好看", "好吃", "好用", "厉害", "漂亮",
        "开心", "高兴", "麻烦", "抱歉", "不好意思", "加油", "早点", "晚点", "有空", "没空", "一点点", "最好", "终于", "刚好", "正好",
        "顺便", "直接", "肯定", "大概", "差不多", "部分", "问题", "情况", "方面", "时间", "结论", "地点", "事儿", "消息", "信息",
        "内容", "有人", "朋友", "兄弟", "我家", "你家", "他家", "这次", "那次", "上次", "下次", "这周", "下周", "上周", "周末",
        "周一", "周二", "周三", "周四", "周五", "周六", "周日", "星期", "月底", "月初", "年底", "年初", "今晚", "今早", "明早",
        "明晚", "昨晚", "小时", "分钟", "天天", "每天", "半天", "一共", "最后", "第一", "一次", "两次", "不少", "很多", "好多",
        "恭喜", "舒服", "合适", "兴趣", "推荐", "看下", "看一下", "说一下", "一声", "一趟", "回头", "到时候", "时间点", "那天", "这天",
        "以内", "以上", "以下", "其他", "其它", "判断", "睡觉", "可以了", "没有了", "知道了", "好了", "行了", "算了", "对了", "来了", "走了", "到了", "收到了", "怎么了", "为什么呢"
    ]

    private static let numeralChars = Set("0123456789一二三四五六七八九十百千万亿两几半零")
    private static let unitChars = Set("个月天日号点分秒年次周岁时期遍件条张位名层元块斤")

    /// "九月", "十二分", "3号", "两次": numbers with an optional unit carry no topic.
    static func isNumericPhrase(_ token: String) -> Bool {
        let chars = Array(token)
        guard let first = chars.first, numeralChars.contains(first) else { return false }
        return chars.allSatisfy { numeralChars.contains($0) || unitChars.contains($0) }
    }

    /// Splits text into topic-bearing words (lower-cased for Latin), dropping stop words, numbers and punctuation.
    public static func tokenize(_ text: String) -> [String] {
        tokenizeWithDisplay(text).map(\.key)
    }

    /// Like `tokenize`, keeping each token's original spelling (e.g. key "csv", display "CSV").
    static func tokenizeWithDisplay(_ text: String) -> [(key: String, display: String)] {
        let cleaned = stripWeChatEmoji(text)
        guard !cleaned.isEmpty else { return [] }
        // NLTagger segments Chinese more accurately than NLTokenizer (e.g. "去|川西" rather than "去川|西").
        let tagger = NLTagger(tagSchemes: [.tokenType])
        tagger.string = cleaned
        tagger.setLanguage(.simplifiedChinese, range: cleaned.startIndex..<cleaned.endIndex)
        var tokens: [(key: String, display: String)] = []
        tagger.enumerateTags(in: cleaned.startIndex..<cleaned.endIndex, unit: .word, scheme: .tokenType,
                             options: [.omitWhitespace, .omitPunctuation, .omitOther]) { _, range in
            let raw = String(cleaned[range]).trimmingCharacters(in: .whitespacesAndNewlines)
            if let token = normalizeToken(raw) {
                tokens.append((token, raw))
            }
            return true
        }
        return tokens
    }

    static func normalizeToken(_ raw: String) -> String? {
        guard !raw.isEmpty else { return nil }
        let hasCJK = raw.unicodeScalars.contains { isCJK($0) }
        let token: String
        if hasCJK {
            guard raw.count >= 2, raw.count <= 8 else { return nil }
            // Drop tokens made of one repeated character (哈哈哈, 嗯嗯) and pure filler.
            if Set(raw).count == 1 { return nil }
            token = raw
        } else {
            let lowered = raw.lowercased()
            guard lowered.count >= 3, lowered.count <= 24 else { return nil }
            guard lowered.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "." || $0 == "+" }) else { return nil }
            guard let first = lowered.unicodeScalars.first, CharacterSet.letters.contains(first) else { return nil }
            token = lowered
        }
        if stopWords.contains(token) || isNumericPhrase(token) { return nil }
        if token.allSatisfy({ $0.isNumber || $0.isPunctuation }) { return nil }
        return token
    }

    static func isCJK(_ scalar: Unicode.Scalar) -> Bool {
        (0x4E00...0x9FFF).contains(scalar.value) || (0x3400...0x4DBF).contains(scalar.value)
    }

    // MARK: - Emoji

    private static let weChatEmojiRegex = try! NSRegularExpression(pattern: "\\[[\\u4e00-\\u9fa5A-Za-z]{1,5}\\]")

    /// WeChat text emoji such as `[破涕为笑]` plus Unicode emoji found in the text.
    public static func emojis(in text: String) -> [String] {
        var found: [String] = []
        let ns = text as NSString
        for match in weChatEmojiRegex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            found.append(ns.substring(with: match.range))
        }
        for ch in text where isEmojiCharacter(ch) {
            found.append(String(ch))
        }
        return found
    }

    static func isEmojiCharacter(_ ch: Character) -> Bool {
        guard let first = ch.unicodeScalars.first else { return false }
        if first.properties.isEmojiPresentation { return true }
        return first.properties.isEmoji && ch.unicodeScalars.count > 1 && first.value > 0x238C
    }

    static func stripWeChatEmoji(_ text: String) -> String {
        let ns = text as NSString
        return weChatEmojiRegex.stringByReplacingMatches(in: text, range: NSRange(location: 0, length: ns.length), withTemplate: " ")
    }

    // MARK: - TF-IDF

    /// Ranks the terms of one document against a corpus of documents (one term-count map per conversation).
    public static func tfidf(
        termCounts: [String: Int],
        documentFrequency: [String: Int],
        documentCount: Int,
        limit: Int,
        minCount: Int = 2
    ) -> [WeightedTerm] {
        let total = max(1, termCounts.values.reduce(0, +))
        let n = Double(max(1, documentCount))
        var scored: [WeightedTerm] = []
        for (term, count) in termCounts where count >= minCount {
            let df = Double(documentFrequency[term] ?? 1)
            let idf = log((n + 1) / (df + 0.5)) + 1
            let tf = Double(count) / Double(total)
            // Favour longer, more specific words slightly.
            let lengthBoost = 1 + min(0.6, Double(max(0, term.count - 2)) * 0.15)
            scored.append(WeightedTerm(term: term, weight: tf * idf * lengthBoost, count: count))
        }
        scored.sort { $0.weight != $1.weight ? $0.weight > $1.weight : $0.term < $1.term }
        return dedupeOverlapping(Array(scored.prefix(limit * 2)), limit: limit)
    }

    /// Drops a term when a longer kept term already contains it (e.g. "解密" vs "解密引擎").
    static func dedupeOverlapping(_ terms: [WeightedTerm], limit: Int) -> [WeightedTerm] {
        var kept: [WeightedTerm] = []
        for term in terms {
            if kept.contains(where: { $0.term.contains(term.term) || term.term.contains($0.term) }) { continue }
            kept.append(term)
            if kept.count >= limit { break }
        }
        return kept
    }

    // MARK: - Representative Messages

    /// Picks verbatim messages that best cover the conversation's keywords, spread across different months.
    static func representativeMessages(
        _ candidates: [AnalyzedMessage],
        keywords: [WeightedTerm],
        limit: Int
    ) -> [AnalyzedMessage] {
        guard !candidates.isEmpty, !keywords.isEmpty else { return [] }
        let weights = Dictionary(keywords.map { ($0.term, $0.weight) }, uniquingKeysWith: max)
        var scored: [(AnalyzedMessage, Double)] = []
        for msg in candidates {
            let length = msg.text.count
            guard length >= 6, length <= 90 else { continue }
            let hits = Set(msg.tokens).compactMap { weights[$0] }
            guard hits.count >= 1 else { continue }
            let score = hits.reduce(0, +) * Double(hits.count) / sqrt(Double(length))
            scored.append((msg, score))
        }
        scored.sort { $0.1 > $1.1 }

        var picked: [AnalyzedMessage] = []
        var usedMonths = Set<Int>()
        var usedTerms = Set<String>()
        for (msg, _) in scored {
            if usedMonths.contains(msg.month) { continue }
            let terms = Set(msg.tokens).filter { weights[$0] != nil }
            if !terms.isEmpty && terms.isSubset(of: usedTerms) { continue }
            picked.append(msg)
            usedMonths.insert(msg.month)
            usedTerms.formUnion(terms)
            if picked.count >= limit { break }
        }
        if picked.count < limit {
            for (msg, _) in scored where !picked.contains(where: { $0.id == msg.id }) {
                picked.append(msg)
                if picked.count >= limit { break }
            }
        }
        return picked.sorted { $0.timestamp < $1.timestamp }
    }
}

/// A text message reduced to what the annual report needs.
struct AnalyzedMessage: Sendable {
    let id: String
    let timestamp: Int64
    let month: Int
    let senderName: String
    let isSelf: Bool
    let text: String
    let tokens: [String]
}
