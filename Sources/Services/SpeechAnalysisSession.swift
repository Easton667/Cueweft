import AVFoundation
import CoreMedia
import Speech

/// 麦克风和共享音频都只采集、重采样一次。两路分析器按相同采样位置接收音频。
final class SpeechInput: @unchecked Sendable {
    typealias Sink = AsyncStream<AnalyzerInput>.Continuation
    private let primary: Sink
    private let lock = NSLock()
    private var secondary: Sink?
    private var frames: Int64 = 0
    private let rate: CMTimeScale

    init(primary: Sink, format: AVAudioFormat) {
        self.primary = primary
        rate = CMTimeScale(format.sampleRate.rounded())
    }

    func attach(_ sink: Sink?) {
        let previous = lock.withLock {
            let old = secondary
            secondary = sink
            return old
        }
        previous?.finish()
    }

    func submit(_ buffer: AVAudioPCMBuffer) {
        let (time, other) = lock.withLock {
            let start = CMTime(value: frames, timescale: rate)
            frames += Int64(buffer.frameLength)
            return (start, secondary)
        }
        primary.yield(AnalyzerInput(buffer: buffer, bufferStartTime: time))
        other?.yield(AnalyzerInput(buffer: buffer, bufferStartTime: time))
    }

    func finish() {
        attach(nil)
        primary.finish()
    }
}

/// 管理一次识别的语言模型、结果流和生命周期。辅助语言不可用时保持主识别器运行。
@MainActor
final class SpeechAnalysisSession {
    typealias Fragment = SpeechPreviewBuffer.Fragment
    private var primary: SpeechAnalyzer?
    private var chinese: SpeechAnalyzer?
    private var input: SpeechInput?
    private var primaryResults: Task<Void, Never>?
    private var chineseResults: Task<Void, Never>?
    private var preparation: Task<Void, Never>?
    private var deadline: Task<Void, Never>?
    private var timeline = SpeechResultTimeline()
    private let primaryBoundary = SpeechBoundaryFinalizer()
    private let chineseBoundary = SpeechBoundaryFinalizer()
    private var stopped = false
    private var lastPreview = ""

    var onUpdate: (([Fragment], String) -> Void)?
    var onFailure: ((String) -> Void)?
    var onNotice: ((String?) -> Void)?

    enum StartupError: LocalizedError {
        case unsupportedDevice
        case unsupportedLocale(String)
        case missingAudioFormat
        case modelInstallation(Error)

        var errorDescription: String? {
            switch self {
            case .unsupportedDevice: return "当前设备不支持新一代本机识别。"
            case .unsupportedLocale(let identifier): return "语音识别暂不支持 \(identifier)。"
            case .missingAudioFormat: return "无法取得语音识别需要的音频格式。"
            case .modelInstallation(let error): return "语音模型安装失败：\(error.localizedDescription)"
            }
        }
    }

    func start(locale: Locale, chineseLocale: Locale?, capacity: Int) async throws -> (AVAudioFormat, SpeechInput) {
        guard SpeechTranscriber.isAvailable else { throw StartupError.unsupportedDevice }
        guard let supported = await SpeechTranscriber.supportedLocale(equivalentTo: locale) else {
            throw StartupError.unsupportedLocale(locale.identifier)
        }
        try checkActive()
        let transcriber = Self.transcriber(supported, bilingual: chineseLocale != nil)
        try await installIfNeeded(supported, transcriber)
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else {
            throw StartupError.missingAudioFormat
        }
        try checkActive()
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        primary = analyzer
        try? await analyzer.prepareToAnalyze(in: format)
        try checkActive()
        let (stream, sink) = AsyncStream<AnalyzerInput>.makeStream(bufferingPolicy: .bufferingNewest(capacity))
        let feed = SpeechInput(primary: sink, format: format)
        input = feed
        primaryResults = observe(transcriber, secondary: false)
        try await analyzer.start(inputSequence: stream)
        try checkActive()
        if let chineseLocale {
            // 在开始采集前接上有界队列，模型预热期间的第一句话也有机会被识别。
            let (audio, sink) = AsyncStream<AnalyzerInput>.makeStream(bufferingPolicy: .bufferingNewest(capacity))
            feed.attach(sink)
            timeline.bilingual = true
            preparation = Task { [weak self] in
                await self?.startChinese(chineseLocale, format: format, stream: audio)
            }
        }
        return (format, feed)
    }

