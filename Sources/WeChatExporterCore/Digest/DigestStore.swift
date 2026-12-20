import Foundation
import Security

/// Settings file, run log and a lock, all under Application Support. Secrets go to the Keychain instead.
public struct DigestStore: Sendable {
    public let directory: URL

    public init(directory: URL = DigestStore.defaultDirectory) {
        self.directory = directory
    }

    public static var defaultDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("WeChatGroupExporter", isDirectory: true)
    }

    public var configURL: URL { directory.appendingPathComponent("digest.json") }
    public var logURL: URL { directory.appendingPathComponent("digest.log") }
    var lockURL: URL { directory.appendingPathComponent("digest.lock") }

    public func load() -> DigestConfig {
        guard let data = try? Data(contentsOf: configURL) else { return DigestConfig() }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode(DigestConfig.self, from: data)) ?? DigestConfig()
    }

    public func save(_ config: DigestConfig) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(config).write(to: configURL, options: .atomic)
    }

    public func appendLog(_ line: String) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let entry = "[\(f.string(from: Date()))] \(line)\n"
        if let handle = try? FileHandle(forWritingTo: logURL) {
            handle.seekToEndOfFile()
            handle.write(Data(entry.utf8))
            try? handle.close()
        } else {
            try? Data(entry.utf8).write(to: logURL)
        }
        trimLog()
    }

    public func recentLog(lines: Int = 40) -> [String] {
        guard let text = try? String(contentsOf: logURL, encoding: .utf8) else { return [] }
        return Array(text.split(separator: "\n").suffix(lines).map(String.init))
    }

    private func trimLog() {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: logURL.path),
              let size = attrs[.size] as? Int, size > 512_000,
              let text = try? String(contentsOf: logURL, encoding: .utf8) else { return }
        let kept = text.split(separator: "\n").suffix(2000).joined(separator: "\n") + "\n"
        try? kept.write(to: logURL, atomically: true, encoding: .utf8)
    }

    /// Runs `body` while holding an exclusive lock, so the app and the background job never run at once.
    /// Returns nil when another run holds the lock.
    public func withLock<T>(_ body: () throws -> T) rethrows -> T? {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let fd = open(lockURL.path, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else { return try body() }
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { return nil }
        defer { flock(fd, LOCK_UN) }
        return try body()
    }
}

/// Keychain storage for the SMTP authorization code and the WeChat database keys.
public enum DigestKeychain {
    static let smtpService = "com.local.wechat-export-helper.smtp"
    static let keysService = "com.local.wechat-export-helper.wechat-keys"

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

    public static func deleteKeyBundle() {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: keysService]
        SecItemDelete(query as CFDictionary)
    }

    static func read(service: String, account: String) -> Data? {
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
