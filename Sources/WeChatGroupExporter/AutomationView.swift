import SwiftUI
import WeChatAutomation
import WeChatExporterCore

// MARK: - Sidebar

struct AutomationSidebar: View {
    @Bindable var automation: AutomationController
    @State private var showTemplates = false

    var body: some View {
        VStack(spacing: 0) {
            List(selection: $automation.selection) {
                HStack {
                    Label("运行动态", systemImage: "list.bullet.rectangle")
                    Spacer()
                    if automation.attentionCount > 0 {
                        Text("\(automation.attentionCount)")
                            .font(.caption2.monospacedDigit().weight(.semibold))
                            .padding(.horizontal, 7).padding(.vertical, 1)
                            .background(.orange.opacity(0.2), in: Capsule())
                            .foregroundStyle(.orange)
                            .accessibilityLabel("\(automation.attentionCount) 条需要处理")
                    }
                }
                .tag(AutomationController.Selection.activity)

                Section("规则") {
                    ForEach(automation.config.rules) { rule in
                        RuleRow(rule: automation.config.editing(rule.id) ?? rule, enabled: rule.enabled, hasDraft: automation.config.hasDraft(rule.id), hasProblem: rule.enabled && !automation.config.problems(of: rule).isEmpty)
                            .tag(AutomationController.Selection.rule(rule.id))
                    }
                }
            }
            .listStyle(.sidebar)

            Divider()
            VStack(spacing: 8) {
                Button { showTemplates = true } label: { Label("新建规则", systemImage: "plus").frame(maxWidth: .infinity) }
                    .popover(isPresented: $showTemplates, arrowEdge: .trailing) { TemplatePicker(automation: automation) { showTemplates = false } }
                HStack(spacing: 6) {
                    let summary = automation.status.summary(rules: automation.config.runnableRules.count)
                    Circle().fill(automation.runsElsewhere ? .orange : summary.color).frame(width: 7, height: 7)
                    Text(automation.runsElsewhere ? "已在另一个窗口运行" : summary.text)
                        .font(.caption).foregroundStyle(.secondary).lineLimit(2).help(summary.text)
                    Spacer()
                    Button(automation.config.paused ? "继续" : "全部暂停") { automation.config.paused.toggle() }
                        .controlSize(.small)
                }
            }
            .padding(10)
        }
    }
}

private struct RuleRow: View {
    let rule: AutomationRule
    let enabled: Bool
    let hasDraft: Bool
    let hasProblem: Bool

    private var caption: (text: String, color: Color) {
        if hasProblem { return ("还没设置完", .orange) }
        return (enabled ? rule.actionSummary : "未启用", .secondary)
    }

    var body: some View {
        HStack(spacing: 8) {
            Circle().fill(hasProblem ? .orange : enabled ? .green : .secondary.opacity(0.35)).frame(width: 7, height: 7)
            VStack(alignment: .leading, spacing: 2) {
                Text(rule.name).fontWeight(.medium).lineLimit(1)
                Text(caption.text).font(.caption).foregroundStyle(caption.color).lineLimit(1)
            }
            Spacer(minLength: 4)
            Image(systemName: "pencil").font(.caption).foregroundStyle(.secondary).opacity(hasDraft ? 1 : 0)
                .help("有修改未保存").accessibilityLabel("有修改未保存").accessibilityHidden(!hasDraft)
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }
}

extension AutomationRule {
    var actionSummary: String {
        actions.map { action in
            switch action.kind {
            case .email: action.schedule.map { "邮件（\($0.summary)）" } ?? "邮件"
            case .service: "发给服务"
            case .ask: "回答"
            case .app: "记到手机"
            }
        }.joined(separator: " + ")
    }
}

struct TemplatePicker: View {
    let automation: AutomationController
    let done: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(AutomationController.Template.allCases) { template in
                Button {
                    automation.addRule(template)
                    done()
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: template.icon).foregroundStyle(.green).frame(width: 22)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(template.rawValue).fontWeight(.medium)
                            Text(template.detail).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(8)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(8)
        .frame(width: 320)
    }
}

// MARK: - Detail

struct AutomationDetail: View {
    @Bindable var state: AppState
    @Bindable var automation: AutomationController
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        VStack(spacing: 0) {
            if let error = automation.configError {
                notice(error, color: .red) { EmptyView() }
            } else if automation.config.source == nil {
                notice(state.lastLoadedSource == nil ? "自动化需要先连接微信数据" : "让自动化使用「\(state.lastLoadedSource!.label)」读取新消息？", color: .orange) {
                    if state.lastLoadedSource == nil {
                        Button("连接微信数据") { state.showSetupSheet = true }
                    } else {
                        Button("使用当前数据") { automation.useSource(state.lastLoadedSource, keyBundle: state.lastLoadedKeyBundle) }
                    }
                }
            }
            if let source = automation.config.source, let loaded = state.lastLoadedSource, source != loaded, case .rule = automation.selection {
                notice("聊天里打开的是「\(loaded.label)」，自动化读取的是「\(source.label)」，两边的群可能不同", color: .orange) {
                    Button("改用当前数据") { automation.useSource(loaded, keyBundle: state.lastLoadedKeyBundle) }
                }
            }
            if let message = automation.message {
                notice(message.text, color: message.isError ? .red : .green) {
                    Button { automation.message = nil } label: { Image(systemName: "xmark") }.buttonStyle(.plain).accessibilityLabel("关闭提示")
                }
            }
            switch automation.selection {
            case .rule(let id):
                if let saved = automation.config.rules.first(where: { $0.id == id }) {
                    RuleEditor(state: state, automation: automation, saved: saved, rule: automation.editing(saved)).id(id)
                } else { ActivityView(automation: automation) }
            default:
                ActivityView(automation: automation)
            }
        }
        .onAppear { automation.refresh(); automation.refreshReplyChecks() }
    }

