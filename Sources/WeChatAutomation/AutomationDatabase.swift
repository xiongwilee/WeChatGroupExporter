import Foundation
import SQLite3

/// How far a scheduled mail has got.
public struct ActionRun: Sendable, Hashable {
    public var lastRunAt: Date?
    /// Messages up to this Unix time have been handled.
    public var checkedUntil: Int64?
    public var result: String?

    public init(lastRunAt: Date? = nil, checkedUntil: Int64? = nil, result: String? = nil) {
        self.lastRunAt = lastRunAt
        self.checkedUntil = checkedUntil
        self.result = result
    }
}

/// A message that matched at least one rule.
public struct AutomationEvent: Sendable, Hashable {
    public var id: String
    public var sourceKey: String
    public var chatID: String
    public var chatName: String
    public var messageKey: String
    public var senderID: String
    public var senderName: String
    public var text: String?
    public var question: String?
    public var mention: MentionState
    public var occurredAt: Int64
    /// For services: the kind of message, its own text without the quote, the address of a link and the quoted message.
    public var kind = "text"
    public var body: String?
    public var url: String?
    public var quote: String?
}

/// One action for one message (or one scheduled mail).
public struct Delivery: Sendable, Hashable, Identifiable {
    public enum State: String, Sendable {
        case pending, running
        /// An answer is ready and waits for the person to confirm it.
        case awaiting
        /// Cleared for sending to WeChat.
        case approved
        case sending, succeeded, failed
        /// It may or may not have gone out. Never retried automatically.
        case uncertain
        case skipped
    }

    public var id: String
    public var eventID: String?
    public var ruleID: UUID
    public var ruleName: String
    public var actionID: UUID
    public var kind: RuleAction.Kind
    public var targetName: String
    /// Identifies the exact recipient at the time; old messages never go to a changed one.
    public var fingerprint: String
    public var state: State
    public var attempts: Int
    public var nextAt: Date
    public var note: String?
    public var reply: String?
    public var autoApproved: Bool
    public var createdAt: Date
    public var updatedAt: Date
    // From the event
    public var chatID: String?
    public var chatName: String?
    public var senderName: String?
    public var text: String?
    public var question: String?
    public var occurredAt: Date?
    /// What was sent, see `AutomationDatabase.content`. Messages that went out in one mail share it.
    public var contentID: String?

    public var needsAttention: Bool { [.awaiting, .failed, .uncertain].contains(state) }
}

/// SQLite records of what was seen and done. Safe to open twice (the engine and the window each have one).
public final class AutomationDatabase: @unchecked Sendable {
    public struct DatabaseError: LocalizedError {
        let message: String
        public var errorDescription: String? { "自动化记录读写失败：\(message)" }
    }

    enum Value {
        case text(String?), int(Int64?), real(Double)
    }

    struct Row {
        let stmt: OpaquePointer
        func text(_ i: Int32) -> String? { sqlite3_column_text(stmt, i).map { String(cString: $0) } }
        func int(_ i: Int32) -> Int64? { sqlite3_column_type(stmt, i) == SQLITE_NULL ? nil : sqlite3_column_int64(stmt, i) }
        func date(_ i: Int32) -> Date? { sqlite3_column_type(stmt, i) == SQLITE_NULL ? nil : Date(timeIntervalSince1970: sqlite3_column_double(stmt, i)) }
    }

    private var db: OpaquePointer?
    private let lock = NSRecursiveLock()

