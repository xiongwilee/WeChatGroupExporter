import AppKit
import Observation
import SwiftUI
import WeChatAutomation
import WeChatExporterCore

/// Connects to WeChat's Channels page while videos are being looked up: certificate, helper, network
/// setting, WeChat. Everything but the certificate is undone on disconnect.
@MainActor
@Observable
final class ChannelsConnection {
    enum Step: Int, CaseIterable {
        case certificate, quit, helper, network, page
        var title: String {
            switch self {
            case .certificate: "确认本机证书"
            case .quit: "退出微信"
            case .helper: "启动视频号助手"
            case .network: "重新打开微信"
            case .page: "打开视频号"
            }
        }
    }
    enum Phase: Equatable {
        case off
        case working(Step)
        case on
        case failed(Step, String)
    }

    private(set) var phase = Phase.off
    /// What is going on within the current step, and since when the step runs.
    private(set) var activity = ""
    private(set) var stepStarted = Date()
    private(set) var canForceQuit = false
    private(set) var helper: ChannelsHelper?
    private(set) var hasCertificate = false
    @ObservationIgnored private var process: Process?
    /// Closing it, also by crashing, ends the helper.
    @ObservationIgnored private var lifeline: Pipe?
    @ObservationIgnored private var closedWeChat = false
    @ObservationIgnored private var task: Task<Void, Never>?
    private static let restoreKey = "channelsProxyToRestore"
    private static let wechatID = "com.tencent.xinWeChat"

    private static let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("WeChatGroupExporter/Channels", isDirectory: true)
    private static var certificateFile: URL { folder.appendingPathComponent("channels-ca.pem") }
    private static var tool: URL { Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/ChannelsHelper") }

    /// Connected before, but the Channels page in WeChat was closed. Only that has to be opened again.
    var needsOnlyPage: Bool { phase == .off && helper != nil && process?.isRunning == true }

    init() { hasCertificate = ChannelsCertificate(pem: Self.certificateFile)?.isTrusted == true }

    func connect(then done: @escaping @MainActor () -> Void) {
        if case .working = phase { return }
        if phase == .on { return done() }
        task = Task {
            var step = Step.certificate
            do {
                try await run {
                    step = $0
                    (activity, stepStarted, canForceQuit) = ("", Date(), false)
                    phase = .working($0)
                }
                phase = .on
                done()
            } catch {
                tearDown()
                reopenWeChat()
                phase = error is CancellationError ? .off : .failed(step, error.localizedDescription)
            }
        }
    }

    func cancel() {
        if let task, case .working = phase { task.cancel() } else { disconnect() }
    }

    /// A lookup failed because nothing answers any more.
    func lost() {
        if process?.isRunning == true { phase = .off } else { disconnect() }
    }

    func disconnect() {
        tearDown()
        phase = .off
    }

    func removeCertificate() async throws {
        disconnect()
        guard let certificate = ChannelsCertificate(pem: Self.certificateFile) else { return }
        try await Task.detached { try certificate.remove() }.value
        try? FileManager.default.removeItem(at: Self.folder)
        hasCertificate = false
    }

    private func run(_ enter: (Step) -> Void) async throws {
        if process?.isRunning != true || helper == nil {
            tearDown()
            try await prepare(enter)
        }
        enter(.page)
        try await waitForPage()
    }

    private func prepare(_ enter: (Step) -> Void) async throws {
        enter(.certificate)
        guard FileManager.default.isExecutableFile(atPath: Self.tool.path) else { throw ChatVideoError.setupFailed("这个版本没有带视频号助手，请重新安装") }
        let tool = Self.tool, folder = Self.folder
        let made = await Task.detached { () -> Bool in
            let process = Process()
            process.executableURL = tool
            process.arguments = ["certificate", "-dir", folder.path]
            guard (try? process.run()) != nil else { return false }
            process.waitUntilExit()
            return process.terminationStatus == 0
        }.value
        guard made, let certificate = ChannelsCertificate(pem: Self.certificateFile) else { throw ChatVideoError.setupFailed("没能生成本机证书") }
        if !certificate.isTrusted {
            report("请在系统弹窗里输入密码，或使用触控 ID。")
            try await Task.detached { try certificate.trust() }.value
        }
        hasCertificate = true
        try Task.checkCancellation()

        enter(.quit)
        guard let wechat = NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.wechatID) else { throw ChatVideoError.setupFailed("这台 Mac 上没有安装微信") }
        // WeChat keeps pages it opened before, so it has to start after us.
        try await quitWeChat()

        enter(.helper)
        report("正在清理旧的视频号页面缓存…")
        let (pac, upstream) = SystemProxy.current()
        let port = try await startHelper(otherwise: pac, upstream: upstream)

        enter(.network)
        report("正在设置网络，系统可能会要求输入密码…")
        let saved = try SystemProxy().prepare(url: "http://127.0.0.1:\(port)/proxy.pac")
        // Written first: if the app dies in between, the next launch puts it back.
        UserDefaults.standard.set(try JSONEncoder().encode(saved), forKey: Self.restoreKey)
        try await Task.detached { try SystemProxy().apply(saved) }.value
        try Task.checkCancellation()
        report("正在打开微信…")
        _ = try await NSWorkspace.shared.openApplication(at: wechat, configuration: NSWorkspace.OpenConfiguration())
        closedWeChat = false
    }

