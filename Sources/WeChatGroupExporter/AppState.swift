import AppKit
import Foundation
import Observation
import WeChatAutomation
import WeChatExporterCore

enum GroupSortOption: String, CaseIterable, Identifiable {
    case lastActive = "按最近活跃"
    case messageCount = "按消息数"
    case name = "按群名称"

    var id: String { rawValue }
}

enum AppSection: String, CaseIterable, Identifiable {
    case chats = "聊天"
    case automation = "自动化"

    var id: String { rawValue }
}

@MainActor
@Observable
final class AppState {
    static let shared = AppState()

    var section: AppSection = .chats
    let automation = AutomationController()
    let videoDownloads = VideoDownloads()

    // Environment & Source
    var environment: LocalWeChatEnvironment
    var activeSourceLabel: String = "未加载数据源"
    var activeStorageVersion: WeChatStorageVersion = .unknown
    var showSetupSheet: Bool = false

    // Loaded Data
    private var reader: WeChatDatabaseReader?
    var currentReader: WeChatDatabaseReader? { reader }
    var groups: [GroupChat] = []
    var selectedGroupIDs: Set<String> = []
    /// Per-group checked message IDs (`group.username -> Set<ChatMessage.id>`).
    /// Absent (`nil`) means message selection is unused for that group (exports ALL messages).
    /// Present (`Set<String>`) means ONLY those checked messages are exported for that group.
    var selectedMessageIDsByGroup: [String: Set<String>] = [:]
    var activeGroupID: String?
    var activeMessages: [ChatMessage] = []
    /// Changes when a chat has been opened, which shows its newest message.
    private(set) var openedChat = UUID()
    private var isSwitchingGroup: Bool = false

    // Filtering & Sorting
    var groupSearchText: String = ""
    var groupSort: GroupSortOption = .lastActive
    var messageSearchText: String = ""
    var selectedSenderWxid: String = ""
    var enableDateFilter: Bool = false
    var filterStartDate: Date = Calendar.current.date(byAdding: .month, value: -3, to: Date()) ?? Date()
    var filterEndDate: Date = Date()
    var includeSystemMessages: Bool = true
    var includeRawXMLInJSON: Bool = true

    // Export Options & State
    var selectedFormats: Set<ExportFormat> = Set(ExportFormat.allCases)
    var outputDirectory: URL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first!
        .appendingPathComponent("WeChatExports", isDirectory: true)

    // UI Status & Logs
    var isBusy: Bool = false
    var progress: Double = 0
    var statusMessage: String = ""
    var errorMessage: String?
    var decryptLogs: [String] = []
    var lastExportResult: BatchExportResult?
    var generatedCaptureScriptURL: URL?

    // Annual Report
    var showAnnualReportSheet: Bool = false
    var annualReportYear: Int = Calendar.current.component(.year, from: Date())
    var annualIncludePrivateChats: Bool = true
    var annualIncludeGroups: Bool = true
    var annualUseOnDeviceAI: Bool = ConversationSummarizerFactory.isOnDeviceModelAvailable
    var annualTopCount: Int = 6
    var isGeneratingAnnualReport: Bool = false
    var annualProgress: Double = 0
    var annualStatus: String = ""
    var annualError: String?
    var lastAnnualReportURL: URL?
    private var annualReportTask: Task<Void, Never>?
    var defaultOutputKeyURL: URL

    /// What was loaded last, so the automation can read the same data.
    var lastLoadedSource: DigestSource?
    var lastLoadedKeyBundle: WeChatKeyBundle?

    // Refreshing
    /// WeChat's messages up to this moment are shown. Nil for folders that do not follow WeChat.
    private(set) var dataAsOf: Date?
    /// Changes whenever other data is shown.
    private(set) var dataVersion = UUID()
    private(set) var isRefreshing = false
    @ObservationIgnored private var refreshTask: Task<String?, Never>?
    @ObservationIgnored private var snapshotter: ChatSnapshotter?

    init() {
        self.environment = KeyExtractionService.inspectLocalEnvironment()
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("WeChatGroupExporter", isDirectory: true)
        self.defaultOutputKeyURL = appSupport.appendingPathComponent("all_keys.json")
    }

