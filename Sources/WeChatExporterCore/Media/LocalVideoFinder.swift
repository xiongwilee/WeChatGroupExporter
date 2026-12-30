import Foundation
import SQLite3

/// Finds the videos WeChat 4.x has already stored on this Mac. WeChat's folder is only read.
public final class LocalVideoFinder {
    private let accountFolder: URL
    private let keyBundle: WeChatKeyBundle?
    private var videos: [String: URL]?
    private var files: [URL]?
    private var links: [String: String]?

    /// - Parameter accountFolder: the folder that holds `msg` and `db_storage`.
    public init(accountFolder: URL, keyBundle: WeChatKeyBundle?) {
        self.accountFolder = accountFolder
        self.keyBundle = keyBundle
    }

    public func find(names: [String]) -> URL? {
        let index = videoIndex()
        if let hit = names.lazy.compactMap({ index[$0] }).first { return hit }
        // The name on disk can differ from the hashes in the message; WeChat's own index knows both.
        let links = linkIndex()
        return names.lazy.compactMap { links[$0].flatMap { index[$0] } }.first
    }

    public func find(fileName: String, size: Int64?) -> URL? {
        let wanted = fileName as NSString
        let stem = wanted.deletingPathExtension, ext = wanted.pathExtension.lowercased()
        let matches = fileList().filter { url in
            guard url.pathExtension.lowercased() == ext else { return false }
            let name = url.deletingPathExtension().lastPathComponent
            guard name != stem else { return true }
            // A second file of the same name is stored as "name(1)".
            guard name.hasPrefix(stem + "("), name.hasSuffix(")") else { return false }
            return name.dropFirst(stem.count + 1).dropLast().allSatisfy(\.isNumber)
        }
        guard let size, size > 0 else { return matches.count == 1 ? matches[0] : nil }
        return matches.first { Self.size(of: $0) == size }
    }

    static func size(of url: URL) -> Int64? {
        ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value
    }

    private func contents(of folder: String) -> [URL] {
        let root = accountFolder.appendingPathComponent(folder, isDirectory: true)
        guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else { return [] }
        return walker.compactMap { $0 as? URL }
    }

    private func fileList() -> [URL] {
        if let files { return files }
        let found = contents(of: "msg/file").filter { ChatVideo.fileExtensions.contains($0.pathExtension.lowercased()) }
        files = found
        return found
    }

    /// "<name>.mp4" and, for the original quality, "<name>_raw.mp4", which is preferred.
    private func videoIndex() -> [String: URL] {
        if let videos { return videos }
        var index: [String: URL] = [:]
        for url in contents(of: "msg/video") where ["mp4", "mov", "m4v"].contains(url.pathExtension.lowercased()) {
            let name = url.deletingPathExtension().lastPathComponent.lowercased()
            if name.hasSuffix("_raw") { index[String(name.dropLast(4))] = url } else if index[name] == nil { index[name] = url }
        }
        videos = index
        return index
    }

    /// Hash in the message → name on disk, from hardlink.db.
    private func linkIndex() -> [String: String] {
        if let links { return links }
        let index = (try? readLinks()) ?? [:]
        links = index
        return index
    }

    private func readLinks() throws -> [String: String] {
        let source = accountFolder.appendingPathComponent("db_storage/hardlink/hardlink.db")
        guard FileManager.default.fileExists(atPath: source.path) else { return [:] }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("WeChatGroupExporter_Links_\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        let copy = folder.appendingPathComponent("hardlink.db")
        if SQLCipherDecryptor.isPlaintextSQLite(at: source) {
            _ = try SQLCipherDecryptor.decryptDatabase(sourceURL: source, destinationURL: copy, encKey: Data(count: 32))
        } else {
            guard let keyBundle else { return [:] }
            let (key, spec) = try SQLCipherDecryptor.resolveEncKey(for: source, relativePath: "hardlink/hardlink.db", bundle: keyBundle)
            _ = try SQLCipherDecryptor.decryptDatabase(sourceURL: source, destinationURL: copy, encKey: key, spec: spec)
        }

        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(copy.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else { return [:] }
        func rows(_ sql: String, _ body: (OpaquePointer) -> Void) {
            var statement: OpaquePointer?
            defer { sqlite3_finalize(statement) }
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { return }
            while sqlite3_step(statement) == SQLITE_ROW { body(statement) }
        }
        func text(_ statement: OpaquePointer, _ column: Int32) -> String { sqlite3_column_text(statement, column).map { String(cString: $0) } ?? "" }
        var tables: [String] = []
        rows("SELECT name FROM sqlite_master WHERE type = 'table' AND name LIKE 'video_hardlink_info%'") { tables.append(text($0, 0)) }
        var index: [String: String] = [:]
        for table in tables {
            rows("SELECT md5, file_name FROM \"\(table.replacingOccurrences(of: "\"", with: "\"\""))\"") { row in
                var name = (text(row, 1) as NSString).deletingPathExtension.lowercased()
                if name.hasSuffix("_raw") { name = String(name.dropLast(4)) }
                if !name.isEmpty { index[text(row, 0).lowercased()] = name }
            }
        }
        return index
    }
}
