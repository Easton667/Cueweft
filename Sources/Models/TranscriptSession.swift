import Foundation

/// 一次完整的字幕会话（结束后保存，可在记录页回看）
struct TranscriptSession: Identifiable, Codable, Hashable {
    let id: UUID
    let startedAt: Date
    var endedAt: Date
    let sourceLanguageIdentifier: String
    let targetLanguageIdentifier: String
    var segments: [CaptionSegment]
    /// AI 摘要（生成后随会话一起保存）
    var summary: String?
    var speakerNames: [Int: String]?
    /// 老记录没有这个字段，沿用原 id 作为首批录制标识。
    var continuations: [RecordingBoundary]?

    struct RecordingBoundary: Codable, Hashable {
        let id: UUID
        let firstSegmentID: UUID
        let startedAt: Date
        let previousSummary: String?
    }

    var nextSpeakerNumber: Int {
        let last = max(segments.compactMap { $0.speaker?.number }.max() ?? 0, speakerNames?.keys.max() ?? 0)
        return last < Int.max ? last + 1 : 1
    }

    func containsRecording(_ recording: UUID) -> Bool {
        id == recording || continuations?.contains(where: { $0.id == recording }) == true
    }

    /// 各批次使用独立的识别时钟，历史时间轴只累计实际录制时段。
    func appending(_ batch: TranscriptSession) -> TranscriptSession? {
        guard sourceLanguageIdentifier == batch.sourceLanguageIdentifier,
              targetLanguageIdentifier == batch.targetLanguageIdentifier,
              !containsRecording(batch.id), let first = batch.segments.first else { return nil }
        var merged = self
        var boundaries = continuations ?? []
        boundaries.append(RecordingBoundary(id: batch.id, firstSegmentID: first.id,
                                            startedAt: batch.startedAt, previousSummary: summary))
        merged.continuations = boundaries
        let offset = segments.reduce(0.0) { max($0, $1.startTime + ($1.duration ?? 0)) }
        merged.segments.append(contentsOf: batch.segments.map { $0.shifted(by: offset) })
        merged.endedAt = max(endedAt, batch.endedAt)
        merged.summary = nil
        if let names = batch.speakerNames {
            merged.speakerNames = (speakerNames ?? [:]).merging(names) { existing, _ in existing }
        }
        return merged
    }

    init(
        id: UUID = UUID(),
        startedAt: Date,
        endedAt: Date,
        sourceLanguageIdentifier: String,
        targetLanguageIdentifier: String,
        segments: [CaptionSegment],
        summary: String? = nil,
        speakerNames: [Int: String]? = nil
    ) {
        self.id = id
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.sourceLanguageIdentifier = sourceLanguageIdentifier
        self.targetLanguageIdentifier = targetLanguageIdentifier
        self.segments = segments
        self.summary = summary
        self.speakerNames = speakerNames
    }

    /// 导出的纯文本内容（用于分享 / 拷贝）
    func exportText() -> String {
        let dateFormatter = DateFormatter()
        dateFormatter.dateFormat = "yyyy-MM-dd HH:mm"
        var lines: [String] = [
            "会话时间：\(dateFormatter.string(from: startedAt))",
            "识别语言：\(sourceLanguageIdentifier) → \(targetLanguageIdentifier)",
        ]
        if let summary {
            lines.append("")
            lines.append("AI 摘要：")
            lines.append(summary)
        }
        lines.append("")
        for segment in segments {
            if let boundary = continuations?.first(where: { $0.firstSegmentID == segment.id }) {
                lines.append("\n── 继续录制 · \(dateFormatter.string(from: boundary.startedAt)) ──")
            } else if segment.startsTopic == true {
                lines.append("")
            }
            lines.append("[\(Self.timestamp(segment.startTime))] \(segment.originalText)")
            if let translated = segment.displayTranslatedText {
                lines.append("    \(translated)")
            }
        }
        return lines.joined(separator: "\n")
    }

    private static func timestamp(_ interval: TimeInterval) -> String {
        let total = max(0, Int(interval.rounded()))
        return String(format: "%02d:%02d", total / 60, total % 60)
    }
}