import Foundation

/// Asks the running Channels helper (see ChannelsHelper/main.go), which WeChat's Channels page is connected to,
/// for a video's current address and key.
public struct ChannelsHelper: Sendable {
    let baseURL: URL
    private let session: URLSession

    public init(port: Int, token: String) {
        baseURL = URL(string: "http://127.0.0.1:\(port)")!
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpAdditionalHeaders = ["Authorization": "Bearer \(token)"]
        configuration.timeoutIntervalForRequest = 20
        session = URLSession(configuration: configuration)
    }

    init(baseURL: URL, session: URLSession) {
        self.baseURL = baseURL
        self.session = session
    }

    public func media(for card: ChannelsCard) async throws -> ChannelsMedia {
        guard !card.objectID.isEmpty, !card.nonceID.isEmpty else { throw ChatVideoError.helperFailed("卡片里没有视频编号") }
        try await checkConnection()
        let answer = try await get("/api/channels/feed/profile", ["oid": card.objectID, "nid": card.nonceID])
        return try Self.media(inProfile: answer)
    }

    /// Throws `helperMissing` or `helperNotConnected` when videos cannot be looked up yet.
    public func checkConnection() async throws {
        let status = try await get("/api/channels/status", [:])
        guard (status["data"] as? [String: Any])?["available"] as? Bool == true else { throw ChatVideoError.helperNotConnected }
    }

    private func get(_ path: String, _ query: [String: String]) async throws -> [String: Any] {
        var parts = URLComponents(url: baseURL.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        if !query.isEmpty { parts.queryItems = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) } }
        let data: Data
        do {
            data = try await session.data(from: parts.url!).0
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            throw ChatVideoError.helperMissing
        }
        // Something else may be using the port.
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any], object["code"] != nil else { throw ChatVideoError.helperMissing }
        return object
    }

    static func media(inProfile answer: [String: Any]) throws -> ChannelsMedia {
        func reason(_ object: [String: Any], _ code: String, _ message: String) -> String? {
            guard let value = (object[code] as? NSNumber)?.intValue, value != 0 else { return nil }
            let text = object[message] as? String ?? ""
            return text.isEmpty ? "错误 \(value)" : text
        }
        if let problem = reason(answer, "code", "msg") { throw ChatVideoError.helperFailed(problem) }
        let reply = answer["data"] as? [String: Any] ?? [:]
        if let problem = reason(reply, "errCode", "errMsg") { throw ChatVideoError.helperFailed(problem) }
        guard let description = objectDescription(in: reply), let item = (description["media"] as? [[String: Any]])?.first else {
            throw ChatVideoError.helperFailed("可能已被删除或设为私密")
        }
        // 2 is a picture post.
        if (item["mediaType"] as? NSNumber)?.intValue == 2 { throw ChatVideoError.noVideoInCard }
        let key = (item["decodeKey"] as? String) ?? (item["decodeKey"] as? NSNumber)?.stringValue
        guard let media = ChannelsMedia(address: (item["url"] as? String ?? "") + (item["urlToken"] as? String ?? ""), key: key) else {
            throw ChatVideoError.helperFailed("没有视频地址")
        }
        return media
    }

    private static func objectDescription(in value: Any, depth: Int = 0) -> [String: Any]? {
        guard depth < 6, let object = value as? [String: Any] else { return nil }
        if let found = object["objectDesc"] as? [String: Any] { return found }
        // "object" is the video that was asked for; anything else may be a recommendation.
        for key in ["object", "data"] { if let inner = object[key], let found = objectDescription(in: inner, depth: depth + 1) { return found } }
        return nil
    }
}

public enum VideoFile {
    /// MP4 and MOV files name their type right after the first four bytes.
    static func isMovie(head: Data) -> Bool {
        guard head.count >= 12 else { return false }
        return ["ftyp", "moov", "mdat", "free", "wide", "skip"].contains(String(decoding: head.dropFirst(4).prefix(4), as: UTF8.self))
    }

    /// Makes a downloaded Channels video playable in place.
    static func unlock(_ url: URL, key: UInt64?) throws {
        let handle = try FileHandle(forUpdating: url)
        defer { try? handle.close() }
        var head = try handle.read(upToCount: ChannelsCipher.encryptedLength) ?? Data()
        if isMovie(head: head) { return }
        guard let key else { throw ChatVideoError.notAVideo }
        ChannelsCipher.apply(to: &head, key: key)
        guard isMovie(head: head) else { throw ChatVideoError.notAVideo }
        try handle.seek(toOffset: 0)
        try handle.write(contentsOf: head)
    }

