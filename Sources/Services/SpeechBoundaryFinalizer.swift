import CoreMedia
import Foundation
import Speech

@MainActor
final class SpeechBoundaryFinalizer {
    private var through: TimeInterval = 0
    private var retryAfter: TimeInterval = 0
    private var task: Task<Void, Never>?

    func requestIfNeeded(for preview: SpeechPreviewBuffer, analyzer: SpeechAnalyzer) {
        guard task == nil, let window = preview.finalizationWindow(after: through),
              window.observedEnd >= retryAfter else { return }

        task = Task { [weak self] in
            // 推进定稿边界，不结束分析器。结果仍由原有结果流提交。
            do {
                try await analyzer.finalize(through: window.through)
                if !Task.isCancelled { self?.through = window.through.seconds }
            } catch {
                if !Task.isCancelled {
                    self?.retryAfter = window.observedEnd + 1.5
                }
            }
            if !Task.isCancelled { self?.task = nil }
        }
    }

    func reset() {
        task?.cancel()
        task = nil
        through = 0
        retryAfter = 0
    }
}
