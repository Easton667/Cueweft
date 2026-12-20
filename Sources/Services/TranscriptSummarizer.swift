import Foundation

enum TranscriptSummaryError: LocalizedError {
    case engineUnavailable
    case emptyTranscript
    case emptyResponse
    case intermediateSummaryTooLong

    var errorDescription: String? {
        switch self {
        case .engineUnavailable:
            return "请先在设置中启用可用的 AI 引擎。"
        case .emptyTranscript:
            return "这条会话没有可供总结的字幕。"
        case .emptyResponse:
            return "AI 未返回摘要，请重试。"
        case .intermediateSummaryTooLong:
            return "AI 返回的分段摘要过长，无法合并。请重试。"
        }
    }
}

enum TranscriptSummaryProgress: Equatable {
    case summarizing
    case organizing(current: Int, total: Int)
    case merging(current: Int, total: Int)
    case finishing
}

@MainActor
enum TranscriptSummarizer {
    // 以 UTF-8 字节数保守分段，为设备端模型的提示词和生成结果留出空间。
    private static let inputBytes = 3_000
    private static let intermediateBytes = 1_400

    static func summarize(
        _ session: TranscriptSession,
        using provider: any TextAIProviding,
        onProgress: (TranscriptSummaryProgress) -> Void
    ) async throws -> String {
        let blocks = session.segments.compactMap { segment -> String? in
            let original = segment.originalText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !original.isEmpty else { return nil }
            if let translation = segment.displayTranslatedText, !translation.isEmpty {
                return "\(original)\n译文：\(translation)"
            }
            return original
        }
        var chunks = boundedChunks(blocks)
        guard !chunks.isEmpty else { throw TranscriptSummaryError.emptyTranscript }

        let language = LanguageOption.option(for: session.sourceLanguageIdentifier).displayName
        var isMerging = false
        while chunks.count > 1 {
            var partials: [String] = []
            for (index, chunk) in chunks.enumerated() {
                onProgress(isMerging
                    ? .merging(current: index + 1, total: chunks.count)
                    : .organizing(current: index + 1, total: chunks.count))
                let brief = try await request(
                    chunk,
                    instruction: "生成用于后续合并的简短纪要，限 160 字或 80 个英文单词，保留关键事实和决定。",
                    language: language,
                    using: provider
                )
                // 两份中间摘要一定能放进下一批，保证每轮合并都会收敛。
                guard brief.utf8.count <= intermediateBytes else {
                    let shorter = try await request(
                        chunk,
                        instruction: "仅用 100 字或 45 个英文单词写出最重要的事实，作为后续合并的材料。",
                        language: language,
                        using: provider
                    )
                    guard shorter.utf8.count <= intermediateBytes else {
                        throw TranscriptSummaryError.intermediateSummaryTooLong
                    }
                    partials.append(shorter)
                    continue
                }
                partials.append(brief)
            }
            chunks = boundedChunks(partials)
            isMerging = true
        }

        onProgress(isMerging ? .finishing : .summarizing)
        return try await request(
            chunks[0],
            instruction: isMerging
                ? "以下是按会话顺序排列的分段纪要。合并重复内容，归纳整场会话，保留不同阶段的重要决定。"
                : "生成这场会话的摘要。",
            language: language,
            using: provider
        )
    }

    private static func request(
        _ text: String,
        instruction: String,
        language: String,
        using provider: any TextAIProviding
    ) async throws -> String {
        try Task.checkCancellation()
        let prompt = "\(instruction)\n摘要语言：\(language)。\n\n\(text)"
        guard let summary = try await provider.summarize(prompt),
              !summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw TranscriptSummaryError.emptyResponse
        }
        try Task.checkCancellation()
        return summary
    }

    private static func boundedChunks(_ blocks: [String]) -> [String] {
        var chunks: [String] = []
        var current = ""
        var byteCount = 0

        for block in blocks {
            for part in slices(of: block) {
                let partBytes = part.utf8.count
                if byteCount > 0, byteCount + 1 + partBytes > inputBytes {
                    chunks.append(current)
                    current = ""
                    byteCount = 0
                }
                if byteCount > 0 {
                    current.append("\n")
                    byteCount += 1
                }
                current.append(part)
                byteCount += partBytes
            }
        }
        if !current.isEmpty { chunks.append(current) }
        return chunks
    }

    /// 优先沿字幕划分。单条字幕超长时，按 Unicode 标量分切，避免截断 UTF-8。
    private static func slices(of text: String) -> [String] {
        guard text.utf8.count > inputBytes else { return [text] }
        var pieces: [String] = []
        var current = ""
        var byteCount = 0
        for scalar in text.unicodeScalars {
            let size = String(scalar).utf8.count
            if byteCount + size > inputBytes {
                pieces.append(current)
                current = ""
                byteCount = 0
            }
            current.unicodeScalars.append(scalar)
            byteCount += size
        }
        if !current.isEmpty { pieces.append(current) }
        return pieces
    }
}
