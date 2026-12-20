import AVFoundation
import FluidAudio
import Foundation

/// 在串行队列上运行 FluidAudio 分离，避免占用主线程和音频写入线程。
final class SpeakerDiarizationEngine {
    struct Update {
        let streamRevision: Int
        let spans: [SpeakerSpan]
        /// speakerId -> 该窗口内估计到的基频样本（Hz）
        let pitchBySpeaker: [String: [Double]]
        let processingSeconds: Double
    }

    var onUpdate: (@MainActor (Update) -> Void)?

    private let queue = DispatchQueue(label: "com.example.cueweft.diarizer", qos: .utility)
    private let pendingAudio = DispatchSemaphore(value: 96)
    private var manager: DiarizerManager?
    private var stream: AudioStream?
    private var sessionStart: Date?
    private var streamRevision = 0

    func start(sessionStart: Date?) async throws {
        // 首次会下载模型，之后走本地缓存
        let models = try await DiarizerModels.downloadIfNeeded()
        let offset = sessionStart.map { Date().timeIntervalSince($0) } ?? 0
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                do {
                    // DiarizerManager 内部会把 clusteringThreshold 放大 1.2 倍
                    // 作为说话人分配距离（默认 0.84），容易把不同音色合并成同一个人；
                    // 这里显式收紧距离阈值，保证两个人能被分开。
                    var config = DiarizerConfig()
                    config.minSpeechDuration = 0.6
                    config.minEmbeddingUpdateDuration = 1.5
                    let manager = DiarizerManager(config: config)
                    manager.initialize(models: models)
                    manager.speakerManager.speakerThreshold = 0.50
                    manager.speakerManager.embeddingThreshold = 0.48
                    // 建新说话人需要更长的语音，避免噪声造出「说话人 3」
                    manager.speakerManager.minSpeechDuration = 0.9
                    self.sessionStart = sessionStart
                    if self.streamRevision == 0 {
                        self.stream = try self.makeStream(offset: offset)
                    }
                    self.manager = manager
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func makeStream(offset: TimeInterval) throws -> AudioStream {
        let revision = streamRevision
        let stream = try AudioStream(
            chunkDuration: 5.0,
            chunkSkip: 2.0,
            streamStartTime: offset,
            chunkingStrategy: .useMostRecent,
            startupStrategy: .waitForFullChunk
        )
        stream.bind { [weak self] chunk, time in
            self?.queue.async { [weak self] in
                guard let self, self.streamRevision == revision else { return }
                self.process(chunk, at: time)
            }
        }
        return stream
    }

    /// 保留同场说话人的聚类信息，但不把暂停两侧的音频拼进同一个窗口。
    func interruptStream() {
        queue.async { [weak self] in
            guard let self else { return }
            self.streamRevision &+= 1
            self.stream?.unbind()
            self.stream = nil
        }
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        guard pendingAudio.wait(timeout: .now()) == .success else { return }
        let received = Date()
        queue.async { [weak self, pendingAudio] in
            defer { pendingAudio.signal() }
            guard let self, self.manager != nil else { return }
            if self.stream == nil {
                let offset = self.sessionStart.map { received.timeIntervalSince($0) } ?? 0
                self.stream = try? self.makeStream(offset: max(0, offset))
            }
            guard let stream = self.stream else { return }
            autoreleasepool { try? stream.write(from: buffer) }
        }
    }

    func stop() {
        queue.async { [weak self] in
            self?.stream?.unbind()
            self?.stream = nil
            self?.manager = nil
        }
    }

    private func process(_ chunk: [Float], at time: TimeInterval) {
        guard let manager else { return }
        let started = Date()
        do {
            let result = try manager.performCompleteDiarization(chunk, atTime: time)
            let pitchBySpeaker = SpeakerPitchEstimator.pitchBySpeaker(
                chunk: chunk,
                segments: result.segments,
                chunkStart: time
            )
            // 基频估计也计入处理耗时，指标更接近真实开销
            let processing = Date().timeIntervalSince(started)
            let spans = result.segments
                .filter { !$0.speakerId.isEmpty }
                .map { segment in
                    SpeakerSpan(
                        speakerID: segment.speakerId,
                        start: Double(segment.startTimeSeconds),
                        end: Double(segment.endTimeSeconds)
                    )
                }
            guard !spans.isEmpty else { return }
            let update = Update(
                streamRevision: streamRevision,
                spans: spans,
                pitchBySpeaker: pitchBySpeaker,
                processingSeconds: processing
            )
            DispatchQueue.main.async { [weak self] in
                self?.onUpdate?(update)
            }
        } catch {
            // 单个窗口失败不影响字幕
        }
    }
}
