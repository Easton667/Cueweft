import SwiftUI
import UIKit

/// 实时字幕主界面：顶部大字幕 + 分段记录 + 悬浮控制栏（麦克风 / 系统共享音频）
/// 具体 UI 与交互按职责拆分在同目录的 +Header / +Transcript / +Controls 扩展中。
struct LiveCaptionsView: View {

    @EnvironmentObject var viewModel: LiveSessionViewModel
    @EnvironmentObject var settings: SettingsStore
    @EnvironmentObject var aiService: AIService
    @EnvironmentObject var speakerDiarization: SpeakerDiarizationService
    /// 横屏兜底判断：部分情况下窗口尺寸更新滞后，紧凑高度也视为横屏
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    let broadcastExtensionID = "com.example.sublingo.broadcast"
    let bottomAnchorID = "transcript-bottom"

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State var captionReveal = LiveCaptionReveal()
    @State var scrollLock: CaptionScrollLock = .off
    @State var isTranscriptUserScrolling = false
    @State var isScrollLockHandleVisible = false
    @State var scrollLockHideTask: Task<Void, Never>?
    @State var lockTimeAdjustment: ScrollLockAdjustment?
    @GestureState var isLockHandlePressed = false
    @AppStorage("autoScrollResumeSeconds") var autoScrollResumeSeconds: Double = 0
    /// 系统共享面板正在唤起：给出即时反馈并避免重复点击排队
    @State var isSystemPanelRequesting = false
    @State var systemPanelRequestTask: Task<Void, Never>?
    /// 单词释义弹窗
    @State var wordLookupRequest: WordLookupRequest?

    var body: some View {
        GeometryReader { proxy in
            let isLandscape = proxy.size.width > proxy.size.height || verticalSizeClass == .compact
            // iPad 窗口化 / 台前调度下的窗口控制按钮会占用左上角，
            // 用系统给的容器圆角内边距把顶栏内容整体右移避让
            let windowControlsInset = proxy.containerCornerInsets.topLeading.width
            transcriptColumn(isLandscape: isLandscape, windowControlsInset: windowControlsInset)
            .frame(maxWidth: isLandscape ? .infinity : 900, maxHeight: .infinity)
            .background(Color(.systemBackground).ignoresSafeArea())
            .onAppear {
                captionReveal.showImmediately(viewModel.liveDisplayText)
            }
            .onChange(of: viewModel.liveDisplayText) { _, value in
                if reduceMotion {
                    captionReveal.showImmediately(value)
                } else {
                    captionReveal.update(value, at: ContinuousClock().now)
                }
            }
            .onChange(of: reduceMotion) { _, enabled in
                if enabled { captionReveal.finish() }
            }
            .task(id: captionReveal.deadline) {
                guard let deadline = captionReveal.deadline else { return }
                let remaining = ContinuousClock().now.duration(to: deadline)
                if remaining > .zero { try? await Task.sleep(for: remaining) }
                guard !Task.isCancelled, captionReveal.deadline == deadline else { return }
                captionReveal.finish()
            }
            .onChange(of: settings.keepScreenOnWhileRecognizing) { _, _ in
                viewModel.refreshIdleTimer()
            }
            .onChange(of: settings.pipOriginalFontScale) { _, _ in
                viewModel.refreshPictureInPicture()
            }
            .onChange(of: settings.pipTranslatedFontScale) { _, _ in
                viewModel.refreshPictureInPicture()
            }
            .onDisappear {
                captionReveal.finish()
                resetScrollLockPresentation()
            }
            .sheet(item: $wordLookupRequest) { request in
                WordLookupCard(request: request)
                    .presentationDetents([.height(300), .medium])
                    .presentationDragIndicator(.visible)
                    .presentationCornerRadius(28)
            }
        }
    }

    /// 顶栏和底部控制区都使用系统安全区栏，让滚动边缘效果覆盖按钮所在区域。
    private func transcriptColumn(isLandscape: Bool, windowControlsInset: CGFloat) -> some View {
        segmentList(isLandscape: isLandscape)
            .safeAreaBar(edge: .top, spacing: 0) {
                header(isLandscape: isLandscape, windowControlsInset: windowControlsInset)
            }
            .safeAreaBar(edge: .bottom, spacing: 0) {
                floatingControls
                    .padding(.trailing, isLandscape ? 16 : 20)
                    .padding(.bottom, isLandscape ? 12 : 16)
                    .frame(maxWidth: .infinity, minHeight: isLandscape ? 76 : 96, alignment: .bottomTrailing)
            }
    }
}
