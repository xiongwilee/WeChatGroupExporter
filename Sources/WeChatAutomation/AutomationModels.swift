import Foundation

/// A chat picked by its WeChat id. The name is only for display; two groups may share one.
public struct ChatRef: Codable, Hashable, Identifiable, Sendable {
    public var id: String
    public var name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }

    public var isGroup: Bool { id.hasSuffix("@chatroom") || id.hasSuffix("@im.chatroom") }
}

public struct ChatScope: Codable, Hashable, Sendable {
    public enum Mode: String, Codable, Sendable {
        case selected
        /// Every chat of the chosen kinds. Only allowed for rules that just send email.
        case all
    }

    public var mode: Mode
    public var chats: [ChatRef]
    public var includeGroups: Bool
    public var includePrivateChats: Bool
    /// Carried over from the old email reminders, which picked chats by name.
    public var nameContains: [String]

    public init(mode: Mode = .selected, chats: [ChatRef] = [], includeGroups: Bool = true, includePrivateChats: Bool = false, nameContains: [String] = []) {
        self.mode = mode
        self.chats = chats
        self.includeGroups = includeGroups
        self.includePrivateChats = includePrivateChats
        self.nameContains = nameContains
    }
}

public struct RuleAction: Codable, Hashable, Identifiable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case email
        /// Hand the message to a service. Nothing it returns is ever posted to WeChat.
        case service
        /// Ask a service for an answer and reply in the group the question came from.
        case ask
        /// Hand the message to an app on the person's own phone, for one of the uses that app offers.
        case app

        /// Goes to someone else's program: only for groups picked one by one, never for my own messages.
        public var isService: Bool { self == .service || self == .ask }
    }

    public var id: UUID
    public var kind: Kind
    // Email
    public var recipients: [String]
    /// nil sends as soon as a message matches; otherwise matches are collected into one mail.
    public var schedule: DigestSchedule?
    // Service and ask
    public var serviceID: UUID?
    public var includeText: Bool
    public var includeSender: Bool
    /// Ask only. Takes effect per group, and only in groups that passed the delivery check.
    public var autoReply: Bool
    /// Service only: links, files and other messages that are not typed text, and what a message quotes.
    /// Absent, and therefore off, in rules from before 1.1.2, so they never start sending more than was agreed to.
    var everything: Bool?
    public var sendsEverything: Bool {
        get { everything ?? false }
        set { everything = newValue }
    }

    // App
    public var appID: String?
    public var useID: String?
    /// By the id of the option in `AppUse`.
    public var options: [String: String]?

    public static func app(_ app: ConnectableApp, use: String) -> RuleAction {
        var action = RuleAction(kind: .app)
        action.appID = app.id
        action.useID = use
        return action
    }

    public init(id: UUID = UUID(), kind: Kind, recipients: [String] = [], schedule: DigestSchedule? = nil, serviceID: UUID? = nil,
                includeText: Bool = true, includeSender: Bool = false, autoReply: Bool = false) {
        self.id = id
        self.kind = kind
        self.recipients = recipients
        self.schedule = schedule
        self.serviceID = serviceID
        self.includeText = includeText
        self.includeSender = includeSender
        self.autoReply = autoReply
        everything = kind == .service ? true : nil
    }
}

public struct AutomationRule: Codable, Hashable, Identifiable, Sendable {
    public var id: UUID
    public var name: String
    public var enabled: Bool
    public var createdAt: Date
    /// Messages older than this never trigger the rule. Moves forward when the rule is enabled or watches other chats.
    public var activeSince: Date
    public var scope: ChatScope
    public var keywords: [String]
    public var excludeKeywords: [String]
    public var senders: [String]
    public var excludeSelf: Bool
    public var onlyMentionsMe: Bool
    public var actions: [RuleAction]

