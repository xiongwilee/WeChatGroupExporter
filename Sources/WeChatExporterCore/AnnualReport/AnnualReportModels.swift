import Foundation

// MARK: - Annual Report Options

public struct AnnualReportOptions: Sendable {
    public var year: Int
    public var includePrivateChats: Bool
    public var includeGroups: Bool
    /// How many top private chats / groups get a detailed section.
    public var topContactCount: Int
    public var topGroupCount: Int
    /// Use Apple's on-device language model (macOS 26+, Apple Intelligence) for content summaries when available.
    public var useOnDeviceAI: Bool
    public var excludedConversationIDs: Set<String>

    public init(
        year: Int,
        includePrivateChats: Bool = true,
        includeGroups: Bool = true,
        topContactCount: Int = 6,
        topGroupCount: Int = 6,
        useOnDeviceAI: Bool = true,
        excludedConversationIDs: Set<String> = []
    ) {
        self.year = year
        self.includePrivateChats = includePrivateChats
        self.includeGroups = includeGroups
        self.topContactCount = topContactCount
        self.topGroupCount = topGroupCount
        self.useOnDeviceAI = useOnDeviceAI
        self.excludedConversationIDs = excludedConversationIDs
    }
}

// MARK: - Annual Report Data (embedded as JSON into the generated web page)

public struct LabelCount: Codable, Hashable, Sendable {
    public let label: String
    public let count: Int

    public init(label: String, count: Int) {
        self.label = label
        self.count = count
    }
}

public struct WeightedTerm: Codable, Hashable, Sendable {
    public let term: String
    public let weight: Double
    public let count: Int

    public init(term: String, weight: Double, count: Int) {
        self.term = term
        self.weight = weight
        self.count = count
    }
}

public struct MessageMoment: Codable, Hashable, Sendable {
    /// `yyyy-MM-dd`
    public let date: String
    /// `HH:mm`
    public let time: String
    public let conversation: String
    public let sender: String
    public let text: String

    public init(date: String, time: String, conversation: String, sender: String, text: String) {
        self.date = date
        self.time = time
        self.conversation = conversation
        self.sender = sender
        self.text = text
    }
}

public struct BusiestDay: Codable, Hashable, Sendable {
    public let date: String
    public let count: Int
    public let topConversation: String
    public let topConversationCount: Int
}

public struct AnnualTotals: Codable, Hashable, Sendable {
    public var totalMessages: Int = 0
    public var sentMessages: Int = 0
    public var receivedMessages: Int = 0
    public var textCharsSent: Int = 0
    public var activeDays: Int = 0
    public var activeConversations: Int = 0
    public var activePrivateChats: Int = 0
    public var activeGroups: Int = 0
    public var longestStreakDays: Int = 0
    public var longestStreakStart: String?
    public var longestStreakEnd: String?
    public var imagesSent: Int = 0
    public var voicesSent: Int = 0
    public var stickersSent: Int = 0
    public var linksShared: Int = 0
    public var filesShared: Int = 0
    public var redPackets: Int = 0
    public var transfers: Int = 0
    /// Messages I sent between 00:00 and 04:59.
    public var lateNightSent: Int = 0
}

public enum SummarySource: String, Codable, Sendable {
    /// Summarised by Apple's on-device language model from message excerpts.
    case onDeviceAI = "ai"
    /// Built only from keywords and verbatim quotes (no generation).
    case extractive = "extract"
}

/// What one conversation was about during one quarter.
public struct QuarterTopic: Codable, Hashable, Sendable {
    /// "1–3 月"
    public let label: String
    public let messageCount: Int
    /// Distinctive words of this quarter.
    public let keywords: [String]
    /// One verbatim message that best represents the quarter.
    public let quote: MessageMoment?
    /// One sentence from the on-device model, when it was used.
    public var summary: String?
}

public struct ConversationHighlight: Codable, Hashable, Sendable, Identifiable {
    public let id: String
    public let name: String
    public let isGroup: Bool
    public let memberCount: Int
    public let messageCount: Int
    public let sentByMe: Int
    public let receivedCount: Int
    public let activeDays: Int
    public let firstDate: String?
    public let lastDate: String?
    /// 1...12
    public let peakMonth: Int
    public let peakMonthCount: Int
    public let monthly: [Int]
    /// Groups only: my rank among speakers (1 = most messages), 0 if I never spoke.
    public let myRank: Int
    public let topSpeakers: [LabelCount]
    public let keywords: [String]
    /// A conversation starts after two hours of silence.
    public let conversations: Int
    public let conversationsStartedByMe: Int
    /// Private chats only: median seconds before I answer them, and before they answer me.
    public let myReplySeconds: Int?
    public let theirReplySeconds: Int?
    public let quarters: [QuarterTopic]
    /// Year-level points from the on-device model (empty when it was not used).
    public var summary: [String]
    public var summarySource: SummarySource
}

public struct AnnualReport: Codable, Sendable {
    public let year: Int
    public let generatedAt: String
    public let ownerName: String
    public let summaryEngine: String
    public let includesPrivateChats: Bool
    public let includesGroups: Bool

    public let totals: AnnualTotals
    /// 12 values: all messages per month.
    public let monthly: [Int]
    /// 12 values: messages I sent per month.
    public let monthlySent: [Int]
    /// 24 values: messages I sent per hour of day (falls back to all messages when I sent none).
    public let hourly: [Int]
    /// 7 values, Monday first.
    public let weekday: [Int]
    /// One value per day of the year, starting at January 1st.
    public let daily: [Int]
    public let typeBreakdown: [LabelCount]
    public let busiestDay: BusiestDay?
    public let latestNight: MessageMoment?
    public let firstMessage: MessageMoment?
    public let topContacts: [ConversationHighlight]
    public let topGroups: [ConversationHighlight]
    public let keywords: [WeightedTerm]
    public let emojis: [LabelCount]
    /// Plain findings computed from the data, most notable first.
    public let observations: [String]
}
