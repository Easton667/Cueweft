import CoreMedia
import Foundation
import Speech

/// 临时结果可能属于不同的音频范围，只用新结果替换它覆盖的部分。
struct SpeechPreviewBuffer {
    struct Fragment {
        let result: SpeechTranscriber.Result
        let range: CMTimeRange
        let text: String

        func clipped(to range: CMTimeRange) -> Fragment? {
            let transcription = result.text
            var lower: AttributedString.Index?
            var upper: AttributedString.Index?
            for run in transcription.runs {
                guard let audio = run[AttributeScopes.SpeechAttributes.TimeRangeAttribute.self],
                      audio.start < range.end, audio.end > range.start else { continue }
                if lower == nil { lower = run.range.lowerBound }
                upper = run.range.upperBound
            }
            guard let lower, let upper else { return nil }
            let slice = lower..<upper
            let text = String(transcription[slice].characters).trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : Fragment(result: result, range: range, text: text)
        }
    }

    private var timed: [Fragment] = []
    private var untimed: Fragment?

    var fragments: [Fragment] {
        untimed.map { timed + [$0] } ?? timed
    }

    var observedEnd: TimeInterval? { timed.last?.range.end.seconds }

    /// 仅向系统请求定稿，原文仍由系统回传的最终结果决定。
    func finalizationBoundary(after lastBoundary: TimeInterval) -> CMTime? {
        guard let first = timed.first, let end = observedEnd else { return nil }
        let start = max(first.range.start.seconds, lastBoundary)
        guard end - start >= 2.4 else { return nil }

        var scan = SpeechBoundaryScan(start: start, end: end)
        for fragment in timed where fragment.range.end.seconds > start {
            let text = fragment.result.text
            for run in text.runs {
                let time = run[AttributeScopes.SpeechAttributes.TimeRangeAttribute.self]
                scan.observe(
                    time, in: fragment.range,
                    lastCharacter: text[run.range].characters.last(where: { !$0.isWhitespace })
                )
            }
        }
        return scan.boundary
    }

    mutating func apply(_ result: SpeechTranscriber.Result, text: String) {
        let range = result.range
        let incoming = Fragment(result: result, range: range, text: text)
        let keepsPreview = !result.isFinal && !text.isEmpty
        guard range.isValid, range.start.isNumeric, range.end.isNumeric, !range.isEmpty else {
            untimed = keepsPreview ? incoming : nil
            return
        }
        untimed = nil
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
            if let fragment = timed[lower].clipped(to: prefix) { replacement.append(fragment) }
        }
        if keepsPreview { replacement.append(incoming) }
        if lower < upper, timed[upper - 1].range.end > range.end {
            let suffix = CMTimeRange(start: range.end, end: timed[upper - 1].range.end)
            if let fragment = timed[upper - 1].clipped(to: suffix) { replacement.append(fragment) }
        }
        timed.replaceSubrange(lower..<upper, with: replacement)
    }
}

/// 优先在停顿或句末定稿。没有可用词尾时沿用 8 秒兜底。
private struct SpeechBoundaryScan {
    let start: TimeInterval
    let end: TimeInterval
    private var previousEnd: CMTime?
    private var naturalEnd: CMTime?
    private var wordEnd: CMTime?

    init(start: TimeInterval, end: TimeInterval) {
        self.start = start
        self.end = end
    }

    mutating func observe(
        _ time: CMTimeRange?,
        in fragment: CMTimeRange,
        lastCharacter: @autoclosure () -> Character?
    ) {
        if let time {
            guard time.start.isNumeric, time.end.isNumeric, time.start >= fragment.start,
                  time.end <= fragment.end, time.end > time.start, time.end.seconds > start else { return }
            if let previousEnd, time.start.seconds - previousEnd.seconds >= 0.4 {
                considerPause(at: previousEnd)
            }
            previousEnd = time.end
            if time.end.seconds >= max(start + 3.5, end - 3), time.end.seconds <= end - 1.1 {
                wordEnd = time.end
            }
        }
        // 英文句点也可能来自小数或缩写，这时仅依据实际停顿。
        guard let previousEnd, previousEnd > fragment.start, previousEnd.seconds >= start + 1.7,
              previousEnd.seconds <= end - 0.7, let mark = lastCharacter(),
              "。！？!?".contains(mark) else { return }
        considerPause(at: previousEnd)
    }

    private mutating func considerPause(at point: CMTime) {
        if point.seconds >= start + 1.7, point.seconds <= end - 0.7 {
            naturalEnd = point
        }
    }

    var boundary: CMTime? {
        if let naturalEnd { return naturalEnd }
        if end - start >= 5.5, let wordEnd { return wordEnd }
        guard end - start >= 8 else { return nil }
        return CMTime(seconds: end - 1.2, preferredTimescale: 600)
    }
}
