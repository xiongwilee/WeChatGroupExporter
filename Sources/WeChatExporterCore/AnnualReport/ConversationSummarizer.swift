import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

/// One time slice of a conversation, already reduced to the most informative lines.
public struct SummaryChunk: Sendable {
    /// e.g. "1–3 月"
    public let label: String
    /// Lines formatted as `MM-dd 名字：内容`, chronological.
    public let lines: [String]
}

public struct ConversationSummaryRequest: Sendable {
    public let conversationName: String
    public let isGroup: Bool
    public let year: Int
    public let keywords: [String]
    public let chunks: [SummaryChunk]
}

public struct ConversationSummary: Sendable {
    /// One sentence per chunk label.
    public let quarterLines: [String: String]
    /// Up to three points for the whole year.
    public let overall: [String]
}

/// Produces short, factual sentences describing what a conversation was about.
public protocol ConversationSummarizing: Sendable {
    var engineName: String { get }
    func summarize(_ request: ConversationSummaryRequest) async throws -> ConversationSummary
}

public enum ConversationSummarizerFactory {
    /// Human-readable status of the on-device model, for the UI.
    public static var onDeviceAvailabilityDescription: String {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            switch SystemLanguageModel.default.availability {
            case .available:
                return "Apple 端侧模型可用，在本机运行，聊天内容不会上传"
            case .unavailable(let reason):
                switch reason {
                case .deviceNotEligible:
                    return "这台 Mac 不支持 Apple Intelligence，将只用关键词和原话"
                case .appleIntelligenceNotEnabled:
                    return "未开启 Apple Intelligence（系统设置 › Apple Intelligence 与 Siri），将只用关键词和原话"
                case .modelNotReady:
                    return "Apple 端侧模型还没准备好（可能仍在下载），将只用关键词和原话"
                @unknown default:
                    return "Apple 端侧模型不可用，将只用关键词和原话"
                }
            }
        }
        #endif
        return "需要 macOS 26 和 Apple Intelligence，将只用关键词和原话"
    }

    public static var isOnDeviceModelAvailable: Bool {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            if case .available = SystemLanguageModel.default.availability { return true }
        }
        #endif
        return false
    }

    /// Returns the on-device summarizer when Apple's model is ready, otherwise nil (callers fall back to extraction).
    public static func makeOnDeviceIfAvailable() -> (any ConversationSummarizing)? {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *), isOnDeviceModelAvailable {
            return OnDeviceConversationSummarizer()
        }
        #endif
        return nil
    }

    /// Cleans model output into at most `limit` short lines.
    static func parseBullets(_ text: String, limit: Int, maxLength: Int = 42) -> [String] {
        var bullets: [String] = []
        for rawLine in text.components(separatedBy: .newlines) {
            var line = rawLine.trimmingCharacters(in: .whitespaces)
            for prefix in ["- ", "-", "• ", "•", "* ", "·", "– "] where line.hasPrefix(prefix) {
                line = String(line.dropFirst(prefix.count))
                break
            }
            if let dot = line.firstIndex(of: "."), line[..<dot].allSatisfy(\.isNumber), line.distance(from: line.startIndex, to: dot) <= 2 {
                line = String(line[line.index(after: dot)...])
            }
            line = line.trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: "*")))
            guard line.count >= 4 else { continue }
            if line.hasPrefix("要点") || line.hasPrefix("总结") || line.hasPrefix("以下") { continue }
            if line.hasSuffix("。") { line.removeLast() }
            if line.count > maxLength {
                line = String(line.prefix(maxLength - 1)) + "…"
            }
            if !bullets.contains(line) { bullets.append(line) }
            if bullets.count >= limit { break }
        }
        return bullets
    }
}

#if canImport(FoundationModels)
/// Summarizes conversations with Apple's on-device foundation model (macOS 26+).
/// Each quarter is summarized on its own (so every prompt fits the small context window),
/// then the quarter sentences are merged into a few points for the year.
@available(macOS 26.0, *)
struct OnDeviceConversationSummarizer: ConversationSummarizing {
    let engineName = "Apple 端侧模型"

    private static let instructions = """
    你在帮用户整理自己的微信聊天记录。
    规则：
    1. 只写聊天节选里明确出现的事，不推测，不补充节选里没有的人名、数字、地点或事件。
    2. 用「你」称呼用户本人（节选里名为「我」的人）。
    3. 写具体的事和结果，不写感受和评价，不用形容词堆砌。
    4. 只输出要求的内容，不加开场白。
    """

    func summarize(_ request: ConversationSummaryRequest) async throws -> ConversationSummary {
        let target = request.isGroup ? "群聊「\(request.conversationName)」" : "你和「\(request.conversationName)」的私聊"
        var lines: [String: String] = [:]
        var ordered: [(String, String)] = []
        for chunk in request.chunks where !chunk.lines.isEmpty {
            let prompt = """
            \(request.year) 年\(chunk.label)，\(target)的聊天节选：
            \(chunk.lines.joined(separator: "\n"))

            用一句话（不超过 28 个字）说清这段时间主要在聊什么事。
            """
            if let text = try? await respond(prompt),
               let line = ConversationSummarizerFactory.parseBullets(text, limit: 1, maxLength: 34).first {
                lines[chunk.label] = line
                ordered.append((chunk.label, line))
            }
        }
        guard ordered.count >= 2 else { return ConversationSummary(quarterLines: lines, overall: []) }

        let mergePrompt = """
        \(target)在 \(request.year) 年各时间段聊的事：
        \(ordered.map { "- \($0.0)：\($0.1)" }.joined(separator: "\n"))

        挑出这一年最重要的 2 到 3 件事，按时间顺序，每条一行，以「- 」开头，每条不超过 30 个字。
        """
        let overall = (try? await respond(mergePrompt)).map { ConversationSummarizerFactory.parseBullets($0, limit: 3) } ?? []
        return ConversationSummary(quarterLines: lines, overall: overall)
    }

    private func respond(_ prompt: String) async throws -> String {
        let session = LanguageModelSession(instructions: Self.instructions)
        let response = try await session.respond(to: prompt, options: GenerationOptions(temperature: 0.2))
        return response.content
    }
}
#endif