    private func startChinese(_ locale: Locale, format: AVAudioFormat, stream: AsyncStream<AnalyzerInput>) async {
        do {
            guard let chineseLocale = await SpeechTranscriber.supportedLocale(equivalentTo: locale) else {
                throw StartupError.unsupportedLocale(locale.identifier)
            }
            try checkActive()
            let transcriber = Self.transcriber(chineseLocale, bilingual: true)
            try await installIfNeeded(chineseLocale, transcriber, secondary: true)
            try checkActive()
            let formats = await transcriber.availableCompatibleAudioFormats
            guard formats.contains(where: { $0.sampleRate == 0 || $0 == format }) else {
                throw StartupError.missingAudioFormat
            }
            try checkActive()
            let analyzer = SpeechAnalyzer(modules: [transcriber])
            chinese = analyzer
            try await analyzer.prepareToAnalyze(in: format)
            try checkActive()
            try await analyzer.start(inputSequence: stream)
            try checkActive()
            timeline.bilingual = true
            chineseResults = observe(transcriber, secondary: true)
            onNotice?(nil)
        } catch {
            if !stopped && !Task.isCancelled { dropChinese() }
        }
    }

    private static func transcriber(_ locale: Locale, bilingual: Bool) -> SpeechTranscriber {
        SpeechTranscriber(
            locale: locale, transcriptionOptions: [],
            reportingOptions: [.volatileResults, .fastResults],
            attributeOptions: bilingual ? [.audioTimeRange, .transcriptionConfidence] : [.audioTimeRange]
        )
    }

    private func checkActive() throws {
        try Task.checkCancellation()
        if stopped { throw CancellationError() }
    }

    private func installIfNeeded(_ locale: Locale, _ transcriber: SpeechTranscriber, secondary: Bool = false) async throws {
        let installed = await SpeechTranscriber.installedLocales
        try checkActive()
        if installed.contains(where: { $0.identifier(.bcp47) == locale.identifier(.bcp47) }) { return }
        do {
            if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                try checkActive()
                if secondary {
                    let update = timeline.disableSecondary()
                    publish(update)
                    onNotice?("正在下载中文语音模型，英语识别可继续使用。")
                }
                try await request.downloadAndInstall()
            }
        } catch {
            throw StartupError.modelInstallation(error)
        }
    }

    private func observe(_ transcriber: SpeechTranscriber, secondary: Bool) -> Task<Void, Never> {
        Task.detached { [weak self] in
            do {
                for try await result in transcriber.results {
                    guard !Task.isCancelled else { return }
                    await self?.receive(result, secondary: secondary)
                }
                await self?.ended(secondary: secondary, message: "语音识别意外结束。")
            } catch {
                await self?.ended(secondary: secondary, message: "识别中断：\(error.localizedDescription)")
            }
        }
    }

    private func ended(secondary: Bool, message: String) {
        guard !stopped, !Task.isCancelled else { return }
        if secondary { dropChinese() } else { onFailure?(message) }
    }

    private func dropChinese() {
        input?.attach(nil)
        // 这里只可能来自准备失败或中文结果流自身结束。取消当前任务会让回退通知被过滤掉。
        chineseResults = nil
        chineseBoundary.reset()
        if let chinese { Task { await chinese.cancelAndFinishNow() } }
        chinese = nil
        publish(timeline.disableSecondary())
        onNotice?("中文语音模型或系统资源暂不可用，本次继续识别英语。")
    }

    private func receive(_ result: SpeechTranscriber.Result, secondary: Bool) {
        guard !stopped, !Task.isCancelled, !secondary || chinese != nil else { return }
        let update = timeline.accept(result.text, range: result.range, boundary: result.resultsFinalizationTime,
                                     final: result.isFinal, secondary: secondary)
        publish(update)
        guard !result.isFinal else { return }
        if secondary, let chinese {
            chineseBoundary.requestIfNeeded(for: timeline.secondary, analyzer: chinese)
        } else if let primary {
            primaryBoundary.requestIfNeeded(for: timeline.primary, analyzer: primary)
        }
    }

    private func publish(_ update: SpeechResultTimeline.Update) {
        deadline?.cancel()
        deadline = nil
        if !update.committed.isEmpty || update.preview != lastPreview {
            lastPreview = update.preview
            onUpdate?(update.committed, update.preview)
        }
        if !stopped, let until = update.deadline {
            deadline = Task { [weak self] in
                try? await ContinuousClock().sleep(until: until)
                guard let self, !self.stopped, !Task.isCancelled else { return }
                // publish 会取消旧定时器。先解除当前任务，避免连同本次定稿回调一起取消。
                self.deadline = nil
                let next = self.timeline.resolve()
                self.publish(next)
            }
        }
    }

    func discardPreview() {
        deadline?.cancel()
        lastPreview = ""
        timeline.discardPreview()
    }

    func finishPreview() -> [Fragment] {
        deadline?.cancel()
        return timeline.resolve(flush: true).committed
    }

    func stop() {
        stopped = true
        preparation?.cancel()
        deadline?.cancel()
        primaryResults?.cancel()
        chineseResults?.cancel()
        primaryBoundary.reset()
        chineseBoundary.reset()
        input?.finish()
        input = nil
        if let primary { Task { await primary.cancelAndFinishNow() } }
        if let chinese { Task { await chinese.cancelAndFinishNow() } }
        primary = nil
        chinese = nil
    }
}