    public init(id: UUID = UUID(), name: String, enabled: Bool = false, createdAt: Date = Date(), activeSince: Date = Date(),
                scope: ChatScope = ChatScope(), keywords: [String] = [], excludeKeywords: [String] = [], senders: [String] = [],
                excludeSelf: Bool = true, onlyMentionsMe: Bool = false, actions: [RuleAction] = []) {
        self.id = id
        self.name = name
        self.enabled = enabled
        self.createdAt = createdAt
        self.activeSince = activeSince
        self.scope = scope
        self.keywords = keywords
        self.excludeKeywords = excludeKeywords
        self.senders = senders
        self.excludeSelf = excludeSelf
        self.onlyMentionsMe = onlyMentionsMe
        self.actions = actions
    }

    /// Equal apart from whether and since when it runs.
    func hasSameSettings(as other: AutomationRule) -> Bool {
        var copy = other
        copy.enabled = enabled
        copy.activeSince = activeSince
        copy.createdAt = createdAt
        return self == copy
    }

    public var scopeSummary: String {
        switch scope.mode {
        case .selected:
            if scope.chats.isEmpty { return "未选择聊天" }
            return scope.chats.prefix(2).map(\.name).joined(separator: "、") + (scope.chats.count > 2 ? " 等 \(scope.chats.count) 个" : "")
        case .all:
            let kind: String
            switch (scope.includeGroups, scope.includePrivateChats) {
            case (true, true): kind = "聊天"
            case (true, false): kind = "群聊"
            case (false, true): kind = "私聊"
            case (false, false): return "未选择聊天"
            }
            return scope.nameContains.isEmpty ? "所有\(kind)" : "名称含「\(scope.nameContains.joined(separator: "、"))」的\(kind)"
        }
    }

    public var conditionSummary: String {
        var parts: [String] = []
        if onlyMentionsMe { parts.append("@ 我的") }
        if !senders.isEmpty { parts.append("「\(senders.joined(separator: "、"))」发的") }
        if !keywords.isEmpty { parts.append("含「\(keywords.joined(separator: "、"))」的") }
        var text = parts.isEmpty ? "所有消息" : parts.joined() + "消息"
        if !excludeKeywords.isEmpty { text += "（排除「\(excludeKeywords.joined(separator: "、"))」）" }
        return text
    }
}

public struct ExternalService: Codable, Hashable, Identifiable, Sendable {
    public enum Purpose: String, Codable, CaseIterable, Sendable {
        case receive
        case answer

        public var label: String { self == .receive ? "接收消息" : "提供回答" }
    }

    public var id: UUID
    public var name: String
    public var url: String
    public var purpose: Purpose

    public init(id: UUID = UUID(), name: String, url: String, purpose: Purpose) {
        self.id = id
        self.name = name
        self.url = url
        self.purpose = purpose
    }

    /// HTTPS anywhere, plain HTTP only on this Mac.
    public static func urlProblem(_ string: String) -> String? {
        guard let parts = URLComponents(string: string.trimmingCharacters(in: .whitespaces)), let scheme = parts.scheme?.lowercased(),
              let host = parts.host?.lowercased(), !host.isEmpty, ["http", "https"].contains(scheme) else {
            return "请填写完整地址，例如 https://example.com/events"
        }
        if parts.user != nil || parts.password != nil { return "地址里不能包含账号或密码" }
        let local = ["127.0.0.1", "localhost", "::1", "[::1]"].contains(host)
        if scheme == "http" && !local { return "远程地址必须用 https，只有本机地址可以用 http" }
        return nil
    }
}

public struct AutomationConfig: Codable, Hashable, Sendable {
    public var version = 1
    public var source: DigestSource?
    public var smtp: SMTPSettings
    public var services: [ExternalService]
    public var rules: [AutomationRule]
    public var paused: Bool
    public var backgroundEnabled: Bool
    /// Edits that are not saved yet, by the id of their rule. Never executed. (Optional: absent in older files.)
    var drafts: [AutomationRule]?
    /// Days that records and the messages in them are kept.
    var recordDays: Int?
    /// Apps on the phone. (Optional: absent in files from before 1.2.)
    var apps: [AppConnection]?

