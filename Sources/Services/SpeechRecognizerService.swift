import AVFoundation
import CoreMedia
import Foundation
import Speech

/// 基于 iOS 26 SpeechAnalyzer + SpeechTranscriber 的实时语音识别实现。
/// 由系统返回最终文本，连续讲话时按词的时间戳请求提前定稿。
@MainActor
final class SpeechRecognizerService: SpeechRecognizing {

    var locale: Locale = Locale(identifier: "zh-Hans")

    var onFinalSegment: ((_ text: String, _ startTime: TimeInterval, _ duration: TimeInterval) -> Void)?
    var onPartialUpdate: ((_ text: String) -> Void)?
    var onAnalysisBuffer: (@Sendable (AVAudioPCMBuffer, TimeInterval) -> Void)?
    var onMicrophoneBuffer: ((AVAudioPCMBuffer) -> Void)?
    var onError: ((_ message: String) -> Void)?

    private let audioEngine = AVAudioEngine()
    private var analyzer: SpeechAnalyzer?
    private var inputContinuation: AsyncStream<AnalyzerInput>.Continuation?
    private var resultsTask: Task<Void, Never>?
    private var analyzerFormat: AVAudioFormat?
    /// 外部音频重采样放到后台串行队列，避免每个音频包占用主线程
    private let externalAudioQueue = DispatchQueue(label: "com.example.cueweft.external.audio", qos: .userInitiated)
    private static let audioBufferLimit = 200
    private let pendingConversion = DispatchSemaphore(value: SpeechRecognizerService.audioBufferLimit)
    private var externalConverterBox = ExternalAudioConverter()

    private var generation = 0
    private var hasMicrophoneAudioSession = false
    private var isTapInstalled = false
    private var isRunning = false
    private var isExternalAudio = false
    /// 首帧音频可能早于识别会话就绪到达：先缓存，启动后立即补喂，避免开头整段丢失
    private var externalAudioBacklog = AudioBacklog<(buffer: AVAudioPCMBuffer, receivedAt: Date)>(
        capacity: SpeechRecognizerService.audioBufferLimit
    )
    private var sessionStartDate = Date()
    private var analysisTimeOffset: TimeInterval = 0
    private var preview = SpeechPreviewBuffer()
    private let boundaryFinalizer = SpeechBoundaryFinalizer()
    private var lastSegmentEnd: TimeInterval = 0

    // MARK: - 生命周期（麦克风）

    func start() async {
        tearDown()
        let generation = self.generation
        let granted = await AVAudioApplication.requestRecordPermission()
        guard isCurrent(generation) else { return }
        guard granted else {
            onError?("未获得麦克风权限，请到系统设置中授权。")
            return
        }

        do {
            try await startAnalysis(generation: generation)
        } catch {
            failStartup(error, generation: generation)
            return
        }
        guard isCurrent(generation) else { return }

        hasMicrophoneAudioSession = true
        do {
            try await AppAudioSession.activateMicrophone()
        } catch {
            guard isCurrent(generation) else { return }
            finishAnalysisWithError("音频会话启动失败：\(error.localizedDescription)")
            return
        }
        guard isCurrent(generation) else { return }

        // 校验麦克风输入格式（采样率或通道为 0 时 installTap 会崩溃）
        let inputNode = audioEngine.inputNode
        var format = inputNode.outputFormat(forBus: 0)
        if format.sampleRate <= 0 || format.channelCount == 0 {
            format = inputNode.inputFormat(forBus: 0)
        }
        guard format.sampleRate > 0, format.channelCount > 0 else {
            onError?("未检测到可用的麦克风输入，请检查麦克风或蓝牙耳机连接后重试。")
            tearDown()
            return
        }

        let targetFormat = analyzerFormat ?? format
        guard let converter = AVAudioConverter(from: format, to: targetFormat) else {
            onError?("无法创建音频转换器，请重试。")
            tearDown()
            return
        }
        let continuation = inputContinuation

        // 安装音频 Tap：转换成识别引擎需要的格式后喂入 AnalyzerInput
        if isTapInstalled {
            inputNode.removeTap(onBus: 0)
            isTapInstalled = false
        }
        let micHandler = onMicrophoneBuffer
        let monitor = onAnalysisBuffer
        // 按输入采样率请求约 40 ms 的音频块，系统可按硬件调整实际回调大小。
        let tapFrames = AVAudioFrameCount(min(4096, max(512, format.sampleRate * 0.04)))
        inputNode.installTap(onBus: 0, bufferSize: tapFrames, format: format) { buffer, _ in
            guard let converted = convertSpeechPCM(buffer, using: converter, to: targetFormat) else { return }
            continuation?.yield(AnalyzerInput(buffer: converted))
            monitor?(converted, 0)
            micHandler?(converted)
        }
        isTapInstalled = true

        audioEngine.prepare()
        do {
            try audioEngine.start()
        } catch {
            onError?("音频引擎启动失败：\(error.localizedDescription)")
            tearDown()
            return
        }
    }

    func stop() {
        commitRemainingPreview()
        resetEngine(deactivateAudioSession: true)
    }

