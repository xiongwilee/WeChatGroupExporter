import AppKit
import SwiftUI

@main
struct WeChatGroupExporterApp: App {
    @State private var appState = AppState()

    init() {
        // Ensure foreground GUI activation even when launched directly via `swift run`
        NSApplication.shared.setActivationPolicy(.regular)
        if let iconURL = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
           let iconImage = NSImage(contentsOf: iconURL) {
            NSApplication.shared.applicationIconImage = iconImage
        }
        NSApplication.shared.activate(ignoringOtherApps: true)
    }

    var body: some Scene {
        WindowGroup("微信聊天导出助手") {
            ContentView(state: appState)
                .frame(minWidth: 980, minHeight: 640)
        }
        .defaultSize(width: 1180, height: 760)
        .commands {
            CommandGroup(after: .newItem) {
                Button("数据源与解密向导...") {
                    appState.showSetupSheet = true
                }
                .keyboardShortcut("o", modifiers: [.command])

                Button("导出所选群聊") {
                    appState.exportSelectedGroups()
                }
                .keyboardShortcut("e", modifiers: [.command])
                .disabled(appState.selectedGroupIDs.isEmpty || !appState.hasLoadedData)

                Button("生成年度总结...") {
                    appState.showAnnualReportSheet = true
                }
                .keyboardShortcut("y", modifiers: [.command, .shift])
                .disabled(!appState.hasLoadedData)
            }
        }
    }
}
