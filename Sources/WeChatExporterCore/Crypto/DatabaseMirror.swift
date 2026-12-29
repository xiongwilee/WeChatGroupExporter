import Foundation

/// A decrypted copy of the contact, session and message databases that can be brought up to date cheaply.
///
/// The first refresh decrypts everything. Later refreshes only look at databases whose files changed, and only
/// decrypt the pages whose stored HMAC changed, then lay the committed WAL frames on top. The source is only read.
/// Not thread-safe: use it from one queue.
public final class DatabaseMirror {
    public enum MirrorError: LocalizedError {
        case unstable(String)
        case noDatabases(String)

        public var errorDescription: String? {
            switch self {
            case .unstable(let name): return "微信正在写入 \(name)，稍后会自动重试"
            case .noDatabases(let path): return "没有找到微信数据库：\(path)"
            }
        }
    }

    public struct Refresh: Sendable {
        /// Relative paths of databases whose content may have changed.
        public var changed: Set<String> = []
        public var pagesDecrypted = 0
        /// Databases that could not be opened with the saved keys.
        public var skipped: [String] = []
    }

    struct Signature: Equatable {
        var mainSize: UInt64 = 0, mainModified: Double = 0
        var walSize: UInt64 = 0, walModified: Double = 0
    }

    struct FileState {
        var signature: Signature?
        var encKey: Data?
        var macKey: Data?
        var spec: SQLCipherSpec?
        /// Tail of each page's stored HMAC as of the last decrypt; 0 means "decrypt again".
        var fingerprints: [UInt64] = []
    }

    public let sourceURL: URL
    public let mirrorURL: URL
    private let keyBundle: WeChatKeyBundle
    private var states: [String: FileState] = [:]
    /// Test hook, called between reading the main file and re-checking that it did not move underneath us.
    var afterRead: (() -> Void)?