    public var connections: [AppConnection] {
        get { apps ?? [] }
        set { apps = newValue.isEmpty ? nil : newValue }
    }

    public func connection(_ appID: String?) -> AppConnection? { connections.first { $0.id == appID } }

    /// The use an action refers to, as the connected app declares it or, before connecting, as expected.
    public func use(of action: RuleAction) -> AppUse? {
        let uses = connection(action.appID)?.profile.uses ?? ConnectableApp.all.first { $0.id == action.appID }?.expected
        return uses?.first { $0.id == action.useID }
    }

    public func appName(_ action: RuleAction) -> String {
        connection(action.appID)?.profile.name ?? ConnectableApp.all.first { $0.id == action.appID }?.name ?? "手机上的应用"
    }

    /// "北北熊成长 · 成长记（小满）"
    public func appTarget(_ action: RuleAction) -> String {
        let picked = (use(of: action)?.options ?? []).filter(\.isChoice).compactMap { o in o.choices?.first { $0.id == action.options?[o.id] }?.name }
        return "\(appName(action)) · \(use(of: action)?.title ?? "")" + (picked.isEmpty ? "" : "（\(picked.joined(separator: "、"))）")
    }

    /// Fills in what leaves no choice, for example the only child.
    public func withDefaults(_ action: RuleAction) -> RuleAction {
        var action = action
        for o in use(of: action)?.options ?? [] where o.isChoice && action.options?[o.id] == nil {
            if let choices = o.choices, choices.count == 1 { action.options = (action.options ?? [:]).merging([o.id: choices[0].id]) { $1 } }
        }
        return action
    }

    public static let recordDayChoices = [1, 7, 30, 90]
    public var keepsRecordsForDays: Int {
        get { max(1, recordDays ?? 7) }
        set { recordDays = newValue }
    }

    public init(source: DigestSource? = nil, smtp: SMTPSettings = SMTPSettings(), services: [ExternalService] = [],
                rules: [AutomationRule] = [], paused: Bool = false, backgroundEnabled: Bool = false) {
        self.source = source
        self.smtp = smtp
        self.services = services
        self.rules = rules
        self.paused = paused
        self.backgroundEnabled = backgroundEnabled
    }

    // MARK: Drafts

    /// The rule as being edited: its draft if there is one, otherwise the saved version.
    public func editing(_ id: UUID) -> AutomationRule? { drafts?.first { $0.id == id } ?? rules.first { $0.id == id } }

    public func hasDraft(_ id: UUID) -> Bool { drafts?.contains { $0.id == id } ?? false }

    /// Keeps an edit without taking it over. An edit that ends up where it started is no draft.
    public mutating func setDraft(_ draft: AutomationRule) {
        discardDraft(draft.id)
        guard let rule = rules.first(where: { $0.id == draft.id }), !draft.hasSameSettings(as: rule) else { return }
        drafts = (drafts ?? []) + [draft]
    }

    public mutating func discardDraft(_ id: UUID) {
        drafts?.removeAll { $0.id == id }
        if drafts?.isEmpty ?? false { drafts = nil }
    }

    /// There are changes to keep. A running rule cannot be saved into a state in which it would not run.
    public func canSave(_ id: UUID) -> Bool {
        guard hasDraft(id), let rule = rules.first(where: { $0.id == id }), let edited = editing(id) else { return false }
        return !rule.enabled || problems(of: edited).isEmpty
    }

    /// Takes over the edited version. Whether the rule runs does not change.
    public mutating func save(_ id: UUID, now: Date = Date()) {
        guard canSave(id), let i = rules.firstIndex(where: { $0.id == id }), var next = editing(id) else { return }
        // A rule that watches other chats only counts messages from now on.
        next.activeSince = rules[i].scope != next.scope ? now : rules[i].activeSince
        next.enabled = rules[i].enabled
        rules[i] = next
        discardDraft(id)
    }

