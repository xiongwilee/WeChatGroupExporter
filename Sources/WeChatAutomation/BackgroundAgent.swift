import Foundation

/// A per-user LaunchAgent that starts the app in the menu bar at login and restarts it if it crashes.
public enum BackgroundAgent {
    public static let label = "com.local.wechat-export-helper.automation"
    public static let argument = "--background"
    /// Used by the agent of earlier versions, which started the app every 15 minutes.
    public static let legacyArgument = "--run-digest"
    static let legacyLabel = "com.local.wechat-export-helper.digest"

    static func plistURL(_ label: String) -> URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents/\(label).plist")
    }

    public static var installedExecutable: String? {
        guard let dict = NSDictionary(contentsOf: plistURL(label)), let args = dict["ProgramArguments"] as? [String] else { return nil }
        return args.first
    }

    static func plist(executablePath: String) -> [String: Any] {
        [
            "Label": label,
            "ProgramArguments": [executablePath, argument],
            "RunAtLoad": true,
            // Quitting on purpose is a successful exit and stays quit.
            "KeepAlive": ["SuccessfulExit": false],
            "ThrottleInterval": 30,
            "LimitLoadToSessionType": "Aqua",
        ]
    }

    /// Only takes effect at the next login: the app is running already, and a second copy would exit at once.
    public static func install(executablePath: String) throws {
        let url = plistURL(label)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: plist(executablePath: executablePath), format: .xml, options: 0).write(to: url, options: .atomic)
        removeLegacy()
    }

    public static func uninstall() {
        // Not unloaded here: if this very process was started by the agent, that would kill it.
        try? FileManager.default.removeItem(at: plistURL(label))
        removeLegacy()
    }

    public static func removeLegacy() {
        let url = plistURL(legacyLabel)
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = ["bootout", "gui/\(getuid())/\(legacyLabel)"]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        if (try? p.run()) != nil { p.waitUntilExit() }
        try? FileManager.default.removeItem(at: url)
    }
}
