import Foundation
import Observation
import SwiftUI
import WeChatExporterCore

/// Saves videos from the chat, one after the other.
@MainActor
@Observable
final class VideoDownloads {
    enum Status: Equatable {
        case waiting
        case running(Double?)
        case done(URL)
        case failed(String)
    }

    struct Job {
        let message: ChatMessage
        let video: ChatVideo
        let folder: URL
        let finder: LocalVideoFinder?
    }

    let channels = ChannelsConnection()
    @ObservationIgnored private var idle: Task<Void, Never>?
    private(set) var statuses: [String: Status] = [:]
    /// Shows how to connect Channels. Its videos wait in `stalled` meanwhile.
    var showsHelperGuide = false
    private(set) var stalled: [Job] = []
    private(set) var saved = 0
    private(set) var failed = 0
    private(set) var lastSaved: URL?
    @ObservationIgnored private var queue: [Job] = []
    @ObservationIgnored private var worker: Task<Void, Never>?
    private(set) var isRunning = false

    var waitingCount: Int { statuses.values.filter { if case .waiting = $0 { true } else { false } }.count }

    func add(_ jobs: [Job]) {
        if !isRunning { (saved, failed, lastSaved) = (0, 0, nil) }
        let ids = Set(jobs.map(\.message.id))
        stalled.removeAll { ids.contains($0.message.id) }
        for job in jobs {
            switch statuses[job.message.id] {
            case .waiting, .running: continue
            case .done(let url) where FileManager.default.fileExists(atPath: url.path): continue
            default:
                statuses[job.message.id] = .waiting
                queue.append(job)
            }
        }
        guard !isRunning, !queue.isEmpty else { return }
        isRunning = true
        idle?.cancel()
        worker = Task { await work() }
    }

    func cancel() {
        for job in queue { statuses[job.message.id] = nil }
        queue = []
        worker?.cancel()
    }

    /// Other data is shown now.
    func reset() {
        cancel()
        channels.cancel()
        statuses = [:]
        stalled = []
        showsHelperGuide = false
        (saved, failed, lastSaved) = (0, 0, nil)
    }

    /// Channels is connected now: carry on with the videos that needed it.
    func resumeStalled() {
        showsHelperGuide = false
        add(stalled)
    }

    private func work() async {
        while !queue.isEmpty {
            let job = queue.removeFirst(), id = job.message.id
            statuses[id] = .running(nil)
            do {
                let url = try await save(job)
                statuses[id] = .done(url)
                saved += 1
                lastSaved = url
            } catch is CancellationError {
                statuses[id] = nil
            } catch {
                statuses[id] = .failed(error.localizedDescription)
                failed += 1
                if (error as? ChatVideoError)?.needsHelper == true {
                    channels.lost()
                    stalled.append(job)
                    showsHelperGuide = true
                }
            }
            if Task.isCancelled { break }
        }
        isRunning = false
        // Added while the last one was being cancelled.
        if !queue.isEmpty { return add([]) }
        // Stay connected a little for the next video: connecting restarts WeChat.
        idle = Task {
            try? await Task.sleep(for: .seconds(300))
            if !Task.isCancelled, channels.phase == .on { channels.disconnect() }
        }
    }

    private func save(_ job: Job) async throws -> URL {
        let name = VideoFile.name(for: job.message, video: job.video), folder = job.folder
        if case .channels(let card) = job.video {
            let id = job.message.id
            let file = try await ChannelsDownloader(helper: channels.helper).download(card) { part in
                Task { @MainActor in
                    if case .running = self.statuses[id] { self.statuses[id] = .running(part) }
                }
            }
            defer { try? FileManager.default.removeItem(at: file) }
            return try VideoFile.place(file, in: folder, name: name, moving: true)
        }
        guard let finder = job.finder else { throw ChatVideoError.noAccountFolder }
        let box = FinderBox(finder: finder), video = job.video
        return try await Task.detached(priority: .userInitiated) {
            let source: URL? = switch video {
            case .message(let names): box.finder.find(names: names)
            case .file(let name, let size): box.finder.find(fileName: name, size: size)
            case .channels: nil
            }
            guard let source else { throw ChatVideoError.notOnThisMac }
            return try VideoFile.place(source, in: folder, name: name, moving: false)
        }.value
    }

    /// The queue uses a finder from one task at a time.
    private struct FinderBox: @unchecked Sendable { let finder: LocalVideoFinder }
}

/// The download control under a message that has a video.
struct VideoDownloadControl: View {
    let status: VideoDownloads.Status?
    let onDownload: () -> Void
    let onReveal: (URL) -> Void

    var body: some View {
        HStack(spacing: 8) {
            switch status {
            case nil:
                Button(action: onDownload) { Label("下载视频", systemImage: "arrow.down.circle") }
            case .waiting:
                ProgressView().controlSize(.small)
                Text("排队中").foregroundStyle(.secondary)
            case .running(let part):
                if let part {
                    ProgressView(value: min(max(part, 0), 1)).frame(width: 90)
                    Text("\(Int(part * 100))%").monospacedDigit().foregroundStyle(.secondary)
                } else {
                    ProgressView().controlSize(.small)
                    Text("正在下载").foregroundStyle(.secondary)
                }
            case .done(let url):
                Label("已保存", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                Button("在 Finder 中显示") { onReveal(url) }
            case .failed(let reason):
                Text(reason).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                Button("重试", action: onDownload)
            }
        }
        .font(.caption)
        .controlSize(.small)
    }
}

/// Progress and results above the export bar.
struct VideoDownloadsBar: View {
    let downloads: VideoDownloads
    let onReveal: (URL) -> Void

    var body: some View {
        if downloads.isRunning || downloads.saved + downloads.failed > 0 {
            HStack(spacing: 10) {
                if downloads.isRunning { ProgressView().controlSize(.small) } else { Image(systemName: "film").foregroundStyle(.green) }
                Text(summary).font(.callout).lineLimit(1)
                if !downloads.stalled.isEmpty, !downloads.isRunning { Button("连接视频号…") { downloads.showsHelperGuide = true } }
                if downloads.channels.phase == .on, !downloads.isRunning {
                    Button("断开视频号") { downloads.channels.disconnect() }.help("恢复网络设置。5 分钟不用会自动断开")
                }
                Spacer()
                if downloads.isRunning { Button("停止") { downloads.cancel() } }
                if let url = downloads.lastSaved { Button("在 Finder 中显示") { onReveal(url) } }
            }
            .controlSize(.small)
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(.green.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
        }
    }

    private var summary: String {
        var parts = [downloads.isRunning ? "正在下载视频" : "视频下载结束", "已保存 \(downloads.saved) 个"]
        if downloads.waitingCount > 0 { parts.append("还有 \(downloads.waitingCount) 个") }
        if downloads.failed > 0 { parts.append("\(downloads.failed) 个没有成功，原因见对应消息") }
        return parts.joined(separator: "，")
    }
}
