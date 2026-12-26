import Foundation

struct SpeechFragment: Codable, Hashable {
    let id: UUID
    let text: String
    private(set) var start: TimeInterval
    let duration: TimeInterval
    let createdAt: Date
    let isChineseSpeech: Bool?

    init(_ segment: CaptionSegment) {
        id = segment.id
        text = segment.originalText
        start = segment.startTime
        duration = segment.duration ?? 0
        createdAt = segment.createdAt
        isChineseSpeech = segment.isChineseSpeech
    }

    func shifted(by offset: TimeInterval) -> Self {
        var copy = self
        copy.start += offset
        return copy
    }

    func segment(speaker: CaptionSpeaker?) -> CaptionSegment {
        var value = CaptionSegment(id: id, originalText: text, startTime: start, duration: duration,
                                   createdAt: createdAt, speaker: speaker)
        value.isChineseSpeech = isChineseSpeech
        return value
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
    /// 仅用于评估断点，不截断或丢弃任何短句。
    static func isShort(_ text: String) -> Bool {
        let letters = text.filter { $0.isLetter || $0.isNumber }
        if letters.count <= 4 { return true }
        return letters.allSatisfy(\.isASCII) && text.split(whereSeparator: \.isWhitespace).count <= 2
    }

    private static func isHardStop(_ text: String) -> Bool {
        guard let last = text.trimmingCharacters(in: closing).last else { return true }
        return "?!？！؟".contains(last)
    }

    private static let closing = CharacterSet(charactersIn: "\"'”’」』》】）)]}").union(.whitespacesAndNewlines)

    static func shouldJoin(_ last: CaptionSegment, _ next: CaptionSegment,
                           probability: Double?, advice: TurnAdvice,
                           withinResult: Bool = false, continuousSpeech: Bool = false) -> Bool {
        let end = last.startTime + (last.duration ?? 0)
        let gap = next.startTime - end
        let text = last.originalText
        guard (last.isChineseSpeech == true) == (next.isChineseSpeech == true),
              advice != .separate, advice != .topic, gap >= -0.12, gap < 3,
              next.startTime > last.startTime, next.startTime + (next.duration ?? 0) > end,
              (last.duration ?? 0) > 0, (next.duration ?? 0) > 0,
              next.startTime - last.startTime < 15, last.polishedText == nil,
              text != next.originalText, !text.isEmpty, !next.originalText.isEmpty else { return false }
        if let a = last.speaker, let b = next.speaker, a.number != b.number { return false }
        let words = CharacterSet.punctuationCharacters.union(.whitespacesAndNewlines)
        guard let mark = text.trimmingCharacters(in: closing).last, !isHardStop(text),
              text.trimmingCharacters(in: words).caseInsensitiveCompare(
                next.originalText.trimmingCharacters(in: words)
              ) != .orderedSame else { return false }
        if let probability, probability >= 0.7 { return false }
        if advice == .join { return true }

        let continuing = probability.map { $0 <= 0.30 } ?? false
        let known = last.speaker != nil && next.speaker != nil
        let shortHead = isShort(text)
        let shortTail = isShort(next.originalText)
        let noPause = probability == nil && continuousSpeech && gap <= 0.22
        if "。.".contains(mark) {
            // 防止连续简短答复被粘在一起。短引导语遇到连续发声则可以续接。
            if shortHead && shortTail { return continuing && known && gap <= 0.35 }
            if continuing { return gap < (known ? 1.8 : 1.3) }
            return noPause && shortHead && !shortTail
        }
        if continuing { return gap < (known ? 2.2 : 1.3) }
        let punctuation = "，、,:：…".contains(mark)
        if withinResult {
            // AI 换行不代表确实换人。只修复紧邻且没有完整句末的零碎分段。
            return (shortHead || shortTail) && gap <= 0.22 && probability == nil
                && !"；;".contains(mark)
        }
        if !shortTail, shortHead, gap <= 0.22, probability == nil { return true }
        let limit = punctuation ? 1.2 : (known ? 0.8 : 0.38)
        return gap < limit && (punctuation || text.count > 3)
    }

    /// 分组迟到时，仅在不同说话人之间恢复边界，同一人的连续片段保留已做的续接。
    static func regroup(_ parts: [SpeechFragment], speakers: [CaptionSpeaker?]) -> [CaptionSegment]? {
        guard speakers.count == parts.count, Set(speakers.compactMap { $0?.number }).count > 1 else { return nil }
        var rows: [CaptionSegment] = []
        for (index, part) in parts.enumerated() {
            var speaker = speakers[index]
            // 极短片段可能还没有声纹。只有两侧已确认是同一人时才补齐。
            if speaker == nil, index > 0, index + 1 < parts.count,
               let left = speakers[index - 1], left.number == speakers[index + 1]?.number {
                speaker = left
            }
            let next = part.segment(speaker: speaker)
            if let speaker, let last = rows.last, last.speaker?.number == speaker.number,
               last.isChineseSpeech == next.isChineseSpeech {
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
        result.isChineseSpeech = first.isChineseSpeech
        return result
    }
}
