import Foundation

public enum DigestError: LocalizedError, Sendable {
    case noSource
    case missingKeys
    case missingPassword
    case smtpNotConfigured
    case busy

    public var errorDescription: String? {
        switch self {
        case .noSource: return "还没有设置数据来源：先在主界面解密并加载一次微信数据，再在「邮件提醒」里点「使用当前数据」"
        case .missingKeys: return "钥匙串里没有找到微信数据库密钥，请重新解密一次并点「使用当前数据」"
        case .missingPassword: return "还没有保存发件邮箱的授权码"
        case .smtpNotConfigured: return "发件邮箱还没有设置好"
        case .busy: return "另一个提醒任务正在运行，稍后再试"
        }
    }
}

/// Opens the configured source, runs the due rules and mails what they find.
public struct DigestRunner: Sendable {
    public struct Outcome: Sendable, Hashable {
        public let ruleID: UUID
        public let ruleName: String
        public let matched: Int
        public let sent: Bool
        public let message: String
    }

    public let store: DigestStore
    public var send: @Sendable (MailMessage, SMTPSettings, String) throws -> Void
    public var password: @Sendable (SMTPSettings) -> String?
    public var keyBundle: @Sendable () -> WeChatKeyBundle?

    public init(
        store: DigestStore = DigestStore(),
        send: @escaping @Sendable (MailMessage, SMTPSettings, String) throws -> Void = { try SMTPClient.send($0, settings: $1, password: $2) },
        password: @escaping @Sendable (SMTPSettings) -> String? = { DigestKeychain.smtpPassword(for: $0.username) },
        keyBundle: @escaping @Sendable () -> WeChatKeyBundle? = { DigestKeychain.keyBundle() }
    ) {
        self.store = store
        self.send = send
        self.password = password
        self.keyBundle = keyBundle
    }

    /// Runs every enabled rule that is due (or, with `only`, exactly those rules right now).
    @discardableResult
    public func run(now: Date = Date(), only ruleIDs: Set<UUID>? = nil) throws -> [Outcome] {
        guard let result = try store.withLock({ try runLocked(now: now, only: ruleIDs) }) else {
            if ruleIDs != nil { throw DigestError.busy }
            return []
        }
        return result
    }

    private func runLocked(now: Date, only ruleIDs: Set<UUID>?) throws -> [Outcome] {
        let config = store.load()
        let rules = config.rules.filter { rule in
            if let ruleIDs { return ruleIDs.contains(rule.id) }
            return rule.isDue(now: now)
        }
        guard !rules.isEmpty else { return [] }
        guard let source = config.source else { throw DigestError.noSource }
        guard config.smtp.isConfigured else { throw DigestError.smtpNotConfigured }
        guard let password = password(config.smtp), !password.isEmpty else { throw DigestError.missingPassword }

        let opened = try open(source)
        defer { if let cleanup = opened.cleanup { try? FileManager.default.removeItem(at: cleanup) } }
        let chats = try opened.reader.loadGroupChats() + opened.reader.loadPrivateChats()

        let to = Int64(now.timeIntervalSince1970)
        var outcomes: [Outcome] = []
        var updates: [UUID: DigestRule] = [:]
        for var rule in rules {
            let from = rule.checkedUntil ?? Int64(now.addingTimeInterval(-rule.schedule.period).timeIntervalSince1970)
            rule.lastRunAt = now
            do {
                guard !rule.recipients.isEmpty else { throw SMTPError.notConfigured("规则「\(rule.name)」没有填写收件邮箱") }
                let hits = try DigestMatcher.collect(reader: opened.reader, chats: chats, rule: rule, from: from, to: to)
                let count = hits.reduce(0) { $0 + $1.messages.count }
                if count == 0 {
                    rule.checkedUntil = to
                    rule.lastResult = "没有新的匹配消息"
                    outcomes.append(Outcome(ruleID: rule.id, ruleName: rule.name, matched: 0, sent: false, message: rule.lastResult!))
                } else {
                    let mail = DigestMailComposer.compose(rule: rule, hits: hits, settings: config.smtp, from: from, to: to)
                    try send(mail, config.smtp, password)
                    rule.checkedUntil = to
                    rule.lastResult = "已发送 \(count) 条到 \(rule.recipients.joined(separator: "、"))"
                    outcomes.append(Outcome(ruleID: rule.id, ruleName: rule.name, matched: count, sent: true, message: rule.lastResult!))
                }
            } catch {
                // Keep checkedUntil so the next run still covers these messages.
                rule.lastResult = "失败：\(error.localizedDescription)"
                outcomes.append(Outcome(ruleID: rule.id, ruleName: rule.name, matched: 0, sent: false, message: rule.lastResult!))
            }
            updates[rule.id] = rule
            store.appendLog("「\(rule.name)」\(rule.lastResult ?? "")")
        }

        // Re-read so edits made in the app while this ran are not lost; only the run fields change.
        var latest = store.load()
        for i in latest.rules.indices {
            if let u = updates[latest.rules[i].id] {
                latest.rules[i].lastRunAt = u.lastRunAt
                latest.rules[i].checkedUntil = u.checkedUntil
                latest.rules[i].lastResult = u.lastResult
            }
        }
        try store.save(latest)
        return outcomes
    }

