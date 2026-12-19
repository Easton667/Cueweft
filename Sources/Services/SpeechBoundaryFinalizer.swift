import CoreMedia
import Foundation
import Speech

@MainActor
final class SpeechBoundaryFinalizer {
    private var through: TimeInterval = 0
    private var nextProbe: TimeInterval = 0
    private var task: Task<Void, Never>?

    func requestIfNeeded(for preview: SpeechPreviewBuffer, analyzer: SpeechAnalyzer) {
        guard task == nil, let end = preview.observedEnd, end >= nextProbe else { return }
        nextProbe = end + 0.25
        guard let boundary = preview.finalizationBoundary(after: through) else { return }

        task = Task { [weak self] in
            // 推进定稿边界，不结束分析器。结果仍由原有结果流提交。
            do {
                try await analyzer.finalize(through: boundary)
                if !Task.isCancelled { self?.through = boundary.seconds }
            } catch {
                if !Task.isCancelled {
                    self?.nextProbe = end + 1.5
                }
            }
            if !Task.isCancelled { self?.task = nil }
        }
    }

    func reset() {
        task?.cancel()
        task = nil
        through = 0
        nextProbe = 0
    }
}
