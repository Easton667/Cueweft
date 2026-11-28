import SwiftUI

enum CaptionSpeakerStyle {
    static func lineColor(for speaker: CaptionSpeaker?) -> Color {
        usesPinkAccent(speaker) ? .pink : .accentColor
    }

    static func continuesTurn(_ speaker: CaptionSpeaker?, after previous: CaptionSpeaker?) -> Bool {
        guard let speaker, let previous, speaker.number == previous.number else { return false }
        return usesPinkAccent(speaker) == usesPinkAccent(previous)
    }

    /// 同一个临时编号出现相互冲突的声别时，只显示编号，避免沿用上一个人的名字。
    static func displayName(for speaker: CaptionSpeaker, inferredName: String?, after previous: CaptionSpeaker?) -> String {
        if let previous, previous.number == speaker.number,
           previous.gender != .unknown, speaker.gender != .unknown, previous.gender != speaker.gender {
            return speaker.fallbackName
        }
        return inferredName ?? speaker.fallbackName
    }

    private static func usesPinkAccent(_ speaker: CaptionSpeaker?) -> Bool {
        speaker?.gender == .female
    }
}
