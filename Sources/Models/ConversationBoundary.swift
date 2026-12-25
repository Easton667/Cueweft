import Foundation

struct SpeechFragment: Codable, Hashable {
    let id: UUID
    let text: String
    private(set) var start: TimeInterval
    let duration: TimeInterval
    let createdAt: Date

    init(_ segment: CaptionSegment) {
        id = segment.id
        text = segment.originalText
        start = segment.startTime
        duration = segment.duration ?? 0
        createdAt = segment.createdAt
    }

    func shifted(by offset: TimeInterval) -> Self {
        var copy = self
        copy.start += offset
        return copy
    }

    func segment(speaker: CaptionSpeaker?) -> CaptionSegment {
        CaptionSegment(id: id, originalText: text, startTime: start, duration: duration,
                       createdAt: createdAt, speaker: speaker)
    }
}

enum TurnAdvice: String {
    case automatic = "AUTO"
    case join = "JOIN"
    case separate = "NEW"
    case topic = "TOPIC"
}

struct SegmentationPlan {
    var lines: [String]
    var advice: TurnAdvice = .automatic
    var needsContext = false
}

/// 模型只决定边界。按原文取切片，允许英文空格被换行替代，拒绝改词或任意词内切分。
enum AISegmentationParser {
    static func parse(_ content: String, original: String, smart: Bool) -> SegmentationPlan? {
        var lines = content.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        var advice = TurnAdvice.automatic
        var contextual = false
        if smart, lines.count > 1, let first = lines.first {
            let tags = first.split(separator: " ").map(String.init)
            if let tag = tags.first, let action = TurnAdvice(rawValue: tag),
               tags.count == 1 || tags == [tag, "CONTEXT"] {
                advice = action
                contextual = tags.count == 2
                lines.removeFirst()
            }
        }
        let source = original.trimmingCharacters(in: .whitespacesAndNewlines)
        var remaining = source[...]
        var result: [String] = []
        for line in lines {
            guard line.unicodeScalars.contains(where: CharacterSet.alphanumerics.contains),
                  remaining.hasPrefix(line) else { return nil }
            let slice = remaining.prefix(line.count)
            remaining = remaining.dropFirst(slice.count)
            if let last = slice.last, let next = remaining.first,
               last.isASCII, next.isASCII, last.isLetter || last.isNumber, next.isLetter || next.isNumber {
                return nil
            }
            result.append(String(slice))
            remaining = remaining.drop(while: { $0.isWhitespace })
        }
        guard remaining.isEmpty, !result.isEmpty else { return nil }
        return SegmentationPlan(lines: result, advice: advice, needsContext: contextual)
    }
}

enum ConversationBoundary {
    static func shouldJoin(_ last: CaptionSegment, _ next: CaptionSegment,
                           probability: Double?, advice: TurnAdvice) -> Bool {
        let end = last.startTime + (last.duration ?? 0)
        let gap = next.startTime - end
        let text = last.originalText
        guard advice != .separate, advice != .topic, gap >= -0.12, gap < 3,
              next.startTime > last.startTime, next.startTime + (next.duration ?? 0) > end,
              (last.duration ?? 0) > 0, (next.duration ?? 0) > 0,
              next.startTime - last.startTime < 15, last.polishedText == nil,
              text != next.originalText, !text.isEmpty, !next.originalText.isEmpty else { return false }
        if let a = last.speaker, let b = next.speaker, a.number != b.number { return false }
        let closing = CharacterSet(charactersIn: "\"'”’」』》】）)]}").union(.whitespacesAndNewlines)
        let words = CharacterSet.punctuationCharacters.union(.whitespacesAndNewlines)
        guard let mark = text.trimmingCharacters(in: closing).last, !"?!？！؟".contains(mark),
              text.trimmingCharacters(in: words).caseInsensitiveCompare(
                next.originalText.trimmingCharacters(in: words)
              ) != .orderedSame else { return false }
        if let probability, probability >= 0.7 { return false }
        if advice == .join { return true }

        // 只有停顿模型明确认为未说完，才允许跨系统自动句号续接。
        let continuing = probability.map { $0 <= 0.30 } ?? false
        let known = last.speaker != nil && next.speaker != nil
        if "。.".contains(mark) {
            return continuing && gap < (known ? 1.8 : 1.3) && text.count > 3
        }
        if continuing { return gap < (known ? 2.2 : 1.3) }
        let punctuation = "，、,:：…".contains(mark)
        let limit = punctuation ? 1.2 : (known ? 0.8 : 0.38)
        return gap < limit && (punctuation || text.count > 3)
    }

    /// 分组迟到时，仅在不同说话人之间恢复边界，同一人的连续片段保留已做的续接。
    static func regroup(_ parts: [SpeechFragment], speakers: [CaptionSpeaker?]) -> [CaptionSegment]? {
        guard speakers.count == parts.count, Set(speakers.compactMap { $0?.number }).count > 1 else { return nil }
        var rows: [CaptionSegment] = []
        for (part, speaker) in zip(parts, speakers) {
            let next = part.segment(speaker: speaker)
            if let speaker, let last = rows.last, last.speaker?.number == speaker.number {
                rows[rows.count - 1] = joined(last, next)
            } else {
                rows.append(next)
            }
        }
        return rows
    }

    static func joined(_ first: CaptionSegment, _ next: CaptionSegment) -> CaptionSegment {
        var head = first.originalText
        if head.last == "。" || (head.last == "." && !head.hasSuffix("..")) { head.removeLast() }
        let text = CaptionText.join([head, next.originalText])
        var result = CaptionSegment(
            id: first.id, originalText: text, startTime: first.startTime,
            duration: max(0, next.startTime + (next.duration ?? 0) - first.startTime),
            createdAt: first.createdAt, speaker: first.speaker ?? next.speaker
        )
        result.fragments = (first.fragments ?? [SpeechFragment(first)]) + (next.fragments ?? [SpeechFragment(next)])
        result.startsTopic = first.startsTopic
        return result
    }
}
