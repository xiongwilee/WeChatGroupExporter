import AppKit
import SwiftUI
import WeChatAutomation
import WeChatExporterCore

/// Settings, engine and records of the automation, shared by the main window, Settings and the menu bar.
@MainActor
@Observable
final class AutomationController {
    enum Selection: Hashable {
        case activity
        case rule(UUID)
    }

    enum Template: String, CaseIterable, Identifiable {
        case keyword = "关键词提醒我"
        case digest = "每天汇总发给我"
        case growth = "记录宝宝成长"
        case service = "转发给我的服务"
        case answer = "群里 @ 我时回答"

        var id: String { rawValue }
        var icon: String {
            switch self {
            case .keyword: "bell"
            case .digest: "envelope"
            case .growth: ConnectableApp.growth.icon
            case .service: "paperplane"
            case .answer: "at"
            }
        }
        var detail: String {
            switch self {
            case .keyword: "出现某些词时马上发邮件"
            case .digest: "每天固定时间，把匹配的消息整理成一封邮件"
            case .growth: "把老师在群里的反馈记进手机上的「北北熊成长」"
            case .service: "把匹配的消息发给你自己的程序"
            case .answer: "向你的服务要答案，确认后回到原群"
            }
        }
    }

    let store = AutomationStore()
    var config = AutomationConfig() { didSet { configChanged(from: oldValue) } }
    /// Set when the settings file cannot be read. Nothing is saved then, so the file stays recoverable.
    private(set) var configError: String?
    private(set) var status = AutomationStatus()
    private(set) var deliveries: [Delivery] = []
    private(set) var runs: [UUID: ActionRun] = [:]
    /// Confirmed replies per group on the installed WeChat version.
    private(set) var replyChecks: [String: Int] = [:]
    private(set) var runsElsewhere = false
    var selection: Selection? = .activity
    var settingsTab: SettingsTab = .source
    var message: (text: String, isError: Bool)?
    var isWorking = false

    @ObservationIgnored private var engine: AutomationEngine?
    @ObservationIgnored private var database: AutomationDatabase?
    @ObservationIgnored private var lock: AutomationStore.Lock?
    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private var poked = false
    @ObservationIgnored private var loading = false

    init() {
        loading = true
        do { config = try store.loadConfig() } catch { configError = "自动化设置无法读取：\(error.localizedDescription)" }
        loading = false
    }

    // MARK: Running

