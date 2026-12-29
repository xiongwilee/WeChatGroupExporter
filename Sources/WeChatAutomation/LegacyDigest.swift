import Foundation

/// The settings file of the old "邮件提醒" (`digest.json`). Only read, to carry its rules over.
struct LegacyDigestConfig: Codable {
    var source: DigestSource?
    var smtp: SMTPSettings
    var rules: [LegacyDigestRule]
    var backgroundEnabled: Bool
}

struct LegacyDigestRule: Codable {
    var id: UUID
    var name: String
    var enabled: Bool
    var includeGroups: Bool
    var includePrivateChats: Bool
    var conversationFilter: [String]
    var keywords: [String]
    var senders: [String]
    var excludeSelf: Bool
    var schedule: DigestSchedule
    var recipients: [String]
    var createdAt: Date
    var lastRunAt: Date?
    var checkedUntil: Int64?
    var lastResult: String?

    /// Same id for the rule and its one action, so migrating twice gives the same result.
    var migrated: AutomationRule {
        AutomationRule(
            id: id, name: name, enabled: enabled, createdAt: createdAt, activeSince: createdAt,
            scope: ChatScope(mode: .all, includeGroups: includeGroups, includePrivateChats: includePrivateChats, nameContains: conversationFilter),
            keywords: keywords, senders: senders, excludeSelf: excludeSelf,
            actions: [RuleAction(id: id, kind: .email, recipients: recipients, schedule: schedule)]
        )
    }
}