    private func notice<Trailing: View>(_ text: String, color: Color, @ViewBuilder trailing: () -> Trailing) -> some View {
        HStack(spacing: 8) {
            Image(systemName: color == .green ? "checkmark.circle.fill" : "exclamationmark.triangle.fill").foregroundStyle(color)
            Text(text).font(.callout).textSelection(.enabled)
            Spacer()
            trailing().controlSize(.small)
        }
        .padding(.horizontal, 16).padding(.vertical, 9)
        .background(color.opacity(0.1))
    }
}

// MARK: - Activity

struct ActivityView: View {
    @Bindable var automation: AutomationController

    var body: some View {
        let waiting = automation.deliveries.filter(\.needsAttention)
        let rest = automation.deliveries.filter { !$0.needsAttention }
        if automation.config.rules.isEmpty && automation.deliveries.isEmpty {
            VStack(spacing: 18) {
                Image(systemName: "bolt.circle").font(.system(size: 46)).foregroundStyle(.green)
                VStack(spacing: 6) {
                    Text("让重要的消息自己找到你").font(.title2.bold())
                    Text("选一个开始，之后都可以改").foregroundStyle(.secondary)
                }
                TemplatePicker(automation: automation) {}
                    .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            VStack(spacing: 0) {
                HStack {
                    Text("运行动态").font(.title3.bold())
                    Spacer()
                    if let last = automation.status.lastCheck {
                        Text("最近检查 \(last.formatted(date: .omitted, time: .standard))").font(.caption).foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 16).padding(.vertical, 12)
                Divider()
                if automation.deliveries.isEmpty {
                    ContentUnavailableView("还没有动态", systemImage: "tray", description: Text("有消息匹配规则后，处理结果会显示在这里"))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List {
                        if !waiting.isEmpty {
                            Section("需要你处理 · \(waiting.count)") { ForEach(waiting) { AttentionRow(automation: automation, delivery: $0) } }
                        }
                        RecordSections(automation: automation, deliveries: rest, showsRule: true)
                    }
                    .listStyle(.inset)
                }
                Divider()
                RecordFooter(automation: automation)
            }
        }
    }
}

private struct RecordFooter: View {
    let automation: AutomationController

    var body: some View {
        Text("记录和消息内容只存在这台 Mac，保留 \(automation.config.keepsRecordsForDays) 天，可以在「设置 → 后台与隐私」调整")
            .font(.caption).foregroundStyle(.secondary).padding(8)
    }
}

/// Everything one rule has done.
struct RuleHistory: View {
    let automation: AutomationController
    let ruleID: UUID
    @State private var list: [Delivery] = []
    @State private var confirmClear = false

    var body: some View {
        VStack(spacing: 0) {
            if list.isEmpty {
                ContentUnavailableView("还没有发送记录", systemImage: "tray", description: Text("有消息匹配这条规则后，发了什么、发到哪里都会记在这里"))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    let waiting = list.filter(\.needsAttention)
                    if !waiting.isEmpty {
                        Section("需要你处理 · \(waiting.count)") { ForEach(waiting) { AttentionRow(automation: automation, delivery: $0) } }
                    }
                    RecordSections(automation: automation, deliveries: list.filter { !$0.needsAttention }, showsRule: false)
                }
                .listStyle(.inset)
            }
            Divider()
            HStack {
                RecordFooter(automation: automation)
                Spacer()
                Button("清空记录...") { confirmClear = true }.disabled(!list.contains { [.succeeded, .skipped].contains($0.state) })
            }
            .padding(.leading, 8).padding(.trailing, 16).frame(height: 48)
        }
        .onAppear(perform: load)
        .onChange(of: automation.deliveries) { load() }
        .confirmationDialog("清空这条规则的发送记录？", isPresented: $confirmClear) {
            Button("清空", role: .destructive) {
                automation.clearHistory(of: ruleID)
                load()
            }
            Button("取消", role: .cancel) {}
        } message: { Text("已完成的记录和其中的消息内容会被删除，不能恢复。需要你处理的不受影响。") }
    }

    private func load() { list = automation.history(of: ruleID) }
}

/// Finished records by day. Messages that went out in one mail are one record.
private struct RecordSections: View {
    let automation: AutomationController
    let deliveries: [Delivery]
    let showsRule: Bool