    /// Someone whose connection failed should not be left without WeChat.
    private func reopenWeChat() {
        guard closedWeChat, let wechat = NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.wechatID) else { return }
        closedWeChat = false
        NSWorkspace.shared.openApplication(at: wechat, configuration: NSWorkspace.OpenConfiguration())
    }

    private func waitForPage() async throws {
        guard let helper else { throw ChatVideoError.helperMissing }
        var pressed: Date?
        let start = Date()
        var looked = Date.distantPast
        report(WeChatReplySender.hasPermission ? "等待微信就绪。要求登录时请先登录，之后会自动点开视频号。" : "请登录微信，然后点左侧的「视频号」。")
        while Date().timeIntervalSince(start) < 300 {
            try await Task.sleep(for: .seconds(0.5))
            guard process?.isRunning == true else { throw ChatVideoError.setupFailed("视频号助手意外退出") }
            do { return try await helper.checkConnection() } catch ChatVideoError.helperNotConnected {}
            // Give an opened page time to load before trying again.
            guard Date().timeIntervalSince(looked) > 1.5, pressed.map({ Date().timeIntervalSince($0) > 20 }) ?? true else { continue }
            if pressed != nil { report("视频号还没有连上，请在微信里随便播放一个视频。") }
            looked = Date()
            if ChannelsPage.open() {
                if pressed == nil { report("已点开视频号，正在等页面加载…") }
                pressed = Date()
            } else if pressed == nil, Date().timeIntervalSince(start) > 20 {
                report("没有自动点开视频号。请确认微信已登录，然后点左侧的「视频号」。")
            }
        }
        throw ChatVideoError.setupFailed("微信的视频号一直没有连上")
    }

    private func quitWeChat() async throws {
        guard await WeChatProcess.state() != .gone else { return }
        closedWeChat = true
        report("正在请微信退出…")
        WeChatProcess.quit()
        let start = Date()
        var askedPages = false
        while true {
            let state = await WeChatProcess.state(), waited = Date().timeIntervalSince(start)
            if state == .gone { break }
            if state == .pagesLeft, !askedPages {
                askedPages = true
                canForceQuit = false
                report("微信已退出，正在结束它的后台网页…")
                await WeChatProcess.endLeftoverPages()
            } else if state == .running, waited > 6, !canForceQuit {
                canForceQuit = true
                report("微信还没有退出，请看看它是不是在等你确认。")
            }
            if waited > 90 { throw ChatVideoError.setupFailed("微信没有完全退出，请手动退出微信后再试") }
            try await Task.sleep(for: .seconds(0.2))
        }
        canForceQuit = false
    }

    /// Only on the person's click: text not sent yet may be lost.
    func forceQuitWeChat() {
        canForceQuit = false
        report("正在强制退出微信…")
        WeChatProcess.quit(force: true)
    }

    private func report(_ text: String) { activity = text }

    private func startHelper(otherwise: String, upstream: String?) async throws -> Int {
        let process = Process(), input = Pipe(), output = Pipe()
        let token = (0..<32).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
        process.executableURL = Self.tool
        process.arguments = ["serve", "-dir", Self.folder.path, "-otherwise", otherwise] + (upstream.map { ["-upstream", $0] } ?? [])
        process.environment = ["HOME": NSHomeDirectory(), "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "CHANNELS_HELPER_TOKEN": token]
        process.standardInput = input
        process.standardOutput = output
        let problems = Pipe()
        process.standardError = problems
        do { try process.run() } catch {
            throw ChatVideoError.setupFailed("系统没有允许视频号助手运行（\(error.localizedDescription)）。公司电脑可能限制了程序运行")
        }
        (self.process, lifeline) = (process, input)
        let reader = output.fileHandleForReading, errors = problems.fileHandleForReading
        // Ends as well when the helper exits.
        let text = await Task.detached { () -> String in
            var text = ""
            while !text.contains("\n") {
                let part = reader.availableData
                if part.isEmpty { break }
                text += String(decoding: part, as: UTF8.self)
            }
            return text
        }.value
        guard let port = ((try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any])?["port"] as? Int else {
            process.terminate()
            let (reason, killed) = await Task.detached { () -> (String, Bool) in
                let reason = String(decoding: errors.readDataToEndOfFile(), as: UTF8.self)
                process.waitUntilExit()
                return (reason, process.terminationReason == .uncaughtSignal && process.terminationStatus == SIGKILL)
            }.value
            if killed { throw ChatVideoError.setupFailed("视频号助手刚启动就被系统或安全软件结束了。公司电脑可能限制了程序运行") }
            let detail = (reason + text).trimmingCharacters(in: .whitespacesAndNewlines).prefix(200)
            throw ChatVideoError.setupFailed("视频号助手启动出错\(detail.isEmpty ? "" : "：\(detail)")")
        }
        // Nothing is read from it later, and a full pipe must not stall the helper.
        errors.readabilityHandler = { if $0.availableData.isEmpty { $0.readabilityHandler = nil } }
        helper = ChannelsHelper(port: port, token: token)
        return port
    }

    private func tearDown() {
        Self.restoreNetwork()
        try? lifeline?.fileHandleForWriting.close()
        process?.terminate()
        (process, lifeline, helper) = (nil, nil, nil)
    }

    /// Also called at launch, for a run that ended without cleaning up.
    static func restoreNetwork() {
        guard let data = UserDefaults.standard.data(forKey: restoreKey), let saved = try? JSONDecoder().decode(SystemProxy.Saved.self, from: data) else { return }
        do {
            try SystemProxy().restore(saved)
            UserDefaults.standard.removeObject(forKey: restoreKey)
        } catch {} // Tried again at the next launch.
    }
}