    var filteredGroups: [GroupChat] {
        let q = groupSearchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let base = q.isEmpty ? groups : groups.filter { g in
            g.displayName.lowercased().contains(q)
                || g.username.lowercased().contains(q)
                || g.members.contains(where: { $0.displayName.lowercased().contains(q) || $0.wxid.lowercased().contains(q) })
        }
        switch groupSort {
        case .lastActive:
            return base.sorted { ($0.lastMessageTime ?? 0) > ($1.lastMessageTime ?? 0) }
        case .messageCount:
            return base.sorted { $0.messageCount > $1.messageCount }
        case .name:
            return base.sorted { $0.displayName.localizedCompare($1.displayName) == .orderedAscending }
        }
    }

    var activeGroup: GroupChat? {
        guard let id = activeGroupID else { return nil }
        return groups.first { $0.id == id }
    }

    var activeSenders: [(wxid: String, name: String)] {
        var seen: [String: String] = [:]
        for msg in activeMessages where msg.sender.wxid != "system" {
            seen[msg.sender.wxid] = msg.sender.displayName
        }
        return seen.map { ($0.key, $0.value) }.sorted { $0.name.localizedCompare($1.name) == .orderedAscending }
    }

    var filteredActiveMessages: [ChatMessage] {
        let q = messageSearchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let startTs = enableDateFilter ? Int64(Calendar.current.startOfDay(for: filterStartDate).timeIntervalSince1970) : nil
        let endTs = enableDateFilter ? Int64(Calendar.current.date(byAdding: .day, value: 1, to: Calendar.current.startOfDay(for: filterEndDate))?.timeIntervalSince1970 ?? filterEndDate.timeIntervalSince1970) : nil

        return activeMessages.filter { msg in
            if !includeSystemMessages && (msg.messageType == 10000 || msg.messageType == 10002) {
                return false
            }
            if !selectedSenderWxid.isEmpty && msg.sender.wxid != selectedSenderWxid {
                return false
            }
            if let startTs, msg.timestamp < startTs { return false }
            if let endTs, msg.timestamp > endTs { return false }
            if !q.isEmpty {
                let hay = "\(msg.content) \(msg.sender.displayName) \(msg.sender.wxid) \(msg.sender.remark) \(msg.sender.nickName) \(msg.quoted?.content ?? "")".lowercased()
                if !hay.contains(q) { return false }
            }
            return true
        }
    }

    var hasLoadedData: Bool {
        reader != nil
    }

    var isMessageFilterActive: Bool {
        !messageSearchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !selectedSenderWxid.isEmpty
            || enableDateFilter
    }

    var activeGroupSelectedMessageIDs: Set<String>? {
        guard let gid = activeGroupID else { return nil }
        return selectedMessageIDsByGroup[gid]
    }

    var activeGroupHasManualOrFilteredSelection: Bool {
        activeGroupSelectedMessageIDs != nil
    }

    var activeGroupSelectedCount: Int {
        activeGroupSelectedMessageIDs?.count ?? 0
    }

    var exportButtonTitle: String {
        if selectedGroupIDs.count == 1,
           let gid = selectedGroupIDs.first,
           let picked = selectedMessageIDsByGroup[gid] {
            return "导出所选群聊 (仅 \(picked.count) 条勾选)"
        }
        if selectedGroupIDs.contains(where: { selectedMessageIDsByGroup[$0] != nil }) {
            return "导出所选群聊 (\(selectedGroupIDs.count) 群·含勾选)"
        }
        return "导出所选群聊 (\(selectedGroupIDs.count))"
    }

    func isMessageChecked(_ messageID: String) -> Bool {
        activeGroupSelectedMessageIDs?.contains(messageID) ?? false
    }

    func toggleMessageSelection(_ messageID: String) {
        guard let gid = activeGroupID else { return }
        var current = selectedMessageIDsByGroup[gid] ?? Set<String>()
        if current.contains(messageID) {
            current.remove(messageID)
            if current.isEmpty && !isMessageFilterActive {
                selectedMessageIDsByGroup.removeValue(forKey: gid)
            } else {
                selectedMessageIDsByGroup[gid] = current
            }
        } else {
            current.insert(messageID)
            selectedMessageIDsByGroup[gid] = current
            selectedGroupIDs.insert(gid)
        }
    }

