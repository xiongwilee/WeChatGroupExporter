import AppKit
import SwiftUI
import WeChatExporterCore

@MainActor
@Observable
final class DigestViewModel {
    let store = DigestStore()
    var config: DigestConfig
    var selectedRuleID: UUID?
    var password: String = ""
    var hasSavedPassword: Bool = false
    var isWorking: Bool = false
    var status: String = ""
    var error: String?
    var previewDays: Int = 7
    var previewHits: [DigestHit]?
    var log: [String] = []

    init() {
        config = store.load()
        selectedRuleID = config.rules.first?.id
        refreshPasswordState()
        refreshLog()
        // Keep the background job pointing at this copy of the app (it may have been moved or updated).
        if config.backgroundEnabled, let exe = Bundle.main.executablePath, DigestLaunchAgent.installedExecutable != exe {
            try? DigestLaunchAgent.install(executablePath: exe)
        }
    }

    var runner: DigestRunner { DigestRunner(store: store) }

    var selectedIndex: Int? { config.rules.firstIndex { $0.id == selectedRuleID } }

    func save() {
        do { try store.save(config) } catch { self.error = "保存设置失败：\(error.localizedDescription)" }
    }

    func reload() {
        config = store.load()
        if selectedIndex == nil { selectedRuleID = config.rules.first?.id }
        refreshPasswordState()
        refreshLog()
    }

    func refreshLog() { log = store.recentLog(lines: 30).reversed() }

    func refreshPasswordState() {
        hasSavedPassword = !config.smtp.username.isEmpty && DigestKeychain.smtpPassword(for: config.smtp.username) != nil
    }

    func addRule() {
        var rule = DigestRule(name: "规则 \(config.rules.count + 1)")
        if SMTPClient.isValidAddress(config.smtp.username) { rule.recipients = [config.smtp.username] }
        config.rules.append(rule)
        selectedRuleID = rule.id
        previewHits = nil
        save()
    }

    func deleteSelectedRule() {
        guard let i = selectedIndex else { return }
        config.rules.remove(at: i)
        selectedRuleID = config.rules.first?.id
        previewHits = nil
        save()
    }

    func applyPreset(_ preset: SMTPSettings.Preset) {
        config.smtp.host = preset.host
        config.smtp.port = preset.port
        config.smtp.security = preset.security
        save()
    }

    func savePassword() {
        guard SMTPClient.isValidAddress(config.smtp.username) else { error = "先填写正确的发件邮箱地址"; return }
        guard !password.isEmpty else { error = "授权码是空的"; return }
        do {
            try DigestKeychain.setSMTPPassword(password, for: config.smtp.username)
            password = ""
            error = nil
            status = "授权码已保存到钥匙串"
            save()
            refreshPasswordState()
        } catch { self.error = error.localizedDescription }
    }

    func useSource(_ source: DigestSource?, keyBundle: WeChatKeyBundle?) {
        guard let source else { error = "当前没有加载数据，先在主界面解密或加载演示数据"; return }
        do {
            if source.kind == .account {
                guard let keyBundle else { error = "没有拿到这次解密用的密钥"; return }
                try DigestKeychain.setKeyBundle(keyBundle)
            }
            config.source = source
            save()
            error = nil
            status = "数据来源已设为「\(source.label)」"
        } catch { self.error = "保存密钥失败：\(error.localizedDescription)" }
    }

