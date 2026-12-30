import AppKit
import SwiftUI
import WeChatAutomation
import WeChatExporterCore

@main
enum AppEntry {
    static func main() {
        // The login item of earlier versions ran the app every 15 minutes. Do one round and leave.
        if CommandLine.arguments.contains(BackgroundAgent.legacyArgument) {
            let done = DispatchSemaphore(value: 0)
            Task.detached {
                let store = AutomationStore()
                if let lock = store.acquireLock(), let engine = try? AutomationEngine(store: store) {
                    await engine.tick()
                    await engine.stop()
                    withExtendedLifetime(lock) {}
                }
                done.signal()
            }
            done.wait()
            exit(0)
        }
        WeChatGroupExporterApp.main()
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    static let startsInBackground = AppUpdater.consumeBackgroundRelaunch() || CommandLine.arguments.contains(BackgroundAgent.argument)
    static let mainWindowID = "main"
    /// SwiftUI only hands out this action inside a scene; reopening from the Dock or Finder needs it here.
    static var openMainWindow: (() -> Void)?
    /// Set when the app really has to go: asked for in the menu bar, or an update is being installed.
    static var isQuitting = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        let running = AppState.shared.automation.start()
        // Another copy is already at work.
        if Self.startsInBackground, !running { exit(0) }
        AppUpdater.shared.start()
        ChannelsConnection.restoreNetwork()
        guard Self.startsInBackground else { return }
        for window in NSApp.windows where window.canBecomeMain { window.close() }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// ⌘Q leaves the automation running in the menu bar when the person asked for that. Logging out always quits.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let systemQuit = NSAppleEventManager.shared().currentAppleEvent?.attributeDescriptor(forKeyword: AEKeyword(kAEQuitReason)) != nil
        if Self.isQuitting || systemQuit || !AppState.shared.automation.keepsRunning { return .terminateNow }
        for window in NSApp.windows where window.canBecomeMain { window.close() }
        NSApp.setActivationPolicy(.accessory)
        return .terminateCancel
    }

    func applicationWillTerminate(_ notification: Notification) {
        AppState.shared.automation.shutDown()
        AppState.shared.videoDownloads.channels.disconnect()
        AppState.shared.removeWorkingCopies()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        NSApp.setActivationPolicy(.regular)
        if !NSApp.windows.contains(where: { $0.canBecomeMain && $0.isVisible }) { Self.openMainWindow?() }
        return true
    }

    func quitCompletely() {
        Self.isQuitting = true
        NSApp.terminate(nil)
    }
}

struct WeChatGroupExporterApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @Environment(\.openWindow) private var openWindow
    @Bindable private var appState = AppState.shared

    init() {
        if AppDelegate.startsInBackground {
            NSApplication.shared.setActivationPolicy(.accessory)
            return
        }
        // Ensure foreground GUI activation even when launched directly via `swift run`
        NSApplication.shared.setActivationPolicy(.regular)
        if let iconURL = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
           let iconImage = NSImage(contentsOf: iconURL) {
            NSApplication.shared.applicationIconImage = iconImage
        }
        NSApplication.shared.activate(ignoringOtherApps: true)
    }

    private func showMainWindow(_ section: AppSection? = nil) {
        if let section { appState.section = section }
        NSApp.setActivationPolicy(.regular)
        openWindow(id: AppDelegate.mainWindowID)
        NSApp.activate(ignoringOtherApps: true)
    }

    var body: some Scene {
        Window("微信聊天助手", id: AppDelegate.mainWindowID) {
            ContentView(state: appState)
                .frame(minWidth: 980, minHeight: 640)
                .onAppear { AppDelegate.openMainWindow = { openWindow(id: AppDelegate.mainWindowID) } }
        }
        .defaultSize(width: 1180, height: 760)
        .commands {
            CommandGroup(after: .appInfo) {
                Button("检查更新...") { AppUpdater.shared.check() }.disabled(!AppUpdater.shared.isAvailable)
            }
            CommandGroup(after: .newItem) {
                Button("连接微信数据...") {
                    showMainWindow()
                    appState.showSetupSheet = true
                }
                .keyboardShortcut("o", modifiers: [.command])

                Button("刷新聊天数据") { appState.refreshNow() }
                    .keyboardShortcut("r", modifiers: [.command])
                    .disabled(!appState.hasLoadedData || appState.isRefreshing || appState.isBusy || appState.section != .chats)

                Button("导出所选群聊") {
                    appState.exportSelectedGroups()
                }
                .keyboardShortcut("e", modifiers: [.command])
                .disabled(appState.selectedGroupIDs.isEmpty || !appState.hasLoadedData || appState.section != .chats)

                Button("生成年度总结...") {
                    showMainWindow(.chats)
                    appState.showAnnualReportSheet = true
                }
                .keyboardShortcut("y", modifiers: [.command, .shift])
                .disabled(!appState.hasLoadedData)
            }
            CommandGroup(before: .sidebar) {
                Button("聊天") { showMainWindow(.chats) }.keyboardShortcut("1", modifiers: [.command])
                Button("自动化") { showMainWindow(.automation) }.keyboardShortcut("2", modifiers: [.command])
                Divider()
            }
        }

        Settings {
            SettingsView(state: appState, automation: appState.automation)
        }

        MenuBarExtra(isInserted: .constant(appState.automation.config.rules.contains(where: \.enabled))) {
            let automation = appState.automation
            Text(automation.status.summary(rules: automation.config.runnableRules.count).text)
            Button(automation.attentionCount > 0 ? "\(automation.attentionCount) 条需要处理..." : "运行动态...") {
                automation.selection = .activity
                showMainWindow(.automation)
            }
            if let version = AppUpdater.shared.waitingVersion {
                Button("安装新版本 \(version)...") { AppUpdater.shared.check() }
            }
            Divider()
            Button(automation.config.paused ? "继续运行" : "全部暂停") { automation.config.paused.toggle() }
            Button("打开主窗口") { showMainWindow() }
            Divider()
            Button("完全退出") { delegate.quitCompletely() }
        } label: {
            let automation = appState.automation
            Image(systemName: automation.config.paused ? "pause.circle" : "bolt.circle")
                .onAppear { AppDelegate.openMainWindow = { openWindow(id: AppDelegate.mainWindowID) } }
            if automation.attentionCount > 0 { Text("\(automation.attentionCount)") }
        }
    }
}