    public func canEnable(_ id: UUID) -> Bool {
        guard let rule = rules.first(where: { $0.id == id }), let edited = editing(id) else { return false }
        return !rule.enabled && problems(of: edited).isEmpty
    }

    /// Switches the rule on, for messages from now on. Changes that are still open are saved first.
    public mutating func enable(_ id: UUID, now: Date = Date()) {
        guard canEnable(id) else { return }
        save(id, now: now)
        guard let i = rules.firstIndex(where: { $0.id == id }) else { return }
        rules[i].activeSince = now
        rules[i].enabled = true
    }

    /// Switches the rule off. Changes that are still open stay.
    public mutating func stop(_ id: UUID) {
        if let i = rules.firstIndex(where: { $0.id == id }) { rules[i].enabled = false }
    }

    public mutating func deleteRule(_ id: UUID) {
        rules.removeAll { $0.id == id }
        discardDraft(id)
    }

    public func service(_ id: UUID?) -> ExternalService? { services.first { $0.id == id } }

    /// Why a rule cannot run yet. A rule with problems is never executed.
    public func problems(of rule: AutomationRule) -> [String] {
        var out: [String] = []
        switch rule.scope.mode {
        case .selected: if rule.scope.chats.isEmpty { out.append("选择至少一个聊天") }
        case .all: if !rule.scope.includeGroups && !rule.scope.includePrivateChats { out.append("选择群聊或私聊") }
        }
        if rule.actions.isEmpty { out.append("添加至少一个动作") }

        for action in rule.actions {
            switch action.kind {
            case .email:
                if action.recipients.isEmpty { out.append("填写收件邮箱") }
                for r in action.recipients where !SMTPClient.isValidAddress(r) { out.append("收件邮箱不正确：\(r)") }
                if !smtp.isConfigured { out.append("在设置里填写发件邮箱") }
            case .service, .ask:
                let purpose: ExternalService.Purpose = action.kind == .ask ? .answer : .receive
                if let service = service(action.serviceID), service.purpose == purpose {
                    if ExternalService.urlProblem(service.url) != nil { out.append("服务「\(service.name)」的地址不正确") }
                } else {
                    out.append(action.kind == .ask ? "选择提供回答的服务" : "选择接收消息的服务")
                }
                if rule.scope.mode == .all || rule.scope.chats.contains(where: { !$0.isGroup }) {
                    out.append(action.kind == .ask ? "自动回答要逐个选择群聊" : "发给服务要逐个选择群聊")
                }
            case .app: break
            }
        }
        for action in rule.actions where action.kind == .app {
            if let connection = connection(action.appID) {
                if connection.gone { out.append("重新连接「\(connection.profile.name)」") }
                if let use = use(of: action) {
                    for o in use.options ?? [] where o.isChoice && !(o.choices ?? []).contains(where: { $0.id == action.options?[o.id] }) { out.append("选择\(o.title)") }
                } else {
                    out.append("把手机上的「\(connection.profile.name)」更新到支持这个用途的版本")
                }
            } else {
                out.append("连接手机上的「\(appName(action))」")
            }
            if rule.scope.mode == .all { out.append("逐个选择聊天") }
        }
        let asks = rule.actions.filter { $0.kind == .ask }
        if !asks.isEmpty {
            if !rule.onlyMentionsMe { out.append("自动回答只能用于 @ 我的消息") }
            if asks.count > 1 { out.append("一条规则只能有一个自动回答") }
            let mine = Set(rule.scope.chats.map(\.id))
            for other in rules where other.id != rule.id && other.enabled && other.actions.contains(where: { $0.kind == .ask }) {
                if let shared = other.scope.chats.first(where: { mine.contains($0.id) }) {
                    out.append("「\(shared.name)」已经由规则「\(other.name)」自动回答")
                }
            }
        }
        var seen = Set<String>()
        return out.filter { seen.insert($0).inserted }
    }

    public var runnableRules: [AutomationRule] { rules.filter { $0.enabled && problems(of: $0).isEmpty } }
}