    func selectAllFilteredMessages() {
        guard let gid = activeGroupID else { return }
        let ids = Set(filteredActiveMessages.map(\.id))
        selectedMessageIDsByGroup[gid] = ids
        if !ids.isEmpty {
            selectedGroupIDs.insert(gid)
        }
    }

    func clearMessageSelectionForActiveGroup() {
        guard let gid = activeGroupID else { return }
        selectedMessageIDsByGroup.removeValue(forKey: gid)
    }

    /// Automatically selects all matching messages whenever search/sender/date filters are active,
    /// and clears the auto-selection back to "export all" once all filters are cleared.
    func syncSelectionWithFilterChange() {
        guard !isSwitchingGroup, let gid = activeGroupID else { return }
        if isMessageFilterActive {
            let matchedIDs = Set(filteredActiveMessages.map(\.id))
            selectedMessageIDsByGroup[gid] = matchedIDs
            if !matchedIDs.isEmpty {
                selectedGroupIDs.insert(gid)
            }
        } else {
            selectedMessageIDsByGroup.removeValue(forKey: gid)
        }
    }

    // MARK: - Actions

    /// Turns what is being looked at into a rule: this chat, the search words and the chosen sender.
    func automateCurrentFilter() {
        guard let group = activeGroup else { return }
        let word = messageSearchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let sender = activeSenders.first { $0.wxid == selectedSenderWxid }?.name
        automation.addRule(.keyword, chat: group, keywords: word.isEmpty ? [] : [word], senders: sender.map { [$0] } ?? [])
        section = .automation
    }

    /// Videos among the ticked messages, or among all shown ones when nothing is ticked.
    var downloadableMessages: [ChatMessage] {
        let ticked = activeGroupSelectedMessageIDs
        return filteredActiveMessages.filter { ticked?.contains($0.id) != false && ChatVideo.isPossible($0) }
    }

    func downloadVideos(_ messages: [ChatMessage]) {
        guard let group = activeGroup else { return }
        let name = VideoFile.clean(group.displayName)
        let folder = outputDirectory.appendingPathComponent("视频", isDirectory: true)
            .appendingPathComponent(name.isEmpty ? "聊天" : name, isDirectory: true)
        // Made anew each time, so videos opened in WeChat since are found.
        let finder = wechatAccountFolder.map { LocalVideoFinder(accountFolder: $0, keyBundle: lastLoadedKeyBundle) }
        videoDownloads.add(messages.compactMap { message in
            ChatVideo(message).map { VideoDownloads.Job(message: message, video: $0, folder: folder, finder: finder) }
        })
    }

    /// The WeChat folder of the account being shown, which is where its videos are.
    private var wechatAccountFolder: URL? {
        guard activeStorageVersion == .v4, let source = lastLoadedSource else { return nil }
        if source.kind == .account, let path = source.path {
            let url = URL(fileURLWithPath: path)
            return url.lastPathComponent == "db_storage" ? url.deletingLastPathComponent() : url
        }
        guard source.kind == .decryptedDirectory, let mine = reader?.selfWxid else { return nil }
        return environment.accounts.first { $0.version == .v4 && ($0.accountHash == mine || $0.accountHash.hasPrefix(mine + "_")) }?.rootURL
    }

    func refreshLocalEnvironment() {
        environment = KeyExtractionService.inspectLocalEnvironment()
    }