    private struct Entry: Identifiable {
        var id: String { items[0].id }
        var items: [Delivery]
    }

    var body: some View {
        ForEach(days, id: \.day) { group in
            Section(title(group.day)) {
                ForEach(group.entries) { RecordRow(automation: automation, deliveries: $0.items, showsRule: showsRule) }
            }
        }
    }

    private var days: [(day: Date, entries: [Entry])] {
        Dictionary(grouping: deliveries) { Calendar.current.startOfDay(for: $0.createdAt) }.map { day, items in
            var entries: [Entry] = [], index: [String: Int] = [:]
            for d in items {
                let key = "\(d.contentID ?? d.id)|\(d.state.rawValue)"
                if let i = index[key] { entries[i].items.append(d) } else {
                    index[key] = entries.count
                    entries.append(Entry(items: [d]))
                }
            }
            return (day, entries)
        }
        .sorted { $0.day > $1.day }
    }

    private func title(_ day: Date) -> String {
        Calendar.current.isDateInToday(day) ? "今天" : Calendar.current.isDateInYesterday(day) ? "昨天" : day.formatted(date: .abbreviated, time: .omitted)
    }
}

/// Text whose web addresses can be clicked.
private func linked(_ text: String) -> AttributedString {
    var out = AttributedString(), from = text.startIndex
    for (range, url) in WebLinks.ranges(in: text) {
        out += AttributedString(String(text[from..<range.lowerBound]))
        var link = AttributedString(String(text[range]))
        link.link = url
        out += link
        from = range.upperBound
    }
    return out + AttributedString(String(text[from...]))
}

private struct AttentionRow: View {
    let automation: AutomationController
    let delivery: Delivery

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(headline).fontWeight(.medium)
                if let text = delivery.question ?? delivery.text { Text(linked(text)).lineLimit(3).foregroundStyle(.secondary) }
                if delivery.state == .awaiting, let reply = delivery.reply {
                    Text(reply).textSelection(.enabled)
                        .padding(.horizontal, 10).padding(.vertical, 6)
                        .background(.green.opacity(0.16), in: RoundedRectangle(cornerRadius: 8))
                }
                if let note = delivery.note { Text(note).font(.caption).foregroundStyle(.orange).textSelection(.enabled) }
            }
            Spacer()
            HStack(spacing: 6) {
                switch delivery.state {
                case .awaiting:
                    Button("忽略") { automation.ignore(delivery) }
                    Button("复制") { automation.copyReply(delivery) }.help("复制回答，由你自己粘贴到群里")
                    Button("确认发送") {
                        if WeChatReplySender.hasPermission { automation.confirm(delivery) } else { WeChatReplySender.requestPermission() }
                    }
                    .buttonStyle(.borderedProminent).tint(.green)
                    .help(WeChatReplySender.hasPermission ? "通过这台 Mac 上的微信发回原群" : "首次使用需要「辅助功能」权限")
                case .failed:
                    Button("知道了") { automation.ignore(delivery) }
                    if delivery.kind != .ask || delivery.reply == nil { Button("重试") { automation.retry(delivery) } }
                default:
                    Button("知道了") { automation.ignore(delivery) }
                }
            }
            .controlSize(.small)
        }
        .padding(.vertical, 6)
    }

    private var headline: String {
        switch delivery.state {
        case .awaiting: "\(delivery.chatName ?? "")：\(delivery.senderName ?? "") 问你"
        case .uncertain: "\(delivery.ruleName)：无法确认是否已发出"
        default: "\(delivery.ruleName)：\(delivery.kind == .ask ? "回答" : "发给 \(delivery.targetName) ")失败"
        }
    }
}

