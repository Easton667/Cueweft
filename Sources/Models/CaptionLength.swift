import Foundation

enum CaptionLength {
    /// 优先在靠近上限的标点或空格处切开，连续无分隔符时也限制气泡长度。
    static func split(_ text: String, limit: Int) -> [String] {
        var remaining = text[...]
        var segments: [String] = []
        while let windowEnd = remaining.index(remaining.startIndex, offsetBy: limit, limitedBy: remaining.endIndex),
              windowEnd < remaining.endIndex {
            let windowStart = remaining.index(remaining.startIndex, offsetBy: limit / 2)
            let boundaries = windowStart..<windowEnd
            let punctuation = remaining[boundaries].lastIndex { "，、；：,;:。！？!?".contains($0) }
            let space = remaining[boundaries].lastIndex(where: \.isWhitespace)
            let cut = (punctuation ?? space).map { remaining.index(after: $0) } ?? windowEnd
            let piece = remaining[..<cut].trimmingCharacters(in: .whitespacesAndNewlines)
            if !piece.isEmpty { segments.append(piece) }
            remaining = remaining[cut...]
        }
        let tail = remaining.trimmingCharacters(in: .whitespacesAndNewlines)
        if !tail.isEmpty { segments.append(tail) }
        return segments
    }

    static func previewTail(_ text: String, limit: Int) -> String {
        guard text.count > limit else { return text }
        let tail = text.suffix(limit)
        if let firstSpace = tail.prefix(limit / 5).firstIndex(where: \.isWhitespace) {
            return tail[tail.index(after: firstSpace)...].trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return String(tail)
    }
}