    init(url: URL) throws {
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else {
            let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? "无法打开"
            sqlite3_close(db)
            throw DatabaseError(message: message)
        }
        sqlite3_busy_timeout(db, 5000)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        try run("PRAGMA journal_mode = WAL")
        // Expired message text must really disappear from the file.
        try run("PRAGMA secure_delete = ON")
        try run("""
        CREATE TABLE IF NOT EXISTS cursors (source TEXT, chat TEXT, shard TEXT, last_id INTEGER, PRIMARY KEY (source, chat, shard))
        """)
        try run("""
        CREATE TABLE IF NOT EXISTS events (
            id TEXT PRIMARY KEY, source TEXT, chat TEXT, chat_name TEXT, message_key TEXT, sender_id TEXT, sender_name TEXT,
            text TEXT, question TEXT, mention TEXT, occurred_at INTEGER, received_at REAL, UNIQUE (source, chat, message_key))
        """)
        try run("""
        CREATE TABLE IF NOT EXISTS deliveries (
            id TEXT PRIMARY KEY, event_id TEXT, rule_id TEXT, rule_name TEXT, action_id TEXT, kind TEXT, target_name TEXT, fingerprint TEXT,
            state TEXT, attempts INTEGER DEFAULT 0, next_at REAL, note TEXT, reply TEXT, auto INTEGER DEFAULT 0,
            created_at REAL, updated_at REAL, UNIQUE (event_id, rule_id, action_id))
        """)
        try run("CREATE INDEX IF NOT EXISTS deliveries_state ON deliveries (state, next_at)")
        // Added in 1.1.1.
        if try !query("PRAGMA table_info(deliveries)", [], { $0.text(1) }).contains("content_id") {
            try run("ALTER TABLE deliveries ADD COLUMN content_id TEXT")
        }
        // Added in 1.1.2.
        let eventColumns = try query("PRAGMA table_info(events)", [], { $0.text(1) })
        for column in ["kind", "body", "url", "quote"] where !eventColumns.contains(column) {
            try run("ALTER TABLE events ADD COLUMN \(column) TEXT")
        }
        try run("CREATE TABLE IF NOT EXISTS contents (id TEXT PRIMARY KEY, content TEXT, created_at REAL)")
        try run("CREATE INDEX IF NOT EXISTS deliveries_rule ON deliveries (rule_id, created_at)")
        try run("CREATE TABLE IF NOT EXISTS runs (action_id TEXT PRIMARY KEY, last_run REAL, checked_until INTEGER, result TEXT)")
        // Added in 1.2.
        try run("CREATE TABLE IF NOT EXISTS app_links (link TEXT PRIMARY KEY, profile TEXT, gone INTEGER)")
        try run("CREATE TABLE IF NOT EXISTS reply_checks (chat TEXT PRIMARY KEY, client TEXT, passed INTEGER)")
    }

    deinit { sqlite3_close(db) }

    // MARK: Low level

    @discardableResult
    func run(_ sql: String, _ values: [Value] = []) throws -> Int {
        lock.lock()
        defer { lock.unlock() }
        _ = try query(sql, values) { _ in 0 }
        return Int(sqlite3_changes(db))
    }

