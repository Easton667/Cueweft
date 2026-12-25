import Observation
import Foundation
import NaturalLanguage

struct SpeechWordTiming {
    let letters: Range<Int>
    let start: TimeInterval
    let end: TimeInterval

    /// 跨越句界的粗粒度时间戳不能拆成两个精确时间。此时回退到原有估算。
    static func span(in words: [Self], covering range: Range<Int>) -> (start: TimeInterval, duration: TimeInterval)? {
        guard let first = words.first(where: { $0.letters.overlaps(range) }),
              let last = words.last(where: { $0.letters.overlaps(range) }),
              first.letters.lowerBound >= range.lowerBound, last.letters.upperBound <= range.upperBound,
              first.start < last.end else { return nil }
        return (first.start, last.end - first.start)
    }
}

enum CaptionText {
    private static let sentenceSeparators = CharacterSet.punctuationCharacters.union(.newlines)

    static func sentences(in text: String) -> [String] {
        guard !text.isEmpty else { return [] }
        // 连续出字且尚无标点或换行时，无需每次都分句和拼回全文。
        guard text.unicodeScalars.contains(where: sentenceSeparators.contains) else { return [text] }
        let tokenizer = NLTokenizer(unit: .sentence)
        tokenizer.string = text
        let parts = tokenizer.tokens(for: text.startIndex..<text.endIndex)
            .map { text[$0].trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !parts.isEmpty,
              parts.joined().filter({ !$0.isWhitespace }) == text.filter({ !$0.isWhitespace }) else { return [text] }
        return parts
    }

    static func join(_ fragments: [String]) -> String {
        var text = ""
        for fragment in fragments where !fragment.isEmpty {
            if let previous = text.last, let next = fragment.first,
               previous.isASCII, next.isASCII, !previous.isWhitespace,
               next.isLetter || next.isNumber {
                text.append(" ")
            }
            text.append(fragment)
        }
        return text
    }
}

/// 移出预览队列时保留最后一帧，不把旧行的原文先清成空串。
@Observable
final class CaptionDraft {
    private(set) var text: String
    var awaitingSegmentation = false
    let appearedAt = ContinuousClock().now

    init(_ text: String) { self.text = text }

    func update(_ text: String) {
        if self.text != text { self.text = text }
    }
}

/// 只有分句数量变化才更新列表结构。普通出字只通知对应草稿。
@Observable
final class LivePreviewState {
    private(set) var text = ""
    private(set) var drafts: [CaptionDraft] = []

    func update(_ text: String, awaitingSegmentation: Bool) {
        if self.text != text {
            self.text = text
            let parts = CaptionText.sentences(in: text)
            if drafts.count > parts.count { drafts.removeLast(drafts.count - parts.count) }
            for (index, part) in parts.enumerated() {
                if index < drafts.count {
                    drafts[index].update(part)
                } else {
                    drafts.append(CaptionDraft(part))
                }
            }
        }
        if let last = drafts.last, last.awaitingSegmentation != awaitingSegmentation {
            last.awaitingSegmentation = awaitingSegmentation
        }
    }
}
