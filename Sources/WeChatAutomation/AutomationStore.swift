import Foundation
import Security
import WeChatExporterCore

/// Where the automation keeps its settings, records and lock. Secrets go to the Keychain instead.
public struct AutomationStore: Sendable {
    public let directory: URL

    public init(directory: URL = AutomationStore.defaultDirectory) {
        self.directory = directory
    }

    public static var defaultDirectory: URL {
        #if DEBUG
        if let override = ProcessInfo.processInfo.environment["WCE_HOME"] { return URL(fileURLWithPath: override, isDirectory: true) }
        #endif
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("WeChatGroupExporter", isDirectory: true)
    }

    public var configURL: URL { directory.appendingPathComponent("automation.json") }
    public var databaseURL: URL { directory.appendingPathComponent("automation.db") }
    var legacyConfigURL: URL { directory.appendingPathComponent("digest.json") }
    var lockURL: URL { directory.appendingPathComponent("automation.lock") }
    /// Decrypted working copy, only present while the automation runs.
    var liveURL: URL { directory.appendingPathComponent("live", isDirectory: true) }

    private func prepareDirectory() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    /// The saved settings. On first use the old email reminders are carried over; their file is left as it is.
    /// Throws when the file exists but cannot be read, so that it is never silently replaced by empty settings.
    public func loadConfig() throws -> AutomationConfig {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if FileManager.default.fileExists(atPath: configURL.path) {
            return try decoder.decode(AutomationConfig.self, from: Data(contentsOf: configURL))
        }
        guard FileManager.default.fileExists(atPath: legacyConfigURL.path) else { return AutomationConfig() }
        let old = try decoder.decode(LegacyDigestConfig.self, from: Data(contentsOf: legacyConfigURL))
        let config = AutomationConfig(source: old.source, smtp: old.smtp, rules: old.rules.map(\.migrated), backgroundEnabled: old.backgroundEnabled)
        let db = try openDatabase()
        for rule in old.rules {
            // Keep how far each rule had got, so nothing is mailed twice or skipped.
            try db.seedRun(actionID: rule.id, ActionRun(lastRunAt: rule.lastRunAt, checkedUntil: rule.checkedUntil, result: rule.lastResult))
        }
        try saveConfig(config)
        return config
    }

    public func saveConfig(_ config: AutomationConfig) throws {
        try prepareDirectory()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(config).write(to: configURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: configURL.path)
    }

    public func openDatabase() throws -> AutomationDatabase {
        try prepareDirectory()
        return try AutomationDatabase(url: databaseURL)
    }

    /// Held for as long as a process runs the automation, so two copies never act on the same message.
    public final class Lock: @unchecked Sendable {
        private let fd: Int32
        init(fd: Int32) { self.fd = fd }
        deinit { flock(fd, LOCK_UN); close(fd) }
    }

    /// nil when another process is already running the automation.
    public func acquireLock() -> Lock? {
        try? prepareDirectory()
        let fd = open(lockURL.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return nil }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { close(fd); return nil }
        return Lock(fd: fd)
    }
}

/// Keychain storage for the SMTP authorization code, the WeChat database keys and the signing key of each service.
public enum AutomationKeychain {
    static let smtpService = "com.local.wechat-export-helper.smtp"
    static let keysService = "com.local.wechat-export-helper.wechat-keys"
    static let appService = "com.local.wechat-export-helper.app-link"
    static let signingService = "com.local.wechat-export-helper.service-signing"

    public static func smtpPassword(for username: String) -> String? {
        read(service: smtpService, account: username).map { String(decoding: $0, as: UTF8.self) }
    }

    public static func setSMTPPassword(_ password: String, for username: String) throws {
        try write(Data(password.utf8), service: smtpService, account: username)
    }

    public static func keyBundle() -> WeChatKeyBundle? {
        read(service: keysService, account: "default").flatMap { try? JSONDecoder().decode(WeChatKeyBundle.self, from: $0) }
    }

    public static func setKeyBundle(_ bundle: WeChatKeyBundle) throws {
        try write(try JSONEncoder().encode(bundle), service: keysService, account: "default")
    }

    public static func signingKey(for serviceID: UUID) -> String? {
        read(service: signingService, account: serviceID.uuidString).map { String(decoding: $0, as: UTF8.self) }
    }

    /// Creates a random signing key for a new service.
    public static func createSigningKey(for serviceID: UUID) throws {
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        guard status == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
        try write(Data(bytes.map { String(format: "%02x", $0) }.joined().utf8), service: signingService, account: serviceID.uuidString)
    }

    public static func deleteSigningKey(for serviceID: UUID) { delete(service: signingService, account: serviceID.uuidString) }

    public static func appSecret(for linkID: String) -> AppLinkSecret? {
        read(service: appService, account: linkID).flatMap { try? JSONDecoder().decode(AppLinkSecret.self, from: $0) }
    }

    public static func setAppSecret(_ secret: AppLinkSecret, for linkID: String) throws {
        try write(try JSONEncoder().encode(secret), service: appService, account: linkID)
    }

    public static func deleteAppSecret(for linkID: String) { delete(service: appService, account: linkID) }

    private static func delete(service: String, account: String) {
        #if DEBUG
        if let dir = debugDirectory { return (try? FileManager.default.removeItem(at: dir.appendingPathComponent("\(service)-\(account)"))) ?? () }
        #endif
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }

    #if DEBUG
    /// With WCE_HOME set, a debug build keeps test secrets in that folder and never touches the Keychain.
    private static var debugDirectory: URL? {
        ProcessInfo.processInfo.environment["WCE_HOME"].map { URL(fileURLWithPath: $0).appendingPathComponent("test-secrets") }
    }
    #endif

    static func read(service: String, account: String) -> Data? {
        #if DEBUG
        if let dir = debugDirectory { return try? Data(contentsOf: dir.appendingPathComponent("\(service)-\(account)")) }
        #endif
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var out: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess else { return nil }
        return out as? Data
    }

    static func write(_ data: Data, service: String, account: String) throws {
        #if DEBUG
        if let dir = debugDirectory {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try data.write(to: dir.appendingPathComponent("\(service)-\(account)"))
            return
        }
        #endif
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let update: [String: Any] = [kSecValueData as String: data]
        var status = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        if status == errSecItemNotFound {
            var add = query
            add[kSecValueData as String] = data
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            status = SecItemAdd(add as CFDictionary, nil)
        }
        guard status == errSecSuccess else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status), userInfo: [NSLocalizedDescriptionKey: "写入钥匙串失败（\(status)）"])
        }
    }
}

extension AutomationStore {
    /// Deletes the decrypted working copy. Only for the process that holds the lock, on its way out.
    public func removeWorkingCopy() { try? FileManager.default.removeItem(at: liveURL) }
}
