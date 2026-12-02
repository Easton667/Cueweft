import ActivityKit
import SwiftUI
import WidgetKit

/// Widget 扩展入口：提供实时字幕的锁屏 / 灵动岛界面
@main
struct LiveSubtitleWidgetBundle: WidgetBundle {
    var body: some Widget {
        LiveCaptionLiveActivity()
    }
}

struct LiveCaptionLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: LiveCaptionAttributes.self) { context in
            LockScreenCaptionView(state: context.state)
                .activityBackgroundTint(Color.black.opacity(0.55))
                .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    ActivityWaveform(size: 22)
                }
                DynamicIslandExpandedRegion(.center) {
                    // 灵动岛不展示说话内容，只显示状态与语言对
                    VStack(alignment: .leading, spacing: 2) {
                        Text("正在聆听…")
                            .font(.caption.weight(.medium))
                        Text(context.state.languagePair)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            } compactLeading: {
                ActivityWaveform(size: 16)
            } compactTrailing: {
                // 右侧留空，紧凑态只显示左侧字幕图标
                EmptyView()
            } minimal: {
                ActivityWaveform(size: 16)
            }
            .keylineTint(.cyan)
        }
    }
}

/// 紧凑态保持清晰的单色波形，展开时沿用相同轮廓。
private struct ActivityWaveform: View {
    let size: CGFloat

    var body: some View {
        Image(systemName: "waveform")
            .symbolRenderingMode(.monochrome)
            .font(.system(size: size, weight: .semibold, design: .rounded))
            .foregroundStyle(.cyan)
            .accessibilityLabel("实时字幕")
    }
}

/// 锁屏卡片视图
private struct LockScreenCaptionView: View {
    let state: LiveCaptionAttributes.ContentState

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                ActivityWaveform(size: 17)
                Text(state.languagePair)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
                Text("实时字幕")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
            }
            Text(state.originalText)
                .font(.subheadline)
                .lineLimit(3)
            if let translated = state.translatedText {
                Text(translated)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
    }
}