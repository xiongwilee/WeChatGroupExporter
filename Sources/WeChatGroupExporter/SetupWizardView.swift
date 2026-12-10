import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WeChatExporterCore

struct SetupWizardView: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var state: AppState

    @State private var selectedTab: Int = 0
    @State private var selectedAccountID: String = ""
    @State private var selectedKeyFileURL: URL?
    @State private var manualKeyInput: String = ""

    var selectedAccount: WeChatAccountDirectory? {
        if let found = state.environment.accounts.first(where: { $0.id == selectedAccountID }) {
            return found
        }
        return state.environment.accounts.first
    }

    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("数据源与微信 4.x/3.x 解密向导")
                        .font(.title2.bold())
                    Text("全本地只读处理 · 不修改原版 WeChat.app · 无需关闭 macOS SIP")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("关闭") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(18)

            Divider()

            Picker("", selection: $selectedTab) {
                Text("本机微信自动解密").tag(0)
                Text("打开已解密目录").tag(1)
                Text("内置加密演示数据").tag(2)
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 18)
            .padding(.vertical, 12)

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if selectedTab == 0 {
                        localWeChatTab
                    } else if selectedTab == 1 {
                        decryptedFolderTab
                    } else {
                        demoTab
                    }

                    if let error = state.errorMessage {
                        Label(error, systemImage: "exclamationmark.triangle.fill")
                            .font(.callout)
                            .foregroundStyle(.red)
                            .padding(12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                    }

                    if !state.decryptLogs.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("执行日志")
                                .font(.caption.bold())
                                .foregroundStyle(.secondary)
                            ForEach(state.decryptLogs, id: \.self) { line in
                                Text(line)
                                    .font(.system(.caption, design: .monospaced))
                                    .textSelection(.enabled)
                            }
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
                    }
                }
                .padding(18)
            }
        }
        .frame(width: 680, height: 590)
        .onAppear {
            state.refreshLocalEnvironment()
            if selectedAccountID.isEmpty, let first = state.environment.accounts.first {
                selectedAccountID = first.id
            }
            if FileManager.default.fileExists(atPath: state.defaultOutputKeyURL.path) {
                selectedKeyFileURL = state.defaultOutputKeyURL
            }
        }
    }

    // MARK: - Tab 0: Local WeChat Decryption

    @ViewBuilder
    private var localWeChatTab: some View {
        // Environment Card
        GroupBox("1. 本机环境检测") {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 16) {
                    envBadge(title: "系统", value: "macOS \(state.environment.macOSVersion) · \(state.environment.architecture)")
                    envBadge(title: "本机微信", value: state.environment.appVersion.map { "v\($0)" } ?? (state.environment.appInstalled ? "已安装" : "未检测到"))
                    Spacer()
                    Button {
                        state.refreshLocalEnvironment()
                    } label: {
                        Label("刷新检测", systemImage: "arrow.clockwise")
                    }
                    .controlSize(.small)
                }

                HStack {
                    if state.environment.hasFullDiskAccess {
                        Label("已具备微信容器目录读取权限", systemImage: "checkmark.seal.fill")
                            .foregroundStyle(.green)
                            .font(.callout)
                    } else {
                        Label("尚未检测到「完全磁盘访问权限」，可能无法扫描 ~/Library/Containers/com.tencent.xinWeChat", systemImage: "lock.shield")
                            .foregroundStyle(.orange)
                            .font(.callout)
                        Spacer()
                        Button("前往系统设置授权") {
                            state.openFullDiskAccessSettings()
                        }
                        .controlSize(.small)
                    }
                }

                if !state.environment.accounts.isEmpty {
                    Picker("检测到微信账号目录：", selection: $selectedAccountID) {
                        ForEach(state.environment.accounts) { acc in
                            Text("\(acc.accountHash) (\(acc.version.rawValue) · \(acc.databaseFiles.count) 个 DB)")
                                .tag(acc.id)
                        }
                    }
                } else {
                    Text("未自动扫描到账号目录（授予完全磁盘访问权限后点击「刷新检测」，或直接切换到「打开已解密目录」）。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(6)
        }

        // Step 2: Private Debug Copy Key Capture
        GroupBox("2. 获取密钥（免 LLDB 私有副本拦截方案 · 适配微信 4.1 / 4.2）") {
            VStack(alignment: .leading, spacing: 10) {
                Text("系统将自动检测并提示先退出原版微信（避免单例锁退出 255），随后在 `/tmp` 复制临时副本并用轻量级 `DYLD_INSERT_LIBRARIES` 拦截 `CCKeyDerivationPBKDF`（无调试器附加、绕开反调试），实时 HMAC-SHA512 验真生成 `all_keys.json` 并自动清理临时副本。原版微信零改动。")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                HStack(spacing: 10) {
                    Button {
                        state.preparePrivateDebugKeyCapture(account: selectedAccount, openInTerminal: true)
                    } label: {
                        Label("在终端运行安全提密向导", systemImage: "terminal.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.green)

                    Button {
                        state.copyCaptureCommandToClipboard(account: selectedAccount)
                    } label: {
                        Label("复制终端命令", systemImage: "doc.on.doc")
                    }

                    if let scriptURL = state.generatedCaptureScriptURL {
                        Button("在 Finder 查看脚本") {
                            state.revealInFinder(scriptURL.path)
                        }
                    }
                }
            }
            .padding(6)
        }

        // Step 3: Load Keys & Decrypt
        GroupBox("3. 导入密钥并解密到只读工作区") {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    if let keyURL = selectedKeyFileURL {
                        Label("密钥文件：\(keyURL.lastPathComponent)", systemImage: "key.fill")
                            .foregroundStyle(.green)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    } else {
                        Text("可导入 all_keys.json / keys.json（兼容 wechat-decrypt / wcdb-key-tool 格式）")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("选择密钥文件...") {
                        pickKeyFile()
                    }
                }

                TextField("或者直接粘贴 64 位十六进制密钥 / 微信 4.2 主口令（Passphrase）", text: $manualKeyInput)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.body, design: .monospaced))

                HStack {
                    Spacer()
                    Button {
                        guard let acc = selectedAccount else {
                            state.errorMessage = "未检测到本机微信账号目录，请先授权完全磁盘访问权限或手动指定加密目录。"
                            return
                        }
                        state.decryptAndLoad(
                            sourceStorageURL: acc.dbStorageURL,
                            keyFileURL: selectedKeyFileURL,
                            manualKeyOrPassphrase: manualKeyInput,
                            sourceLabel: "本机微信 (\(acc.accountHash))"
                        )
                    } label: {
                        if state.isBusy {
                            ProgressView().controlSize(.small)
                        } else {
                            Label("一键解密并加载群聊", systemImage: "lock.open.fill")
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(state.isBusy || selectedAccount == nil)
                }
            }
            .padding(6)
        }
    }

    // MARK: - Tab 1: Open Decrypted Folder

    @ViewBuilder
    private var decryptedFolderTab: some View {
        GroupBox("直接打开已解密的微信数据库目录") {
            VStack(alignment: .leading, spacing: 12) {
                Text("如果你已经通过 `wechat-db-decrypt-macos`、`wcdb-key-tool`、`chatlog` 或其他工具得到了明文 SQLite 目录（包含 `contact.db` + `message_*.db` 或 3.x 的 `wccontact_new2.db` + `msg_*.db`），可直接选择该文件夹，零配置立即按群预览与导出。")
                    .font(.callout)
                    .foregroundStyle(.secondary)

                Button {
                    pickDecryptedFolder()
                } label: {
                    Label("选择已解密的 db_storage 文件夹...", systemImage: "folder.badge.plus")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
            }
            .padding(8)
        }
    }

    // MARK: - Tab 2: Demo Dataset

    @ViewBuilder
    private var demoTab: some View {
        GroupBox("真实加密-解密全链路体验（无需授权本机微信）") {
            VStack(alignment: .leading, spacing: 12) {
                Text("点击下方按钮将在临时目录生成一个**真实 SQLCipher 4 加密（AES-256-CBC + PBKDF2-HMAC-SHA512 256,000 次迭代 + HMAC-SHA512 校验）**的微信 4.2 模拟数据库，包含多群聊、跨分片独立 `Name2Id`、WCDB Zstd 压缩消息、Protobuf 群内昵称、引用回复、文件/链接/语音/位置卡片，并实时执行完整解密流程。")
                    .font(.callout)
                    .foregroundStyle(.secondary)

                Button {
                    state.loadEncryptedDemoDataset()
                } label: {
                    if state.isBusy {
                        ProgressView().controlSize(.small)
                    } else {
                        Label("生成加密演示库并一键解密加载", systemImage: "sparkles")
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(.green)
                .controlSize(.large)
                .disabled(state.isBusy)
            }
            .padding(8)
        }
    }

    // MARK: - Helpers

    private func envBadge(title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption2).foregroundStyle(.secondary)
            Text(value).font(.callout.weight(.medium))
        }
    }

    private func pickKeyFile() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.json, .plainText]
        panel.prompt = "选择密钥文件"
        if panel.runModal() == .OK, let url = panel.url {
            selectedKeyFileURL = url
        }
    }

    private func pickDecryptedFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.prompt = "打开已解密目录"
        if panel.runModal() == .OK, let url = panel.url {
            state.loadDecryptedDirectory(url)
        }
    }
}