    func openFullDiskAccessSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
            NSWorkspace.shared.open(url)
        }
    }

    func selectAllFilteredGroups() {
        for g in filteredGroups {
            selectedGroupIDs.insert(g.id)
        }
    }

    func deselectAllGroups() {
        selectedGroupIDs.removeAll()
    }

    func toggleGroupSelection(_ groupID: String) {
        if selectedGroupIDs.contains(groupID) {
            selectedGroupIDs.remove(groupID)
        } else {
            selectedGroupIDs.insert(groupID)
        }
    }

    func selectActiveGroup(_ groupID: String?) {
        isSwitchingGroup = true
        activeGroupID = groupID
        selectedSenderWxid = ""
        messageSearchText = ""
        enableDateFilter = false
        isSwitchingGroup = false

        loadActiveMessages()
    }

    private func loadActiveMessages() {
        guard let groupID = activeGroupID, let group = groups.first(where: { $0.id == groupID }), let reader else {
            activeMessages = []
            return
        }
        let currentReader = reader
        let version = dataVersion
        Task {
            do {
                let msgs = try await Task.detached(priority: .userInitiated) {
                    try currentReader.loadMessages(for: group, includeSystemMessages: true)
                }.value
                // A refresh in the meantime has already put newer messages here.
                if self.activeGroupID == groupID, self.dataVersion == version {
                    self.activeMessages = msgs
                    self.openedChat = UUID()
                }
            } catch {
                self.errorMessage = "读取群消息失败：\(error.localizedDescription)"
            }
        }
    }

    // MARK: - Refresh

    /// Shows what WeChat has received since, keeping the open chat, the filters and everything ticked.
    /// Returns what went wrong, if anything; the data shown before then stays.
    @discardableResult
    func refreshData(ifOlderThan age: TimeInterval = 0) async -> String? {
        if let refreshTask { return await refreshTask.value }
        guard let reader, let source = lastLoadedSource, !isBusy else { return nil }
        // Folders that do not follow WeChat are only read again when asked for.
        if age > 0 {
            guard let dataAsOf, Date().timeIntervalSince(dataAsOf) > age else { return nil }
        }
        isRefreshing = true
        let task = Task { () -> String? in
            do {
                try await self.loadNewerData(replacing: reader, source: source)
                return nil
            } catch DatabaseMirror.MirrorError.unstable {
                return "微信正在写入数据，这次没能更新，请稍后再刷新"
            } catch {
                return "刷新失败，仍显示之前的数据：\(error.localizedDescription)"
            }
        }
        refreshTask = task
        let problem = await task.value
        refreshTask = nil
        isRefreshing = false
        return problem
    }

    /// For buttons and menus: problems are shown in the main window.
    func refreshNow() {
        guard hasLoadedData, !isRefreshing, !isBusy else { return }
        errorMessage = nil
        Task { if let problem = await refreshData() { errorMessage = problem } }
    }

    private func loadNewerData(replacing old: WeChatDatabaseReader, source: DigestSource) async throws {
        let version = dataVersion
        let started = Date()
        let newReader: WeChatDatabaseReader
        var unreadable: [String] = []
        if source.kind == .account, let path = source.path, let bundle = lastLoadedKeyBundle {
            let current = snapshotter ?? ChatSnapshotter(sourceURL: URL(fileURLWithPath: path), keyBundle: bundle, mirrorURL: Self.newWorkspaceURL("Mirror"))
            snapshotter = current
            let snapshot = try await current.snapshot(at: Self.newWorkspaceURL("Workspace"))
            newReader = snapshot.reader
            unreadable = snapshot.unreadable
        } else {
            let folder = old.rootURL
            newReader = try await Task.detached(priority: .userInitiated) { try WeChatDatabaseReader(decryptedDirectoryURL: folder) }.value
        }

        let mine = old.selfWxid
        let openID = activeGroupID
        let (newGroups, messages) = try await Task.detached(priority: .userInitiated) {
            newReader.identifySelf(accountFolderName: mine)
            let groups = try newReader.loadGroupChats()
            let open = try groups.first { $0.id == openID }.map { try newReader.loadMessages(for: $0, includeSystemMessages: true) }
            return (groups, open)
        }.value
        // Other data was opened in the meantime.
        guard dataVersion == version else { return }

        // A selection that is exactly the search result keeps following the search.
        let followsFilter = isMessageFilterActive && activeGroupSelectedMessageIDs == Set(filteredActiveMessages.map(\.id))
        let existing = Set(newGroups.map(\.id))
        reader = newReader
        groups = newGroups
        selectedGroupIDs.formIntersection(existing)
        dataVersion = UUID()
        if source.kind == .account { dataAsOf = started }
        if let id = activeGroupID, !existing.contains(id) { activeGroupID = nil }
        if activeGroupID == openID {
            activeMessages = messages ?? []
            if followsFilter { syncSelectionWithFilterChange() }
        } else {
            loadActiveMessages()
        }
        if unreadable.contains(where: { $0.lowercased().contains("message_") }) {
            errorMessage = "有 \(unreadable.count) 个数据库用现有密钥打不开，可能缺少最新消息，请点「切换」重新连接"
        }
    }

    private static func newWorkspaceURL(_ kind: String) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("WeChatGroupExporter_\(kind)_\(UUID().uuidString.prefix(8))", isDirectory: true)
    }

    /// Deletes the decrypted working copies on the way out.
    func removeWorkingCopies() {
        if let reader, reader.deletesFolderWhenReleased { try? FileManager.default.removeItem(at: reader.rootURL) }
        if let snapshotter { try? FileManager.default.removeItem(at: snapshotter.mirrorURL) }
    }

    func preparePrivateDebugKeyCapture(account: WeChatAccountDirectory?, openInTerminal: Bool) {
        errorMessage = nil
        do {
            let result = try KeyExtractionService.preparePrivateDebugCaptureScripts(
                dbStorageURL: account?.dbStorageURL,
                outputKeyFileURL: defaultOutputKeyURL
            )
            generatedCaptureScriptURL = result.scriptURL
            decryptLogs.append("✓ 已生成私有调试副本提密脚本：\(result.scriptURL.path)")

            if openInTerminal {
                let terminalURL = URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app")
                let config = NSWorkspace.OpenConfiguration()
                NSWorkspace.shared.open([result.scriptURL], withApplicationAt: terminalURL, configuration: config)
            }
        } catch {
            errorMessage = "生成提密脚本失败：\(error.localizedDescription)"
        }
    }

    func copyCaptureCommandToClipboard(account: WeChatAccountDirectory?) {
        preparePrivateDebugKeyCapture(account: account, openInTerminal: false)
        guard let scriptURL = generatedCaptureScriptURL else { return }
        let cmd = "zsh '\(scriptURL.path)'"
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(cmd, forType: .string)
        statusMessage = "已复制提密命令到剪贴板，可粘贴到终端运行"
    }

    func decryptAndLoad(
        sourceStorageURL: URL,
        keyFileURL: URL?,
        manualKeyOrPassphrase: String,
        sourceLabel: String
    ) {
        errorMessage = nil
        isBusy = true
        statusMessage = "正在校验密钥并解密微信数据库（含 WAL 增量帧合并）..."
        decryptLogs = []

        let workspaceURL = Self.newWorkspaceURL("Workspace")
        let started = Date()

        Task {
            do {
                let bundle: WeChatKeyBundle
                let trimmedManual = manualKeyOrPassphrase.trimmingCharacters(in: .whitespacesAndNewlines)
                if let keyFileURL {
                    bundle = try KeyExtractionService.loadKeyBundle(from: keyFileURL)
                } else if !trimmedManual.isEmpty {
                    let isHex64 = trimmedManual.count == 64 && trimmedManual.allSatisfy(\.isHexDigit)
                    bundle = WeChatKeyBundle(
                        passphrase: trimmedManual,
                        defaultRawKeyHex: isHex64 ? trimmedManual : nil,
                        cipherVersion: 4
                    )
                } else if FileManager.default.fileExists(atPath: defaultOutputKeyURL.path) {
                    bundle = try KeyExtractionService.loadKeyBundle(from: defaultOutputKeyURL)
                } else {
                    throw SQLCipherError.invalidHexKey("请先运行提密向导、选择 all_keys.json 文件或输入密钥/口令")
                }

                let report = try await Task.detached(priority: .userInitiated) {
                    try KeyExtractionService.decryptAccountStorage(
                        sourceStorageURL: sourceStorageURL,
                        keyBundle: bundle,
                        workspaceURL: workspaceURL
                    )
                }.value

                self.decryptLogs = report.details
                try await self.openDecryptedWorkspace(
                    url: report.workspaceURL,
                    label: "\(sourceLabel)（已解密 \(report.decryptedCount) 库）",
                    accountFolder: sourceStorageURL.lastPathComponent == "db_storage" ? sourceStorageURL.deletingLastPathComponent().lastPathComponent : nil
                )
                self.reader?.deletesFolderWhenReleased = true
                self.dataAsOf = started
                self.lastLoadedSource = DigestSource(kind: .account, path: sourceStorageURL.path, label: sourceLabel)
                self.lastLoadedKeyBundle = bundle
                self.showSetupSheet = false
            } catch {
                self.errorMessage = error.localizedDescription
                self.statusMessage = ""
                self.isBusy = false
            }
        }
    }

    func loadDecryptedDirectory(_ url: URL, label: String? = nil) {
        errorMessage = nil
        isBusy = true
        statusMessage = "正在扫描群聊数据库..."
        Task {
            do {
                try await openDecryptedWorkspace(url: url, label: label ?? "已解密目录：\(url.lastPathComponent)")
                self.lastLoadedSource = DigestSource(kind: .decryptedDirectory, path: url.path, label: "已解密目录：\(url.lastPathComponent)")
                self.lastLoadedKeyBundle = nil
                self.showSetupSheet = false
            } catch {
                self.errorMessage = error.localizedDescription
                self.statusMessage = ""
                self.isBusy = false
            }
        }
    }

    func loadEncryptedDemoDataset() {
        errorMessage = nil
        isBusy = true
        statusMessage = "正在生成真实 SQLCipher 4 + Zstd 加密演示库并实时解密..."
        decryptLogs = []

        let demoBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("WeChatGroupExporter_Demo_\(UUID().uuidString.prefix(8))", isDirectory: true)
        let decryptedWorkspace = demoBase.appendingPathComponent("decrypted_workspace", isDirectory: true)

        Task {
            do {
                let (report, workspace) = try await Task.detached(priority: .userInitiated) {
                    let generated = try DemoDatasetBuilder.createEncryptedDemoDataset(at: demoBase, includeAnnualSample: true)
                    let report = try KeyExtractionService.decryptAccountStorage(
                        sourceStorageURL: generated.encryptedStorageURL,
                        keyBundle: generated.keyBundle,
                        workspaceURL: decryptedWorkspace
                    )
                    return (report, report.workspaceURL)
                }.value

                self.decryptLogs = report.details
                try await self.openDecryptedWorkspace(
                    url: workspace,
                    label: "内置演示数据（实时 SQLCipher 4 + Zstd 解密）",
                    accountFolder: "wxid_me_0001"
                )
                self.lastLoadedSource = DigestSource(kind: .demo, label: "内置演示数据")
                self.lastLoadedKeyBundle = nil
                self.showSetupSheet = false
            } catch {
                self.errorMessage = "演示数据加载失败：\(error.localizedDescription)"
                self.statusMessage = ""
                self.isBusy = false
            }
        }
    }

    /// - Parameter accountFolder: name of the WeChat account folder, which tells which messages are mine.
    private func openDecryptedWorkspace(url: URL, label: String, accountFolder: String? = nil) async throws {
        let (newReader, loadedGroups) = try await Task.detached(priority: .userInitiated) {
            let reader = try WeChatDatabaseReader(decryptedDirectoryURL: url)
            reader.identifySelf(accountFolderName: accountFolder)
            let groups = try reader.loadGroupChats()
            return (reader, groups)
        }.value

        self.reader = newReader
        self.videoDownloads.reset()
        self.snapshotter = nil
        self.dataAsOf = nil
        self.dataVersion = UUID()
        self.activeStorageVersion = newReader.storageVersion
        self.activeSourceLabel = label
        self.groups = loadedGroups
        self.selectedGroupIDs = Set(loadedGroups.prefix(1).map(\.id))
        self.selectedMessageIDsByGroup = [:]
        self.isBusy = false
        self.statusMessage = "已加载 \(loadedGroups.count) 个群聊（\(newReader.storageVersion.rawValue)）"

        if let first = loadedGroups.first {
            selectActiveGroup(first.id)
        } else {
            activeGroupID = nil
            activeMessages = []
        }
    }

    func exportSelectedGroups() {
        guard let reader else { return }
        let targetGroups = groups.filter { selectedGroupIDs.contains($0.id) }
        guard !targetGroups.isEmpty else {
            errorMessage = "请至少勾选一个群聊再导出"
            return
        }
        guard !selectedFormats.isEmpty else {
            errorMessage = "请至少选择一种无加密导出格式（JSON / Markdown / HTML / CSV）"
            return
        }

        // Prevent accidental 0-message export if every selected group has an explicit empty selection
        let allExplicitlyEmpty = targetGroups.allSatisfy { g in
            if let picked = selectedMessageIDsByGroup[g.id] {
                return picked.isEmpty
            }
            return false
        }
        if allExplicitlyEmpty {
            errorMessage = "当前搜索/勾选结果为 0 条消息，请调整筛选关键词或点击「取消勾选」导出全部消息"
            return
        }

        errorMessage = nil
        lastExportResult = nil
        isBusy = true
        progress = 0.05
        statusMessage = "准备导出 \(targetGroups.count) 个群聊..."

        let options = ExportOptions(
            formats: selectedFormats,
            startDate: enableDateFilter ? Calendar.current.startOfDay(for: filterStartDate) : nil,
            endDate: enableDateFilter ? Calendar.current.date(byAdding: .day, value: 1, to: Calendar.current.startOfDay(for: filterEndDate)) : nil,
            includeSystemMessages: includeSystemMessages,
            includeRawXMLInJSON: includeRawXMLInJSON,
            selectedMessageIDsByGroup: selectedMessageIDsByGroup,
            outputDirectory: outputDirectory
        )
        let currentReader = reader

        Task {
            do {
                let result = try await Task.detached(priority: .userInitiated) {
                    try ChatExporter.exportGroups(targetGroups, using: currentReader, options: options) { pct, msg in
                        Task { @MainActor in
                            self.progress = pct
                            self.statusMessage = msg
                        }
                    }
                }.value

                self.lastExportResult = result
                self.isBusy = false
                self.progress = 1.0
                self.statusMessage = "导出完成：\(result.totalGroups) 个群聊，共 \(result.totalMessages) 条明文消息"
            } catch {
                self.errorMessage = "导出失败：\(error.localizedDescription)"
                self.isBusy = false
            }
        }
    }

    // MARK: - Annual Report

    /// Years that have messages, newest first (falls back to the current year).
    var availableReportYears: [Int] {
        let calendar = Calendar.current
        let current = calendar.component(.year, from: Date())
        let firsts = groups.compactMap(\.firstMessageTime)
        guard let earliest = firsts.min() else { return [current] }
        let firstYear = calendar.component(.year, from: Date(timeIntervalSince1970: TimeInterval(earliest)))
        return Array((min(firstYear, current)...current).reversed())
    }

    func generateAnnualReport() {
        guard let reader, !isGeneratingAnnualReport else { return }
        guard annualIncludePrivateChats || annualIncludeGroups else {
            annualError = "请至少选择私聊或群聊中的一项"
            return
        }
        annualError = nil
        lastAnnualReportURL = nil
        isGeneratingAnnualReport = true
        annualProgress = 0.01
        annualStatus = "准备生成 \(annualReportYear) 年度总结…"

        let options = AnnualReportOptions(
            year: annualReportYear,
            includePrivateChats: annualIncludePrivateChats,
            includeGroups: annualIncludeGroups,
            topContactCount: annualTopCount,
            topGroupCount: annualTopCount,
            useOnDeviceAI: annualUseOnDeviceAI
        )
        let summarizer = annualUseOnDeviceAI ? ConversationSummarizerFactory.makeOnDeviceIfAvailable() : nil
        let outputDir = outputDirectory.appendingPathComponent("年度总结_\(annualReportYear)", isDirectory: true)
        let currentReader = reader

        annualReportTask = Task {
            do {
                let output = try await Task.detached(priority: .userInitiated) {
                    let report = try await AnnualReportBuilder.build(
                        reader: currentReader,
                        options: options,
                        summarizer: summarizer
                    ) { pct, msg in
                        Task { @MainActor in
                            self.annualProgress = pct
                            self.annualStatus = msg
                        }
                    }
                    return try AnnualReportHTMLRenderer.write(report, to: outputDir)
                }.value
                self.lastAnnualReportURL = output.htmlURL
                self.annualProgress = 1
                self.annualStatus = "年度总结已生成"
                self.isGeneratingAnnualReport = false
                NSWorkspace.shared.open(output.htmlURL)
            } catch is CancellationError {
                self.annualStatus = "已取消"
                self.isGeneratingAnnualReport = false
            } catch {
                self.annualError = "生成失败：\(error.localizedDescription)"
                self.annualStatus = ""
                self.isGeneratingAnnualReport = false
            }
        }
    }

    func cancelAnnualReport() {
        annualReportTask?.cancel()
    }

    func chooseOutputDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "选择导出目录"
        if panel.runModal() == .OK, let url = panel.url {
            outputDirectory = url
        }
    }

    func revealInFinder(_ path: String) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }
}
