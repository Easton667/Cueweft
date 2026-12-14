import Foundation
import NaturalLanguage

enum CaptionText {
    static func sentences(in text: String) -> [String] {
        guard !text.isEmpty else { return [] }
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

    init(text: String = "") {
        self.text = text
        self.sentences = CaptionText.sentences(in: text)
    }
}
