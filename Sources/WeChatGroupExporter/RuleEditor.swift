import SwiftUI
import WeChatAutomation
import WeChatExporterCore

/// One rule, read top to bottom as a sentence: in which chats, on which messages, do what.
struct RuleEditor: View {
    @Bindable var state: AppState
    @Bindable var automation: AutomationController
    /// The version that runs.
    let saved: AutomationRule
    /// The version being edited.
    @Binding var rule: AutomationRule
    @Environment(\.openSettings) private var openSettings

    private enum Page: String, CaseIterable { case settings = "设置", history = "发送记录" }

    @State private var page = Page.settings
    @State private var showChatPicker = false
    private enum Step { case save, enable }
    @State private var confirming: Step?
    @State private var confirmDelete = false
    @State private var preview: [MailSection]?
    @State private var previewing = false
    @State private var sample = ""

    private var problems: [String] { automation.config.problems(of: rule) }
    private var hasDraft: Bool { automation.config.hasDraft(saved.id) }
    private var canSave: Bool { automation.config.canSave(saved.id) }
    private var canEnable: Bool { automation.config.canEnable(saved.id) }
    /// To a program of someone's own: groups only, and everyone in them should know.
    private var sendsOut: Bool { rule.actions.contains { $0.kind.isService } }
    private var sendsToPhone: Bool { rule.actions.contains { $0.kind == .app } }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            switch page {
            case .settings:
                Form {
                    chatsSection
                    messagesSection
                    actionsSection
                    trySection
                }
                .formStyle(.grouped)
                Divider()
                editBar
            case .history:
                RuleHistory(automation: automation, ruleID: saved.id)
            }
        }
        .sheet(isPresented: $showChatPicker) { ChatPicker(state: state, allowPrivate: !sendsOut, selection: $rule.scope.chats) }
        .confirmationDialog(confirmTitle, isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } }), presenting: confirming) { step in
            Button(step == .save ? "保存" : hasDraft ? "保存并启用" : "启用") { step == .save ? automation.save(saved.id) : automation.enable(saved.id) }
            Button("取消", role: .cancel) {}
        } message: { _ in
            Text(sendsToPhone && !sendsOut ? "\(rule.scopeSummary)里\(rule.conditionSummary)，会加密发给「\(appNames)」，由手机上的 AI 整理。" : sendsOut ? "\(rule.scopeSummary)里\(rule.conditionSummary)，会发给「\([serviceNames, appNames].filter { !$0.isEmpty }.joined(separator: "、"))」。请确认群成员知道并同意。" : "会先保存刚才的修改，再按新的设置开始运行。")
        }
        .confirmationDialog("删除「\(rule.name)」？", isPresented: $confirmDelete) {
            Button("删除", role: .destructive) { automation.deleteRule(rule.id) }
            Button("取消", role: .cancel) {}
        }
        .onChange(of: rule.scope) { preview = nil }
        .onChange(of: rule.keywords + rule.excludeKeywords + rule.senders) { preview = nil }
        .onChange(of: rule.onlyMentionsMe) { preview = nil }
        .onAppear { automation.refreshReplyChecks() }
    }

    private var confirmTitle: String {
        confirming == .save ? "保存「\(rule.name)」的修改？" : hasDraft ? "保存修改并启用「\(rule.name)」？" : "启用「\(rule.name)」？"
    }

    private var appNames: String { rule.actions.filter { $0.kind == .app }.map(automation.config.appTarget).joined(separator: "、") }

    private var serviceNames: String {
        rule.actions.filter(\.kind.isService).compactMap { automation.config.service($0.serviceID)?.name }.joined(separator: "、")
    }

    /// Always the same three things in the same places. Everything about unsaved changes is in `editBar`.
    private var header: some View {
        HStack(spacing: 16) {
            TextField("规则名称", text: $rule.name).textFieldStyle(.plain).font(.title3.bold()).frame(minWidth: 100)
            Picker("", selection: $page) { ForEach(Page.allCases, id: \.self) { Text($0.rawValue).tag($0) } }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
            HStack(spacing: 10) {
                Toggle("启用", isOn: running).toggleStyle(.switch).tint(.green).disabled(!saved.enabled && !canEnable)
                    .help(saved.enabled ? "关掉后不再处理新消息，设置会保留" : canEnable ? "开始处理新消息" : "还差：\(problems.joined(separator: "、"))")
                Menu {
                    Button("删除规则...", role: .destructive) { confirmDelete = true }
                } label: { Image(systemName: "ellipsis") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().accessibilityLabel("更多")
            }
        }
        .padding(.horizontal, 16).frame(height: 52)
    }

    /// Keeps its place and its buttons whether or not there is something to save, so nothing moves while editing.
    private var editBar: some View {
        HStack(spacing: 10) {
            Text(editNote.text).font(.callout).foregroundStyle(editNote.color).lineLimit(1).truncationMode(.tail).help(editNote.text)
            Spacer(minLength: 12)
            Button("放弃修改") { automation.config.discardDraft(saved.id) }.disabled(!hasDraft).help("回到上次保存的设置")
            Button("保存") {
                if saved.enabled && changesWhatIsSent { confirming = .save } else { automation.save(saved.id) }
            }
            .buttonStyle(.borderedProminent).tint(.green).disabled(!canSave)
            .keyboardShortcut("s", modifiers: .command)
        }
        .padding(.horizontal, 16).frame(height: 48)
    }

    /// One thing at a time: what is missing matters more than that something is unsaved.
    private var editNote: (text: String, color: Color) {
        if !problems.isEmpty { return ("还差：\(problems.joined(separator: "、"))", .orange) }
        if hasDraft { return (saved.enabled ? "有修改，保存后生效" : "有修改未保存", .secondary) }
        return ("", .secondary)
    }

    private var running: Binding<Bool> {
        Binding(get: { saved.enabled }, set: { on in
            if !on { automation.config.stop(saved.id) } else if sendsOut || sendsToPhone || hasDraft { confirming = .enable } else { automation.enable(saved.id) }
        })
    }

    /// Sending messages to a service needs a clear yes whenever that changes, not for a new name.
    private var changesWhatIsSent: Bool {
        (sendsOut || sendsToPhone) && (rule.scope != saved.scope || rule.actions != saved.actions || rule.conditionSummary != saved.conditionSummary)
    }

    // MARK: Which chats

    private var chatsSection: some View {
        Section("在哪些聊天") {
            if !(sendsOut || sendsToPhone) || rule.scope.mode == .all {
                Picker("范围", selection: $rule.scope.mode) {
                    Text("指定聊天").tag(ChatScope.Mode.selected)
                    Text("所有聊天").tag(ChatScope.Mode.all)
                }
                .pickerStyle(.segmented)
            }
            if rule.scope.mode == .selected {
                ForEach(rule.scope.chats) { chat in
                    HStack {
                        Label(chat.name, systemImage: chat.isGroup ? "person.3" : "person")
                        Spacer()
                        Button { rule.scope.chats.removeAll { $0.id == chat.id } } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                            .buttonStyle(.plain).accessibilityLabel("移除 \(chat.name)")
                    }
                }
                Button(rule.scope.chats.isEmpty ? "选择聊天..." : "添加或移除...") { showChatPicker = true }
            } else {
                Toggle("群聊", isOn: $rule.scope.includeGroups)
                Toggle("私聊", isOn: $rule.scope.includePrivateChats)
                ListField("名称包含", list: $rule.scope.nameContains, prompt: "不填就是全部")
            }
        }
    }

    // MARK: Which messages

    private var messagesSection: some View {
        Section {
            Toggle("只处理 @ 我的消息", isOn: $rule.onlyMentionsMe).disabled(rule.actions.contains { $0.kind == .ask } && rule.onlyMentionsMe)
            ListField("包含任一关键词", list: $rule.keywords, prompt: "不填就是所有消息，多个用逗号分隔")
            ListField("排除", list: $rule.excludeKeywords, prompt: "出现这些词就不处理")
            ListField("发送人", list: $rule.senders, prompt: "不填就是任何人")
            if !sendsOut { Toggle("忽略我自己发的", isOn: $rule.excludeSelf) }
        } header: {
            Text("收到什么消息")
        } footer: {
            if sendsToPhone && !sendsOut && rule.senders.isEmpty {
                Text("在「发送人」里填老师的称呼，就只处理老师说的话。").foregroundStyle(.secondary).multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
            } else if rule.actions.contains(where: { $0.kind == .service }) && rule.keywords.isEmpty && rule.senders.isEmpty && !rule.onlyMentionsMe {
                Text("没有设置条件，这些群里别人发的全部\(rule.actions.contains { $0.sendsEverything } ? "" : "文字")消息都会发给服务。").foregroundStyle(.orange).multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    // MARK: Do what

    private var actionsSection: some View {
        Section("就做什么") {
            ForEach($rule.actions) { $action in
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Label(title(action), systemImage: icon(action)).fontWeight(.medium)
                        Spacer()
                        Button { rule.actions.removeAll { $0.id == action.id } } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                            .buttonStyle(.plain).accessibilityLabel("移除动作：\(title(action))")
                    }
                    switch action.kind {
                    case .email: emailFields($action)
                    case .service: serviceFields($action)
                    case .ask: askFields($action)
                    case .app: AppUseFields(automation: automation, action: $action)
                    }
                }
                .padding(.vertical, 4)
            }
            Menu("添加动作") {
                Button("发邮件") {
                    rule.actions.append(RuleAction(kind: .email, recipients: SMTPClient.isValidAddress(automation.config.smtp.username) ? [automation.config.smtp.username] : []))
                }
                ForEach(ConnectableApp.all) { app in
                    Section(app.name) {
                        ForEach(automation.config.connection(app.id)?.profile.uses ?? app.expected) { use in
                            Button(use.title) {
                                rule.scope.mode = .selected
                                rule.actions.append(automation.config.withDefaults(.app(app, use: use.id)))
                            }
                        }
                    }
                }
                Divider()
                Button("发给服务") { addServiceAction(.service, .receive) }
                Button("回答提问") {
                    rule.onlyMentionsMe = true
                    addServiceAction(.ask, .answer)
                }
                .disabled(rule.actions.contains { $0.kind == .ask })
            }
            .fixedSize()
        }
    }

    private func addServiceAction(_ kind: RuleAction.Kind, _ purpose: ExternalService.Purpose) {
        rule.scope.mode = .selected
        rule.scope.chats.removeAll { !$0.isGroup }
        rule.actions.append(RuleAction(kind: kind, serviceID: automation.config.services.first { $0.purpose == purpose }?.id))
    }

    private func title(_ action: RuleAction) -> String {
        switch action.kind {
        case .email: "发邮件"
        case .service: "发给服务"
        case .ask: "回答提问"
        case .app: "\(automation.config.appName(action)) · \(automation.config.use(of: action)?.title ?? "未知用途")"
        }
    }

    private func icon(_ action: RuleAction) -> String {
        switch action.kind {
        case .email: "envelope"
        case .service: "paperplane"
        case .ask: "text.bubble"
        case .app: ConnectableApp.all.first { $0.id == action.appID }?.icon ?? "iphone"
        }
    }

    @ViewBuilder
    private func emailFields(_ action: Binding<RuleAction>) -> some View {
        ListField("收件邮箱", list: action.recipients, prompt: "name@example.com")
        Picker("什么时候发", selection: Binding<DigestSchedule.Kind?>(
            get: { action.wrappedValue.schedule?.kind },
            set: { kind in
                guard let kind else { return action.wrappedValue.schedule = nil }
                var schedule = action.wrappedValue.schedule ?? DigestSchedule()
                schedule.kind = kind
                action.wrappedValue.schedule = schedule
            }
        )) {
            Text("立即").tag(DigestSchedule.Kind?.none)
            ForEach(DigestSchedule.Kind.allCases, id: \.self) { Text("\($0.label)汇总").tag(DigestSchedule.Kind?.some($0)) }
        }
        if let schedule = Binding(action.schedule) {
            if schedule.wrappedValue.kind == .weekly {
                Picker("星期", selection: schedule.weekday) {
                    ForEach([2, 3, 4, 5, 6, 7, 1], id: \.self) { Text(DigestSchedule.weekdayNames[$0 - 1]).tag($0) }
                }
            }
            if schedule.wrappedValue.kind == .hourly {
                Stepper("每 \(schedule.wrappedValue.intervalHours) 小时", value: schedule.intervalHours, in: 1...24)
            } else {
                DatePicker("时间", selection: schedule.timeOfDay, displayedComponents: .hourAndMinute)
            }
            HStack {
                Text(automation.runs[action.wrappedValue.id]?.result.map { "上次：\($0)" } ?? "还没有运行过").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("现在就汇总一次") { automation.runNow(rule.id) }
                    .controlSize(.small)
                    .disabled(automation.isWorking || hasDraft || !problems.isEmpty || automation.config.source == nil)
                    .help(hasDraft ? "先保存修改" : "")
            }
        }
        if !automation.config.smtp.isConfigured {
            Button("设置发件邮箱...") { openSettings(tab: .mail) }.controlSize(.small)
        }
    }

    private func servicePicker(_ action: Binding<RuleAction>, _ purpose: ExternalService.Purpose) -> some View {
        let options = automation.config.services.filter { $0.purpose == purpose }
        return HStack {
            if options.isEmpty {
                Text(purpose == .receive ? "还没有接收消息的服务" : "还没有提供回答的服务").foregroundStyle(.secondary)
                Spacer()
            } else {
                Picker("服务", selection: action.serviceID) {
                    if automation.config.service(action.wrappedValue.serviceID) == nil { Text("请选择").tag(UUID?.none) }
                    ForEach(options) { Text($0.name).tag(UUID?.some($0.id)) }
                }
            }
            Button("添加服务...") { openSettings(tab: .services) }.controlSize(.small)
        }
        .onChange(of: options) { if options.count == 1, action.wrappedValue.serviceID == nil { action.wrappedValue.serviceID = options[0].id } }
    }

    @ViewBuilder
    private func serviceFields(_ action: Binding<RuleAction>) -> some View {
        servicePicker(action, .receive)
        Toggle(isOn: action.sendsEverything) {
            Text("包括链接、文件等非文字消息")
            Text(action.wrappedValue.sendsEverything ? "链接带网址，回复带引用的原文；图片、语音和文件只发类型或名称。" : "现在只发文字消息，命中的链接、文件会被跳过。")
        }
        DisclosureGroup("发送哪些内容") {
            Toggle("消息正文", isOn: action.includeText)
            Toggle("发送人代号", isOn: action.includeSender)
            Text("总会附上消息编号、时间和群代号。群和成员只用代号，不会附带名字或微信号。").font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func askFields(_ action: Binding<RuleAction>) -> some View {
        servicePicker(action, .answer)
        let total = rule.scope.chats.count
        let ready = rule.scope.chats.filter { (automation.replyChecks[$0.id] ?? 0) >= AutomationDatabase.requiredChecks }.count
        let unlocked = total > 0 && ready == total
        Picker("回答方式", selection: action.autoReply) {
            Text("发送前让我确认").tag(false)
            if unlocked || action.wrappedValue.autoReply { Text("自动发送").tag(true) }
        }
        Text(unlocked
            ? "这些群都已通过验证。微信更新后需要重新验证。"
            : "每个群先由你确认并成功发送 \(AutomationDatabase.requiredChecks) 次，核对无误后才能选「自动发送」。已通过 \(ready)/\(total) 个群。")
            .font(.caption).foregroundStyle(.secondary)
        if !WeChatReplySender.hasPermission {
            HStack {
                Text("发回微信需要「辅助功能」权限；不授权也可以复制回答自己发。").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("去授权") { WeChatReplySender.requestPermission() }.controlSize(.small)
            }
        }
    }

    // MARK: Try it

    private var trySection: some View {
        Section {
            HStack {
                Text(previewText).foregroundStyle(.secondary)
                Spacer()
                if previewing { ProgressView().controlSize(.small) }
                Button("看看最近 7 天会命中什么") { runPreview() }.disabled(previewing || state.currentReader == nil)
            }
            if let preview {
                ForEach(preview.prefix(8)) { section in
                    VStack(alignment: .leading, spacing: 3) {
                        Text("\(section.chatName) · \(section.lines.count) 条").fontWeight(.medium)
                        ForEach(Array(section.lines.suffix(3).enumerated()), id: \.offset) { _, line in
                            Text("\(Date(timeIntervalSince1970: TimeInterval(line.timestamp)).formatted(date: .numeric, time: .shortened))  \(line.sender)：\(line.text)")
                                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                }
            }
            TextField("输入一条消息", text: $sample, prompt: Text("例如：样例房源降价 10 万"))
            if !sample.isEmpty {
                let hit = MessageMatcher.textMatches(sample, rule: rule)
                Label(hit ? "会处理\(rule.onlyMentionsMe ? "（如果这条消息 @ 了你）" : "")\(rule.actions.isEmpty ? "" : "：\(rule.actionSummary)")" : "不会处理", systemImage: hit ? "checkmark.circle.fill" : "minus.circle")
                    .foregroundStyle(hit ? .green : .secondary)
            }
        } header: {
            Text("试一试")
        } footer: {
            Text("只在本机查看，不会发送任何东西。").foregroundStyle(.secondary).multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var previewText: String {
        if state.currentReader == nil { return "在「聊天」里加载微信数据后可以预览" }
        guard let preview else { return "" }
        let count = preview.reduce(0) { $0 + $1.lines.count }
        return count == 0 ? "最近 7 天没有命中" : "最近 7 天命中 \(count) 条"
    }

    private func runPreview() {
        let rule = rule
        previewing = true
        Task {
            if let problem = await state.refreshData(ifOlderThan: 60) { automation.message = (problem, true) }
            guard let reader = state.currentReader else { return previewing = false }
            let result = await Task.detached { Result { try AutomationEngine.preview(rule: rule, reader: reader, days: 7) } }.value
            previewing = false
            switch result {
            case .success(let sections): preview = sections
            case .failure(let error): automation.message = (error.localizedDescription, true)
            }
        }
    }

    private func openSettings(tab: SettingsTab) {
        automation.settingsTab = tab
        openSettings()
    }
}

// MARK: - Chat picker

private struct ChatPicker: View {
    @Bindable var state: AppState
    let allowPrivate: Bool
    @Binding var selection: [ChatRef]
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""
    @State private var privateChats: [GroupChat] = []
    @State private var refreshProblem: String?

    private var visible: [GroupChat] {
        let all = state.groups + (allowPrivate ? privateChats : [])
        let q = search.trimmingCharacters(in: .whitespaces).lowercased()
        return q.isEmpty ? all : all.filter { $0.displayName.lowercased().contains(q) }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("选择聊天").font(.headline)
                Spacer()
                if state.isRefreshing {
                    Text("正在更新列表…").font(.caption).foregroundStyle(.secondary)
                } else if let refreshProblem {
                    Text("列表可能不是最新").font(.caption).foregroundStyle(.orange).help(refreshProblem)
                }
                Text("已选 \(selection.count) 个").font(.caption).foregroundStyle(.secondary)
            }
            .padding(14)
            TextField("搜索群名\(allowPrivate ? "或联系人" : "")", text: $search).textFieldStyle(.roundedBorder).padding(.horizontal, 14).padding(.bottom, 10)
            Divider()
            if state.currentReader == nil {
                ContentUnavailableView("还没有加载微信数据", systemImage: "tray", description: Text("先在「聊天」里连接微信数据"))
            } else {
                List(visible) { chat in
                    Toggle(isOn: Binding(
                        get: { selection.contains { $0.id == chat.id } },
                        set: { on in
                            if on { selection.append(ChatRef(id: chat.id, name: chat.displayName)) } else { selection.removeAll { $0.id == chat.id } }
                        }
                    )) {
                        HStack {
                            Label(chat.displayName, systemImage: chat.isPrivateChat ? "person" : "person.3")
                            Spacer()
                            if !chat.isPrivateChat { Text("\(chat.memberCount) 人").font(.caption).foregroundStyle(.secondary) }
                        }
                    }
                }
            }
            Divider()
            HStack {
                if !allowPrivate { Text("只能选择群聊，请确认群成员知情同意").font(.caption).foregroundStyle(.secondary) }
                Spacer()
                Button("完成") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            .padding(12)
        }
        .frame(width: 440, height: 520)
        .task { refreshProblem = await state.refreshData(ifOlderThan: 60) }
        .task(id: state.dataVersion) {
            guard allowPrivate, let reader = state.currentReader else { return }
            let chats = await Task.detached { (try? reader.loadPrivateChats()) ?? [] }.value
            if !Task.isCancelled { privateChats = chats }
        }
    }
}

// MARK: - Bindings

/// Edits a list as comma-separated text. The list is always clean; the text stays exactly as typed.
struct ListField: View {
    let title: String
    @Binding var list: [String]
    let prompt: String
    @State private var text: String

    init(_ title: String, list: Binding<[String]>, prompt: String) {
        self.title = title
        _list = list
        self.prompt = prompt
        _text = State(initialValue: list.wrappedValue.joined(separator: "，"))
    }

    static func parse(_ text: String) -> [String] {
        text.split { ",，、;；\n".contains($0) }.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    var body: some View {
        TextField(title, text: $text, prompt: Text(prompt))
            .onChange(of: text) { if Self.parse(text) != list { list = Self.parse(text) } }
            .onChange(of: list) { if Self.parse(text) != list { text = list.joined(separator: "，") } }
    }
}

extension Binding where Value == DigestSchedule {
    @MainActor
    var timeOfDay: Binding<Date> {
        Binding<Date>(
            get: { Calendar.current.date(from: DateComponents(hour: wrappedValue.hour, minute: wrappedValue.minute)) ?? Date() },
            set: { date in
                let c = Calendar.current.dateComponents([.hour, .minute], from: date)
                wrappedValue.hour = c.hour ?? 9
                wrappedValue.minute = c.minute ?? 0
            }
        )
    }
}
