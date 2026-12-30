import SwiftUI
import WeChatAutomation
import WeChatExporterCore

struct ContentView: View {
    @Bindable var state: AppState
    @State private var showMembersPopover = false
    @State private var showsNewestMessage = true

    var body: some View {
        NavigationSplitView {
            VStack(spacing: 0) {
                Picker("", selection: $state.section) {
                    ForEach(AppSection.allCases) { section in
                        Text(section == .automation && state.automation.attentionCount > 0 ? "\(section.rawValue) (\(state.automation.attentionCount))" : section.rawValue).tag(section)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .padding(10)
                switch state.section {
                case .chats: sidebarView
                case .automation: AutomationSidebar(automation: state.automation)
                }
            }
            .frame(maxHeight: .infinity, alignment: .top)
            .navigationSplitViewColumnWidth(min: 290, ideal: 330, max: 420)
        } detail: {
            switch state.section {
            case .chats: detailView
            case .automation: AutomationDetail(state: state, automation: state.automation)
            }
        }
        .toolbar {
            ToolbarItemGroup(placement: .automatic) {
                if state.hasLoadedData, state.section == .chats {
                    Button {
                        state.showAnnualReportSheet = true
                    } label: {
                        Label("年度总结", systemImage: "sparkles.rectangle.stack")
                    }
                    .help("生成微信年度总结网页")
                }
                SettingsLink {
                    Label("设置", systemImage: "gearshape")
                }
                .help("微信数据、发件邮箱、连接和后台运行")
            }
        }
        .sheet(isPresented: $state.showSetupSheet) {
            SetupWizardView(state: state)
        }
        .sheet(isPresented: $state.showAnnualReportSheet) {
            AnnualReportSheet(state: state)
        }
        .sheet(isPresented: Bindable(state.videoDownloads).showsHelperGuide) {
            ChannelsConnectSheet(downloads: state.videoDownloads)
        }
    }

    // MARK: - Left Sidebar (Group List with Multi-Select)

    private var dataStatus: String {
        let count = "\(state.groups.count) 个群聊"
        if state.isRefreshing { return "\(count) · 正在更新…" }
        guard let date = state.dataAsOf else { return "\(count) · 不随微信更新" }
        let time = date.formatted(date: Calendar.current.isDateInToday(date) ? .omitted : .abbreviated, time: .shortened)
        return "\(count) · 截至 \(time)"
    }

    private var sidebarView: some View {
        VStack(spacing: 0) {
            // Active Source Banner
            HStack(spacing: 8) {
                Image(systemName: state.hasLoadedData ? "checkmark.circle.fill" : "tray")
                    .foregroundStyle(state.hasLoadedData ? .green : .secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(state.activeSourceLabel)
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                    if state.hasLoadedData {
                        Text(dataStatus)
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .help("微信 \(state.activeStorageVersion.rawValue)")
                    }
                }
                Spacer()
                if state.hasLoadedData {
                    Button {
                        state.refreshNow()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .controlSize(.mini)
                    .disabled(state.isRefreshing || state.isBusy)
                    .help(state.dataAsOf == nil ? "重新读取这个目录（⌘R）" : "读取微信里的最新消息（⌘R）")
                    .accessibilityLabel("刷新聊天数据")
                }
                Button(state.hasLoadedData ? "切换" : "连接") {
                    state.showSetupSheet = true
                }
                .controlSize(.mini)
            }
            .padding(10)
            .background(Color(nsColor: .controlBackgroundColor))

            Divider()

            // Search + Sort
            VStack(spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                    TextField("搜索群名称、成员或群ID...", text: $state.groupSearchText)
                        .textFieldStyle(.plain)
                    if !state.groupSearchText.isEmpty {
                        Button {
                            state.groupSearchText = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 7))

                HStack {
                    Button("全选") { state.selectAllFilteredGroups() }
                        .controlSize(.mini)
                    Button("清空") { state.deselectAllGroups() }
                        .controlSize(.mini)
                    Text("已选 \(state.selectedGroupIDs.count) 群")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.green)
                    Spacer()
                    Picker("", selection: $state.groupSort) {
                        ForEach(GroupSortOption.allCases) { opt in
                            Text(opt.rawValue).tag(opt)
                        }
                    }
                    .labelsHidden()
                    .controlSize(.mini)
                    .frame(width: 102)
                }
            }
            .padding(10)

            Divider()

            // Group List
            if state.filteredGroups.isEmpty {
                ContentUnavailableView(
                    state.hasLoadedData ? "无匹配群聊" : "尚未加载微信数据",
                    systemImage: state.hasLoadedData ? "magnifyingglass" : "bubble.left.and.bubble.right",
                    description: Text(state.hasLoadedData ? "请尝试调整搜索关键词" : "在右侧连接本机微信，或体验演示数据")
                )
            } else {
                List(state.filteredGroups, selection: Binding(
                    get: { state.activeGroupID },
                    set: { if $0 != state.activeGroupID { state.selectActiveGroup($0) } }
                )) { group in
                    GroupSidebarRow(
                        group: group,
                        isChecked: state.selectedGroupIDs.contains(group.id),
                        selectedMessageCount: state.selectedMessageIDsByGroup[group.id]?.count,
                        onToggleCheck: { state.toggleGroupSelection(group.id) }
                    )
                    .tag(group.id)
                }
                .listStyle(.sidebar)
            }
        }
    }

    // MARK: - Detail Area

    @ViewBuilder
    private var detailView: some View {
        if !state.hasLoadedData {
            onboardingView
        } else if let group = state.activeGroup {
            VStack(spacing: 0) {
                groupHeaderBar(group)
                Divider()
                messageFilterBar
                Divider()
                messagePreviewList
                Divider()
                bottomExportBar
            }
        } else {
            ContentUnavailableView(
                "请在左侧选择一个群聊",
                systemImage: "person.3.fill",
                description: Text("支持左侧多选群聊批量导出为不加密的 JSON / Markdown / HTML / CSV 明文文件")
            )
        }
    }

    // MARK: - Empty Onboarding View

    private var onboardingView: some View {
        VStack(spacing: 24) {
            if let iconURL = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
               let nsImg = NSImage(contentsOf: iconURL) {
                Image(nsImage: nsImg)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 84, height: 84)
            } else {
                Image(systemName: "bubble.left.and.text.bubble.right.fill")
                    .font(.system(size: 54))
                    .foregroundStyle(.green.gradient)
            }

            VStack(spacing: 6) {
                Text("微信聊天助手")
                    .font(.title.bold())
                Text("macOS 原生版 · 支持微信 4.2 / 4.x / 3.x · 按群/按消息精准导出 · 100% 不加密明文")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 16) {
                onboardingCard(
                    icon: "lock.open.desktopcomputer",
                    title: "本机微信自动解密",
                    subtitle: "检测到微信 \(state.environment.appVersion ?? "未安装")，私有副本安全提密，不改原版应用、不关 SIP",
                    actionTitle: "打开解密向导",
                    prominent: true
                ) {
                    state.showSetupSheet = true
                }

                onboardingCard(
                    icon: "folder.fill",
                    title: "打开已解密目录",
                    subtitle: "直接导入已解密的 db_storage（4.x）或 Message 目录（3.x）立即导出",
                    actionTitle: "选择文件夹",
                    prominent: false
                ) {
                    let panel = NSOpenPanel()
                    panel.canChooseFiles = false
                    panel.canChooseDirectories = true
                    if panel.runModal() == .OK, let url = panel.url {
                        state.loadDecryptedDirectory(url)
                    }
                }

                onboardingCard(
                    icon: "sparkles",
                    title: "实时解密演示体验",
                    subtitle: "一键生成真实 SQLCipher 4 + Zstd 加密群聊库并现场解密、预览和导出",
                    actionTitle: "立即体验",
                    prominent: false
                ) {
                    state.loadEncryptedDemoDataset()
                }
            }
            .frame(maxWidth: 780)

            if state.isBusy {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(state.statusMessage).font(.callout).foregroundStyle(.secondary)
                }
            }
            if let error = state.errorMessage {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
                    .font(.callout)
            }
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func onboardingCard(
        icon: String,
        title: String,
        subtitle: String,
        actionTitle: String,
        prominent: Bool,
        action: @escaping () -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Image(systemName: icon)
                .font(.title2)
                .foregroundStyle(.green)
            Text(title)
                .font(.headline)
            Text(subtitle)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            if prominent {
                Button(actionTitle, action: action)
                    .buttonStyle(.borderedProminent)
                    .tint(.green)
                    .frame(maxWidth: .infinity)
            } else {
                Button(actionTitle, action: action)
                    .buttonStyle(.bordered)
                    .frame(maxWidth: .infinity)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, minHeight: 175, alignment: .topLeading)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.primary.opacity(0.08)))
    }