    public init(sourceURL: URL, mirrorURL: URL, keyBundle: WeChatKeyBundle) throws {
        self.sourceURL = sourceURL.resolvingSymlinksInPath()
        self.mirrorURL = mirrorURL
        self.keyBundle = keyBundle
        let fm = FileManager.default
        if fm.fileExists(atPath: mirrorURL.path) { try fm.removeItem(at: mirrorURL) }
        try fm.createDirectory(at: mirrorURL, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    deinit { try? FileManager.default.removeItem(at: mirrorURL) }

    /// Only what listing chats and reading messages needs; media and full-text-search databases are left out.
    static func isNeeded(_ url: URL) -> Bool {
        let name = url.lastPathComponent.lowercased()
        if name == "contact.db" || name == "session.db" { return true }
        if name.hasPrefix("message_"), name.dropFirst(8).dropLast(3).allSatisfy(\.isNumber) { return true }
        return name.hasPrefix("msg_") || name.contains("wccontact") || name.contains("group_new") || name.contains("chatroom_new")
    }

    public func refresh() throws -> Refresh {
        var report = Refresh()
        let sources = KeyExtractionService.findDatabaseFiles(under: sourceURL).filter(Self.isNeeded)
        guard !sources.isEmpty else { throw MirrorError.noDatabases(sourceURL.path) }
        for db in sources {
            let full = db.resolvingSymlinksInPath().path
            let rel = full.hasPrefix(sourceURL.path + "/") ? String(full.dropFirst(sourceURL.path.count + 1)) : db.lastPathComponent
            guard signature(of: db) != states[rel]?.signature else { continue }
            var attempt = 0
            while true {
                let before = signature(of: db)
                do {
                    report.pagesDecrypted += try update(db, rel: rel)
                    afterRead?()
                    let after = signature(of: db)
                    // A growing WAL only means newer messages. Anything else means we may have mixed two versions.
                    if before.mainSize == after.mainSize, before.mainModified == after.mainModified, after.walSize >= before.walSize {
                        states[rel]?.signature = before
                        report.changed.insert(rel)
                        break
                    }
                } catch let error as SQLCipherError {
                    if case .keyNotFound = error {
                        // Remember the version so an unreadable database is not retried until it changes.
                        states[rel, default: FileState()].signature = before
                        report.skipped.append(rel)
                        break
                    }
                    if attempt >= 3 { states[rel] = nil; throw error }
                }
                attempt += 1
                if attempt > 3 { states[rel] = nil; throw MirrorError.unstable(rel) }
                usleep(80_000)
            }
        }
        return report
    }

    private func signature(of db: URL) -> Signature {
        func stat(_ path: String) -> (UInt64, Double) {
            guard let a = try? FileManager.default.attributesOfItem(atPath: path) else { return (0, 0) }
            return ((a[.size] as? NSNumber)?.uint64Value ?? 0, (a[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)
        }
        let main = stat(db.path), wal = stat(db.path + "-wal")
        return Signature(mainSize: main.0, mainModified: main.1, walSize: wal.0, walModified: wal.1)
    }

    /// Returns how many pages were decrypted.
    private func update(_ db: URL, rel: String) throws -> Int {
        let fm = FileManager.default
        let destination = mirrorURL.appendingPathComponent(rel)
        try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)

        if SQLCipherDecryptor.isPlaintextSQLite(at: db) {
            for suffix in ["-wal", "-shm"] { try? fm.removeItem(atPath: destination.path + suffix) }
            _ = try SQLCipherDecryptor.decryptDatabase(sourceURL: db, destinationURL: destination, encKey: Data(count: 32))
            states[rel, default: FileState()].fingerprints = []
            return 0
        }

        var state = states[rel] ?? FileState()
        if state.encKey == nil {
            let (key, spec) = try SQLCipherDecryptor.resolveEncKey(for: db, relativePath: rel, bundle: keyBundle)
            state.encKey = key
            state.spec = spec
            state.macKey = try SQLCipherDecryptor.deriveMacKey(encKey: key, salt: try SQLCipherDecryptor.readSalt(at: db), useSHA512: spec.useSHA512)
        }
        guard let encKey = state.encKey, let macKey = state.macKey, let spec = state.spec else { return 0 }
        // Until this finishes the mirror file is half old, half new.
        states[rel]?.signature = nil

        if !fm.fileExists(atPath: destination.path) {
            fm.createFile(atPath: destination.path, contents: nil, attributes: [.posixPermissions: 0o600])
            state.fingerprints = []
        }
        let input = try FileHandle(forReadingFrom: db)
        defer { try? input.close() }
        let output = try FileHandle(forUpdating: destination)
        defer { try? output.close() }

        var decrypted = 0
        var fingerprints: [UInt64] = []
        var page = 0
        let chunkPages = 256
        while let chunk = try input.read(upToCount: chunkPages * spec.pageSize), !chunk.isEmpty {
            try autoreleasepool {
                var offset = chunk.startIndex
                while offset + spec.pageSize <= chunk.endIndex {
                    let end = offset + spec.pageSize
                    let print = Self.fingerprint(chunk, pageStart: offset, spec: spec)
                    if page >= state.fingerprints.count || state.fingerprints[page] != print || print == 0 {
                        let plain = try SQLCipherDecryptor.decryptPage(
                            encryptedPage: chunk.subdata(in: offset..<end), pageNumber: UInt32(page + 1),
                            encKey: encKey, macKey: macKey, spec: spec, verifyHMAC: true
                        )
                        try output.seek(toOffset: UInt64(page) * UInt64(spec.pageSize))
                        try output.write(contentsOf: plain)
                        decrypted += 1
                    }
                    fingerprints.append(print)
                    page += 1
                    offset = end
                }
            }
        }
        try output.truncate(atOffset: UInt64(page) * UInt64(spec.pageSize))

        var overlaid = Set<UInt32>()
        let wal = URL(fileURLWithPath: db.path + "-wal")
        if fm.fileExists(atPath: wal.path) {
            decrypted += try SQLCipherDecryptor.applyEncryptedWAL(
                walURL: wal, toPlaintextHandle: output, encKey: encKey, macKey: macKey, spec: spec, overlaidPages: &overlaid
            )
        }
        // Those pages no longer match the main file, so take them from it again next time.
        for pgno in overlaid where Int(pgno) <= fingerprints.count { fingerprints[Int(pgno) - 1] = 0 }
        // Page 1 is edited below, so it is always taken again too.
        if !fingerprints.isEmpty { fingerprints[0] = 0 }
        try SQLCipherDecryptor.normalizeJournalModeHeader(handle: output)

        state.fingerprints = fingerprints
        state.signature = nil
        states[rel] = state
        return decrypted
    }

    private static func fingerprint(_ data: Data, pageStart: Int, spec: SQLCipherSpec) -> UInt64 {
        let start = pageStart + spec.pageSize - spec.reserveSize + spec.ivSize
        var value: UInt64 = 0
        for i in 0..<8 { value = value << 8 | UInt64(data[start + i]) }
        return value
    }
}