    func discardPreview() {
        preview.discardPreview()
        externalAudioBacklog.removeAll()
    }

    private func commitRemainingPreview() {
        guard isRunning else { return }
        let remaining = preview.fragments
        preview = SpeechPreviewBuffer()
        for fragment in remaining {
            submitSegment(fragment.text, audioRange: fragment.range)
        }
    }

    // MARK: - 系统共享音频

    func startExternalAudio(sessionStartedAt: Date) async {
        stopExternalAudio(preserveBufferedAudio: true)
        let generation = self.generation
        do {
            try await startAnalysis(generation: generation)
        } catch {
            failStartup(error, generation: generation)
            return
        }
        guard isCurrent(generation) else { return }
        sessionStartDate = sessionStartedAt
        let firstAudioAt = externalAudioBacklog.first?.receivedAt ?? Date()
        analysisTimeOffset = max(0, firstAudioAt.timeIntervalSince(sessionStartedAt))
        lastSegmentEnd = analysisTimeOffset
        flushExternalAudioBacklog()
    }

    private func isCurrent(_ generation: Int) -> Bool {
        self.generation == generation && !Task.isCancelled
    }

    private func failStartup(_ error: Error, generation: Int) {
        guard isCurrent(generation) else { return }
        let message = (error as? StartupError)?.errorDescription
            ?? "语音识别启动失败：\(error.localizedDescription)"
        finishAnalysisWithError(message)
    }

    private func finishAnalysisWithError(_ message: String) {
        commitRemainingPreview()
        if isExternalAudio {
            stopExternalAudio(preserveBufferedAudio: true)
        } else {
            tearDown()
        }
        onError?(message)
    }

    /// 系统共享音频模式只释放识别资源，不关闭 App 的音频会话：
    /// 广播期间主 App 在后台，保活播放器仍需要这个会话来避免被系统挂起。
    private func stopExternalAudio(preserveBufferedAudio: Bool = false) {
        resetEngine(
            deactivateAudioSession: false,
            preserveBufferedAudio: preserveBufferedAudio
        )
    }

    var isExternalAudioRunning: Bool { isRunning && isExternalAudio }

    func appendExternalBuffer(_ buffer: AVAudioPCMBuffer) {
        guard isExternalAudioRunning, let continuation = inputContinuation, let targetFormat = analyzerFormat else {
            externalAudioBacklog.append((buffer, Date()))
            return
        }

        // 重采样在后台串行队列完成，保持音频顺序且不阻塞主线程
        guard pendingConversion.wait(timeout: .now()) == .success else { return }
        let converterBox = externalConverterBox
        let monitor = onAnalysisBuffer
        let offset = analysisTimeOffset
        externalAudioQueue.async { [pendingConversion] in
            defer { pendingConversion.signal() }
            autoreleasepool {
                guard let converted = converterBox.convert(buffer, to: targetFormat) else { return }
                continuation.yield(AnalyzerInput(buffer: converted))
                monitor?(converted, offset)
            }
        }
    }

    private func flushExternalAudioBacklog() {
        guard isExternalAudioRunning, inputContinuation != nil, analyzerFormat != nil else { return }
        while let packet = externalAudioBacklog.popFirst() {
            appendExternalBuffer(packet.buffer)
        }
    }

    // MARK: - 引擎准备

    private enum StartupError: LocalizedError {
        case unsupportedDevice
        case unsupportedLocale(String)
        case missingAudioFormat
        case modelInstallation(Error)

        var errorDescription: String? {
            switch self {
            case .unsupportedDevice:
                return "当前设备不支持新一代本机识别。"
            case .unsupportedLocale(let identifier):
                return "当前引擎暂不支持所选语言（\(identifier)）。"
            case .missingAudioFormat:
                return "语音识别无法取得可用的音频格式。"
            case .modelInstallation(let error):
                return "语音模型安装失败：\(error.localizedDescription)"
            }
        }
    }