    // MARK: - Group Header & Filters

    private func groupHeaderBar(_ group: GroupChat) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(group.displayName)
                        .font(.title3.bold())
                    Text("\(group.messageCount) 条消息")
                        .font(.caption)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2)
                        .background(.green.opacity(0.14), in: Capsule())
                        .foregroundStyle(.green)
                }
                HStack(spacing: 12) {
                    Text("群 ID：\(group.username)")
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                    if !group.shardFiles.isEmpty {
                        Text("分片：\(group.shardFiles.joined(separator: ", "))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            Spacer()
            let watching = state.automation.config.rules.filter { rule in rule.scope.mode == .selected && rule.scope.chats.contains { $0.id == group.id } }
            if !watching.isEmpty {
                Menu {
                    ForEach(watching) { rule in
                        Button(rule.name) {
                            state.automation.selection = .rule(rule.id)
                            state.section = .automation
                        }
                    }
                } label: {
                    Label("\(watching.count) 条规则", systemImage: "bolt")
                }
                .fixedSize()
                .help("查看用到这个群的自动化规则")
            }
            Button {
                showMembersPopover.toggle()
            } label: {
                Label("群成员 (\(group.memberCount))", systemImage: "person.2.fill")
            }
            .popover(isPresented: $showMembersPopover) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("群成员名单（\(group.members.count)）")
                        .font(.headline)
                    Divider()
                    ScrollView {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(group.members) { m in
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(m.displayName).font(.callout.weight(.medium))
                                    Text([
                                        m.wxid,
                                        m.remark.isEmpty ? nil : "备注:\(m.remark)",
                                        m.groupNickname.isEmpty ? nil : "群昵称:\(m.groupNickname)",
                                        m.nickName.isEmpty ? nil : "昵称:\(m.nickName)"
                                    ].compactMap { $0 }.joined(separator: " · "))
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                }
                                Divider()
                            }
                        }
                    }
                }
                .padding(14)
                .frame(width: 340, height: 320)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var messageFilterBar: some View {
        VStack(spacing: 6) {
            HStack(spacing: 10) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("在当前群内搜索消息 / 发送者...", text: $state.messageSearchText)
                        .textFieldStyle(.plain)
                    if !state.messageSearchText.isEmpty {
                        Button {
                            state.messageSearchText = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                .frame(maxWidth: 260)

                Picker("发送者", selection: $state.selectedSenderWxid) {
                    Text("全部发送者").tag("")
                    ForEach(state.activeSenders, id: \.wxid) { s in
                        Text("\(s.name) (\(s.wxid))").tag(s.wxid)
                    }
                }
                .frame(maxWidth: 210)

                Toggle("按日期筛选", isOn: $state.enableDateFilter)
                    .toggleStyle(.checkbox)

                if state.enableDateFilter {
                    DatePicker("", selection: $state.filterStartDate, displayedComponents: .date)
                        .labelsHidden()
                        .frame(width: 105)
                    Text("至").font(.caption).foregroundStyle(.secondary)
                    DatePicker("", selection: $state.filterEndDate, displayedComponents: .date)
                        .labelsHidden()
                        .frame(width: 105)
                }

                Spacer()

                Text("显示 \(state.filteredActiveMessages.count) / \(state.activeMessages.count) 条")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            // Message Checkbox Selection Bar
            HStack(spacing: 8) {
                Button {
                    state.selectAllFilteredMessages()
                } label: {
                    Label("全选当前 (\(state.filteredActiveMessages.count))", systemImage: "checklist.checked")
                }
                .controlSize(.small)
                .disabled(state.filteredActiveMessages.isEmpty)

                if state.activeGroupHasManualOrFilteredSelection {
                    Button {
                        state.clearMessageSelectionForActiveGroup()
                    } label: {
                        Label("取消勾选", systemImage: "xmark.circle")
                    }
                    .controlSize(.small)

                    Text("已勾选 \(state.activeGroupSelectedCount) 条（本次仅导出勾选的消息）")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.green)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2)
                        .background(.green.opacity(0.12), in: Capsule())
                } else {
                    Text("未勾选单条消息（将导出本群全部消息；搜索后会自动勾选全部命中项）")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                let videos = state.downloadableMessages
                Button {
                    state.downloadVideos(videos)
                } label: {
                    Label(videos.isEmpty ? "下载视频" : "下载视频 (\(videos.count))", systemImage: "arrow.down.circle")
                }
                .controlSize(.small)
                .disabled(videos.isEmpty)
                .help("把勾选的（没有勾选时是当前显示的）聊天视频和视频号视频存到「\(state.outputDirectory.lastPathComponent)/视频」")

                Button {
                    state.automateCurrentFilter()
                } label: {
                    Label("以后自动处理这类消息", systemImage: "bolt")
                }
                .controlSize(.small)
                .help("用当前的群、搜索词和发送者新建一条自动化规则")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.6))
        .onChange(of: state.messageSearchText) { _, _ in
            state.syncSelectionWithFilterChange()
        }
        .onChange(of: state.selectedSenderWxid) { _, _ in
            state.syncSelectionWithFilterChange()
        }
        .onChange(of: state.enableDateFilter) { _, _ in
            state.syncSelectionWithFilterChange()
        }
        .onChange(of: state.filterStartDate) { _, _ in
            state.syncSelectionWithFilterChange()
        }
        .onChange(of: state.filterEndDate) { _, _ in
            state.syncSelectionWithFilterChange()
        }
        .onChange(of: state.includeSystemMessages) { _, _ in
            if state.isMessageFilterActive {
                state.syncSelectionWithFilterChange()
            }
        }
    }

    // MARK: - Message Preview Stream

    private var messagePreviewList: some View {
        let messages = state.filteredActiveMessages
        return ScrollViewReader { proxy in
            messageList(messages)
                .onAppear { scrollToNewest(proxy) }
                .onChange(of: state.openedChat) { scrollToNewest(proxy) }
                // Follow new messages and search results, but leave someone reading older ones alone.
                .onChange(of: messages.last?.id) { if showsNewestMessage || state.isMessageFilterActive { scrollToNewest(proxy) } }
        }
    }

    private func scrollToNewest(_ proxy: ScrollViewProxy) {
        Task {
            // Rows get their real heights only once they are shown, so the end moves after the first jump.
            for delay in [0, 60, 200] {
                try? await Task.sleep(for: .milliseconds(delay))
                guard let last = state.filteredActiveMessages.last else { return }
                proxy.scrollTo(last.id, anchor: .bottom)
            }
        }
    }

    private func messageList(_ messages: [ChatMessage]) -> some View {
        List(messages) { msg in
            MessageBubbleRow(
                message: msg,
                isChecked: state.isMessageChecked(msg.id),
                onToggleCheck: { state.toggleMessageSelection(msg.id) },
                videoStatus: state.videoDownloads.statuses[msg.id],
                onDownloadVideo: { state.downloadVideos([msg]) },
                onReveal: { state.revealInFinder($0.path) }
            )
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
            .padding(.vertical, 3)
            .onAppear { if msg.id == messages.last?.id { showsNewestMessage = true } }
            .onDisappear { if msg.id == messages.last?.id { showsNewestMessage = false } }
        }
        .listStyle(.plain)
        .background(Color(nsColor: .textBackgroundColor).opacity(0.5))
    }

    // MARK: - Bottom Export Bar

    private var bottomExportBar: some View {
        VStack(spacing: 8) {
            if let result = state.lastExportResult {
                HStack(spacing: 10) {
                    Image(systemName: "checkmark.seal.fill").foregroundStyle(.green)
                    Text("导出成功：\(result.totalGroups) 个群聊，共 \(result.totalMessages) 条无加密明文消息")
                        .font(.callout.weight(.medium))
                    Spacer()
                    Button("在 Finder 中打开") {
                        state.revealInFinder(result.outputRoot)
                    }
                    .controlSize(.small)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(.green.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
            }

            VideoDownloadsBar(downloads: state.videoDownloads) { state.revealInFinder($0.path) }

            if let error = state.errorMessage {
                HStack {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                    Spacer()
                }
            }

            HStack(spacing: 12) {
                HStack(spacing: 6) {
                    Text("明文格式:").font(.caption.weight(.medium)).foregroundStyle(.secondary)
                    ForEach(ExportFormat.allCases) { format in
                        let isOn = state.selectedFormats.contains(format)
                        Button {
                            if isOn {
                                state.selectedFormats.remove(format)
                            } else {
                                state.selectedFormats.insert(format)
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: isOn ? "checkmark.square.fill" : "square")
                                Text(format.rawValue)
                            }
                            .font(.caption.weight(.medium))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(isOn ? Color.green.opacity(0.15) : Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
                            .foregroundStyle(isOn ? .green : .primary)
                        }
                        .buttonStyle(.plain)
                        .help(format.subtitle)
                    }
                }

                Toggle("含系统消息", isOn: $state.includeSystemMessages)
                    .toggleStyle(.checkbox)
                    .font(.caption)

                Spacer()

                Button {
                    state.chooseOutputDirectory()
                } label: {
                    Label(state.outputDirectory.lastPathComponent, systemImage: "folder")
                        .font(.caption)
                }
                .help("导出目标路径：\(state.outputDirectory.path)")

                Button {
                    state.exportSelectedGroups()
                } label: {
                    if state.isBusy {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text("导出中...")
                        }
                    } else {
                        Label(state.exportButtonTitle, systemImage: "square.and.arrow.up.fill")
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(.green)
                .disabled(state.isBusy || state.selectedGroupIDs.isEmpty || state.selectedFormats.isEmpty)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

// MARK: - Subviews

struct GroupSidebarRow: View {
    let group: GroupChat
    let isChecked: Bool
    let selectedMessageCount: Int?
    let onToggleCheck: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Button(action: onToggleCheck) {
                Image(systemName: isChecked ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(isChecked ? .green : .secondary)
            }
            .buttonStyle(.plain)

            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text(group.displayName)
                        .font(.callout.weight(.semibold))
                        .lineLimit(1)
                    Spacer()
                    if let picked = selectedMessageCount {
                        Text("已勾 \(picked)")
                            .font(.caption2.monospacedDigit().weight(.medium))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(.green.opacity(0.16), in: Capsule())
                            .foregroundStyle(.green)
                    } else {
                        Text("\(group.messageCount)")
                            .font(.caption2.monospacedDigit())
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(.secondary.opacity(0.14), in: Capsule())
                    }
                }
                if !group.lastMessagePreview.isEmpty {
                    Text(group.lastMessagePreview)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                HStack(spacing: 6) {
                    Text("\(group.memberCount)人")
                    if let ts = group.lastMessageTime, ts > 0 {
                        Text("·")
                        Text(Date(timeIntervalSince1970: TimeInterval(ts)), format: .dateTime.month().day().hour().minute())
                    }
                }
                .font(.caption2)
                .foregroundStyle(.tertiary)
            }
        }
        .padding(.vertical, 3)
    }
}

struct MessageBubbleRow: View {
    let message: ChatMessage
    let isChecked: Bool
    let onToggleCheck: () -> Void
    let videoStatus: VideoDownloads.Status?
    let onDownloadVideo: () -> Void
    let onReveal: (URL) -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Button(action: onToggleCheck) {
                Image(systemName: isChecked ? "checkmark.square.fill" : "square")
                    .font(.title3)
                    .foregroundStyle(isChecked ? .green : .secondary.opacity(0.6))
            }
            .buttonStyle(.plain)
            .padding(.top, 6)
            .help(isChecked ? "取消勾选此消息" : "勾选此消息（勾选后仅导出已勾选消息）")

            bubbleContent
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 2)
        .background(
            isChecked ? Color.green.opacity(0.06) : Color.clear,
            in: RoundedRectangle(cornerRadius: 8)
        )
    }

    @ViewBuilder
    private var bubbleContent: some View {
        if message.messageType == 10000 || message.messageType == 10002 {
            HStack {
                Spacer()
                Text("\(message.localTime) · \(message.content)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(Color.secondary.opacity(0.1), in: Capsule())
                Spacer()
            }
        } else {
            HStack(alignment: .top, spacing: 10) {
                if message.sender.isSelf { Spacer(minLength: 60) }

                if !message.sender.isSelf {
                    avatarCircle
                }

                VStack(alignment: message.sender.isSelf ? .trailing : .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(message.sender.displayName)
                            .font(.caption.weight(.semibold))
                        Text(message.sender.wxid)
                            .font(.system(.caption2, design: .monospaced))
                            .foregroundStyle(.secondary)
                        Text(message.localTime)
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        if let quoted = message.quoted {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("引用 \(quoted.senderName)：")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                Text(quoted.content)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(3)
                            }
                            .padding(6)
                            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
                        }

                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            if message.messageType != 1 {
                                Text(message.messageTypeLabel)
                                    .font(.caption2.weight(.medium))
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(Color.green.opacity(0.18), in: RoundedRectangle(cornerRadius: 4))
                                    .foregroundStyle(.green)
                            }
                            Text(message.content)
                                .font(.body)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }

                        if let link = message.link, let urlStr = link.url, let url = URL(string: urlStr) {
                            Link(destination: url) {
                                Label(link.title, systemImage: "link")
                                    .font(.caption)
                            }
                        }

                        if ChatVideo.isPossible(message) {
                            VideoDownloadControl(status: videoStatus, onDownload: onDownloadVideo, onReveal: onReveal)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(
                        message.sender.isSelf
                            ? Color.green.opacity(0.22)
                            : Color(nsColor: .controlBackgroundColor),
                        in: RoundedRectangle(cornerRadius: 10)
                    )
                }

                if message.sender.isSelf {
                    avatarCircle
                } else {
                    Spacer(minLength: 60)
                }
            }
        }
    }

    private var avatarCircle: some View {
        let initial = String(message.sender.displayName.prefix(1)).uppercased()
        return Text(initial.isEmpty ? "?" : initial)
            .font(.callout.bold())
            .foregroundStyle(.white)
            .frame(width: 34, height: 34)
            .background(avatarColor(for: message.sender.wxid), in: RoundedRectangle(cornerRadius: 8))
    }

    private func avatarColor(for seed: String) -> Color {
        let palette: [Color] = [.blue, .green, .orange, .purple, .pink, .teal, .indigo, .brown]
        let hash = seed.unicodeScalars.reduce(0) { ($0 &* 31) &+ Int($1.value) }
        return palette[abs(hash) % palette.count]
    }
}