    func query<T>(_ sql: String, _ values: [Value] = [], _ map: (Row) -> T) throws -> [T] {
        lock.lock()
        defer { lock.unlock() }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { throw failure() }
        defer { sqlite3_finalize(stmt) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (i, value) in values.enumerated() {
            let n = Int32(i + 1)
            switch value {
            case .text(let s): if let s { sqlite3_bind_text(stmt, n, s, -1, transient) } else { sqlite3_bind_null(stmt, n) }
            case .int(let v): if let v { sqlite3_bind_int64(stmt, n, v) } else { sqlite3_bind_null(stmt, n) }
            case .real(let v): sqlite3_bind_double(stmt, n, v)
            }
        }
        var out: [T] = []
        while true {
            switch sqlite3_step(stmt) {
            case SQLITE_ROW: out.append(map(Row(stmt: stmt)))
            case SQLITE_DONE: return out
            default: throw failure()
            }
        }
    }

    private func failure() -> DatabaseError { DatabaseError(message: String(cString: sqlite3_errmsg(db))) }

    func transaction(_ body: () throws -> Void) throws {
        lock.lock()
        defer { lock.unlock() }
        try run("BEGIN IMMEDIATE")
        do {
            try body()
            try run("COMMIT")
        } catch {
            _ = try? run("ROLLBACK")
            throw error
        }
    }

    // MARK: Reading positions

    func cursors(source: String) throws -> [String: [String: Int64]] {
        var out: [String: [String: Int64]] = [:]
        for (chat, shard, id) in try query("SELECT chat, shard, last_id FROM cursors WHERE source = ?", [.text(source)], { ($0.text(0) ?? "", $0.text(1) ?? "", $0.int(2) ?? 0) }) {
            out[chat, default: [:]][shard] = id
        }
        return out
    }

    func setCursors(source: String, chat: String, _ positions: [String: Int64]) throws {
        try run("DELETE FROM cursors WHERE source = ? AND chat = ?", [.text(source), .text(chat)])
        for (shard, id) in positions {
            try run("INSERT INTO cursors VALUES (?, ?, ?, ?)", [.text(source), .text(chat), .text(shard), .int(id)])
        }
    }

    func forgetCursors(source: String, chat: String) throws {
        try run("DELETE FROM cursors WHERE source = ? AND chat = ?", [.text(source), .text(chat)])
    }

    // MARK: Events and deliveries

    /// False when this message is already known.
    func insertEvent(_ e: AutomationEvent, now: Date) throws -> Bool {
        try run("INSERT OR IGNORE INTO events (id, source, chat, chat_name, message_key, sender_id, sender_name, text, question, mention, occurred_at, received_at, kind, body, url, quote) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)", [
            .text(e.id), .text(e.sourceKey), .text(e.chatID), .text(e.chatName), .text(e.messageKey), .text(e.senderID), .text(e.senderName),
            .text(e.text), .text(e.question), .text(e.mention.rawValue), .int(e.occurredAt), .real(now.timeIntervalSince1970),
            .text(e.kind), .text(e.body), .text(e.url), .text(e.quote),
        ]) > 0
    }

    func event(_ id: String) throws -> AutomationEvent? {
        try query("SELECT id, source, chat, chat_name, message_key, sender_id, sender_name, text, question, mention, occurred_at, kind, body, url, quote FROM events WHERE id = ?", [.text(id)]) { r in
            AutomationEvent(id: r.text(0) ?? "", sourceKey: r.text(1) ?? "", chatID: r.text(2) ?? "", chatName: r.text(3) ?? "", messageKey: r.text(4) ?? "",
                            senderID: r.text(5) ?? "", senderName: r.text(6) ?? "", text: r.text(7), question: r.text(8),
                            mention: MentionState(rawValue: r.text(9) ?? "") ?? .unknown, occurredAt: r.int(10) ?? 0,
                            kind: r.text(11) ?? "text", body: r.text(12), url: r.text(13), quote: r.text(14))
        }.first
    }

    func insertDelivery(id: String, eventID: String?, rule: AutomationRule, action: RuleAction, targetName: String, fingerprint: String,
                        state: Delivery.State = .pending, note: String? = nil, now: Date) throws {
        try run("""
        INSERT OR IGNORE INTO deliveries (id, event_id, rule_id, rule_name, action_id, kind, target_name, fingerprint, state, next_at, note, created_at, updated_at)
        VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?)
        """, [
            .text(id), .text(eventID), .text(rule.id.uuidString), .text(rule.name), .text(action.id.uuidString), .text(action.kind.rawValue),
            .text(targetName), .text(fingerprint), .text(state.rawValue), .real(now.timeIntervalSince1970), .text(note),
            .real(now.timeIntervalSince1970), .real(now.timeIntervalSince1970),
        ])
    }

    public func deliveries(states: [Delivery.State]? = nil, ruleID: UUID? = nil, id: String? = nil, limit: Int = 200) throws -> [Delivery] {
        var clauses: [String] = []
        var values: [Value] = []
        if let states {
            clauses.append("d.state IN (\(states.map { _ in "?" }.joined(separator: ",")))")
            values += states.map { .text($0.rawValue) }
        }
        if let ruleID {
            clauses.append("d.rule_id = ?")
            values.append(.text(ruleID.uuidString))
        }
        if let id {
            clauses.append("d.id = ?")
            values.append(.text(id))
        }
        let sql = """
        SELECT d.id, d.event_id, d.rule_id, d.rule_name, d.action_id, d.kind, d.target_name, d.fingerprint, d.state, d.attempts, d.next_at,
               d.note, d.reply, d.auto, d.created_at, d.updated_at, e.chat, e.chat_name, e.sender_name, e.text, e.question, e.occurred_at, d.content_id
        FROM deliveries d LEFT JOIN events e ON e.id = d.event_id
        \(clauses.isEmpty ? "" : "WHERE " + clauses.joined(separator: " AND "))
        ORDER BY d.created_at DESC, d.rowid DESC LIMIT \(limit)
        """
        return try query(sql, values) { r in
            Delivery(id: r.text(0) ?? "", eventID: r.text(1), ruleID: UUID(uuidString: r.text(2) ?? "") ?? UUID(), ruleName: r.text(3) ?? "",
                     actionID: UUID(uuidString: r.text(4) ?? "") ?? UUID(), kind: RuleAction.Kind(rawValue: r.text(5) ?? "") ?? .email,
                     targetName: r.text(6) ?? "", fingerprint: r.text(7) ?? "", state: Delivery.State(rawValue: r.text(8) ?? "") ?? .failed,
                     attempts: Int(r.int(9) ?? 0), nextAt: r.date(10) ?? .distantPast, note: r.text(11), reply: r.text(12), autoApproved: r.int(13) == 1,
                     createdAt: r.date(14) ?? .distantPast, updatedAt: r.date(15) ?? .distantPast, chatID: r.text(16), chatName: r.text(17),
                     senderName: r.text(18), text: r.text(19), question: r.text(20), occurredAt: r.date(21), contentID: r.text(22))
        }
    }

    public func delivery(_ id: String) throws -> Delivery? {
        try deliveries(id: id, limit: 1).first
    }

    /// Moves a delivery on, but only if it is still in the expected state. Returns whether it was.
    @discardableResult
    public func move(_ id: String, from: [Delivery.State], to state: Delivery.State, note: String? = nil, reply: String? = nil,
                     auto: Bool? = nil, attempts: Int? = nil, nextAt: Date? = nil, now: Date = Date()) throws -> Bool {
        var sets = ["state = ?", "note = ?", "updated_at = ?"]
        var values: [Value] = [.text(state.rawValue), .text(note), .real(now.timeIntervalSince1970)]
        if let reply { sets.append("reply = ?"); values.append(.text(reply)) }
        if let auto { sets.append("auto = ?"); values.append(.int(auto ? 1 : 0)) }
        if let attempts { sets.append("attempts = ?"); values.append(.int(Int64(attempts))) }
        if let nextAt { sets.append("next_at = ?"); values.append(.real(nextAt.timeIntervalSince1970)) }
        values.append(.text(id))
        values += from.map { .text($0.rawValue) }
        return try run("UPDATE deliveries SET \(sets.joined(separator: ", ")) WHERE id = ? AND state IN (\(from.map { _ in "?" }.joined(separator: ",")))", values) > 0
    }

    /// Notes what is about to be sent, for the history.
    func recordContent(_ content: String, id: String, for deliveries: [String], now: Date) throws {
        try transaction {
            try run("INSERT OR REPLACE INTO contents VALUES (?, ?, ?)", [.text(id), .text(content), .real(now.timeIntervalSince1970)])
            for delivery in deliveries { try run("UPDATE deliveries SET content_id = ? WHERE id = ?", [.text(id), .text(delivery)]) }
        }
    }

    public func content(_ id: String) throws -> String? {
        try query("SELECT content FROM contents WHERE id = ?", [.text(id)]) { $0.text(0) }.first ?? nil
    }

    /// Forgets what a rule has finished, including the messages. What still waits or needs the person stays.
    public func clearHistory(ruleID: UUID) throws {
        try transaction {
            try run("DELETE FROM deliveries WHERE rule_id = ? AND state IN ('succeeded', 'skipped')", [.text(ruleID.uuidString)])
            try forgetUnusedText()
        }
    }

    /// The bare event stays: it is what keeps a message from being handled twice.
    private func forgetUnusedText() throws {
        try run("DELETE FROM contents WHERE id NOT IN (SELECT content_id FROM deliveries WHERE content_id IS NOT NULL)")
        try run("UPDATE events SET text = NULL, question = NULL, body = NULL, url = NULL, quote = NULL, sender_name = '' WHERE text IS NOT NULL AND id NOT IN (SELECT event_id FROM deliveries WHERE event_id IS NOT NULL)")
    }

    /// After a crash: asking a service again is harmless, a mail or a WeChat message may already be out.
    func recoverInterrupted(now: Date) throws {
        let t = Value.real(now.timeIntervalSince1970)
        try run("UPDATE deliveries SET state = 'pending', updated_at = ? WHERE state = 'running' AND kind IN ('service', 'ask', 'app')", [t])
        try run("UPDATE deliveries SET state = 'uncertain', note = '发送途中 App 退出了，无法确认是否已发出', updated_at = ? WHERE state IN ('running', 'sending')", [t])
    }

    /// Nothing older than this is sent any more.
    static let deliveryLifetime: TimeInterval = 24 * 3600
    /// Known messages are remembered at least this long, so none is handled twice.
    static let eventLifetime: TimeInterval = 7 * 24 * 3600

    /// Records go after `keepDays`, together with the messages in them.
    func purge(now: Date, keepDays: Int) throws {
        let t = now.timeIntervalSince1970, keep = TimeInterval(keepDays) * 24 * 3600
        try transaction {
            try run("""
            UPDATE deliveries SET state = 'skipped', note = '超过 24 小时，已过期' WHERE state IN ('pending', 'awaiting', 'approved')
            AND event_id IN (SELECT id FROM events WHERE received_at < ?)
            """, [.real(t - Self.deliveryLifetime)])
            try run("DELETE FROM deliveries WHERE created_at < ?", [.real(t - keep)])
            try forgetUnusedText()
            try run("DELETE FROM events WHERE received_at < ?", [.real(t - max(keep, Self.eventLifetime))])
        }
    }

    // MARK: Scheduled mails

    public func lastRun(actionID: UUID) throws -> ActionRun {
        try query("SELECT last_run, checked_until, result FROM runs WHERE action_id = ?", [.text(actionID.uuidString)]) {
            ActionRun(lastRunAt: $0.date(0), checkedUntil: $0.int(1), result: $0.text(2))
        }.first ?? ActionRun()
    }

    func setRun(actionID: UUID, _ run: ActionRun, replace: Bool = true) throws {
        let last: Value = run.lastRunAt.map { .real($0.timeIntervalSince1970) } ?? .text(nil)
        try self.run("INSERT OR \(replace ? "REPLACE" : "IGNORE") INTO runs VALUES (?, ?, ?, ?)", [.text(actionID.uuidString), last, .int(run.checkedUntil), .text(run.result)])
    }

    func seedRun(actionID: UUID, _ run: ActionRun) throws { try setRun(actionID: actionID, run, replace: false) }

    // MARK: Apps on the phone

    /// Some message has reached the mailbox but the phone has not said yet what became of it.
    func waitsForApp() throws -> Bool {
        try !query("SELECT 1 FROM deliveries WHERE kind = 'app' AND state = 'succeeded' AND reply IS NULL LIMIT 1") { _ in 0 }.isEmpty
    }

    /// The engine notes here what it learned; the settings file belongs to the window.
    func setAppStatus(link: String, profile: AppProfile?, gone: Bool) throws {
        let json = try profile.map { String(decoding: try JSONEncoder().encode($0), as: UTF8.self) }
        try run("INSERT INTO app_links VALUES (?, ?, ?) ON CONFLICT (link) DO UPDATE SET profile = COALESCE(excluded.profile, profile), gone = excluded.gone", [.text(link), .text(json), .int(gone ? 1 : 0)])
    }

    public func appStatus(link: String) throws -> (profile: AppProfile?, gone: Bool)? {
        try query("SELECT profile, gone FROM app_links WHERE link = ?", [.text(link)]) { r in
            (r.text(0).flatMap { try? JSONDecoder().decode(AppProfile.self, from: Data($0.utf8)) }, r.int(1) == 1)
        }.first
    }

    // MARK: Reply checks

    /// Confirmed replies a group needs, on the current WeChat version, before automatic replies are allowed.
    public static let requiredChecks = 3

    public func passedChecks(chatID: String, client: String) throws -> Int {
        Int(try query("SELECT passed FROM reply_checks WHERE chat = ? AND client = ?", [.text(chatID), .text(client)]) { $0.int(0) ?? 0 }.first ?? 0)
    }

    func recordCheckPassed(chatID: String, client: String) throws {
        let passed = try passedChecks(chatID: chatID, client: client) + 1
        try run("INSERT OR REPLACE INTO reply_checks VALUES (?, ?, ?)", [.text(chatID), .text(client), .int(Int64(passed))])
    }

    /// nil resets every group.
    func resetChecks(chatID: String?) throws {
        if let chatID { try run("DELETE FROM reply_checks WHERE chat = ?", [.text(chatID)]) } else { try run("DELETE FROM reply_checks") }
    }
}