    /// Moves or copies `source` into `folder` without ever replacing a file that is already there.
    public static func place(_ source: URL, in folder: URL, name: String, moving: Bool) throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let stem = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
        var target = folder.appendingPathComponent(name), number = 2
        while fm.fileExists(atPath: target.path) {
            target = folder.appendingPathComponent("\(stem) \(number).\(ext)")
            number += 1
        }
        if moving { try fm.moveItem(at: source, to: target) } else { try fm.copyItem(at: source, to: target) }
        return target
    }

    /// A name that is safe on disk and says who sent what, and when.
    public static func name(for message: ChatMessage, video: ChatVideo) -> String {
        let time = message.localTime.replacingOccurrences(of: ":", with: "").replacingOccurrences(of: "-", with: "").replacingOccurrences(of: " ", with: "_")
        var parts = [time], ext = "mp4"
        switch video {
        case .message: parts.append(message.sender.displayName)
        case .file(let name, _):
            parts.append((name as NSString).deletingPathExtension)
            let own = (name as NSString).pathExtension
            if !own.isEmpty { ext = own }
        case .channels(let card): parts += [card.author, card.about]
        }
        return parts.map(clean).filter { !$0.isEmpty }.joined(separator: "_") + "." + clean(ext)
    }

    public static func clean(_ text: String) -> String {
        let bad = CharacterSet(charactersIn: "/:\\?%*|\"<>").union(.controlCharacters).union(.newlines)
        let line = text.components(separatedBy: bad).joined(separator: " ").split(separator: " ").joined(separator: " ")
        return String(line.drop { $0 == "." || $0 == " " }.prefix(40)).trimmingCharacters(in: .whitespaces)
    }
}

public struct ChannelsDownloader: Sendable {
    let helper: ChannelsHelper?
    let fetch: @Sendable (URL, @escaping @Sendable (Double) -> Void) async throws -> URL

    /// Without a helper only cards that carry a usable address work.
    public init(helper: ChannelsHelper?) {
        self.init(helper: helper) { try await FileFetch.run($0, progress: $1) }
    }

    init(helper: ChannelsHelper?, fetch: @escaping @Sendable (URL, @escaping @Sendable (Double) -> Void) async throws -> URL) {
        self.helper = helper
        self.fetch = fetch
    }

    /// Returns a playable temporary file, which the caller moves away.
    public func download(_ card: ChannelsCard, progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        // The card's own address needs nothing else, but it is often expired, and without the key the file is no use.
        if let media = card.media, media.key != nil || card.objectID.isEmpty || card.nonceID.isEmpty {
            do { return try await download(media, progress: progress) } catch is CancellationError { throw CancellationError() } catch {}
        }
        guard let helper else { throw ChatVideoError.helperMissing }
        return try await download(try await helper.media(for: card), progress: progress)
    }

    private func download(_ media: ChannelsMedia, progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        let file = try await fetch(media.url, progress)
        do {
            try VideoFile.unlock(file, key: media.key)
            return file
        } catch {
            try? FileManager.default.removeItem(at: file)
            throw error
        }
    }
}

/// One download with progress that only ever talks to Tencent's servers, also when redirected.
private final class FileFetch: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let progress: @Sendable (Double) -> Void
    private let lock = NSLock()
    private var continuation: CheckedContinuation<URL, Error>?
    private var result: Result<URL, Error>?
    /// Set when the download ended before anyone was waiting for it.
    private var early: Result<URL, Error>?

    private init(progress: @escaping @Sendable (Double) -> Void) { self.progress = progress }

    static func run(_ url: URL, progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        let delegate = FileFetch(progress: progress)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let task = session.downloadTask(with: url)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let ended = delegate.lock.withLock {
                    if delegate.early == nil { delegate.continuation = continuation }
                    return delegate.early
                }
                if let ended { continuation.resume(with: ended) } else { task.resume() }
            }
        } onCancel: {
            task.cancel()
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        if totalBytesExpectedToWrite > 0 { progress(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(request.url.map(ChannelsMedia.isTrusted) == true ? request : nil)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        let status = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            result = .failure(ChatVideoError.downloadFailed("服务器返回 \(status)，地址可能已过期"))
            return
        }
        let kept = FileManager.default.temporaryDirectory.appendingPathComponent("WeChatGroupExporter_Video_\(UUID().uuidString).mp4")
        result = Result { try FileManager.default.moveItem(at: location, to: kept); return kept }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let outcome: Result<URL, Error>
        if let error {
            outcome = .failure((error as? URLError)?.code == .cancelled ? CancellationError() : ChatVideoError.downloadFailed(error.localizedDescription))
        } else {
            outcome = result ?? .failure(ChatVideoError.downloadFailed("没有收到文件"))
        }
        let waiting = lock.withLock {
            defer { continuation = nil }
            if continuation == nil { early = outcome }
            return continuation
        }
        waiting?.resume(with: outcome)
    }
}
