import AVFoundation
import Foundation
import Observation

@MainActor
@Observable
final class TurnDetection {
    private(set) var status = "首次开启下载约 18 MB，音频仅在本机分析。"
    private(set) var failed = false
    private(set) var preparing = false
    @ObservationIgnored private var preparation: Task<Void, Never>?
    @ObservationIgnored private var worker: TurnAudioWorker?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var speech: [Range<TimeInterval>] = []
    @ObservationIgnored private var signals: [(time: TimeInterval, score: Double)] = []

    func prepare() {
        guard preparation == nil else { return }
        status = "正在检查或下载分段模型…"
        preparing = true
        failed = false
        preparation = Task { [weak self] in
            do {
                let files = try await TurnModelFiles.shared.prepare()
                guard let self, !Task.isCancelled else { return }
                self.status = "本地模型已就绪"
                self.worker?.load(vad: files.vad, turn: files.turn)
            } catch {
                guard !Task.isCancelled else { return }
                self?.failed = true
                self?.status = "模型下载或校验失败，已使用基础分段。"
            }
            self?.preparing = false
            self?.preparation = nil
        }
    }

    func start() -> @Sendable (AVAudioPCMBuffer, TimeInterval) -> Void {
        stop()
        let token = generation
        let next = TurnAudioWorker { [weak self] time, score in
            guard let self, self.generation == token else { return }
            self.signals.append((time, score))
            if self.signals.count > 32 { self.signals.removeFirst() }
        } voiced: { [weak self] start, end in
            guard let self, self.generation == token else { return }
            if let last = self.speech.last, abs(last.upperBound - start) < 0.005 {
                self.speech[self.speech.count - 1] = last.lowerBound..<end
            } else {
                self.speech.append(start..<end)
            }
            if self.speech.count > 32 { self.speech.removeFirst() }
        } status: { [weak self] loaded in
            guard let self, self.generation == token else { return }
            self.status = loaded ? "正在本机分析语音停顿" : "模型暂不可用，已使用基础分段。"
            self.failed = !loaded
        }
        worker = next
        prepare()
        return { [weak next] buffer, offset in next?.append(buffer, offset: offset) }
    }

    func continuousSpeech(near end: TimeInterval, nextStart: TimeInterval) -> Bool {
        speech.contains { $0.lowerBound <= end - 0.12 && $0.upperBound >= nextStart + 0.12 }
    }

    func score(near end: TimeInterval, nextStart: TimeInterval) -> Double? {
        // 一帧 VAD 为 256 ms。下一句结束处的停顿不能反过来决定前一句的边界。
        let upper = min(end + 0.52, nextStart + 0.256)
        return signals.lazy.filter { $0.time >= end - 0.256 && $0.time <= upper }
            .min(by: { abs($0.time - end) < abs($1.time - end) })?.score
    }

    func stop() {
        generation &+= 1
        signals.removeAll()
        speech.removeAll()
        if worker != nil, !failed, !preparing { status = "本地模型已就绪" }
        worker = nil
    }

    func disable() {
        stop()
        preparation?.cancel()
        preparation = nil
        preparing = false
        failed = false
        status = "首次开启下载约 18 MB，音频仅在本机分析。"
    }
}
