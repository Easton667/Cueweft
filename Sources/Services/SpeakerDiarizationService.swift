import AVFoundation
import FluidAudio
import Foundation
import SwiftUI

/// 本地说话人分离给出的一个时间片
struct SpeakerSpan {
    let speakerID: String
    /// 时间片保存当时的说话人编号和声别。
    var speaker: CaptionSpeaker? = nil
    let start: TimeInterval
    let end: TimeInterval
}

/// 一个说话人的累计信息：固定显示序号、基频样本与性别估计
private struct SpeakerProfile {
    let index: Int
    var pitchSamples: [Double] = []
    var gender: SpeakerGender = .unknown

    var captionSpeaker: CaptionSpeaker { CaptionSpeaker(number: index, gender: gender) }

}

/// 实验性本地说话人分离：FluidAudio（Core ML / ANE）流式分析，给字幕提供说话人参考标签。
@MainActor
final class SpeakerDiarizationService: ObservableObject {
    @Published private(set) var statusText = "未启用"
    private var isReady = false
    @Published private(set) var speakerCount = 0
    @Published private(set) var lastChunkSeconds: Double = 0
    @Published private(set) var currentSpeaker: CaptionSpeaker?
    /// 是否正在下载模型
    @Published private(set) var isPreparingModel = false

    var onSpansUpdated: (() -> Void)?

    private var engine: SpeakerDiarizationEngine?
    private var streamRevision = 0
    private var spans: [SpeakerSpan] = []
    private var coverage: [String: [Range<TimeInterval>]] = [:]
    /// 按 FluidAudio 的 speakerId 累计说话人资料与性别
    private var profiles: [String: SpeakerProfile] = [:]
    private var nextSpeakerIndex = 1
    /// 共用的模型下载任务，避免设置页与录制启动同时写模型目录
    private var prepareTask: Task<Void, Never>?
    private var modelDownloadError: String?

    /// 每场录制持有独立引擎，模型加载完成时核对录制是否仍有效。
    func start(sessionStart: Date?, firstSpeaker: Int = 1) async {
        guard engine == nil else { return }
        let engine = SpeakerDiarizationEngine()
        self.engine = engine
        streamRevision = 0
        engine.onUpdate = { [weak self, weak engine] update in
            guard let self, let engine, self.engine === engine, self.isReady else { return }
            guard self.streamRevision == update.streamRevision else { return }
            self.apply(update)
        }
        resetSessionMetrics()
        nextSpeakerIndex = firstSpeaker
        statusText = "下载/加载本地模型…"
        await prepareModel()
        guard self.engine === engine else { return }
        guard hasModelOnDisk else {
            self.engine = nil
            statusText = "模型下载失败：\(modelDownloadError ?? "网络异常")"
            return
        }
        statusText = "加载本地模型…"
        do {
            try await engine.start(sessionStart: sessionStart)
            guard self.engine === engine else {
                engine.stop()
                return
            }
            isReady = true
            statusText = "运行中（5 秒窗口）"
        } catch {
            guard self.engine === engine else { return }
            self.engine = nil
            statusText = "不可用：\(error.localizedDescription)"
        }
    }

