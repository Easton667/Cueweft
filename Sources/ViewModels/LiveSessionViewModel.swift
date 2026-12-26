import Foundation
import SwiftUI
import UIKit

/// 编排一次实时字幕会话：语音识别 → 追加片段 → 异步翻译回填 → 字幕浮窗同步 → 结束保存。
/// 支持两种音频来源：麦克风直录 / 系统共享音频（ReplayKit 广播扩展）。
@MainActor
final class LiveSessionViewModel: ObservableObject {

    enum SessionState: Equatable {
        case idle
        case listening
        case ended
    }

    // MARK: - 对外状态

    @Published var state: SessionState = .idle {
        didSet {
            guard state != oldValue else { return }
            refreshIdleTimer()
        }
    }
    @Published var segments: [LiveCaptionSegment] = []
    @Published private(set) var captionListID = UUID()
    func clearCaptionRows() {
        segments.removeAll()
        captionListID = UUID()
    }

    @Published private(set) var translationRevision = 0
    var translationTasks: [UUID: Task<Void, Never>] = [:]
    let preview = LivePreviewState()
    var hasLivePreview: Bool { !preview.drafts.isEmpty }
    var livePartialText = "" {
        didSet { if oldValue != livePartialText { refreshPreviewText() } }
    }
    var pendingText = "" {
        didSet { if oldValue != pendingText { refreshPreviewText() } }
    }
    @Published var errorMessage: String?
    /// 中性提示（例如已停止识别但系统共享仍在录制）
    @Published var infoMessage: String?
    @Published var languageNotice: String?

    var liveDisplayText: String { preview.text }

    private func refreshPreviewText() {
        let text = CaptionText.join([pendingText, livePartialText])
        preview.update(text, awaitingSegmentation: !pendingText.isEmpty)
    }

    /// 实时气泡占位文案：区分暂停、等待共享音频与正常聆听，便于确认通道是否接上
    var livePlaceholderText: String {
        if isRecognitionPaused {
            return "已暂停识别，录屏仍在继续"
        }
        if audioSourceMode == .systemAudio {
            return systemAudioInputStage.placeholder
        }
        return "正在聆听…"
    }
    /// 灵动岛字幕是否已开启（由用户手动触发或按设置自动开启）
    @Published var isLiveActivityActive = false
    /// 系统音频的占位提示只在输入状态变化时刷新。
    @Published private(set) var systemAudioInputStage = SystemAudioInputStage.waitingForBroadcast

    var isWaitingForBroadcast: Bool {
        systemAudioInputStage == .waitingForBroadcast && !systemAudio.dismissedByUser
    }

    func updateSystemAudioInputStage(_ stage: SystemAudioInputStage) {
        guard stage != systemAudioInputStage else { return }
        systemAudioInputStage = stage
    }
    /// 系统音频识别是否已暂停（录屏广播保持不断开，只是不再喂入识别）
    @Published var isRecognitionPaused = false
    /// 画中画字幕是否已激活
    @Published var isPictureInPictureActive = false


    // MARK: - 依赖

    let speechRecognizer: any SpeechRecognizing
    let translationService: any TextTranslating
    let reverseTranslationService = TranslationService()
    @Published private(set) var reverseTranslationRevision = 0
    let settings: SettingsStore
    let transcriptStore: TranscriptStore
    let liveActivity: LiveActivityService
    let systemAudioServer: SystemAudioStreamServer
    let aiService: AIService
    let keepAlive = SilentAudioKeepAlive()
    let pipController = CaptionPictureInPictureController()
    /// 实验性说话人分离（设置中开启后生效）
    let speakerDiarization = SpeakerDiarizationService()
    @Published var speakerNames: [Int: String] = [:]
    var speakerNameAnalysis = SpeakerNameAnalysisState()

    // MARK: - 会话上下文

    @Published var selectedTab = 0
    @Published var continuation: TranscriptSession?
    var canContinueRecording: Bool { state != .listening && microphoneStartTask == nil }
    let turns = TurnDetection()
    var topicDetector = TopicDetector()
    var conversation = ConversationMemory()
    var sessionID = UUID()
    var sessionStart = Date()
    @Published var languagePolicy = CaptionLanguagePolicy(source: "", target: "", mode: .disabled)
    var sourceIdentifier: String { languagePolicy.source }
    var targetIdentifier: String { languagePolicy.target }
    var lastActivityPreview: ContinuousClock.Instant?
    var lastPiPPreview: ContinuousClock.Instant?
    var pipPreviewTask: Task<Void, Never>?
    /// 实时预览节流：最近一次已发布的部分识别结果与发布时间
    var latestPartialText = ""
    var lastPartialPublish: ContinuousClock.Instant?
    var partialThrottleTask: Task<Void, Never>?