    /// 准备期间只使用局部变量。取消或超时的启动不能覆盖新会话的格式或输入流。
    private func startAnalysis(generation: Int) async throws {
        #if CUEWEFT_DIAGNOSTICS
        CaptionTimings.beginAnalysis()
        #endif
        guard SpeechTranscriber.isAvailable else { throw StartupError.unsupportedDevice }
        let requestedLocale = locale
        let supportedLocale = await SpeechTranscriber.supportedLocale(equivalentTo: requestedLocale)
        guard isCurrent(generation) else { return }
        guard let supportedLocale else { throw StartupError.unsupportedLocale(requestedLocale.identifier) }

        // volatile + fast：优先保证边说边出字，避免结果攒到一段结束才刷新
        let transcriber = SpeechTranscriber(
            locale: supportedLocale,
            transcriptionOptions: [],
            reportingOptions: [.volatileResults, .fastResults],
            attributeOptions: [.audioTimeRange]
        )
        try await installModelIfNeeded(for: supportedLocale, transcriber: transcriber)
        guard isCurrent(generation) else { return }
        let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber])
        guard isCurrent(generation) else { return }
        guard let format else { throw StartupError.missingAudioFormat }

        let analyzer = SpeechAnalyzer(modules: [transcriber])
        self.analyzer = analyzer
        try? await analyzer.prepareToAnalyze(in: format)
        guard isCurrent(generation) else { return }

        // 识别器落后时保留近期音频，避免待分析的 PCM 持续积压。
        let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream(
            bufferingPolicy: .bufferingNewest(Self.audioBufferLimit)
        )
        analyzerFormat = format
        inputContinuation = continuation
        sessionStartDate = Date()
        analysisTimeOffset = 0
        lastSegmentEnd = 0
        startResultsLoop(with: transcriber, generation: generation)
        try await analyzer.start(inputSequence: stream)
        guard isCurrent(generation) else { return }
        isRunning = true
        #if CUEWEFT_DIAGNOSTICS
        CaptionTimings.analyzerReady()
        #endif
    }

    private func installModelIfNeeded(for locale: Locale, transcriber: SpeechTranscriber) async throws {
        let installed = await SpeechTranscriber.installedLocales
        let isInstalled = installed.contains { $0.identifier(.bcp47) == locale.identifier(.bcp47) }
        guard !isInstalled else { return }
        do {
            try Task.checkCancellation()
            if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                try Task.checkCancellation()
                try await request.downloadAndInstall()
            }
        } catch {
            throw StartupError.modelInstallation(error)
        }
    }

    private func startResultsLoop(with transcriber: SpeechTranscriber, generation: Int) {
        // 在主 actor 外消费结果，避免实时字幕被攒到一整段处理完才刷新。
        resultsTask = Task.detached { [weak self] in
            do {
                for try await result in transcriber.results {
                    guard !Task.isCancelled else { return }
                    await self?.receiveResult(result, generation: generation)
                }
            } catch {
                await self?.handleResultsEnded(generation: generation, message: "识别中断：\(error.localizedDescription)")
                return
            }
            await self?.handleResultsEnded(generation: generation, message: "语音识别意外结束。")
        }
    }

    private func receiveResult(_ result: SpeechTranscriber.Result, generation: Int) {
        guard isCurrent(generation), isRunning else { return }
        let ready = preview.apply(
            result.text, range: result.range, finalizedTo: result.resultsFinalizationTime, isFinal: result.isFinal
        )
        #if CUEWEFT_DIAGNOSTICS
        if !ready.isEmpty || !preview.fragments.isEmpty { CaptionTimings.receivedText() }
        #endif
        for fragment in ready {
            submitSegment(fragment.text, audioRange: fragment.range)
        }
        onPartialUpdate?(CaptionText.join(preview.fragments.map(\.text)))
        if !result.isFinal, let analyzer {
            boundaryFinalizer.requestIfNeeded(for: preview, analyzer: analyzer)
        }
    }

    private func handleResultsEnded(generation: Int, message: String) {
        guard isCurrent(generation) else { return }
        finishAnalysisWithError(message)
    }

    // MARK: - 收尾

    private func tearDown() {
        resetEngine(deactivateAudioSession: true)
    }

    /// 统一释放识别会话资源，避免停止 / 收尾 / 外部音频三条路径各写一遍
    private func resetEngine(
        deactivateAudioSession: Bool,
        preserveBufferedAudio: Bool = false
    ) {
        generation += 1
        isRunning = false
        isExternalAudio = preserveBufferedAudio
        externalConverterBox = ExternalAudioConverter()
        if !preserveBufferedAudio {
            externalAudioBacklog.removeAll()
        }
        preview = SpeechPreviewBuffer()
        boundaryFinalizer.reset()

        inputContinuation?.finish()
        inputContinuation = nil
        resultsTask?.cancel()
        resultsTask = nil

        if audioEngine.isRunning {
            audioEngine.stop()
        }
        if isTapInstalled {
            audioEngine.inputNode.removeTap(onBus: 0)
            isTapInstalled = false
        }

        if let analyzer {
            // 尾句已经提交，结果流已取消，可以直接释放未消费的音频。
            Task { await analyzer.cancelAndFinishNow() }
        }
        analyzer = nil
        analyzerFormat = nil
        if deactivateAudioSession, hasMicrophoneAudioSession {
            hasMicrophoneAudioSession = false
            AppAudioSession.deactivate()
        }
    }

    /// 段落落库：优先使用识别结果携带的音频时间，缺失时沿用上一段结束时间
    private func submitSegment(_ text: String, audioRange: CMTimeRange?) {
        let now = max(lastSegmentEnd, Date().timeIntervalSince(sessionStartDate))
        let seconds = audioRange.map { CMTimeGetSeconds($0.start) }
        let elapsed = seconds.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        let start = max(lastSegmentEnd, min(elapsed.map { $0 + analysisTimeOffset } ?? lastSegmentEnd, now))
        let audioDuration = audioRange.map { CMTimeGetSeconds($0.duration) }
        let duration = audioDuration.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? 0
        lastSegmentEnd = min(now, start + duration)
        onFinalSegment?(text, start, duration)
    }
}
