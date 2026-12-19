import Combine
import Foundation
import NaturalLanguage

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

struct CaptionPreview {
    let text: String
    let sentences: [String]
    var awaitingSegmentation: Bool

    init(text: String = "", awaitingSegmentation: Bool = false) {
        self.awaitingSegmentation = awaitingSegmentation
        self.text = text
        self.sentences = CaptionText.sentences(in: text)
    }
}

@MainActor
final class LivePreviewState: ObservableObject {
    @Published private(set) var content = CaptionPreview()

    func update(_ text: String, awaitingSegmentation: Bool) {
        if content.text != text {
            content = CaptionPreview(text: text, awaitingSegmentation: awaitingSegmentation)
        } else if content.awaitingSegmentation != awaitingSegmentation {
            content.awaitingSegmentation = awaitingSegmentation
        }
    }
}
