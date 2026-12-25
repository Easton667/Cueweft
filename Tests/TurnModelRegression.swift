import Foundation

/// 在 macOS 上验证按需下载、散列、模型接口和真实计算，无需麦克风和用户录音。
@main
struct TurnModelRegression {
    static func main() async throws {
        let files: (vad: URL, turn: URL)
        let transient: Set<URLError.Code> = [.timedOut, .notConnectedToInternet, .cannotConnectToHost,
                                              .cannotFindHost, .networkConnectionLost]
        do {
            files = try await TurnModelFiles.shared.prepare()
        } catch let error as URLError where transient.contains(error.code) {
            print("::warning::模型仓库网络不可用，跳过 Core ML 推理检查：\(error.localizedDescription)")
            return
        }
        let engine = try TurnInference(vad: files.vad, turn: files.turn)
        let silence = [Float](repeating: 0, count: 8192)
        try silence.withUnsafeBufferPointer { samples in
            try engine.consume(samples, start: 0, report: { _, _ in })
        }
        let input = (0..<16000).map { Float(sin(Double($0) * 0.12) * 0.05) }
        let score = try engine.completionProbability(input)
        precondition(score.isFinite && (0...1).contains(score))
        let full = [Float](repeating: 0, count: 112000) + input
        let padded = try engine.completionProbability(full)
        precondition(abs(score - padded) < 0.01)
        print("Silero VAD 和 Smart Turn Core ML 加载与推理检查通过")
    }
}
