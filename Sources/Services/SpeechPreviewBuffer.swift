import CoreMedia
import Foundation
import Speech

/// 临时结果可能属于不同的音频范围，只用新结果替换它覆盖的部分。
struct SpeechPreviewBuffer {
    struct Fragment {
        let transcription: AttributedString
        let range: CMTimeRange
        let text: String

        /// 一个词只归属一个区间。仅判断相交会让跨边界的词在前后两段各出现一次。
        func clipped(to slice: CMTimeRange, replacing other: Fragment?) -> Fragment? {
            if let other, let remainder = remainderIfAligned(with: other, keeping: slice) {
                return fragment(remainder, in: slice)
            }
            var lower: AttributedString.Index?
            var upper: AttributedString.Index?
            for run in transcription.runs {
                guard let audio = run[AttributeScopes.SpeechAttributes.TimeRangeAttribute.self],
                      audio.start.isNumeric, audio.end.isNumeric else { continue }
                let midpoint = (audio.start.seconds + audio.end.seconds) / 2
                guard midpoint >= slice.start.seconds, midpoint < slice.end.seconds else { continue }
                if lower == nil { lower = run.range.lowerBound }
                upper = run.range.upperBound
            }
            if let lower, let upper {
                let part = String(transcription[lower..<upper].characters)
                if part.trimmingCharacters(in: .whitespacesAndNewlines) != text {
                    return fragment(part, in: slice)
                }
            }
            if let other, let remainder = uniqueMiddleRemainder(around: other, keeping: slice) {
                return fragment(remainder, in: slice)
            }
            guard lower != nil else { return nil }
            return fragment(text, in: slice)
        }

        /// 整句只有一个时间戳时，按相同边界和完全匹配的原文保留另一半。
        private func remainderIfAligned(with other: Fragment, keeping slice: CMTimeRange) -> String? {
            let separators = CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters)
            let anchor = other.text.trimmingCharacters(in: separators)
            guard !anchor.isEmpty else { return nil }
            if range.start == other.range.start, slice.start == other.range.end {
                return suffix(after: anchor)
            }
            if range.end == other.range.end, slice.end == other.range.start {
                let body = text.trimmingCharacters(in: separators)
                guard body.hasSuffix(anchor) else { return nil }
                let head = body.dropLast(anchor.count)
                guard !Self.insideWord(head.last, anchor.first) else { return nil }
                return String(head)
            }
            return nil
        }

        // 同一音频的累积结果可能调整前句标点。逐字符核对后再截取原始后缀。
        private func suffix(after anchor: String) -> String? {
            func separator(_ character: Character) -> Bool {
                character.isWhitespace || "，。！？、,.!?".contains(character)
            }
            var index = text.startIndex
            for character in anchor where !separator(character) {
                while index < text.endIndex, separator(text[index]) { text.formIndex(after: &index) }
                guard index < text.endIndex, text[index] == character else { return nil }
                text.formIndex(after: &index)
            }
            let tail = text[index...]
            guard !Self.insideWord(anchor.last, tail.first) else { return nil }
            return String(tail.drop(while: separator))
        }

        private static func insideWord(_ left: Character?, _ right: Character?) -> Bool {
            guard let left, let right else { return false }
            return left.isASCII && right.isASCII && (left.isLetter || left.isNumber) && (right.isLetter || right.isNumber)
        }

        // 没有可用词级边界时，仅在时间完全包含、文字也唯一匹配时拆出左右两段。
        private func uniqueMiddleRemainder(around other: Fragment, keeping slice: CMTimeRange) -> String? {
            guard range.start < other.range.start, other.range.end < range.end,
                  !other.text.isEmpty, let match = text.range(of: other.text),
                  match == text.range(of: other.text, options: .backwards) else { return nil }
            if slice.end == other.range.start { return String(text[..<match.lowerBound]) }
            if slice.start == other.range.end { return String(text[match.upperBound...]) }
            return nil
        }