    /// 广播开始时 App 在后台，画中画自动启动被推迟到回到前台
    var pendingAutoPiPStart = false
    /// 等待回到前台的自动启动轮询（scenePhase 回调可能被系统面板吞掉）
    var pendingAutoPiPTask: Task<Void, Never>?
    /// 本次录制是否已经尝试过自动开启浮窗，避免用户手动关闭后被反复拉起
    var didAttemptAutoStartVisual = false

    @Published private var microphoneStartTask: Task<Void, Never>?

    // 录制时固定语言对，尾句译文完成后才切到下一次录制的设置。
    var recordingLanguagePair: TranslationLanguagePair? {
        guard state == .listening || microphoneStartTask != nil || !translationTasks.isEmpty,
              !sourceIdentifier.isEmpty, !targetIdentifier.isEmpty else { return nil }
        return TranslationLanguagePair(
            source: Locale.Language(identifier: sourceIdentifier),
            target: Locale.Language(identifier: targetIdentifier)
        )
    }
    var systemAudio = SystemAudioState()
    private var screenCaptureObserver: NSObjectProtocol?

    // MARK: - AI 分段缓冲

    struct PendingSpeechChunk {
        let id = UUID()
        let receivedAt = ContinuousClock().now
        let text: String
        let startTime: TimeInterval
        let duration: TimeInterval
        let words: [SpeechWordTiming]
    }

    var pendingChunks: [PendingSpeechChunk] = []
    var segmentationTask: Task<Void, Never>?
    var segmentationDeadlineTask: Task<Void, Never>?
    var isSegmentingPending = false
    /// 已落库的最近几段字幕，作为 AI 分段的上下文
    var recentSegmentContext: [String] = []