private struct RecordRow: View {
    let automation: AutomationController
    /// Never empty; more than one only for a mail with several messages.
    let deliveries: [Delivery]
    let showsRule: Bool
    @State private var expanded = false
    @State private var content: String?

    private var delivery: Delivery { deliveries[0] }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                if !expanded { content = automation.content(of: delivery) }
                expanded.toggle()
            } label: { summary }
            .buttonStyle(.plain)
            .accessibilityHint(expanded ? "收起" : "查看发送内容")
            if expanded { detail }
        }
        .padding(.vertical, 3)
    }

    private var summary: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: "chevron.right").font(.caption2.weight(.semibold)).foregroundStyle(.tertiary).rotationEffect(.degrees(expanded ? 90 : 0))
            Text(delivery.createdAt.formatted(date: .omitted, time: .shortened)).font(.caption.monospacedDigit()).foregroundStyle(.secondary).frame(width: 60, alignment: .leading)
            VStack(alignment: .leading, spacing: 2) {
                Text(deliveries.count > 1 ? "\(deliveries.count) 条消息" : delivery.text ?? delivery.note ?? delivery.ruleName).lineLimit(1)
                Text([chats, delivery.senderName, showsRule ? delivery.ruleName : nil, delivery.text == nil ? nil : delivery.kind == .app ? delivery.reply ?? delivery.note : delivery.note]
                    .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            Label(result.text, systemImage: result.icon).font(.caption).foregroundStyle(result.color)
        }
        .contentShape(Rectangle())
    }

    private var chats: String {
        var seen = Set<String>()
        return deliveries.compactMap(\.chatName).filter { seen.insert($0).inserted }.joined(separator: "、")
    }

    private var detail: some View {
        VStack(alignment: .leading, spacing: 10) {
            if deliveries.count == 1, let text = delivery.text { field("收到的消息", text) }
            if let content { field(sentTitle, content, code: delivery.kind.isService) }
            if let reply = delivery.reply { field(delivery.kind == .app ? "手机的整理结果" : delivery.state == .succeeded ? "回到群里的内容" : "服务给的回答", reply) }
            if content == nil && delivery.reply == nil {
                Text(delivery.state == .skipped ? "没有发出任何内容" : "这条记录没有保存发送内容").font(.caption).foregroundStyle(.secondary)
            }
            HStack(spacing: 14) {
                if delivery.state != .skipped { Text("完成于 \(delivery.updatedAt.formatted(date: .numeric, time: .standard))") }
                if delivery.attempts > 1 { Text("共尝试 \(delivery.attempts) 次") }
                if let note = delivery.note { Text(note) }
            }
            .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
        }
        .padding(.leading, 86)
    }

    private var sentTitle: String {
        switch delivery.kind {
        case .email: "发出的邮件"
        case .service: "发给「\(delivery.targetName)」的内容"
        case .ask: "向「\(delivery.targetName)」提问的内容"
        case .app: "加密发给「\(delivery.targetName)」的内容"
        }
    }

    private func field(_ title: String, _ text: String, code: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                Spacer()
                Button("复制") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                }
                .controlSize(.mini)
            }
            let body = Text(linked(text)).font(code ? .caption.monospaced() : .callout).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading).padding(10)
            // Long mails scroll in place.
            Group {
                if text.count > 900 { ScrollView { body }.frame(height: 260) } else { body }
            }
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.quaternary))
        }
    }

    private var result: (text: String, icon: String, color: Color) {
        switch delivery.state {
        case .succeeded:
            switch delivery.kind {
            case .email: ("已发邮件", "checkmark", .green)
            case .service: ("已发给\(delivery.targetName)", "checkmark", .green)
            case .ask: (delivery.reply == nil ? "已处理" : "已回答", "checkmark", .green)
            // The mailbox has it; the phone picks it up when it is next online.
            case .app: delivery.reply == nil ? ("已送出，等手机整理", "iphone", .secondary) : ("已整理", "checkmark", .green)
            }
        case .skipped: ("未执行", "minus", .secondary)
        case .pending: (delivery.attempts > 0 ? "等待重试" : "等待执行", "clock", .orange)
        case .approved, .sending, .running: ("进行中", "ellipsis", .orange)
        default: ("需要处理", "exclamationmark", .orange)
        }
    }
}