    /// Matches over the last `days` days without sending anything.
    public func preview(rule: DigestRule, reader: WeChatDatabaseReader, days: Int, now: Date = Date()) throws -> [DigestHit] {
        let chats = try reader.loadGroupChats() + reader.loadPrivateChats()
        let to = Int64(now.timeIntervalSince1970)
        let from = to - Int64(days) * 86_400
        return try DigestMatcher.collect(reader: reader, chats: chats, rule: rule, from: from, to: to)
    }

    public func sendTest(to recipients: [String]) throws {
        let config = store.load()
        guard config.smtp.isConfigured else { throw DigestError.smtpNotConfigured }
        guard let password = password(config.smtp), !password.isEmpty else { throw DigestError.missingPassword }
        let mail = MailMessage(
            fromName: config.smtp.fromName,
            fromAddress: config.smtp.username,
            to: recipients,
            subject: "微信提醒 · 测试邮件",
            text: "这是一封测试邮件。收到它说明发件邮箱设置正确，规则匹配到消息时会这样发给你。",
            html: "<div style=\"font-family:-apple-system,'PingFang SC',sans-serif;font-size:15px\"><p>这是一封测试邮件。</p><p>收到它说明发件邮箱设置正确，规则匹配到消息时会这样发给你。</p></div>"
        )
        try send(mail, config.smtp, password)
    }

    struct OpenedSource {
        let reader: WeChatDatabaseReader
        let cleanup: URL?
    }

    func open(_ source: DigestSource) throws -> OpenedSource {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("WeChatDigest_\(UUID().uuidString.prefix(8))", isDirectory: true)
        switch source.kind {
        case .decryptedDirectory:
            guard let path = source.path else { throw DigestError.noSource }
            return OpenedSource(reader: try WeChatDatabaseReader(decryptedDirectoryURL: URL(fileURLWithPath: path)), cleanup: nil)
        case .account:
            guard let path = source.path else { throw DigestError.noSource }
            guard let bundle = keyBundle() else { throw DigestError.missingKeys }
            let report = try KeyExtractionService.decryptAccountStorage(
                sourceStorageURL: URL(fileURLWithPath: path),
                keyBundle: bundle,
                workspaceURL: temp.appendingPathComponent("workspace", isDirectory: true)
            )
            return OpenedSource(reader: try WeChatDatabaseReader(decryptedDirectoryURL: report.workspaceURL), cleanup: temp)
        case .demo:
            let generated = try DemoDatasetBuilder.createEncryptedDemoDataset(at: temp, includeAnnualSample: true)
            let report = try KeyExtractionService.decryptAccountStorage(
                sourceStorageURL: generated.encryptedStorageURL,
                keyBundle: generated.keyBundle,
                workspaceURL: temp.appendingPathComponent("workspace", isDirectory: true)
            )
            return OpenedSource(reader: try WeChatDatabaseReader(decryptedDirectoryURL: report.workspaceURL), cleanup: temp)
        }
    }
}

/// A per-user LaunchAgent that starts the app headless every 15 minutes to run due rules.
public enum DigestLaunchAgent {
    public static let label = "com.local.wechat-export-helper.digest"
    public static let argument = "--run-digest"
    public static let checkInterval = 900

    public static var plistURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/\(label).plist")
    }

    public static var isInstalled: Bool { FileManager.default.fileExists(atPath: plistURL.path) }

    public static var installedExecutable: String? {
        guard let dict = NSDictionary(contentsOf: plistURL), let args = dict["ProgramArguments"] as? [String] else { return nil }
        return args.first
    }

    public static func install(executablePath: String) throws {
        let plist: [String: Any] = [
            "Label": label,
            "ProgramArguments": [executablePath, argument],
            "StartInterval": checkInterval,
            "RunAtLoad": true,
            "ProcessType": "Background",
            "LowPriorityIO": true,
            "StandardOutPath": DigestStore.defaultDirectory.appendingPathComponent("digest-agent.log").path,
            "StandardErrorPath": DigestStore.defaultDirectory.appendingPathComponent("digest-agent.log").path,
        ]
        try FileManager.default.createDirectory(at: plistURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: DigestStore.defaultDirectory, withIntermediateDirectories: true)
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try data.write(to: plistURL, options: .atomic)
        _ = launchctl(["bootout", "gui/\(getuid())/\(label)"])
        let status = launchctl(["bootstrap", "gui/\(getuid())", plistURL.path])
        guard status == 0 else {
            throw NSError(domain: "DigestLaunchAgent", code: Int(status), userInfo: [NSLocalizedDescriptionKey: "注册后台任务失败（launchctl 返回 \(status)）"])
        }
    }

    public static func uninstall() {
        _ = launchctl(["bootout", "gui/\(getuid())/\(label)"])
        try? FileManager.default.removeItem(at: plistURL)
    }

    @discardableResult
    static func launchctl(_ args: [String]) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return -1 }
        p.waitUntilExit()
        return p.terminationStatus
    }
}
