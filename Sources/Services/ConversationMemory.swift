import Foundation
import NaturalLanguage

/// 原文、译文只保留在当前会话；续录时只恢复有限的摘要和末段作为语境。
struct ConversationMemory {
    var closedID: UUID?
    private(set) var contextID = UUID()
    private(set) var topicStart = 0
    var summary = ""
    var prior: [String] = []
    var summarizedCount = 0
    var summaryTask: Task<Void, Never>?
    var topicTask: Task<Void, Never>?
    var translationTokens: [UUID: UUID] = [:]

    mutating func reset(previous: TranscriptSession? = nil, includeNames: Bool = false) {
        summaryTask?.cancel()
        topicTask?.cancel()
        self = ConversationMemory()
        guard let previous else { return }
        let names = includeNames ? (previous.speakerNames ?? [:]) : [:]
        let lastTopic = previous.segments.lastIndex(where: { $0.startsTopic == true })
        let start = lastTopic ?? previous.segments.startIndex
        if lastTopic == nil {
            summary = String((previous.summary ?? previous.continuations?.last?.previousSummary ?? "").prefix(550))
        }
        prior = previous.segments[start...].suffix(12).map { Self.line($0, names: names) }
    }

    /// 切换话题或删除续录来源时，过期纪要与在途分析不得再注入后文。
    mutating func startTopic(at index: Int) {
        summaryTask?.cancel()
        summaryTask = nil
        topicTask?.cancel()
        topicTask = nil
        contextID = UUID()
        prior.removeAll()
        summary = ""
        topicStart = index
        summarizedCount = index
    }

    mutating func didSplitRow(at index: Int, additional: Int) {
        if index < topicStart { topicStart += additional }
        if index < summarizedCount { summarizedCount += additional }
    }

    static func line(_ segment: CaptionSegment, names: [Int: String]) -> String {
        let label = segment.speaker.map { names[$0.number] ?? $0.fallbackName }
        let prefix = label.map { "\($0)：" } ?? ""
        let translation = segment.displayTranslatedText.map { " / \($0.prefix(120))" } ?? ""
        return "\(prefix)\(segment.originalText.suffix(200))\(translation)"
    }

    func context(_ rows: ArraySlice<LiveCaptionSegment>, names: [Int: String]) -> String {
        let current = rows.dropFirst(min(topicStart, rows.count)).suffix(20)
        var lines = prior
        var includeBrief = true
        for row in current {
            if row.startsTopic {
                lines.removeAll()
                if topicStart == 0 && !prior.isEmpty { includeBrief = false }
            }
            lines.append(Self.line(row.snapshot, names: names))
        }
        let tail = lines.suffix(5).joined(separator: "\n")
        let background = lines.dropLast(min(5, lines.count)).suffix(15).joined(separator: "\n")
        let context = [
            !includeBrief || summary.isEmpty ? "" : "此前纪要：\(summary)",
            background.isEmpty ? "" : "较早发言：\(background.suffix(500))",
            tail.isEmpty ? "" : "最近发言：\(tail.suffix(800))"
        ]
        return context.filter { !$0.isEmpty }.joined(separator: "\n")
    }
}

/// 可用时用系统句向量辅助判断长停顿后的话题切换，不阻塞首译。
actor TopicDetector {
    private var language: NLLanguage?
    private var embedding: NLEmbedding?

    func changed(from recent: [String], to text: String) -> Bool {
        guard !Task.isCancelled, recent.count >= 2, text.count >= 12,
              let current = NLLanguageRecognizer.dominantLanguage(for: text) else { return false }
        if language != current {
            language = current
            embedding = NLEmbedding.sentenceEmbedding(for: current)
        }
        guard let embedding, embedding.vector(for: text) != nil else { return false }
        let distances = recent.compactMap { source -> Double? in
            guard source.count >= 10, embedding.vector(for: source) != nil else { return nil }
            return embedding.distance(between: source, and: text)
        }
        return distances.count >= 2 && distances.allSatisfy { $0.isFinite && $0 > 0.86 }
    }
}