    func setBackground(_ enabled: Bool) {
        do {
            if enabled {
                guard let exe = Bundle.main.executablePath else { return }
                try DigestLaunchAgent.install(executablePath: exe)
                status = "已开启后台运行：每 15 分钟检查一次到点的规则"
            } else {
                DigestLaunchAgent.uninstall()
                status = "已关闭后台运行"
            }
            config.backgroundEnabled = enabled
            save()
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func perform(_ label: String, _ work: @escaping @Sendable (DigestRunner) throws -> String) {
        save()
        isWorking = true
        error = nil
        status = label
        let runner = self.runner
        Task {
            let result = await Task.detached { () -> Result<String, Error> in
                Result { try work(runner) }
            }.value
            isWorking = false
            switch result {
            case .success(let message): status = message
            case .failure(let e): error = e.localizedDescription; status = ""
            }
            reload()
        }
    }

    func sendTest() {
        let to = [config.smtp.username]
        perform("正在发送测试邮件…") { runner in
            try runner.sendTest(to: to)
            return "测试邮件已发到 \(to[0])，请查收（可能在垃圾邮件里）"
        }
    }

    func runNow(_ rule: DigestRule) {
        perform("正在检索「\(rule.name)」…（需要重新解密数据，可能要一会儿）") { runner in
            guard let outcome = try runner.run(only: [rule.id]).first else { return "没有运行" }
            if outcome.message.hasPrefix("失败") { throw NSError(domain: "Digest", code: 1, userInfo: [NSLocalizedDescriptionKey: outcome.message]) }
            return outcome.message
        }
    }

    func preview(_ rule: DigestRule, reader: WeChatDatabaseReader?) {
        guard let reader else { error = "预览需要先在主界面加载数据"; return }
        let days = previewDays
        let runner = self.runner
        isWorking = true
        error = nil
        status = "正在预览最近 \(days) 天…"
        Task {
            let result = await Task.detached { Result { try runner.preview(rule: rule, reader: reader, days: days) } }.value
            isWorking = false
            switch result {
            case .success(let hits):
                previewHits = hits
                let n = hits.reduce(0) { $0 + $1.messages.count }
                status = n == 0 ? "最近 \(days) 天没有匹配的消息" : "最近 \(days) 天匹配到 \(n) 条，来自 \(hits.count) 个聊天"
            case .failure(let e):
                error = e.localizedDescription
                status = ""
            }
        }
    }
}


struct DigestSheet: View {
    @Bindable var state: AppState
    @Bindable var model: DigestViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var tab = 0

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("邮件提醒").font(.title2.weight(.semibold))
                    Text("按规则定时检索微信聊天，有新的匹配消息就发到你的邮箱。只检查上次之后的新消息，没有匹配就不发。")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                Picker("", selection: $tab) {
                    Text("规则").tag(0)
                    Text("发件邮箱").tag(1)
                    Text("数据与后台").tag(2)
                }
                .pickerStyle(.segmented)
                .frame(width: 300)
            }
            .padding(20)
            Divider()

            Group {
                switch tab {
                case 0: rulesTab
                case 1: smtpTab
                default: sourceTab
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider()
            HStack(spacing: 10) {
                if model.isWorking { ProgressView().controlSize(.small) }
                if let error = model.error {
                    Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red).lineLimit(3)
                } else if !model.status.isEmpty {
                    Text(model.status).foregroundStyle(.secondary).lineLimit(2)
                }
                Spacer()
                Button("完成") { model.save(); dismiss() }.keyboardShortcut(.defaultAction)
            }
            .font(.callout)
            .padding(16)
        }
        .frame(width: 880, height: 660)
        .onAppear { model.reload() }
    }

    // MARK: Rules

