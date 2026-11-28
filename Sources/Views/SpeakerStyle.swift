import SwiftUI

enum CaptionSpeakerStyle {
    static func lineColor(for speaker: CaptionSpeaker?) -> Color {
        speaker?.gender == .female ? .pink : .accentColor
    }
}
