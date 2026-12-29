import CryptoKit
import Foundation
import WeChatExporterCore

public enum AutomationError: LocalizedError, Sendable {
    case noSource, missingKeys, missingPassword, ruleNotRunnable(String), busy

    public var errorDescription: String? {
        switch self {
        case .noSource: return "还没有连接微信数据"
        case .missingKeys: return "钥匙串里没有微信数据库密钥，请在设置里重新连接微信数据"
        case .missingPassword: return "还没有保存发件邮箱的授权码"
        case .ruleNotRunnable(let why): return why
        case .busy: return "正在处理，请稍后再试"
        }
    }
}

public struct AutomationStatus: Sendable, Equatable {
    public enum Phase: Sendable, Equatable {
        /// No enabled rule, nothing to do.
        case idle
        case preparing
        case watching
        case paused
        case problem(String)
    }

    public var phase: Phase = .idle
    public var lastCheck: Date?

    public init() {}
}

/// Everything the engine touches outside this module, replaceable in tests.
public struct AutomationEnvironment: Sendable {
    public var sendMail: @Sendable (MailMessage, SMTPSettings, String) throws -> Void
    public var smtpPassword: @Sendable (SMTPSettings) -> String?
    public var keyBundle: @Sendable () -> WeChatKeyBundle?
    public var signingKey: @Sendable (UUID) -> String?
    public var services: ServiceClient
    public var replies: any ReplySending
    public var appLinks = AppLinkClient()
    public var appSecret: @Sendable (AppConnection) -> AppLinkSecret? = { AutomationKeychain.appSecret(for: $0.linkID) }
    /// How long to look for a sent reply in the message database.
    public var confirmAttempts = 20
    public var confirmInterval: TimeInterval = 1
    /// At least this long between two replies in the same group.
    public var replyInterval: TimeInterval = 10

    public init(
        sendMail: @escaping @Sendable (MailMessage, SMTPSettings, String) throws -> Void = { try SMTPClient.send($0, settings: $1, password: $2) },
        smtpPassword: @escaping @Sendable (SMTPSettings) -> String? = { AutomationKeychain.smtpPassword(for: $0.username) },
        keyBundle: @escaping @Sendable () -> WeChatKeyBundle? = { AutomationKeychain.keyBundle() },
        signingKey: @escaping @Sendable (UUID) -> String? = { AutomationKeychain.signingKey(for: $0) },
        services: ServiceClient = ServiceClient(),
        replies: any ReplySending = WeChatReplySender()
    ) {
        self.sendMail = sendMail
        self.smtpPassword = smtpPassword
        self.keyBundle = keyBundle
        self.signingKey = signingKey
        self.services = services
        self.replies = replies
    }
}

