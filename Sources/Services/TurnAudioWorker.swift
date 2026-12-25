import AVFoundation
import CoreML
import Foundation

/// 每次启动识别独立创建，在后台串行处理。分析落后时只跳过旁路采样，绝不阻塞识别。
final class TurnAudioWorker: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.example.cueweft.turns", qos: .utility)
    private let capacity = DispatchSemaphore(value: 32)
    private let converter = ExternalAudioConverter()
    private let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)
    private var engine: TurnInference?
    private var elapsed: TimeInterval = 0
    private let report: @MainActor @Sendable (TimeInterval, Double) -> Void
    private let voiced: @MainActor @Sendable (TimeInterval, TimeInterval) -> Void
    private let status: @MainActor @Sendable (Bool) -> Void

    init(report: @escaping @MainActor @Sendable (TimeInterval, Double) -> Void,
         voiced: @escaping @MainActor @Sendable (TimeInterval, TimeInterval) -> Void,
         status: @escaping @MainActor @Sendable (Bool) -> Void) {
        self.report = report
        self.voiced = voiced
        self.status = status
    }

    func load(vad: URL, turn: URL) {
        queue.async { [weak self] in
            guard let self else { return }
            self.engine = try? TurnInference(vad: vad, turn: turn)
            let ready = self.engine != nil
            Task { @MainActor [status = self.status] in status(ready) }
        }
    }

    // 由识别器当前音轨的串行回调调用，起点与 SpeechAnalyzer 的首包一致。
    func append(_ buffer: AVAudioPCMBuffer, offset: TimeInterval) {
        let start = offset + elapsed
        elapsed += Double(buffer.frameLength) / buffer.format.sampleRate
        guard capacity.wait(timeout: .now()) == .success else { return }
        queue.async { [weak self, capacity] in
            defer { capacity.signal() }
            guard let self, let engine = self.engine, let format = self.format else { return }
            autoreleasepool {
                guard let mono = self.converter.convert(buffer, to: format),
                      let channel = mono.floatChannelData?[0] else { return }
                let samples = UnsafeBufferPointer(start: channel, count: Int(mono.frameLength))
                do {
                    try engine.consume(samples, start: start, onSpeech: { [voiced = self.voiced] start, end in
                        Task { @MainActor in voiced(start, end) }
                    }, report: { [report = self.report] time, probability in
                        Task { @MainActor in report(time, probability) }
                    })
                } catch {
                    self.engine = nil
                    Task { @MainActor [status = self.status] in status(false) }
                }
            }
        }
    }
}

/// 直接读取已校验的 Core ML 模型。Silero 连续传递 LSTM 状态，Smart Turn 只在停顿时运行。
final class TurnInference {
    private static let frame = 4096
    private static let window = 128_000
    private let vad: MLModel
    private let turn: MLModel
    private var hidden: MLMultiArray
    private var cell: MLMultiArray
    private var context = [Float](repeating: 0, count: 64)
    private var pending: [Float] = []
    private var history: [Float] = []
    private var wasSpeaking = false
    private var silence = 0
    private var nextTime: TimeInterval?

    init(vad: URL, turn: URL) throws {
        let config = MLModelConfiguration()
        config.computeUnits = .cpuAndNeuralEngine
        self.vad = try MLModel(contentsOf: vad, configuration: config)
        self.turn = try MLModel(contentsOf: turn, configuration: config)
        hidden = try Self.tensor([], size: 128)
        cell = try Self.tensor([], size: 128)
    }

    private static func tensor(_ values: [Float], size: Int) throws -> MLMultiArray {
        let array = try MLMultiArray(shape: [1, NSNumber(value: size)], dataType: .float32)
        let data = array.dataPointer.assumingMemoryBound(to: Float.self)
        let count = min(values.count, size)
        data.update(repeating: 0, count: size - count)
        values.withUnsafeBufferPointer { samples in
            if count > 0, let base = samples.baseAddress {
                data.advanced(by: size - count).update(from: base.advanced(by: values.count - count), count: count)
            }
        }
        return array
    }

    func consume(_ samples: UnsafeBufferPointer<Float>, start: TimeInterval,
                 onSpeech: (TimeInterval, TimeInterval) -> Void = { _, _ in },
                 report: (TimeInterval, Double) -> Void) throws {
        if let nextTime, abs(start - nextTime) > 0.08 {
            pending.removeAll(keepingCapacity: true)
            history.removeAll(keepingCapacity: true)
            hidden = try Self.tensor([], size: 128)
            cell = try Self.tensor([], size: 128)
            context = [Float](repeating: 0, count: 64)
            wasSpeaking = false
            silence = 0
        }
        nextTime = start + Double(samples.count) / 16_000
        var time = start - Double(pending.count) / 16_000
        pending.append(contentsOf: samples)
        var index = 0
        while pending.count - index >= Self.frame {
            let chunk = Array(pending[index..<(index + Self.frame)])
            let speech = try voiced(chunk)
            if speech { onSpeech(time, time + Double(Self.frame) / 16_000) }
            if history.count + chunk.count > Self.window {
                history.removeFirst(history.count + chunk.count - Self.window)
            }
            history.append(contentsOf: chunk)
            if !speech && wasSpeaking {
                let value = try completionProbability(history)
                report(time, value)
                if value >= 0.7 { history.removeAll(keepingCapacity: true) }
            }
            silence = speech ? 0 : silence + 1
            if silence >= 8 { history.removeAll(keepingCapacity: true) }
            wasSpeaking = speech
            index += Self.frame
            time += Double(Self.frame) / 16_000
        }
        if index > 0 { pending.removeFirst(index) }
    }

    func completionProbability(_ samples: [Float]) throws -> Double {
        let input = try Self.tensor(samples, size: Self.window)
        let features = try MLDictionaryFeatureProvider(dictionary: ["audio": input])
        let result = try turn.prediction(from: features)
        guard let value = result.featureValue(for: "probability")?.multiArrayValue?[0].doubleValue,
              value.isFinite, (0...1).contains(value) else { throw CocoaError(.coderInvalidValue) }
        return value
    }

    private func voiced(_ chunk: [Float]) throws -> Bool {
        let audio = try Self.tensor(context + chunk, size: Self.frame + 64)
        context = Array(chunk.suffix(64))
        let input = try MLDictionaryFeatureProvider(dictionary: [
            "audio_input": audio, "hidden_state": hidden, "cell_state": cell
        ])
        let result = try vad.prediction(from: input)
        guard let h = result.featureValue(for: "new_hidden_state")?.multiArrayValue,
              let c = result.featureValue(for: "new_cell_state")?.multiArrayValue,
              let value = result.featureValue(for: "vad_output")?.multiArrayValue?[0].doubleValue,
              value.isFinite else { throw CocoaError(.coderInvalidValue) }
        hidden = h
        cell = c
        return value >= (wasSpeaking ? 0.35 : 0.55)
    }
}
