import Foundation

/// Brings the data shown in the chat list up to date without decrypting everything again.
///
/// A private mirror follows WeChat's databases. Every snapshot is a copy of it that never changes afterwards, so an
/// export or report that is still reading an older snapshot is not disturbed.
public actor ChatSnapshotter {
    public struct Snapshot: Sendable {
        public let reader: WeChatDatabaseReader
        /// Databases the saved keys cannot open. Newer messages may be in there.
        public let unreadable: [String]
    }

    public nonisolated let mirrorURL: URL
    private let sourceURL: URL
    private let keyBundle: WeChatKeyBundle
    private var mirror: DatabaseMirror?
    private var unreadable: Set<String> = []

    public init(sourceURL: URL, keyBundle: WeChatKeyBundle, mirrorURL: URL) {
        self.sourceURL = sourceURL
        self.keyBundle = keyBundle
        self.mirrorURL = mirrorURL
    }

    /// The snapshot is written to `folder`, which is deleted when the returned reader is no longer used.
    public func snapshot(at folder: URL) throws -> Snapshot {
        let mirror: DatabaseMirror
        if let current = self.mirror {
            mirror = current
        } else {
            mirror = try DatabaseMirror(sourceURL: sourceURL, mirrorURL: mirrorURL, keyBundle: keyBundle)
            self.mirror = mirror
        }
        do {
            let refresh = try mirror.refresh()
            unreadable.subtract(refresh.changed)
            unreadable.formUnion(refresh.skipped)
        } catch {
            // The mirror may be half updated; start over from a clean one next time.
            if !(error is DatabaseMirror.MirrorError) {
                self.mirror = nil
                unreadable = []
            }
            throw error
        }
        do {
            // On APFS this shares the unchanged blocks, so it is quick and takes little space.
            try FileManager.default.copyItem(at: mirrorURL, to: folder)
            let reader = try WeChatDatabaseReader(decryptedDirectoryURL: folder)
            reader.deletesFolderWhenReleased = true
            return Snapshot(reader: reader, unreadable: unreadable.sorted())
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }
}
