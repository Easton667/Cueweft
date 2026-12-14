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

    /// 连续语音约 8 秒后，优先在已识别词的末尾请求定稿，为最新音频留出上下文。
    func finalizationWindow(after lastBoundary: TimeInterval) -> (through: CMTime, observedEnd: TimeInterval)? {
        guard let first = timed.first, let last = timed.last else { return nil }
        let start = max(first.range.start.seconds, lastBoundary)
        let end = last.range.end.seconds
        guard end - start >= 8 else { return nil }

        let target = end - 1.2
        let earliest = max(start + 4, target - 2)
        let latestAllowed = CMTime(seconds: target, preferredTimescale: 600)
        var wordEnd: CMTime?
        for fragment in timed where fragment.range.end.seconds >= earliest && fragment.range.start <= latestAllowed {
            for run in fragment.result.text.runs {
                guard let range = run[AttributeScopes.SpeechAttributes.TimeRangeAttribute.self],
                      range.end.isNumeric, range.end >= fragment.range.start, range.end <= fragment.range.end,
                      range.end.seconds >= earliest, range.end <= latestAllowed else { continue }
                if wordEnd.map({ range.end > $0 }) ?? true { wordEnd = range.end }
            }
        }
        return (wordEnd ?? latestAllowed, end)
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
