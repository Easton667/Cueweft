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
            let runs = transcription.runs.filter {
                guard let audioRange = $0[AttributeScopes.SpeechAttributes.TimeRangeAttribute.self] else { return false }
                return audioRange.start < range.end && audioRange.end > range.start
            }
            guard let first = runs.first, let last = runs.last else { return nil }
            let slice = first.range.lowerBound..<last.range.upperBound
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
        for fragment in timed {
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
        timed = timed.flatMap { fragment -> [Fragment] in
            let old = fragment.range
            guard old.start < range.end, range.start < old.end else { return [fragment] }
            var remaining: [Fragment] = []
            if old.start < range.start,
               let prefix = fragment.clipped(to: CMTimeRange(start: old.start, end: range.start)) {
                remaining.append(prefix)
            }
            if range.end < old.end,
               let suffix = fragment.clipped(to: CMTimeRange(start: range.end, end: old.end)) {
                remaining.append(suffix)
            }
            return remaining
        }
        if keepsPreview { timed.append(incoming) }
        timed.sort { $0.range.start < $1.range.start }
    }
}
