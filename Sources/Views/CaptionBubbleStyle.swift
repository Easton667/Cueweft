import SwiftUI
import UIKit

extension View {
    /// 实时字幕和历史记录使用相同的气泡底色与描边。
    func captionBubbleStyle() -> some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        return background {
            shape.fill(Color(.secondarySystemBackground))
                .overlay(shape.strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.8))
        }
    }

    /// 相邻字幕沿用同一说话人时只留基础间距，换人后才显示名称。
    func captionRow(
        speaker: CaptionSpeaker?,
        name: String?,
        after previousSpeaker: CaptionSpeaker?,
        hasPrevious: Bool
    ) -> some View {
        let isContinuation = CaptionSpeakerStyle.continuesTurn(speaker, after: previousSpeaker)
        let gap: CGFloat
        if isContinuation {
            gap = 5
        } else {
            gap = speaker == nil ? 10 : 16
        }

        return VStack(alignment: .leading, spacing: 5) {
            if !isContinuation, let speaker {
                let displayName = CaptionSpeakerStyle.displayName(
                    for: speaker, inferredName: name, after: previousSpeaker
                )
                Text(displayName)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityLabel(Text(speaker.describedName(displayName)))
            }
            self
        }
        .padding(.top, hasPrevious ? gap : 0)
        .padding(.horizontal, 12)
    }

    /// 用内容高度绘制竖线，避免竖线改变字幕的行高。
    func captionAccentLine(_ color: Color, isVisible: Bool = true) -> some View {
        padding(.leading, isVisible ? 11 : 0)
            .overlay(alignment: .leading) {
                if isVisible {
                    Capsule()
                        .fill(color)
                        .frame(width: 3)
                        .padding(.vertical, 2)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
    }
}