    /// 设置页和录制启动共用下载任务，下载状态只由创建任务的一方更新。
    func prepareModel() async {
        if let prepareTask {
            await prepareTask.value
            return
        }
        if hasModelOnDisk {
            if engine == nil { statusText = "模型已就绪" }
            return
        }

        isPreparingModel = true
        if engine == nil { statusText = "下载本地模型…" }
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                self.prepareTask = nil
                self.isPreparingModel = false
            }
            do {
                _ = try await DiarizerModels.downloadIfNeeded()
                self.modelDownloadError = nil
                if self.engine == nil { self.statusText = "模型已就绪" }
            } catch {
                self.modelDownloadError = error.localizedDescription
                if self.engine == nil {
                    self.statusText = "模型下载失败：\(error.localizedDescription)"
                }
            }
        }
        prepareTask = task
        await task.value
    }

    /// 喂入 16kHz 单声道音频；其他格式由 FluidAudio 内部重采样。
    func append(_ buffer: AVAudioPCMBuffer) {
        guard isReady else { return }
        engine?.append(buffer)
    }

    func interruptStream() {
        streamRevision &+= 1
        engine?.interruptStream()
        currentSpeaker = nil
    }

    func stop() {
        engine?.stop()
        engine = nil
        isReady = false
        statusText = "已停止"
        resetSessionMetrics()
    }

    private func resetSessionMetrics() {
        spans = []
        coverage = [:]
        profiles = [:]
        nextSpeakerIndex = 1
        speakerCount = 0
        currentSpeaker = nil
        lastChunkSeconds = 0
    }

    /// 按句子范围选择覆盖最多的分组，忽略重叠分析窗内重复出现的同一段语音。
    func speaker(
        for start: TimeInterval,
        duration: TimeInterval,
        previousAssignment: CaptionSpeaker? = nil
    ) -> CaptionSpeaker? {
        guard isReady else { return nil }
        if duration <= 0 {
            return spans.last(where: { start >= $0.start && start < $0.end })?.speaker
        }

        let end = start + duration
        var best: CaptionSpeaker?
        var bestSeconds = 0.0
        var previous: CaptionSpeaker?
        var previousSeconds = 0.0
        for (speakerID, intervals) in coverage {
            guard let speaker = profiles[speakerID]?.captionSpeaker else { continue }
            let seconds = Self.coveredSeconds(in: intervals, start: start, end: end)
            if speaker.number == previousAssignment?.number {
                previous = speaker
                previousSeconds = seconds
            }
            if seconds > bestSeconds || (seconds == bestSeconds && speaker.number < (best?.number ?? Int.max)) {
                best = speaker
                bestSeconds = seconds
            }
        }
        let minimumCoverage = min(0.25, duration * 0.20)
        guard bestSeconds >= minimumCoverage else { return nil }
        let margin = min(0.20, duration * 0.10)
        if let previous, previousSeconds >= minimumCoverage, bestSeconds - previousSeconds <= margin {
            return previous
        }
        return best
    }

    /// 每批分离结果只做一次区间合并，同一时间片在多个分析窗口里只算一次。
    private static func mergedIntervals(_ spans: [SpeakerSpan]) -> [Range<TimeInterval>] {
        var result: [Range<TimeInterval>] = []
        for span in spans.sorted(by: { $0.start < $1.start }) where span.end > span.start {
            if let last = result.last, span.start <= last.upperBound {
                result[result.count - 1] = last.lowerBound..<max(last.upperBound, span.end)
            } else {
                result.append(span.start..<span.end)
            }
        }
        return result
    }

    private static func coveredSeconds(
        in intervals: [Range<TimeInterval>], start: TimeInterval, end: TimeInterval
    ) -> TimeInterval {
        var covered = 0.0
        // 实时字幕大多位于时间轴末端，从末段查找并在越过句首时结束。
        for interval in intervals.reversed() {
            if interval.upperBound <= start { break }
            guard interval.lowerBound < end else { continue }
            covered += min(end, interval.upperBound) - max(start, interval.lowerBound)
        }
        return covered
    }

    // MARK: - 模型文件

    /// 两个必需的 Core ML 模型是否都已在本地
    private var hasModelOnDisk: Bool {
        let directory = DiarizerModels.defaultModelsDirectory()
        return DiarizerModels.requiredModelNames.allSatisfy { name in
            FileManager.default.fileExists(
                atPath: directory.appendingPathComponent(name).path
            )
        }
    }

    // MARK: - 分离结果

    private func apply(_ update: SpeakerDiarizationEngine.Update) {
        // 新出现的说话人先分配固定序号，保证标签顺序稳定
        for span in update.spans where profiles[span.speakerID] == nil {
            profiles[span.speakerID] = SpeakerProfile(index: nextSpeakerIndex)
            nextSpeakerIndex += 1
        }
        // 基频样本先入库，这样新时间片可以直接带上当时的性别判断
        for (speakerID, pitches) in update.pitchBySpeaker where !pitches.isEmpty {
            if profiles[speakerID] == nil {
                profiles[speakerID] = SpeakerProfile(index: nextSpeakerIndex)
                nextSpeakerIndex += 1
            }
            guard var profile = profiles[speakerID] else { continue }
            profile.pitchSamples.append(contentsOf: pitches)
            if profile.pitchSamples.count > 240 {
                profile.pitchSamples.removeFirst(profile.pitchSamples.count - 240)
            }
            profile.gender = Self.classifyGender(profile.pitchSamples)
            profiles[speakerID] = profile
        }

        // 标签在这里冻结：之后性别再变化，也不会把之前的字幕全部改掉
        var labeledSpans: [SpeakerSpan] = []
        labeledSpans.reserveCapacity(update.spans.count)
        for span in update.spans {
            var labeled = span
            labeled.speaker = profiles[span.speakerID]?.captionSpeaker
            labeledSpans.append(labeled)
        }

        spans.append(contentsOf: labeledSpans)
        // 长时间录制只保留近期时间片，避免无限增长
        if spans.count > 400 {
            spans.removeFirst(spans.count - 400)
        }
        coverage = Dictionary(grouping: spans, by: \.speakerID).mapValues(Self.mergedIntervals)
        if speakerCount != profiles.count { speakerCount = profiles.count }
        lastChunkSeconds = update.processingSeconds
        if let latestSpan = labeledSpans.max(by: { $0.end < $1.end }),
           latestSpan.speaker != currentSpeaker {
            currentSpeaker = latestSpan.speaker
        }
        onSpansUpdated?()
    }

    /// 基频中位数低于 165 Hz 判为男声，否则女声；样本不足时先不标注
    private static func classifyGender(_ samples: [Double]) -> SpeakerGender {
        guard samples.count >= 8 else { return .unknown }
        let sorted = samples.sorted()
        return sorted[sorted.count / 2] < 165 ? .male : .female
    }
}
