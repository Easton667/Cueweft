import Foundation

/// 识别和翻译共用同一份会话配置，避免切换设置影响已经开始的识别。
enum ChineseSpeechMode: String, CaseIterable {
    case original
    case reverse
    case disabled

    var title: String {
        switch self {
        case .original: return "仅显示中文原文"
        case .reverse: return "中文反译成英文"
        case .disabled: return "仅识别英语"
        }
    }
}

struct CaptionLanguagePolicy: Equatable {
    let source: String
    let target: String
    let mode: ChineseSpeechMode

    init(source: String, target: String, mode: ChineseSpeechMode) {
        self.source = source
        self.target = target
        self.mode = source.hasPrefix("en-") && target.hasPrefix("zh-") ? mode : .disabled
    }

    var additionalLocale: Locale? {
        mode == .disabled ? nil : Locale(identifier: target)
    }

    /// 中文识别器也可能返回纯英文。按实际文字选择方向，保留中文句中的英文名和数字。
    func isChinese(_ text: String) -> Bool {
        mode != .disabled && Self.containsHan(text)
    }

    static func containsHan(_ text: String) -> Bool {
        text.unicodeScalars.contains {
            switch $0.value {
            case 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0x20000...0x323AF: return true
            default: return false
            }
        }
    }

    /// 只重新拆分被分段模型合在一起的异语句子，保留中文句内的产品名和缩写。
    func separateLanguages(in text: String) -> [String] {
        guard isChinese(text), text.contains(where: { $0.isASCII && $0.isLetter }) else { return [text] }
        let sentences = CaptionText.sentences(in: text)
        guard sentences.contains(where: { !isChinese($0) }) else { return [text] }
        return sentences
    }

    func direction(for text: String) -> (source: String, target: String)? {
        guard isChinese(text) else { return (source, target) }
        return mode == .reverse ? (target, source) : nil
    }
}