    private var rulesTab: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                List(selection: $model.selectedRuleID) {
                    ForEach(model.config.rules) { rule in
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Circle().fill(rule.enabled ? Color.green : Color.secondary.opacity(0.4)).frame(width: 7, height: 7)
                                Text(rule.name).fontWeight(.medium)
                            }
                            Text(rule.schedule.summary).font(.caption).foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 2)
                        .tag(rule.id)
                    }
                }
                HStack {
                    Button { model.addRule() } label: { Image(systemName: "plus") }
                    Button { model.deleteSelectedRule() } label: { Image(systemName: "minus") }
                        .disabled(model.selectedIndex == nil)
                    Spacer()
                }
                .buttonStyle(.borderless)
                .padding(8)
            }
            .frame(width: 210)
            Divider()
            if let i = model.selectedIndex {
                ruleEditor(i)
            } else {
                VStack(spacing: 10) {
                    Image(systemName: "envelope.badge").font(.largeTitle).foregroundStyle(.secondary)
                    Text("还没有规则").font(.headline)
                    Text("点左下角的 + 新建一条，比如：每天 9 点，把群里提到「发布」的消息发给我。")
                        .foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 360)
                    Button("新建规则") { model.addRule() }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onChange(of: model.config.rules) { model.save() }
    }

    private func ruleEditor(_ i: Int) -> some View {
        let rule = $model.config.rules[i]
        return Form {
            Section {
                TextField("名称", text: rule.name)
                Toggle("启用", isOn: rule.enabled)
            }
            Section {
                Toggle("群聊", isOn: rule.includeGroups)
                Toggle("私聊", isOn: rule.includePrivateChats)
                TextField("聊天名称包含", text: listBinding(rule.conversationFilter), prompt: Text("留空表示全部，多个用逗号分隔，如：核心研发群, 一家人"))
                TextField("关键词", text: listBinding(rule.keywords), prompt: Text("含任意一个就算匹配；留空表示不限"))
                TextField("发送人", text: listBinding(rule.senders), prompt: Text("名字、备注或微信号，留空表示任何人"))
                Toggle("忽略我自己发的消息", isOn: rule.excludeSelf)
            } header: {
                Text("检索什么")
            } footer: {
                Text("当前条件：\(model.config.rules[i].conditionSummary)").foregroundStyle(.secondary)
            }
            Section("什么时候发") {
                Picker("周期", selection: rule.schedule.kind) {
                    ForEach(DigestSchedule.Kind.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                switch model.config.rules[i].schedule.kind {
                case .weekly:
                    Picker("星期", selection: rule.schedule.weekday) {
                        ForEach([2, 3, 4, 5, 6, 7, 1], id: \.self) { Text(DigestSchedule.weekdayNames[$0 - 1]).tag($0) }
                    }
                    timePicker(rule)
                case .daily:
                    timePicker(rule)
                case .hourly:
                    Stepper("每 \(model.config.rules[i].schedule.intervalHours) 小时", value: rule.schedule.intervalHours, in: 1...24)
                }
                TextField("收件邮箱", text: listBinding(rule.recipients), prompt: Text("多个用逗号分隔"))
            }
            Section {
                LabeledContent("上次运行") {
                    Text(model.config.rules[i].lastRunAt.map { $0.formatted(date: .abbreviated, time: .shortened) } ?? "还没运行过")
                }
                if let next = model.config.rules[i].schedule.nextFire(after: Date(), lastRun: model.config.rules[i].lastRunAt) {
                    LabeledContent("下次运行", value: next.formatted(date: .abbreviated, time: .shortened))
                }
                if let result = model.config.rules[i].lastResult {
                    LabeledContent("结果") { Text(result).foregroundStyle(result.hasPrefix("失败") ? .red : .secondary) }
                }
                HStack {
                    Picker("预览范围", selection: $model.previewDays) {
                        Text("最近 1 天").tag(1)
                        Text("最近 7 天").tag(7)
                        Text("最近 30 天").tag(30)
                    }
                    .fixedSize()
                    Button("预览匹配") { model.preview(model.config.rules[i], reader: state.currentReader) }
                        .disabled(model.isWorking || !state.hasLoadedData)
                    Spacer()
                    Button("立即检索并发送") { model.runNow(model.config.rules[i]) }
                        .disabled(model.isWorking)
                }
                if let hits = model.previewHits {
                    previewList(hits)
                }
            } header: {
                Text("运行")
            } footer: {
                Text("预览只在本机显示，不发邮件。「立即检索并发送」会检查上次之后的新消息，有匹配就发信。").foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    private func timePicker(_ rule: Binding<DigestRule>) -> some View {
        DatePicker("时间", selection: Binding(
            get: { Calendar.current.date(from: DateComponents(hour: rule.wrappedValue.schedule.hour, minute: rule.wrappedValue.schedule.minute)) ?? Date() },
            set: { d in
                let c = Calendar.current.dateComponents([.hour, .minute], from: d)
                rule.wrappedValue.schedule.hour = c.hour ?? 9
                rule.wrappedValue.schedule.minute = c.minute ?? 0
            }
        ), displayedComponents: .hourAndMinute)
    }

    private func previewList(_ hits: [DigestHit]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if hits.isEmpty {
                Text("没有匹配的消息").foregroundStyle(.secondary)
            }
            ForEach(hits.prefix(8)) { hit in
                VStack(alignment: .leading, spacing: 3) {
                    Text("\(hit.conversationName) · \(hit.messages.count) 条").font(.callout.weight(.semibold))
                    ForEach(Array(hit.messages.suffix(3).enumerated()), id: \.offset) { _, m in
                        Text("\(Date(timeIntervalSince1970: TimeInterval(m.timestamp)).formatted(date: .numeric, time: .shortened))  \(m.sender.isSelf ? "我" : m.sender.displayName)：\(DigestMatcher.displayText(of: m))")
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
            }
        }
        .padding(.vertical, 4)
    }

    private func listBinding(_ list: Binding<[String]>) -> Binding<String> {
        Binding(
            get: { list.wrappedValue.joined(separator: ", ") },
            set: { text in
                list.wrappedValue = text
                    .split(whereSeparator: { ",，、;；\n".contains($0) })
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty }
            }
        )
    }

    // MARK: SMTP

    private var smtpTab: some View {
        Form {
            Section {
                Picker("邮箱服务商", selection: Binding(
                    get: { SMTPSettings.presets.first { $0.host == model.config.smtp.host }?.name ?? "自定义" },
                    set: { name in if let p = SMTPSettings.presets.first(where: { $0.name == name }) { model.applyPreset(p) } }
                )) {
                    ForEach(SMTPSettings.presets) { Text($0.name).tag($0.name) }
                    Text("自定义").tag("自定义")
                }
                if let preset = SMTPSettings.presets.first(where: { $0.host == model.config.smtp.host }) {
                    Text(preset.hint).font(.caption).foregroundStyle(.secondary)
                }
                TextField("SMTP 服务器", text: $model.config.smtp.host)
                TextField("端口", value: $model.config.smtp.port, format: .number.grouping(.never))
                Picker("加密", selection: $model.config.smtp.security) {
                    ForEach(SMTPSettings.Security.allCases.filter { $0 != .none }, id: \.self) { Text($0.label).tag($0) }
                }
            } header: {
                Text("服务器")
            }
            Section {
                TextField("发件邮箱", text: $model.config.smtp.username, prompt: Text("name@qq.com"))
                    .onSubmit { model.save(); model.refreshPasswordState() }
                TextField("发件人名称", text: $model.config.smtp.fromName)
                HStack {
                    SecureField("授权码", text: $model.password, prompt: Text(model.hasSavedPassword ? "已保存（重新填写可替换）" : "邮箱的 SMTP 授权码"))
                    Button("保存") { model.savePassword() }.disabled(model.password.isEmpty)
                }
            } header: {
                Text("账号")
            } footer: {
                Text("授权码只保存在这台 Mac 的钥匙串里。它不是邮箱登录密码，要在邮箱网页版的设置里开启 SMTP 后生成。")
                    .foregroundStyle(.secondary)
            }
            Section {
                HStack {
                    Text(model.hasSavedPassword ? "已保存授权码" : "还没有保存授权码")
                        .foregroundStyle(model.hasSavedPassword ? .green : .secondary)
                    Spacer()
                    Button("给自己发一封测试邮件") { model.sendTest() }
                        .disabled(model.isWorking || !model.hasSavedPassword || !model.config.smtp.isConfigured)
                }
            }
        }
        .formStyle(.grouped)
        .onChange(of: model.config.smtp) { model.save(); model.refreshPasswordState() }
    }

    // MARK: Source & background

    private var sourceTab: some View {
        Form {
            Section {
                LabeledContent("当前设置") {
                    Text(model.config.source?.label ?? "还没有设置").foregroundStyle(model.config.source == nil ? .secondary : .primary)
                }
                if let path = model.config.source?.path {
                    Text(path).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                }
                HStack {
                    Text("主界面已加载：\(state.lastLoadedSource?.label ?? "无")").foregroundStyle(.secondary)
                    Spacer()
                    Button("使用当前数据") { model.useSource(state.lastLoadedSource, keyBundle: state.lastLoadedKeyBundle) }
                        .disabled(state.lastLoadedSource == nil)
                }
            } header: {
                Text("数据来源")
            } footer: {
                Text("后台任务每次运行时，会用这次解密的密钥重新解密微信数据目录（解密结果用完即删），所以能读到最新消息。密钥保存在钥匙串里。")
                    .foregroundStyle(.secondary)
            }
            Section {
                Toggle(isOn: Binding(get: { model.config.backgroundEnabled }, set: { model.setBackground($0) })) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("关掉 App 也在后台运行")
                        Text("登录后自动启动，每 15 分钟检查一次有没有到点的规则。Mac 睡眠时错过的会在醒来后补上。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                if model.config.backgroundEnabled {
                    Text("后台读取微信数据需要「完全磁盘访问权限」，请确认本 App 已在「系统设置 → 隐私与安全性 → 完全磁盘访问权限」中打开。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            } header: {
                Text("后台运行")
            }
            Section {
                if model.log.isEmpty {
                    Text("还没有运行记录").foregroundStyle(.secondary)
                } else {
                    ScrollView {
                        Text(model.log.joined(separator: "\n"))
                            .font(.caption.monospaced())
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                    .frame(height: 140)
                }
                HStack {
                    Spacer()
                    Button("刷新") { model.refreshLog() }
                    Button("在 Finder 中显示") { NSWorkspace.shared.activateFileViewerSelecting([model.store.logURL]) }
                }
            } header: {
                Text("运行记录")
            }
        }
        .formStyle(.grouped)
    }
}