        private func fragment(_ value: String, in range: CMTimeRange) -> Fragment? {
            let part = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard part.unicodeScalars.contains(where: CharacterSet.alphanumerics.contains) else { return nil }
            return Fragment(transcription: transcription, range: range, text: part)
        }
    }

    private var timed: [Fragment] = []
    private var untimed: Fragment?
    private var finalizedThrough: CMTime = .zero
    // 只留近期已确认的文字边界，供跨多段的累积修订对齐，不保留整段时间戳对象。
    private struct Committed {
        let start: CMTime
        let text: String
    }
    private var recent: [Committed] = []

    /// 清空列表也要推进识别时间线，后续迟到的定稿不能把已清空的气泡放回去。
    mutating func discardPreview() {
        if let end = timed.last?.range.end { _ = drain(through: end) }
        untimed = nil
    }

    var fragments: [Fragment] {
        untimed.map { timed + [$0] } ?? timed
    }

    var observedEnd: TimeInterval? { timed.last?.range.end.seconds }

    /// 连续长语音才主动请求定稿，短句交给系统。保留至少 1.2 秒上下文。
    func finalizationBoundary(after lastBoundary: TimeInterval) -> CMTime? {
        guard let first = timed.first, let end = observedEnd else { return nil }
        let start = max(first.range.start.seconds, lastBoundary, finalizedThrough.seconds)
        guard end - start >= 8 else { return nil }
        let target = end - 1.2
        let earliest = max(start + 4, target - 2)
        for fragment in timed.reversed() where fragment.range.end.seconds >= earliest {
            for run in fragment.transcription.runs.reversed() {
                guard let time = run[AttributeScopes.SpeechAttributes.TimeRangeAttribute.self],
                      time.end.isNumeric, time.end <= fragment.range.end,
                      time.end.seconds >= earliest, time.end.seconds <= target else { continue }
                return time.end
            }
        }
        return CMTime(seconds: target, preferredTimescale: 600)
    }

    /// 先用新结果修订区间，再按系统给出的定稿进度一次性提交前文。
    /// 旧的临时结果转为定稿后，系统可能不会再为它单独发送 isFinal。
    mutating func apply(
        _ transcription: AttributedString, range: CMTimeRange,
        finalizedTo boundary: CMTime, isFinal: Bool
    ) -> [Fragment] {
        let raw = String(transcription.characters).trimmingCharacters(in: .whitespacesAndNewlines)
        let hasSpeech = raw.unicodeScalars.contains(where: CharacterSet.alphanumerics.contains)
        let incoming = Fragment(transcription: transcription, range: range, text: hasSpeech ? raw : "")
        guard range.isValid, range.start.isNumeric, range.end.isNumeric, !range.isEmpty else {
            return applyUntimed(incoming, boundary: boundary, isFinal: isFinal)
        }

        if range.end > finalizedThrough, hasSpeech || isFinal {
            untimed = nil
            replaceUncommitted(with: incoming)
        }
        let limit = isFinal && (!boundary.isNumeric || boundary < range.end) ? range.end : boundary
        return drain(through: limit)
    }

    private mutating func drain(through boundary: CMTime) -> [Fragment] {
        guard boundary.isNumeric, boundary > finalizedThrough else { return [] }
        finalizedThrough = boundary
        guard let first = timed.first, first.range.end <= boundary else { return [] }
        let ready = Array(timed.prefix { $0.range.end <= boundary })
        timed.removeFirst(ready.count)
        recent.append(contentsOf: ready.suffix(32).map { Committed(start: $0.range.start, text: $0.text) })
        if recent.count > 32 { recent.removeFirst(recent.count - 32) }
        return ready
    }

    private mutating func applyUntimed(_ incoming: Fragment, boundary: CMTime, isFinal: Bool) -> [Fragment] {
        if isFinal { untimed = nil }
        if boundary.isNumeric, boundary > .zero, boundary <= finalizedThrough,
           let last = recent.last, Self.equivalent(last.text, incoming.text) { return [] }

        // 个别结果只有定稿进度，没有自身区间。先替换对应预览再提交，保留最终标点。
        if isFinal, !incoming.text.isEmpty, let match = untimedMatch(incoming.text, through: boundary) {
            let span = CMTimeRange(start: timed[match.lowerBound].range.start, end: timed[match.upperBound].range.end)
            let final = Fragment(transcription: incoming.transcription, range: span, text: incoming.text)
            timed.replaceSubrange(match, with: [final])
            return drain(through: boundary.isNumeric ? max(boundary, span.end) : span.end)
        }

        var ready = drain(through: boundary)
        guard !incoming.text.isEmpty else { return ready }
        if let last = ready.last, Self.equivalent(last.text, incoming.text) { return ready }
        if isFinal {
            ready.append(incoming)
        } else if timed.isEmpty {
            untimed = incoming
        }
        return ready
    }

    private static func equivalent(_ lhs: String, _ rhs: String) -> Bool {
        let ignored = CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters)
        return lhs.trimmingCharacters(in: ignored) == rhs.trimmingCharacters(in: ignored)
    }

    private func untimedMatch(_ text: String, through boundary: CMTime) -> ClosedRange<Int>? {
        guard !timed.isEmpty else { return nil }
        let hasBoundary = boundary.isNumeric && boundary > .zero
        guard let end = timed.lastIndex(where: { !hasBoundary || $0.range.end <= boundary }) else { return nil }
        var suffix = ""
        for index in (0...end).reversed() {
            suffix = CaptionText.join([timed[index].text, suffix])
            if Self.equivalent(suffix, text) { return index...end }
            if suffix.utf8.count > text.utf8.count + 16 { break }
        }
        guard !hasBoundary, let index = timed.firstIndex(where: { Self.equivalent($0.text, text) }) else { return nil }
        return index...index
    }

    private mutating func replaceUncommitted(with incoming: Fragment) {
        guard incoming.range.start < finalizedThrough else {
            replace(incoming)
            return
        }
        let suffix = CMTimeRange(start: finalizedThrough, end: incoming.range.end)
        let overlap = recent.lastIndex(where: { $0.start == incoming.range.start }).map { index in
            let covered = CMTimeRange(start: incoming.range.start, end: finalizedThrough)
            let text = CaptionText.join(recent[index...].map(\.text))
            return Fragment(transcription: AttributedString(text), range: covered, text: text)
        }
        if let fresh = incoming.clipped(to: suffix, replacing: overlap) {
            replace(fresh)
        } else if overlap == nil, suffix.duration.seconds > incoming.range.duration.seconds / 2,
                  !incoming.text.isEmpty {
            // 没有词级时间戳且只有开头一小部分跨界时，保留主体属于新时段的原文。
            replace(Fragment(transcription: incoming.transcription, range: suffix, text: incoming.text))
        }
    }

    private mutating func replace(_ incoming: Fragment) {
        let range = incoming.range
        let keepsPreview = !incoming.text.isEmpty
        // timed 始终按时间有序且互不重叠。连续追加和修订末段均无需遍历前文。
        guard let last = timed.last, last.range.end > range.start else {
            if keepsPreview { timed.append(incoming) }
            return
        }
        if last.range.start == range.start, last.range.end <= range.end {
            if keepsPreview {
                timed[timed.count - 1] = incoming
            } else {
                timed.removeLast()
            }
            return
        }

        var lower = timed.count
        while lower > 0, timed[lower - 1].range.end > range.start { lower -= 1 }
        var upper = lower
        while upper < timed.count, timed[upper].range.start < range.end { upper += 1 }

        var replacement: [Fragment] = []
        if lower < upper, timed[lower].range.start < range.start {
            let prefix = CMTimeRange(start: timed[lower].range.start, end: range.start)
            if let fragment = timed[lower].clipped(to: prefix, replacing: incoming) { replacement.append(fragment) }
        }
        if keepsPreview { replacement.append(incoming) }
        if lower < upper, timed[upper - 1].range.end > range.end {
            let suffix = CMTimeRange(start: range.end, end: timed[upper - 1].range.end)
            if let fragment = timed[upper - 1].clipped(to: suffix, replacing: incoming) { replacement.append(fragment) }
        }
        timed.replaceSubrange(lower..<upper, with: replacement)
    }
}
