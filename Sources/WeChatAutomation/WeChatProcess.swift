import AppKit

/// Closing the personal WeChat, including the page processes that can outlive it. WeCom (企业微信) may run
/// page processes of the same name, so they are told apart by where they belong.
public enum WeChatProcess {
    static let main = #"WeChat\.app/Contents/MacOS/WeChat( |$)"#
    static let pages = #"(WeChat\.app/Contents/|com\.tencent\.xinWeChat/).*WeChatAppEx"#

    public enum State: Sendable { case running, pagesLeft, gone }

    public static func state() async -> State {
        await Task.detached {
            if matches("/usr/bin/pgrep", main) { return .running }
            return matches("/usr/bin/pgrep", pages) ? .pagesLeft : .gone
        }.value
    }

    /// Asks WeChat to quit, as its own menu would.
    @MainActor
    public static func quit(force: Bool = false) {
        for app in NSRunningApplication.runningApplications(withBundleIdentifier: WeChatReplySender.bundleID) {
            if force { app.forceTerminate() } else { app.terminate() }
        }
    }

    /// Ends page processes whose WeChat is gone already.
    public static func endLeftoverPages() async {
        await Task.detached { _ = matches("/usr/bin/pkill", pages) }.value
    }

    private static func matches(_ tool: String, _ pattern: String) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = ["-U", String(getuid()), "-f", pattern]
        process.standardOutput = FileHandle.nullDevice
        // Without an answer, assume it still runs.
        guard (try? process.run()) != nil else { return true }
        process.waitUntilExit()
        return process.terminationStatus == 0
    }
}