    init(
        speechRecognizer: any SpeechRecognizing,
        translationService: any TextTranslating,
        settings: SettingsStore,
        transcriptStore: TranscriptStore,
        liveActivity: LiveActivityService,
        systemAudioServer: SystemAudioStreamServer,
        aiService: AIService
    ) {
        self.speechRecognizer = speechRecognizer
        self.translationService = translationService
        self.settings = settings
        self.transcriptStore = transcriptStore
        self.liveActivity = liveActivity
        self.systemAudioServer = systemAudioServer
        self.aiService = aiService
        transcriptStore.onDelete = { [weak self] deletedID in
            guard let self, self.continuation?.id == deletedID else { return }
            self.continuation = nil
            self.conversation.startTopic(at: 0)
            // 中止使用已删除会话语境的分段任务，本批仍保留。
            self.flushPendingBuffer()
        }
        pipController.onStateChange = { [weak self] active in
            self?.isPictureInPictureActive = active
        }
        // 字号在设置里可分别调节原文与译文，渲染时实时读取
        pipController.fontScaleProvider = { [weak settings] in
            (
                original: CGFloat(settings?.pipOriginalFontScale ?? 1),
                translated: CGFloat(settings?.pipTranslatedFontScale ?? 1)
            )
        }
        // 录屏状态辅助恢复监听，识别由广播扩展送来的音频启动
        screenCaptureObserver = NotificationCenter.default.addObserver(
            forName: UIScreen.capturedDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.handleScreenCaptureChange()
            }
        }
        wireCallbacks()
        if audioSourceMode == .systemAudio {
            systemAudioServer.start()
        }
    }

    deinit {
        if let screenCaptureObserver {
            NotificationCenter.default.removeObserver(screenCaptureObserver)
        }
    }


    private func wireCallbacks() {
        translationService.onSessionStalled = { [weak self] in
            self?.translationRevision &+= 1
        }
        speakerDiarization.onSpansUpdated = { [weak self] in
            self?.updateCaptionSpeakers()
        }
        reverseTranslationService.onSessionStalled = { [weak self] in
            self?.reverseTranslationRevision &+= 1
        }
        speechRecognizer.onLanguageNotice = { [weak self] message in self?.languageNotice = message }
        speechRecognizer.onPartialUpdate = { [weak self] text in
            guard let self, !self.isRecognitionPaused else { return }
            self.publishPartialText(text)
        }
        speechRecognizer.onFinalSegment = { [weak self] text, startTime, duration, words in
            self?.handleFinalSegment(text, startTime: startTime, duration: duration, words: words)
        }
        speechRecognizer.onError = { [weak self] message in
            self?.handleError(message)
        }

        systemAudioServer.onAudioBuffer = { [weak self] buffer in
            self?.receiveSystemAudio(buffer)
        }
        systemAudioServer.onBroadcastHeartbeat = { [weak self] in
            self?.handleBroadcastHeartbeat()
        }
        systemAudioServer.onStreamEnded = { [weak self] in
            self?.handleBroadcastEnded()
        }
        systemAudioServer.onStreamStalled = { [weak self] in
            self?.handleBroadcastStalled()
        }
        systemAudioServer.onReconnectTimedOut = { [weak self] in
            self?.handleBroadcastReconnectTimeout()
        }
    }

    var audioSourceMode: AudioSourceMode {
        settings.audioSourceMode
    }

    /// 识别期间按设置阻止屏幕自动熄灭；停止后立刻恢复系统自动息屏
    func refreshIdleTimer() {
        UIApplication.shared.isIdleTimerDisabled = state == .listening && settings.keepScreenOnWhileRecognizing
    }

    func setAudioSourceMode(_ mode: AudioSourceMode) {
        guard mode != audioSourceMode else { return }
        if state == .listening || microphoneStartTask != nil {
            stop()
        } else {
            stopSystemAudioRecovery()
        }
        settings.audioSourceMode = mode
        settings.objectWillChange.send()
        systemAudio.isForeground = UIApplication.shared.applicationState == .active
        updateBroadcastMonitor()
        if mode == .systemAudio {
            systemAudioServer.start()
        } else {
            systemAudioServer.stop()
        }
    }

    func toggleMicrophone() {
        guard audioSourceMode == .microphone else { return }
        if state == .listening {
            stop()
            return
        }
        guard microphoneStartTask == nil else { return }
        microphoneStartTask = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            await self.startMicrophone()
            guard !Task.isCancelled else { return }
            self.microphoneStartTask = nil
        }
    }

    // MARK: - 麦克风模式

    private func connectMicrophoneSpeakerInput() {
        guard settings.speakerDiarizationExperiment else {
            speechRecognizer.onMicrophoneBuffer = nil
            return
        }
        let recordingID = sessionID
        let pendingMicSamples = DispatchSemaphore(value: 48)
        speechRecognizer.onMicrophoneBuffer = { [weak self] buffer in
            guard pendingMicSamples.wait(timeout: .now()) == .success else { return }
            Task { @MainActor [weak self] in
                defer { pendingMicSamples.signal() }
                guard let self, self.sessionID == recordingID, self.state == .listening else { return }
                self.speakerDiarization.append(buffer)
            }
        }
    }

    private func startMicrophone() async {
        guard state != .listening else { return }
        errorMessage = nil
        resetForNewRecording()

        connectMicrophoneSpeakerInput()
        await speechRecognizer.start()
        guard !Task.isCancelled, audioSourceMode == .microphone else { return }

        if errorMessage == nil {
            state = .listening
            startSpeakerDiarizationIfNeeded()
            autoStartVisualIfNeeded()
        }
    }

    func stop() {
        guard state == .listening || microphoneStartTask != nil else { return }
        microphoneStartTask?.cancel()
        microphoneStartTask = nil
        isRecognitionPaused = false
        stopSystemAudioRecovery()
        speechRecognizer.stop()
        // 结束前先保存尚未经过 AI 分段的内容。
        flushPendingBuffer()
        stopTurnAnalysis()
        resetPartialPreview()
        teardownOutputs()
        state = .ended
        updateBroadcastMonitor()
        archiveCurrentSession()
        finishSpeakerNameAnalysis()
    }

    func dismissError() {
        errorMessage = nil
    }

    func resetForNewRecording() {
        resetSpeakerNameAnalysis()
        speakerDiarization.stop()
        isRecognitionPaused = false
        resetExternalRecognitionRetry()
        resetAutomaticVisuals()
        clearCaptionRows()
        // 已归档的尾句仍可异步回填。这里只解除对上一场任务的跟踪。
        translationTasks.removeAll()
        resetPartialPreview()
        resetPendingBuffer()
        startNewSessionContext()
    }

    private func handleError(_ message: String) {
        if state == .listening, audioSourceMode == .systemAudio {
            handleExternalRecognitionError(message)
            return
        }
        errorMessage = message
        if state == .listening {
            stop()
        } else {
            state = .ended
            stopTurnAnalysis()
            teardownOutputs()
        }
    }
}