/// Reads new messages, records what matched, then carries out the actions.
///
/// Matching and the reading position are saved in one transaction before anything is sent, so a crash neither
/// loses nor repeats a message. Each action then succeeds or fails on its own.
public actor AutomationEngine {
    static let retryDelays: [TimeInterval] = [10, 60, 300]
    /// Automatic replies older than this are pointless and may confuse.
    static let autoReplyLifetime: TimeInterval = 120

    private let store: AutomationStore
    private let env: AutomationEnvironment
    private let db: AutomationDatabase
    private let queue = DispatchSerialQueue(label: "automation.engine", qos: .utility)
    /// Decrypting blocks for a while, so the actor has its own thread instead of borrowing a shared one.
    public nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    private struct Session {
        let key: String
        let source: DigestSource
        let mirror: DatabaseMirror?
        let demoFolder: URL?
        var reader: WeChatDatabaseReader?
        var chats: [GroupChat] = []
        var chatsLoadedAt = Date.distantPast
        var positions: [String: [String: Int64]] = [:]
    }

    private var session: Session?
    private var inFlight: [String: Task<Void, Never>] = [:]
    private var replyTask: Task<Void, Never>?
    private var lastReplyAt: [String: Date] = [:]
    private var lastAppSync = Date.distantPast
    private var lastPurge = Date.distantPast
    private var purgedForDays = 0
    private var ticking = false
    public private(set) var status = AutomationStatus()
    private let onChange: (@Sendable (AutomationStatus) -> Void)?

    public init(store: AutomationStore, environment: AutomationEnvironment = AutomationEnvironment(), onChange: (@Sendable (AutomationStatus) -> Void)? = nil) throws {
        self.store = store
        self.env = environment
        self.onChange = onChange
        db = try store.openDatabase()
        try? FileManager.default.removeItem(at: store.liveURL)
        try db.recoverInterrupted(now: Date())
    }

    // MARK: One round

    public func tick(now: Date = Date()) async {
        guard !ticking else { return }
        ticking = true
        defer { ticking = false }
        do {
            let config = try store.loadConfig()
            if now.timeIntervalSince(lastPurge) > 600 || purgedForDays != config.keepsRecordsForDays {
                try db.purge(now: now, keepDays: config.keepsRecordsForDays)
                lastPurge = now
                purgedForDays = config.keepsRecordsForDays
            }
            if config.paused {
                syncApps(config: config, now: now)
                return report(.paused)
            }
            let rules = config.runnableRules
            guard !rules.isEmpty else {
                closeSession()
                syncApps(config: config, now: now)
                return report(.idle)
            }
            let due = try rules.flatMap { rule in
                try rule.actions.filter { action in
                    guard let schedule = action.schedule, action.kind == .email else { return false }
                    return schedule.isDue(lastRun: try db.lastRun(actionID: action.id).lastRunAt ?? rule.activeSince, now: now)
                }.map { (rule, $0) }
            }
            let live = rules.filter { $0.actions.contains { $0.kind != .email || $0.schedule == nil } }
            if !live.isEmpty || !due.isEmpty {
                try openSession(config, reloadChats: !due.isEmpty)
                try ingest(rules: live, config: config, now: now)
                for (rule, action) in due { await runScheduled(rule: rule, action: action, config: config, now: now) }
            }
            dispatch(config: config, now: now)
            syncApps(config: config, now: now)
            report(.watching, checked: now)
        } catch {
            report(.problem(error.localizedDescription))
        }
    }

    /// Waits for everything started so far, for one-shot runs and tests.
    public func drain() async {
        while let task = inFlight.values.first ?? replyTask { await task.value }
    }

    public func stop() async {
        await drain()
        closeSession()
    }

    private func report(_ phase: AutomationStatus.Phase, checked: Date? = nil) {
        status.phase = phase
        if let checked { status.lastCheck = checked }
        onChange?(status)
    }

    // MARK: Reading WeChat

    private func closeSession() {
        if let folder = session?.demoFolder { try? FileManager.default.removeItem(at: folder) }
        session = nil
    }

    private func openSession(_ config: AutomationConfig, reloadChats: Bool = false) throws {
        guard let source = config.source else { throw AutomationError.noSource }
        if session?.source != source {
            closeSession()
            report(.preparing)
            let key = String(Self.hash("\(source.kind.rawValue)|\(source.path ?? "")").prefix(16))
            let live = store.liveURL.appendingPathComponent(UUID().uuidString, isDirectory: true)
            switch source.kind {
            case .decryptedDirectory:
                session = Session(key: key, source: source, mirror: nil, demoFolder: nil)
            case .account:
                guard let path = source.path else { throw AutomationError.noSource }
                guard let keys = env.keyBundle() else { throw AutomationError.missingKeys }
                session = Session(key: key, source: source, mirror: try DatabaseMirror(sourceURL: URL(fileURLWithPath: path), mirrorURL: live, keyBundle: keys), demoFolder: nil)
            case .demo:
                let folder = store.liveURL.appendingPathComponent("demo", isDirectory: true)
                try FileManager.default.createDirectory(at: store.liveURL, withIntermediateDirectories: true)
                let demo = try DemoDatasetBuilder.createEncryptedDemoDataset(at: folder, includeAnnualSample: true)
                session = Session(key: key, source: source, mirror: try DatabaseMirror(sourceURL: demo.encryptedStorageURL, mirrorURL: live, keyBundle: demo.keyBundle), demoFolder: folder)
            }
        }
        try refreshSession(reloadChats: reloadChats)
    }

    /// `reloadChats` is needed where the time of each chat's last message matters, not just which chats exist.
    private func refreshSession(reloadChats: Bool = false) throws {
        guard var s = session else { throw AutomationError.noSource }
        var rebuild = s.reader == nil
        if let mirror = s.mirror {
            do {
                let refresh = try mirror.refresh()
                // New shards and changed contacts need a new reader; new messages do not.
                rebuild = rebuild || refresh.changed.contains { !$0.lowercased().contains("message_") || s.positions["\u{0}shards"]?[$0] == nil }
                var known = s.positions["\u{0}shards"] ?? [:]
                for path in refresh.changed { known[path] = 1 }
                s.positions["\u{0}shards"] = known
            } catch {
                // The working copy may be half updated; start over from a clean one next time.
                if !(error is DatabaseMirror.MirrorError) { closeSession() }
                throw error
            }
        }
        if rebuild {
            let root = try s.mirror?.mirrorURL ?? URL(fileURLWithPath: s.source.path ?? { throw AutomationError.noSource }())
            let reader = try WeChatDatabaseReader(decryptedDirectoryURL: root)
            switch s.source.kind {
            case .account, .decryptedDirectory:
                let path = URL(fileURLWithPath: s.source.path ?? "")
                reader.identifySelf(accountFolderName: path.lastPathComponent == "db_storage" ? path.deletingLastPathComponent().lastPathComponent : path.lastPathComponent)
            case .demo:
                reader.identifySelf(accountFolderName: "wxid_me_0001")
            }
            s.reader = reader
        }
        if rebuild || reloadChats || Date().timeIntervalSince(s.chatsLoadedAt) > 600, let reader = s.reader {
            s.chats = try reader.loadGroupChats() + reader.loadPrivateChats()
            s.chatsLoadedAt = Date()
        }
        session = s
    }

    private func ingest(rules: [AutomationRule], config: AutomationConfig, now: Date) throws {
        guard let session, let reader = session.reader else { return }
        var cursors = try db.cursors(source: session.key)
        var watched: [String: (chat: GroupChat, rules: [AutomationRule])] = [:]
        for rule in rules {
            for chat in MessageMatcher.conversations(in: session.chats, rule: rule) {
                watched[chat.id, default: (chat, [])].rules.append(rule)
            }
        }
        // A chat nobody watches loses its position, so watching it again later does not replay the gap.
        for chat in cursors.keys where watched[chat] == nil {
            try db.forgetCursors(source: session.key, chat: chat)
            cursors[chat] = nil
        }
        let latest = try reader.latestLocalIDs(forChats: Array(watched.keys))
        let oldest = Int64(now.timeIntervalSince1970 - AutomationDatabase.deliveryLifetime)

        for (chatID, entry) in watched {
            let positions = latest[chatID] ?? [:]
            let known = cursors[chatID]
            if known == positions { continue }
            // Positions going backwards mean WeChat rebuilt its database.
            let rebuilt = known?.contains { (positions[$0.key] ?? 0) < $0.value } ?? false
            let messages: [ChatMessage]
            if let known, !rebuilt {
                messages = try reader.loadMessages(for: entry.chat, afterLocalIDs: known)
            } else {
                let since = max(oldest, Int64(entry.rules.map(\.activeSince).min()?.timeIntervalSince1970 ?? 0))
                messages = try reader.loadMessages(for: entry.chat, startDate: Date(timeIntervalSince1970: TimeInterval(since)), includeSystemMessages: false)
            }
            try db.transaction {
                for message in messages where message.timestamp >= oldest {
                    try record(message, chat: entry.chat, rules: entry.rules, config: config, session: session, reader: reader, now: now)
                }
                try db.setCursors(source: session.key, chat: chatID, positions)
            }
        }
    }

    private func record(_ message: ChatMessage, chat: GroupChat, rules: [AutomationRule], config: AutomationConfig, session: Session, reader: WeChatDatabaseReader, now: Date) throws {
        let me = reader.selfWxid
        let mention = MessageMatcher.mention(of: message, selfWxid: me)
        let myNames = me.map { id -> [String] in
            let member = chat.members.first { $0.wxid == id }
            let contact = reader.contactsByWxid[id]
            return [member?.groupNickname, member?.nickName, contact?.nickName, contact?.alias].compactMap { $0 }
        } ?? []
        let text = MessageMatcher.displayText(of: message)
        // Looks like a mention but WeChat's metadata does not say so: never answer, but leave a trace.
        let doubtful = mention == .unknown && message.messageType == 1 && myNames.contains { !$0.isEmpty && text.contains("@" + $0) }

        var planned: [(AutomationRule, RuleAction, Delivery.State, String?)] = []
        let question = MessageMatcher.question(in: text, myNames: myNames)
        for rule in rules where message.timestamp >= Int64(rule.activeSince.timeIntervalSince1970) {
            let matched = MessageMatcher.matches(message, rule: rule, mention: mention)
            for action in rule.actions {
                switch action.kind {
                case .email:
                    if matched, action.schedule == nil { planned.append((rule, action, .pending, nil)) }
                case .service:
                    if matched, !message.sender.isSelf, action.sendsEverything || MessageMatcher.isText(message) { planned.append((rule, action, .pending, nil)) }
                case .app:
                    if matched, config.use(of: action)?.kinds.contains(MessageMatcher.kind(of: message)) ?? false { planned.append((rule, action, .pending, nil)) }
                case .ask:
                    guard !message.sender.isSelf, message.messageType == 1 else { continue }
                    if matched {
                        planned.append((rule, action, question == nil ? .skipped : .pending, question == nil ? "没有识别出问题内容，没有回答" : nil))
                    } else if doubtful, MessageMatcher.matches(message, rule: rule, mention: .yes) {
                        planned.append((rule, action, .skipped, "无法确认是否真的 @ 了你，没有回答"))
                    }
                }
            }
        }
        guard !planned.isEmpty else { return }

        let key = message.serverID > 0 ? "s\(message.serverID)" : "l\(message.shardName)/\(message.localID)"
        let event = AutomationEvent(
            id: "evt_" + Self.hash("\(session.key)|\(chat.id)|\(key)").prefix(20), sourceKey: session.key, chatID: chat.id, chatName: chat.displayName,
            messageKey: key, senderID: message.sender.wxid, senderName: message.sender.displayName, text: text, question: question, mention: mention, occurredAt: message.timestamp,
            kind: MessageMatcher.kind(of: message), body: MessageMatcher.bodyText(of: message), url: message.link?.url, quote: MessageMatcher.quoteText(of: message)
        )
        guard try db.insertEvent(event, now: now) else { return }
        for (rule, action, state, note) in planned {
            let target = Self.target(of: action, config: config)
            try db.insertDelivery(id: Self.deliveryID(event.id, action), eventID: event.id, rule: rule, action: action, targetName: target.name,
                                  fingerprint: target.fingerprint, state: state, note: note, now: now)
        }
    }

    private static func deliveryID(_ eventID: String, _ action: RuleAction) -> String {
        "dlv_" + hash("\(eventID)|\(action.id.uuidString)").prefix(20)
    }

    private static func target(of action: RuleAction, config: AutomationConfig) -> (name: String, fingerprint: String) {
        switch action.kind {
        case .email:
            return (action.recipients.joined(separator: "、"), hash(action.recipients.sorted().joined(separator: ",")))
        case .app:
            // Another child is another recipient; the same child after connecting again, or another nickname, is not.
            let picked = (config.use(of: action)?.options ?? []).filter(\.isChoice).map { "\($0.id)=\(action.options?[$0.id] ?? "")" }
            return (config.appTarget(action), hash(([action.appID ?? "", action.useID ?? ""] + picked.sorted()).joined(separator: "|")))
        case .service, .ask:
            let service = config.service(action.serviceID)
            return (service?.name ?? "", hash("\(service?.id.uuidString ?? "")|\(service?.url ?? "")"))
        }
    }

    static func hash(_ s: String) -> String {
        SHA256.hash(data: Data(s.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Scheduled mail

    /// Collects and sends a scheduled mail right now, whatever its time.
    public func runNow(ruleID: UUID, now: Date = Date()) async throws -> String {
        guard !ticking else { throw AutomationError.busy }
        ticking = true
        defer { ticking = false }
        let config = try store.loadConfig()
        guard let rule = config.rules.first(where: { $0.id == ruleID }) else { throw AutomationError.ruleNotRunnable("规则已被删除") }
        if let problem = config.problems(of: rule).first { throw AutomationError.ruleNotRunnable(problem) }
        try openSession(config, reloadChats: true)
        var results: [String] = []
        for action in rule.actions where action.kind == .email && action.schedule != nil {
            results.append(await runScheduled(rule: rule, action: action, config: config, now: now))
        }
        return results.joined(separator: "；")
    }

    @discardableResult
    private func runScheduled(rule: AutomationRule, action: RuleAction, config: AutomationConfig, now: Date) async -> String {
        guard let schedule = action.schedule, let session, let reader = session.reader else { return "" }
        var run = (try? db.lastRun(actionID: action.id)) ?? ActionRun()
        let to = Int64(now.timeIntervalSince1970)
        // The first mail looks back one period, or to when the rule was switched on if its turn came late.
        let from = run.checkedUntil ?? Int64(min(now.addingTimeInterval(-schedule.period), rule.activeSince).timeIntervalSince1970)
        run.lastRunAt = now
        let id = "mail_" + Self.hash("\(action.id.uuidString)|\(to)").prefix(20)
        let target = Self.target(of: action, config: config)
        var content: String?
        func log(_ state: Delivery.State, _ note: String) {
            try? db.insertDelivery(id: id, eventID: nil, rule: rule, action: action, targetName: target.name, fingerprint: target.fingerprint, state: state, note: note, now: now)
            if let content { try? db.recordContent(content, id: id, for: [id], now: now) }
        }
        do {
            let sections = try MessageMatcher.collect(reader: reader, chats: session.chats, rule: rule, from: from, to: to)
            let count = sections.reduce(0) { $0 + $1.lines.count }
            if count == 0 {
                run.checkedUntil = to
                run.result = "没有新的匹配消息"
            } else {
                let message = MailComposer.compose(rule: rule, action: action, sections: sections, settings: config.smtp, from: from, to: to)
                content = message.record
                do {
                    try await mail(message, config: config)
                    run.result = "已发送 \(count) 条"
                    log(.succeeded, "汇总了 \(count) 条消息")
                } catch let error as SMTPError {
                    guard case .unconfirmed = error else { throw error }
                    run.result = error.localizedDescription
                    log(.uncertain, error.localizedDescription)
                }
                run.checkedUntil = to
            }
        } catch {
            // Keep checkedUntil so the next run still covers these messages.
            run.result = "失败：\(error.localizedDescription)"
            log(.failed, error.localizedDescription + "。下次汇总会补上")
        }
        try? db.setRun(actionID: action.id, run)
        return run.result ?? ""
    }

    private func mail(_ message: MailMessage, config: AutomationConfig) async throws {
        guard let password = env.smtpPassword(config.smtp), !password.isEmpty else { throw AutomationError.missingPassword }
        let send = env.sendMail, smtp = config.smtp
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos: .utility).async { c.resume(with: Result { try send(message, smtp, password) }) }
        }
    }

    // MARK: Carrying out actions

    private func dispatch(config: AutomationConfig, now: Date) {
        let pending = ((try? db.deliveries(states: [.pending], limit: 500)) ?? []).reversed()
            // Dates lose a fraction of a microsecond in the database.
            .filter { $0.nextAt.timeIntervalSince(now) < 0.01 && inFlight[$0.id] == nil }
        var mails: [UUID: [Delivery]] = [:], toApps: [UUID: [Delivery]] = [:]
        for delivery in pending {
            guard let (rule, action) = current(delivery, config: config) else { continue }
            if delivery.kind == .email {
                mails[action.id, default: []].append(delivery)
            } else if delivery.kind == .app {
                toApps[action.id, default: []].append(delivery)
            } else {
                start(delivery.id) { await self.callService(delivery, rule: rule, action: action, config: config) }
            }
        }
        // Messages that matched together go out as one mail.
        for group in mails.values {
            guard let first = group.first, let (rule, action) = current(first, config: config) else { continue }
            start(first.id) { await self.sendMail(group, rule: rule, action: action, config: config) }
        }
        for group in toApps.values {
            for chunk in stride(from: 0, to: group.count, by: AppLinkClient.batch).map({ Array(group[$0..<min($0 + AppLinkClient.batch, group.count)]) }) {
                guard let (_, action) = current(chunk[0], config: config) else { continue }
                start(chunk[0].id) { await self.sendToApp(chunk, action: action, config: config) }
            }
        }
        startReplies()
    }

    private func start(_ id: String, _ work: @escaping @Sendable () async -> Void) {
        inFlight[id] = Task {
            await work()
            self.finished(id)
        }
    }

    private func finished(_ id: String) {
        inFlight[id] = nil
        onChange?(status)
    }

    /// The rule and action as configured now. Anything switched off or pointed elsewhere since is dropped, not redirected.
    private func current(_ delivery: Delivery, config: AutomationConfig) -> (AutomationRule, RuleAction)? {
        var reason: String?
        if let rule = config.runnableRules.first(where: { $0.id == delivery.ruleID }) {
            if let action = rule.actions.first(where: { $0.id == delivery.actionID }) {
                if Self.target(of: action, config: config).fingerprint != delivery.fingerprint {
                    reason = "接收方已更改，旧消息不再发送"
                } else if rule.scope.mode == .selected, let chat = delivery.chatID, !rule.scope.chats.contains(where: { $0.id == chat }) {
                    reason = "这个聊天已移出规则"
                } else {
                    return (rule, action)
                }
            } else { reason = "动作已删除" }
        } else { reason = "规则已停用" }
        _ = try? db.move(delivery.id, from: [.pending, .approved], to: .skipped, note: reason)
        return nil
    }

    private func sendMail(_ group: [Delivery], rule: AutomationRule, action: RuleAction, config: AutomationConfig) async {
        let claimed = group.filter { (try? db.move($0.id, from: [.pending], to: .running, attempts: $0.attempts + 1)) ?? false }
        guard !claimed.isEmpty else { return }
        var sections: [MailSection] = []
        for (chatID, items) in Dictionary(grouping: claimed, by: { $0.chatID ?? "" }) {
            sections.append(MailSection(chatID: chatID, chatName: items[0].chatName ?? "", isGroup: ChatRef(id: chatID, name: "").isGroup, lines: items.map {
                MailLine(timestamp: Int64($0.occurredAt?.timeIntervalSince1970 ?? 0), sender: $0.senderName ?? "", text: $0.text ?? "")
            }))
        }
        let times = claimed.compactMap { $0.occurredAt.map { Int64($0.timeIntervalSince1970) } }
        let message = MailComposer.compose(rule: rule, action: action, sections: sections, settings: config.smtp, from: times.min() ?? 0, to: times.max() ?? 0)
        try? db.recordContent(message.record, id: "mail_\(UUID().uuidString)", for: claimed.map(\.id), now: Date())
        do {
            try await mail(message, config: config)
            for d in claimed { _ = try? db.move(d.id, from: [.running], to: .succeeded) }
        } catch SMTPError.unconfirmed(let why) {
            for d in claimed { _ = try? db.move(d.id, from: [.running], to: .uncertain, note: SMTPError.unconfirmed(why).localizedDescription) }
        } catch {
            for d in claimed { retryLater(d, attempts: d.attempts + 1, reason: error.localizedDescription, after: nil) }
        }
    }

    private func retryLater(_ delivery: Delivery, attempts: Int, reason: String, after: TimeInterval?) {
        if attempts <= Self.retryDelays.count {
            let delay = max(Self.retryDelays[attempts - 1], after ?? 0)
            _ = try? db.move(delivery.id, from: [.running], to: .pending, note: "\(reason)，将自动重试", nextAt: Date().addingTimeInterval(delay))
        } else {
            _ = try? db.move(delivery.id, from: [.running], to: .failed, note: "\(reason)，已重试 \(Self.retryDelays.count) 次")
        }
    }

    // MARK: Apps on the phone

    private func sendToApp(_ group: [Delivery], action: RuleAction, config: AutomationConfig) async {
        guard let connection = config.connection(action.appID) else { return }
        var items: [(id: String, plain: Data)] = [], claimed: [Delivery] = []
        for d in group {
            guard let eventID = d.eventID, let event = try? db.event(eventID), event.text != nil, let plain = try? AppLinkClient.item(event: event, action: action),
                  (try? db.move(d.id, from: [.pending], to: .running, attempts: d.attempts + 1)) == true else { continue }
            var sent = "\(event.chatName) · \(event.senderName) · \(MailComposer.stamp(event.occurredAt))\n\(String((event.body ?? event.text ?? "").prefix(AppLinkClient.maxText)))"
            if let quote = event.quote, !quote.isEmpty { sent += "\n引用：\(quote)" }
            try? db.recordContent(sent, id: d.id, for: [d.id], now: Date())
            items.append((d.id, plain))
            claimed.append(d)
        }
        guard !items.isEmpty else { return }
        do {
            guard let secret = env.appSecret(connection) else { throw AppLinkError.gone }
            try await env.appLinks.post(items, connection, secret)
            for d in claimed { _ = try? db.move(d.id, from: [.running], to: .succeeded) }
        } catch AppLinkError.gone {
            try? db.setAppStatus(link: connection.linkID, profile: nil, gone: true)
            for d in claimed { _ = try? db.move(d.id, from: [.running], to: .failed, note: "手机已断开连接，请重新连接后重试") }
        } catch {
            // The mailbox or the network is down: worth waiting for, until the message is a day old.
            for d in claimed {
                let delay = Self.retryDelays.indices.contains(d.attempts) ? Self.retryDelays[d.attempts] : 900
                _ = try? db.move(d.id, from: [.running], to: .pending, note: "\(error.localizedDescription)，将自动重试", nextAt: Date().addingTimeInterval(delay))
            }
        }
    }

    /// Picks up what the phone made of the messages, and what it offers now.
    private func syncApps(config: AutomationConfig, now: Date) {
        let connected = config.connections.filter { !$0.gone }
        guard !connected.isEmpty, inFlight["app-sync"] == nil else { return }
        let waiting = (try? db.waitsForApp()) ?? false
        guard now.timeIntervalSince(lastAppSync) >= (waiting ? 60 : 600) else { return }
        lastAppSync = now
        start("app-sync") { for c in connected { await self.sync(c) } }
    }

    /// Also when the person is looking at the settings and does not want to wait.
    public func syncAppsNow() async {
        guard let config = try? store.loadConfig() else { return }
        for c in config.connections where !c.gone { await sync(c) }
        onChange?(status)
    }

    private func sync(_ c: AppConnection) async {
        guard let secret = env.appSecret(c) else { return }
        do {
            if let profile = try await env.appLinks.profile(c, secret) { try db.setAppStatus(link: c.linkID, profile: profile, gone: false) }
            for _ in 0..<20 {
                let receipts = try await env.appLinks.receipts(c, secret)
                guard !receipts.isEmpty else { return }
                for r in receipts {
                    let text = String(r.text.prefix(200))
                    // A crash between posting and noting it down leaves the delivery behind its receipt.
                    try db.move(r.id, from: [.succeeded, .pending, .running], to: r.result == "failed" ? .failed : .succeeded, note: r.result == "failed" ? text : nil, reply: r.result == "failed" ? nil : text)
                }
                try await env.appLinks.acknowledge(receipts.map(\.id), c, secret)
            }
        } catch AppLinkError.gone {
            try? db.setAppStatus(link: c.linkID, profile: nil, gone: true)
        } catch {
            // Next time.
        }
    }

    private func callService(_ delivery: Delivery, rule: AutomationRule, action: RuleAction, config: AutomationConfig) async {
        guard let service = config.service(action.serviceID), let eventID = delivery.eventID, let event = try? db.event(eventID), event.text != nil else { return }
        if action.kind == .ask, action.autoReply, Date().timeIntervalSince1970 - TimeInterval(event.occurredAt) > Self.autoReplyLifetime,
           await repliesAutomatically(chatID: event.chatID, action: action) {
            _ = try? db.move(delivery.id, from: [.pending], to: .skipped, note: "提问已超过 2 分钟，没有回答")
            return
        }
        guard let key = env.signingKey(service.id) else {
            _ = try? db.move(delivery.id, from: [.pending], to: .failed, note: "服务「\(service.name)」缺少签名密钥，请在设置里重新添加")
            return
        }
        guard let body = try? ServiceClient.body(event: event, action: action, key: key) else { return }
        let attempts = delivery.attempts + 1
        guard (try? db.move(delivery.id, from: [.pending], to: .running, attempts: attempts)) == true else { return }
        try? db.recordContent(ServiceClient.readable(body), id: delivery.id, for: [delivery.id], now: Date())
        let outcome = await env.services.send(service: service, key: key, deliveryID: delivery.id, eventID: event.id, body: body, now: Date())
        switch outcome {
        case .ok:
            _ = try? db.move(delivery.id, from: [.running], to: .succeeded)
        case .noAnswer:
            _ = try? db.move(delivery.id, from: [.running], to: .succeeded, note: "服务选择不回答")
        case .failed(let why):
            _ = try? db.move(delivery.id, from: [.running], to: .failed, note: why)
        case .retry(let why, let after):
            if action.kind == .ask {
                // A late answer is worse than none.
                _ = try? db.move(delivery.id, from: [.running], to: .failed, note: why)
            } else {
                retryLater(delivery, attempts: attempts, reason: why, after: after)
            }
        case .answer(let text):
            let auto = await repliesAutomatically(chatID: event.chatID, action: action)
            _ = try? db.move(delivery.id, from: [.running], to: auto ? .approved : .awaiting, reply: text, auto: auto)
            if auto { startReplies() }
        }
    }

    private func repliesAutomatically(chatID: String, action: RuleAction) async -> Bool {
        guard action.autoReply else { return false }
        let client = await env.replies.clientVersion()
        return ((try? db.passedChecks(chatID: chatID, client: client)) ?? 0) >= AutomationDatabase.requiredChecks
    }

    // MARK: Replies

    /// Sends the answer the person confirmed.
    public func confirmReply(_ deliveryID: String) throws {
        guard try db.move(deliveryID, from: [.awaiting], to: .approved, auto: false) else { return }
        startReplies()
    }

    private func startReplies() {
        guard replyTask == nil else { return }
        replyTask = Task {
            while await self.sendNextReply() {}
            self.repliesFinished()
        }
    }

    private func repliesFinished() {
        replyTask = nil
        onChange?(status)
    }

    /// One reply at a time. Returns false when nothing is left.
    private func sendNextReply() async -> Bool {
        guard let delivery = (try? db.deliveries(states: [.approved]))?.last, let chatID = delivery.chatID, let text = delivery.reply else { return false }
        if let last = lastReplyAt[chatID] {
            let wait = env.replyInterval - Date().timeIntervalSince(last)
            if wait > 0 { try? await Task.sleep(for: .seconds(wait)) }
        }
        /// Nothing went out: leave it to the person.
        func handBack(_ why: String) -> Bool { (try? db.move(delivery.id, from: [.approved, .sending], to: .awaiting, note: "没有发送：\(why)")) ?? false }

        // Settings are read again here because pausing must win over anything already queued.
        guard let config = try? store.loadConfig() else { return handBack("读取设置失败") }
        if config.paused { return handBack("已暂停") }
        guard current(delivery, config: config) != nil else { return (try? db.delivery(delivery.id))??.state != .approved }
        if delivery.autoApproved, Date().timeIntervalSince(delivery.occurredAt ?? .distantPast) > Self.autoReplyLifetime {
            return (try? db.move(delivery.id, from: [.approved], to: .skipped, note: "提问已超过 2 分钟，没有自动发送")) ?? false
        }
        if let obstacle = await env.replies.obstacle() { return handBack(obstacle) }

        let baseline: [String: Int64]
        let name: String
        do {
            try openSession(config)
            guard let session, let reader = session.reader, let chat = session.chats.first(where: { $0.id == chatID }) else { return handBack("找不到这个群") }
            guard reader.selfWxid != nil else { return handBack("无法确认当前登录的是哪个账号") }
            name = chat.displayName
            guard session.chats.filter({ GuardedReply.titleMatches($0.displayName, name) || GuardedReply.titleMatches(name, $0.displayName) }).count == 1 else {
                return handBack("有其他聊天和「\(name)」同名，无法区分，请给群设置不同的备注")
            }
            baseline = try reader.latestLocalIDs(forChats: [chatID])[chatID] ?? [:]
        } catch { return handBack(error.localizedDescription) }

        guard (try? db.move(delivery.id, from: [.approved], to: .sending)) == true else { return false }
        let sentAt = Date()
        let result = await env.replies.send(text, to: ReplyTarget(chatID: chatID, chatName: name, anchorText: delivery.text ?? ""))
        lastReplyAt[chatID] = Date()
        switch result {
        case .notSent(let why):
            return handBack(why)
        case .handedOver, .unknown:
            await verify(delivery, text: text, chatID: chatID, baseline: baseline, sentAt: sentAt)
        }
        return true
    }

    /// The message database records the group by id, so it proves where the reply really went.
    private func verify(_ delivery: Delivery, text: String, chatID: String, baseline: [String: Int64], sentAt: Date) async {
        let wanted = GuardedReply.normalize(text)
        for _ in 0..<env.confirmAttempts {
            try? await Task.sleep(for: .seconds(env.confirmInterval))
            guard (try? refreshSession()) != nil, let session, let reader = session.reader, let chat = session.chats.first(where: { $0.id == chatID }) else { continue }
            let new = (try? reader.loadMessages(for: chat, afterLocalIDs: baseline)) ?? []
            if new.contains(where: { $0.sender.isSelf && GuardedReply.normalize($0.content) == wanted }) {
                _ = try? db.move(delivery.id, from: [.sending], to: .succeeded, note: "已在原群确认")
                try? db.recordCheckPassed(chatID: chatID, client: await env.replies.clientVersion())
                return
            }
        }
        // Not where it should be. Look everywhere else.
        if let session, let reader = session.reader {
            let start = sentAt.addingTimeInterval(-5)
            for chat in session.chats where chat.id != chatID {
                let mine = (try? reader.loadMessages(for: chat, startDate: start, includeSystemMessages: false)) ?? []
                if mine.contains(where: { $0.sender.isSelf && GuardedReply.normalize($0.content) == wanted }) {
                    try? db.resetChecks(chatID: nil)
                    _ = try? db.move(delivery.id, from: [.sending], to: .failed, note: "回复发到了「\(chat.displayName)」，请尽快撤回。所有群的自动发送已关闭")
                    return
                }
            }
        }
        try? db.resetChecks(chatID: chatID)
        _ = try? db.move(delivery.id, from: [.sending], to: .uncertain, note: "没有在原群里看到这条回复，请到微信里确认")
    }

    // MARK: For the window

    /// Matches over the last `days` days without doing anything.
    public static func preview(rule: AutomationRule, reader: WeChatDatabaseReader, days: Int, now: Date = Date()) throws -> [MailSection] {
        let chats = try reader.loadGroupChats() + reader.loadPrivateChats()
        let to = Int64(now.timeIntervalSince1970)
        return try MessageMatcher.collect(reader: reader, chats: chats, rule: rule, from: to - Int64(days) * 86_400, to: to)
    }

    public static func sendTestMail(config: AutomationConfig, environment: AutomationEnvironment = AutomationEnvironment()) throws {
        guard config.smtp.isConfigured else { throw SMTPError.notConfigured("发件邮箱还没有设置好") }
        guard let password = environment.smtpPassword(config.smtp), !password.isEmpty else { throw AutomationError.missingPassword }
        let text = "这是一封测试邮件。收到它说明发件邮箱设置正确，规则匹配到消息时会这样发给你。"
        try environment.sendMail(MailMessage(
            fromName: config.smtp.fromName, fromAddress: config.smtp.username, to: [config.smtp.username], subject: "微信提醒 · 测试邮件", text: text,
            html: "<div style=\"font-family:-apple-system,'PingFang SC',sans-serif;font-size:15px\"><p>\(text)</p></div>"
        ), config.smtp, password)
    }
}