/// Says what connecting does, does it, and carries on with the waiting videos.
/// A sheet, because long text inside the main window makes the split view outgrow it.
struct ChannelsConnectSheet: View {
    let downloads: VideoDownloads
    @State private var canPress = WeChatReplySender.hasPermission
    private var connection: ChannelsConnection { downloads.channels }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text("连接视频号").font(.title3.bold())
                Text("视频地址只能从微信自己的视频号页面取得。连上后会自动下载等待中的 \(downloads.stalled.count) 个视频。").foregroundStyle(.secondary)
            }
            if connection.phase == .off { explanation } else { progress }
            HStack {
                if case .working = connection.phase { ProgressView().controlSize(.small) }
                Spacer()
                Button("取消") {
                    connection.cancel()
                    downloads.showsHelperGuide = false
                }
                .keyboardShortcut(.cancelAction)
                switch connection.phase {
                case .off: Button("开始连接", action: start).keyboardShortcut(.defaultAction)
                case .failed: Button("重试", action: start).keyboardShortcut(.defaultAction)
                default: EmptyView()
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(20)
        .frame(width: 480)
        .interactiveDismissDisabled()
        .task {
            if connection.needsOnlyPage { start() }
            // The permission is given in System Settings while this is open.
            while !Task.isCancelled {
                canPress = WeChatReplySender.hasPermission
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private func start() {
        connection.connect { downloads.resumeStalled() }
    }

    private var explanation: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !connection.hasCertificate {
                Label("安装一张本机证书，系统会请你确认。它只对视频号的两个域名有效，可以随时在设置里移除。", systemImage: "checkmark.shield")
            }
            Label("微信会退出并重新打开一次，可能需要重新登录。请先发出没写完的消息。", systemImage: "arrow.triangle.2.circlepath")
            Label("下载期间，只有视频号页面的流量会经过本机助手；用完自动恢复网络设置。", systemImage: "network")
            HStack(alignment: .firstTextBaseline) {
                Label(canPress ? "会自动在微信里打开视频号。" : "允许「辅助功能」后，可以自动在微信里打开视频号；不允许就自己点一下。", systemImage: canPress ? "checkmark.circle" : "hand.tap")
                if !canPress { Button("去授权") { WeChatReplySender.requestPermission() }.controlSize(.small) }
            }
        }
        .font(.callout)
    }

    private var progress: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(ChannelsConnection.Step.allCases, id: \.self) { step in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    icon(step).frame(width: 18)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(step.title)
                        if case .failed(step, let reason) = connection.phase { Text(reason).font(.callout).foregroundStyle(.red) }
                        if case .working(step) = connection.phase {
                            if !connection.activity.isEmpty { Text(connection.activity).font(.callout).foregroundStyle(.secondary) }
                            if step == .quit, connection.canForceQuit {
                                Button("强制退出微信") { connection.forceQuitWeChat() }.controlSize(.small).help("没有发出的文字可能会丢失")
                            }
                        }
                    }
                    Spacer(minLength: 0)
                    if case .working(step) = connection.phase {
                        // Shows that it is still going on.
                        TimelineView(.periodic(from: connection.stepStarted, by: 1)) { time in
                            let seconds = Int(time.date.timeIntervalSince(connection.stepStarted))
                            if seconds >= 2 { Text("\(seconds) 秒").font(.callout.monospacedDigit()).foregroundStyle(.tertiary) }
                        }
                    }
                }
            }
        }
    }

    private var current: (step: Int, failed: Bool) {
        switch connection.phase {
        case .off: (-1, false)
        case .working(let step): (step.rawValue, false)
        case .failed(let step, _): (step.rawValue, true)
        case .on: (ChannelsConnection.Step.allCases.count, false)
        }
    }

    private func icon(_ step: ChannelsConnection.Step) -> some View {
        let (now, failed) = current
        let name = step.rawValue < now ? "checkmark.circle.fill" : step.rawValue > now ? "circle" : failed ? "xmark.circle.fill" : "arrow.right.circle.fill"
        return Image(systemName: name).foregroundStyle(step.rawValue < now ? Color.green : step.rawValue > now ? .secondary : failed ? .red : .accentColor)
    }
}
