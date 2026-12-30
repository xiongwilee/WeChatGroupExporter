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
                    stalled.append(job)
                    showsHelperGuide = true
                }
            }
            if Task.isCancelled { break }
        }
        isRunning = false
        // Added while the last one was being cancelled.
        if !queue.isEmpty { add([]) }
    }

    private func save(_ job: Job) async throws -> URL {
        let name = VideoFile.name(for: job.message, video: job.video), folder = job.folder
        if case .channels(let card) = job.video {
            let id = job.message.id
            let file = try await ChannelsDownloader().download(card) { part in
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

/// Walks through connecting Channels and carries on by itself once that worked.
/// A sheet, because long text inside the main window makes the split view outgrow it.
struct ChannelsHelperGuide: View {
    let downloads: VideoDownloads
    @State private var problem: ChatVideoError? = .helperMissing

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text("连接视频号").font(.title3.bold())
                Text("微信只在自己的视频号页面里给出视频地址，要靠开源工具 wx_channels_download 取得。连上后会自动继续下载 \(downloads.stalled.count) 个视频。")
                    .foregroundStyle(.secondary)
            }
            step(1, done: problem != .helperMissing, title: "启动下载器") {
                Text("下载 macOS 版（Apple 芯片选 darwin_arm64）并解压。第一次要在终端里用 sudo ./wx_video_download 运行，之后双击即可。")
                Link("打开下载页", destination: ChannelsHelper.homepage.appendingPathComponent("releases"))
            }
            step(2, done: problem == nil, title: "在电脑微信里打开视频号，播放任意一个视频") {
                Text("微信 4.2 起如果一直连不上，需要改一项微信设置。")
                Link("查看方法", destination: ChannelsHelper.homepage.appendingPathComponent("blob/main/docs/faq/button_inject_failed.md"))
            }
            Text("下载器会在这台 Mac 上安装证书，并在运行时设置系统代理；用完请退出它。聊天里的普通视频不需要这一步。")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack {
                ProgressView().controlSize(.small)
                Text(problem == .helperNotConnected ? "下载器已启动，等待微信连接…" : "正在等待下载器启动…").foregroundStyle(.secondary)
                Spacer()
                Button("以后再说") { downloads.showsHelperGuide = false }.keyboardShortcut(.cancelAction)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(20)
        .frame(width: 480)
        .task {
            while !Task.isCancelled {
                do {
                    try await ChannelsHelper().checkConnection()
                    problem = nil
                    if !downloads.isRunning { return downloads.resumeStalled() }
                } catch {
                    if let known = error as? ChatVideoError { problem = known }
                }
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    private func step(_ number: Int, done: Bool, title: String, @ViewBuilder content: () -> some View) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: done ? "checkmark.circle.fill" : "\(number).circle").foregroundStyle(done ? .green : .primary)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).fontWeight(.medium)
                VStack(alignment: .leading, spacing: 4, content: content).font(.callout)
            }
        }
    }
}