    /// False when another copy of the app already runs the automation.
    @discardableResult
    func start() -> Bool {
        guard loop == nil else { return true }
        do {
            database = try store.openDatabase()
            guard let lock = store.acquireLock() else {
                runsElsewhere = true
                refresh()
                return false
            }
            self.lock = lock
            engine = try AutomationEngine(store: store) { [weak self] status in
                Task { @MainActor in
                    self?.status = status
                    self?.refresh()
                }
            }
        } catch {
            configError = error.localizedDescription
            return true
        }
        syncBackgroundAgent()
        refresh()
        loop = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, let engine = self.engine else { return }
                self.poked = false
                if self.configError == nil { await engine.tick() }
                for _ in 0..<10 where !self.poked { try? await Task.sleep(for: .milliseconds(500)) }
            }
        }
        return true
    }

    func shutDown() {
        guard lock != nil else { return }
        loop?.cancel()
        store.removeWorkingCopy()
    }

    /// Whether quitting the window should leave the automation running in the menu bar.
    var keepsRunning: Bool { config.backgroundEnabled && lock != nil && !config.runnableRules.isEmpty }

    var attentionCount: Int { deliveries.filter(\.needsAttention).count }

    func refresh() {
        guard let database else { return }
        do {
            let list = try database.deliveries(limit: 300)
            if list != deliveries { deliveries = list }
            var runs: [UUID: ActionRun] = [:]
            for action in config.rules.flatMap(\.actions) where action.schedule != nil { runs[action.id] = try database.lastRun(actionID: action.id) }
            if runs != self.runs { self.runs = runs }
            for c in config.connections {
                guard let status = try database.appStatus(link: c.linkID), let i = config.connections.firstIndex(where: { $0.linkID == c.linkID }) else { continue }
                if let profile = status.profile, profile != c.profile { config.connections[i].profile = profile }
                if status.gone != c.gone { config.connections[i].gone = status.gone }
            }
        } catch { message = (error.localizedDescription, true) }
    }

    func refreshReplyChecks() {
        let chats = Set(config.rules.filter { $0.actions.contains { $0.kind == .ask } }.flatMap { $0.scope.chats.map(\.id) })
        guard !chats.isEmpty, let database else { return }
        Task {
            let client = await WeChatReplySender().clientVersion()
            var out: [String: Int] = [:]
            for chat in chats { out[chat] = (try? database.passedChecks(chatID: chat, client: client)) ?? 0 }
            if out != replyChecks { replyChecks = out }
        }
    }

    // MARK: Settings

    private func configChanged(from old: AutomationConfig) {
        guard !loading, config != old else { return }
        guard configError == nil else { return }
        do {
            try store.saveConfig(config)
            // Typing in a draft changes nothing for the engine.
            if config.rules != old.rules || config.paused != old.paused || config.source != old.source || config.services != old.services || config.connections != old.connections || config.keepsRecordsForDays != old.keepsRecordsForDays { poked = true }
        } catch { message = ("保存设置失败：\(error.localizedDescription)", true) }
    }

    /// Edits go to the draft; the running rule only changes with `apply`.
    func editing(_ rule: AutomationRule) -> Binding<AutomationRule> {
        Binding(get: { self.config.editing(rule.id) ?? rule }, set: { self.config.setDraft($0) })
    }

    func save(_ id: UUID) {
        message = nil
        config.save(id)
    }

    func enable(_ id: UUID) {
        message = nil
        config.enable(id)
    }

    func addRule(_ template: Template?, chat: GroupChat? = nil, keywords: [String] = [], senders: [String] = []) {
        let me = SMTPClient.isValidAddress(config.smtp.username) ? [config.smtp.username] : []
        var rule = AutomationRule(name: template?.rawValue ?? "新规则", keywords: keywords, senders: senders)
        if let chat { rule.scope.chats = [ChatRef(id: chat.id, name: chat.displayName)] }
        switch template {
        case .keyword: rule.actions = [RuleAction(kind: .email, recipients: me)]
        case .digest: rule.actions = [RuleAction(kind: .email, recipients: me, schedule: DigestSchedule())]
        case .growth: rule.actions = [config.withDefaults(.app(.growth, use: "growth_record"))]
        case .service: rule.actions = [RuleAction(kind: .service, serviceID: config.services.first { $0.purpose == .receive }?.id)]
        case .answer:
            rule.onlyMentionsMe = true
            rule.actions = [RuleAction(kind: .ask, serviceID: config.services.first { $0.purpose == .answer }?.id)]
        case nil: break
        }
        if let chat, let word = keywords.first { rule.name = "\(chat.displayName) · \(word)" }
        config.rules.append(rule)
        selection = .rule(rule.id)
    }

    func deleteRule(_ id: UUID) {
        config.deleteRule(id)
        selection = .activity
    }

    func addService(name: String, url: String, purpose: ExternalService.Purpose) throws -> UUID {
        let service = ExternalService(name: name, url: url, purpose: purpose)
        try AutomationKeychain.createSigningKey(for: service.id)
        config.services.append(service)
        return service.id
    }

    func deleteService(_ id: UUID) {
        config.services.removeAll { $0.id == id }
        AutomationKeychain.deleteSigningKey(for: id)
    }

    // MARK: Apps on the phone

    /// Replaces an earlier connection to the same app. Rules name the app, so they carry on with the new one.
    func connected(_ connection: AppConnection, secret: AppLinkSecret) throws {
        try AutomationKeychain.setAppSecret(secret, for: connection.linkID)
        if let old = config.connection(connection.id) { forget(old) }
        config.connections = config.connections.filter { $0.id != connection.id } + [connection]
        message = ("已连接「\(connection.profile.device)」上的\(connection.profile.name)", false)
    }

    func disconnect(_ connection: AppConnection) {
        config.connections.removeAll { $0.id == connection.id }
        forget(connection)
    }

    /// Tells the mailbox as well, which deletes everything that is still in it.
    private func forget(_ connection: AppConnection) {
        guard let secret = AutomationKeychain.appSecret(for: connection.linkID) else { return }
        AutomationKeychain.deleteAppSecret(for: connection.linkID)
        Task.detached { try? await AppLinkClient().disconnect(connection, secret) }
    }

    func syncApps() {
        guard let engine else { return }
        Task { await engine.syncAppsNow() }
    }

    func useSource(_ source: DigestSource?, keyBundle: WeChatKeyBundle?) {
        guard let source else { return message = ("请先在「聊天」里加载微信数据", true) }
        do {
            if source.kind == .account {
                guard let keyBundle else { return message = ("没有拿到这次解密用的密钥，请重新连接微信数据", true) }
                try AutomationKeychain.setKeyBundle(keyBundle)
            }
            config.source = source
            message = ("自动化已连接「\(source.label)」", false)
        } catch { message = ("保存密钥失败：\(error.localizedDescription)", true) }
    }

    func setBackground(_ enabled: Bool) {
        do {
            if enabled {
                guard let exe = Bundle.main.executablePath else { return }
                try BackgroundAgent.install(executablePath: exe)
            } else {
                BackgroundAgent.uninstall()
            }
            config.backgroundEnabled = enabled
        } catch { message = ("设置后台运行失败：\(error.localizedDescription)", true) }
    }

    /// Keeps the login item pointing at this copy of the app, and replaces the one of earlier versions.
    private func syncBackgroundAgent() {
        #if !DEBUG
        guard config.backgroundEnabled, configError == nil, let exe = Bundle.main.executablePath, BackgroundAgent.installedExecutable != exe else { return }
        try? BackgroundAgent.install(executablePath: exe)
        #endif
    }

    // MARK: Actions from the activity list

    private func act(_ body: (AutomationDatabase) throws -> Void) {
        guard let database else { return }
        do { try body(database) } catch { message = (error.localizedDescription, true) }
        poked = true
        refresh()
    }

    func history(of ruleID: UUID) -> [Delivery] {
        (try? database?.deliveries(ruleID: ruleID, limit: 1000)) ?? []
    }

    func content(of d: Delivery) -> String? { d.contentID.flatMap { try? database?.content($0) } }

    func clearHistory(of ruleID: UUID) { act { try $0.clearHistory(ruleID: ruleID) } }

    func confirm(_ d: Delivery) {
        guard let engine else { return }
        Task {
            do { try await engine.confirmReply(d.id) } catch { message = (error.localizedDescription, true) }
            refresh()
        }
    }

    func copyReply(_ d: Delivery) {
        guard let reply = d.reply else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(reply, forType: .string)
        act { _ = try $0.move(d.id, from: [.awaiting], to: .succeeded, note: "已复制，由你手动发送") }
    }

    func ignore(_ d: Delivery) {
        act { _ = try $0.move(d.id, from: [.awaiting, .failed, .uncertain], to: .skipped, note: d.state == .awaiting ? "已忽略" : "已知晓：\(d.note ?? "")") }
    }

    func retry(_ d: Delivery) {
        if d.eventID == nil {
            act { _ = try $0.move(d.id, from: [.failed], to: .skipped, note: "已重新汇总") }
            runNow(d.ruleID)
        } else {
            act { _ = try $0.move(d.id, from: [.failed], to: .pending, attempts: 0, nextAt: Date()) }
        }
    }

    func runNow(_ ruleID: UUID) {
        guard let engine else { return }
        perform { try await engine.runNow(ruleID: ruleID) }
    }

    func sendTestMail() {
        let config = config
        perform {
            try await Task.detached { try AutomationEngine.sendTestMail(config: config) }.value
            return "测试邮件已发到 \(config.smtp.username)，请查收（可能在垃圾邮件里）"
        }
    }

    func test(_ service: ExternalService) {
        guard let key = AutomationKeychain.signingKey(for: service.id) else { return message = ("缺少签名密钥，请删除后重新添加这个服务", true) }
        isWorking = true
        Task {
            let result = await ServiceClient().test(service: service, key: key)
            isWorking = false
            message = ("\(service.name)：\(result.message)", !result.ok)
        }
    }

    private func perform(_ work: @escaping @Sendable () async throws -> String) {
        isWorking = true
        message = nil
        Task {
            do { message = (try await work(), false) } catch { message = (error.localizedDescription, true) }
            isWorking = false
            refresh()
        }
    }
}

extension AutomationStatus {
    func summary(rules: Int) -> (text: String, color: Color) {
        switch phase {
        case .idle: ("没有启用的规则", .secondary)
        case .preparing: ("正在准备微信数据…", .orange)
        case .watching: ("正在运行 · \(rules) 条规则", .green)
        case .paused: ("已全部暂停，继续后会补上", .orange)
        case .problem(let why): (why, .red)
        }
    }
}
