import AppKit
import SwiftUI
import WeChatAutomation
import WeChatExporterCore

enum SettingsTab: Hashable {
    case source, mail, services, background, updates
}

/// Everything that is set up once and shared by all rules.
struct SettingsView: View {
    @Bindable var state: AppState
    @Bindable var automation: AutomationController

    var body: some View {
        TabView(selection: $automation.settingsTab) {
            sourceTab.tabItem { Label("微信数据", systemImage: "externaldrive") }.tag(SettingsTab.source)
            MailSettings(automation: automation).tabItem { Label("发件邮箱", systemImage: "envelope") }.tag(SettingsTab.mail)
            ServiceSettings(automation: automation).tabItem { Label("连接", systemImage: "link") }.tag(SettingsTab.services)
            backgroundTab.tabItem { Label("后台与隐私", systemImage: "lock.shield") }.tag(SettingsTab.background)
            updatesTab.tabItem { Label("更新", systemImage: "arrow.down.circle") }.tag(SettingsTab.updates)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let message = automation.message {
                HStack {
                    Label(message.text, systemImage: message.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .foregroundStyle(message.isError ? .red : .green).font(.callout).textSelection(.enabled)
                    Spacer()
                    if automation.isWorking { ProgressView().controlSize(.small) }
                }
                .padding(12)
                .background(.bar)
            }
        }
        .frame(width: 600, height: 480)
    }

    private var sourceTab: some View {
        Form {
            Section {
                LabeledContent("聊天里打开的") { Text(state.hasLoadedData ? state.activeSourceLabel : "还没有连接") }
                Button(state.hasLoadedData ? "更换..." : "连接微信数据...") {
                    state.showSetupSheet = true
                    NSApp.windows.first { $0.canBecomeMain && $0.identifier?.rawValue.contains(AppDelegate.mainWindowID) == true }?.makeKeyAndOrderFront(nil)
                }
            }
            Section {
                LabeledContent("自动化读取的") { Text(automation.config.source?.label ?? "还没有连接") }
                if let source = state.lastLoadedSource, source != automation.config.source {
                    Button("改用「\(source.label)」") { automation.useSource(source, keyBundle: state.lastLoadedKeyBundle) }
                }
            } footer: {
                Text("解密密钥存在这台 Mac 的钥匙串里。自动化运行时会在本机保留一份解密副本，退出 App 时删除。").foregroundStyle(.secondary).multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
            }
            Section {
                LabeledContent("完全磁盘访问权限") {
                    Button("打开系统设置") { state.openFullDiskAccessSettings() }
                }
            } footer: {
                Text("用来读取这台 Mac 上的微信数据，聊天和自动化都需要。").foregroundStyle(.secondary).multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .formStyle(.grouped)
    }

    private var updatesTab: some View {
        @Bindable var updater = AppUpdater.shared
        return Form {
            Section {
                LabeledContent("当前版本") { Text(updater.version) }
                HStack {
                    Text(updater.lastCheck.map { "上次检查：\($0.formatted(date: .abbreviated, time: .shortened))" } ?? "还没有检查过").foregroundStyle(.secondary)
                    Spacer()
                    Button("检查更新") { updater.check() }
                }
            }
            Section {
                Toggle("自动检查更新", isOn: $updater.checksAutomatically)
                Toggle("自动下载并安装", isOn: $updater.installsAutomatically).disabled(!updater.checksAutomatically)
            } footer: {
                Text("每天检查一次，只下载版本信息，不会上传任何聊天或设置。更新包要通过签名校验才会安装。").foregroundStyle(.secondary).multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .formStyle(.grouped)
        .disabled(!updater.isAvailable)
    }

    private var backgroundTab: some View {
        Form {
            Section {
                Toggle(isOn: Binding(get: { automation.config.backgroundEnabled }, set: { automation.setBackground($0) })) {
                    Text("在菜单栏持续运行")
                    Text("登录后自动启动；按 ⌘Q 只关闭窗口。要停下来，在菜单栏里选「完全退出」。").font(.caption).foregroundStyle(.secondary)
                }
            } header: {
                Text("后台运行")
            } footer: {
                Text("只影响自动化，需要至少有一条启用的规则。不开启时，只有 App 打开着自动化才会运行。Mac 睡眠时错过的消息会在醒来后补上，最多补 24 小时。").foregroundStyle(.secondary).multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
            }
            Section {
                Picker("发送记录保留", selection: $automation.config.keepsRecordsForDays) {
                    ForEach(AutomationConfig.recordDayChoices, id: \.self) { Text("\($0) 天").tag($0) }
                }
            } footer: {
                Text("包含匹配到的消息和发出的内容，只存在这台 Mac，到期自动删除。改短后，更早的记录会马上删除。").foregroundStyle(.secondary).multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
            }
            Section {
                LabeledContent("辅助功能权限") {
                    if WeChatReplySender.hasPermission {
                        Label("已授权", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    } else {
                        Button("去授权") { WeChatReplySender.requestPermission() }
                    }
                }
            } header: {
                Text("发回微信")
            } footer: {
                Text("用于把回答发回提问的群，以及下载视频号视频时自动打开视频号。建议在专用的 Mac 上用专用账号，自动操作微信有账号受限的风险。").foregroundStyle(.secondary).multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
            }
            ChannelsCertificateSection(connection: state.videoDownloads.channels)
        }
        .formStyle(.grouped)
    }
}

private struct ChannelsCertificateSection: View {
    let connection: ChannelsConnection
    @State private var problem: String?

    var body: some View {
        if connection.hasCertificate {
            Section {
                LabeledContent("本机证书") {
                    Button("移除…") {
                        Task {
                            do { try await connection.removeCertificate(); problem = nil } catch { problem = error.localizedDescription }
                        }
                    }
                }
                if let problem { Text(problem).foregroundStyle(.red) }
            } header: {
                Text("视频号下载")
            } footer: {
                Text("只对视频号的两个域名有效，密钥只在这台 Mac 上。移除后，下次下载视频号视频时会重新请你确认。").foregroundStyle(.secondary).multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

// MARK: - Mail

private struct MailSettings: View {
    @Bindable var automation: AutomationController
    @State private var password = ""
    @State private var hasSavedPassword = false

    private var preset: SMTPSettings.Preset? { SMTPSettings.presets.first { $0.host == automation.config.smtp.host } }

    var body: some View {
        Form {
            Section {
                Picker("邮箱服务商", selection: Binding(
                    get: { preset?.name ?? "自定义" },
                    set: { name in
                        guard let p = SMTPSettings.presets.first(where: { $0.name == name }) else { return automation.config.smtp.host = "" }
                        automation.config.smtp.host = p.host
                        automation.config.smtp.port = p.port
                        automation.config.smtp.security = p.security
                    }
                )) {
                    ForEach(SMTPSettings.presets) { Text($0.name).tag($0.name) }
                    Text("自定义").tag("自定义")
                }
                if preset == nil {
                    TextField("SMTP 服务器", text: $automation.config.smtp.host)
                    TextField("端口", value: $automation.config.smtp.port, format: .number.grouping(.never))
                    Picker("加密", selection: $automation.config.smtp.security) {
                        ForEach(SMTPSettings.Security.allCases.filter { $0 != .none }, id: \.self) { Text($0.label).tag($0) }
                    }
                }
                TextField("发件邮箱", text: $automation.config.smtp.username, prompt: Text("name@qq.com"))
                TextField("发件人名称", text: $automation.config.smtp.fromName)
                HStack {
                    SecureField("授权码", text: $password, prompt: Text(hasSavedPassword ? "已保存（重新填写可替换）" : "邮箱的 SMTP 授权码"))
                    Button("保存") { save() }.disabled(password.isEmpty)
                }
            } footer: {
                Text("\(preset?.hint ?? "授权码不是邮箱登录密码")。授权码只存在这台 Mac 的钥匙串里。").foregroundStyle(.secondary).multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
            }
            Section {
                Button("给自己发一封测试邮件") { automation.sendTestMail() }
                    .disabled(automation.isWorking || !hasSavedPassword || !automation.config.smtp.isConfigured)
            }
        }
        .formStyle(.grouped)
        .onAppear(perform: check)
        .onChange(of: automation.config.smtp.username) { check() }
    }

    private func check() {
        let user = automation.config.smtp.username
        hasSavedPassword = SMTPClient.isValidAddress(user) && AutomationKeychain.smtpPassword(for: user) != nil
    }

    private func save() {
        guard SMTPClient.isValidAddress(automation.config.smtp.username) else { return automation.message = ("先填写正确的发件邮箱", true) }
        do {
            try AutomationKeychain.setSMTPPassword(password, for: automation.config.smtp.username)
            password = ""
            automation.message = ("授权码已保存到钥匙串", false)
        } catch { automation.message = (error.localizedDescription, true) }
        check()
    }
}

// MARK: - Services

private struct ServiceSettings: View {
    @Bindable var automation: AutomationController
    @State private var name = ""
    @State private var url = ""
    @State private var purpose = ExternalService.Purpose.receive
    @State private var addError: String?
    @State private var deleting: ExternalService?
    @State private var connecting: ConnectableApp?
    @State private var disconnecting: AppConnection?

    var body: some View {
        Form {
            Section {
                ForEach(ConnectableApp.all) { app in
                    let connection = automation.config.connection(app.id)
                    HStack {
                        Image(systemName: app.icon).foregroundStyle(.green).frame(width: 24)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(app.name).fontWeight(.medium)
                            Text(status(app, connection)).font(.caption).foregroundStyle(connection?.gone ?? false ? .orange : .secondary).lineLimit(1)
                        }
                        Spacer()
                        if let connection { Button(connection.gone ? "移除..." : "断开...") { disconnecting = connection } }
                        if connection == nil || connection!.gone { Button(connection == nil ? "连接..." : "重新连接...") { connecting = app } }
                    }
                    .controlSize(.small)
                }
            } header: {
                Text("手机上的应用")
            } footer: {
                Text("消息端到端加密，中转时没有人能看到。").foregroundStyle(.secondary).multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
            }
            Section {
                if automation.config.services.isEmpty { Text("还没有服务").foregroundStyle(.secondary) }
                ForEach(automation.config.services) { service in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(service.name).fontWeight(.medium)
                            Text("\(service.purpose.label) · \(service.url)").font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                        }
                        Spacer()
                        Button("测试") { automation.test(service) }.disabled(automation.isWorking).help("发送一条虚构的测试消息")
                        Button("复制密钥") {
                            guard let key = AutomationKeychain.signingKey(for: service.id) else { return automation.message = ("缺少签名密钥，请删除后重新添加", true) }
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(key, forType: .string)
                            automation.message = ("已复制「\(service.name)」的签名密钥，填到你的服务里用来验证来源", false)
                        }
                        Button { deleting = service } label: { Image(systemName: "trash") }.buttonStyle(.borderless).accessibilityLabel("删除 \(service.name)")
                    }
                    .controlSize(.small)
                }
            } header: {
                Text("自己的服务")
            }
            Section {
                TextField("名称", text: $name, prompt: Text("例如：房源服务"))
                TextField("地址", text: $url, prompt: Text("https://example.com/events"))
                Picker("用途", selection: $purpose) {
                    ForEach(ExternalService.Purpose.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
                HStack {
                    if let addError { Text(addError).font(.caption).foregroundStyle(.red) }
                    Spacer()
                    Button("添加") { add() }
                }
            } header: {
                Text("添加服务")
            } footer: {
                Text(purpose == .receive ? "只接收消息，返回的内容不会发到微信。" : "收到群里的提问后返回答案，由你确认后发回原群。").foregroundStyle(.secondary).multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .formStyle(.grouped)
        .onChange(of: name + url) { addError = nil }
        .onAppear { automation.syncApps() }
        .sheet(item: $connecting) { AppConnectSheet(automation: automation, app: $0) }
        .confirmationDialog("断开「\(disconnecting?.profile.name ?? "")」？", isPresented: Binding(get: { disconnecting != nil }, set: { if !$0 { disconnecting = nil } }), presenting: disconnecting) { c in
            Button("断开", role: .destructive) { automation.disconnect(c) }
            Button("取消", role: .cancel) {}
        } message: { _ in Text("用到它的规则会停下来，手机还没收取的消息会删除。手机上已经记下的内容不受影响。") }
        .confirmationDialog("删除「\(deleting?.name ?? "")」？", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), presenting: deleting) { service in
            Button("删除", role: .destructive) { automation.deleteService(service.id) }
            Button("取消", role: .cancel) {}
        } message: { _ in Text("用到它的规则会停下来，签名密钥也会一并删除。") }
    }

    private func status(_ app: ConnectableApp, _ c: AppConnection?) -> String {
        guard let c else { return "可以用来：\(app.expected.map(\.title).joined(separator: "、"))" }
        return c.gone ? "手机已断开连接" : "已连接 \(c.profile.device) · \(c.profile.uses.map(\.title).joined(separator: "、"))"
    }

    private func add() {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return addError = "请填写名称" }
        if let problem = ExternalService.urlProblem(url) { return addError = problem }
        do {
            _ = try automation.addService(name: trimmed, url: url.trimmingCharacters(in: .whitespaces), purpose: purpose)
            name = ""
            url = ""
            automation.message = ("已添加「\(trimmed)」，可以点「测试」检查连接", false)
        } catch { addError = error.localizedDescription }
    }
}
