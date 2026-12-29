import AppKit
import Sparkle

/// Automatic updates. The feed address and public key come from Info.plist, so only the packaged app updates itself.
@MainActor
@Observable
final class AppUpdater: NSObject {
    static let shared = AppUpdater()

    /// Set while a new version waits and the app only lives in the menu bar, where a sudden window would be in the way.
    private(set) var waitingVersion: String?
    var checksAutomatically = false { didSet { if let updater, updater.automaticallyChecksForUpdates != checksAutomatically { updater.automaticallyChecksForUpdates = checksAutomatically } } }
    var installsAutomatically = false { didSet { if let updater, updater.automaticallyDownloadsUpdates != installsAutomatically { updater.automaticallyDownloadsUpdates = installsAutomatically } } }

    @ObservationIgnored private var controller: SPUStandardUpdaterController?
    private var updater: SPUUpdater? { controller?.updater }

    static let backgroundRelaunchKey = "RelaunchInBackgroundAfterUpdate"

    var isAvailable: Bool { Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") != nil }
    var version: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "开发版" }
    var lastCheck: Date? { updater?.lastUpdateCheckDate }

    func start() {
        guard isAvailable, controller == nil else { return }
        let controller = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: self, userDriverDelegate: self)
        self.controller = controller
        checksAutomatically = controller.updater.automaticallyChecksForUpdates
        installsAutomatically = controller.updater.automaticallyDownloadsUpdates
    }

    func check() {
        waitingVersion = nil
        NSApp.activate(ignoringOtherApps: true)
        controller?.checkForUpdates(nil)
    }

    /// True once after an update that was installed while the app had no window.
    static func consumeBackgroundRelaunch() -> Bool {
        defer { UserDefaults.standard.removeObject(forKey: backgroundRelaunchKey) }
        return UserDefaults.standard.bool(forKey: backgroundRelaunchKey)
    }

    private var runsInMenuBarOnly: Bool { NSApp.activationPolicy() == .accessory }

    private func prepareToQuit() {
        UserDefaults.standard.set(runsInMenuBarOnly, forKey: Self.backgroundRelaunchKey)
        AppDelegate.isQuitting = true
    }
}

extension AppUpdater: SPUUpdaterDelegate {
    func updater(_ updater: SPUUpdater, willInstallUpdate item: SUAppcastItem) { prepareToQuit() }

    /// "Install on quit" would never happen for an app that stays in the menu bar for weeks.
    func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem, immediateInstallationBlock immediateInstallHandler: @escaping () -> Void) -> Bool {
        guard runsInMenuBarOnly else { return false }
        prepareToQuit()
        immediateInstallHandler()
        return true
    }

    func updater(_ updater: SPUUpdater, didAbortWithError error: any Error) { AppDelegate.isQuitting = false }
}

extension AppUpdater: @preconcurrency SPUStandardUserDriverDelegate {
    var supportsGentleScheduledUpdateReminders: Bool { true }

    func standardUserDriverShouldHandleShowingScheduledUpdate(_ update: SUAppcastItem, andInImmediateFocus immediateFocus: Bool) -> Bool {
        !runsInMenuBarOnly
    }

    func standardUserDriverWillHandleShowingUpdate(_ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem, state: SPUUserUpdateState) {
        if !handleShowingUpdate { waitingVersion = update.displayVersionString }
    }

    func standardUserDriverWillFinishUpdateSession() { waitingVersion = nil }
}
