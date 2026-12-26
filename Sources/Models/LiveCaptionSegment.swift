import Foundation
import Observation

/// 录制中只有译文子视图读取这个值。每次回填只发布一次状态变化。
struct CaptionTranslationContent: Equatable {
    enum Status: Equatable { case idle, pending, failed }

    var translated: String?
    var polished: String?
    /// 仅在续句重译期间显示上一句的译文，不写入快照和历史。
    var provisional: String?
    var status: Status = .idle
    var startedAt: ContinuousClock.Instant?
    var text: String? { polished ?? translated ?? provisional }
}

@Observable
final class LiveCaptionTranslation {
    private(set) var content: CaptionTranslationContent

    init(_ segment: CaptionSegment) {
        content = CaptionTranslationContent(translated: segment.translatedText, polished: segment.polishedText)
    }

    func begin(keeping previous: String? = nil) {
        var next = content
        next.provisional = previous
        next.status = .pending
        content = next
    }

    func complete(_ text: String?, at now: ContinuousClock.Instant = ContinuousClock().now) {
        var next = content
        next.provisional = nil
        if let text, !text.isEmpty {
            next.translated = text
            next.status = .idle
        } else {
            next.status = .failed
        }
        if next.text != content.text { next.startedAt = now }
        if content != next { content = next }
    }

    func polish(_ text: String, at now: ContinuousClock.Instant = ContinuousClock().now) {
        var next = content
        next.polished = text
        if next.text != content.text { next.startedAt = now }
        if content != next { content = next }
    }
}

/// 列表保存稳定的原文和说话人，归档、润色时才合成完整字幕。
struct LiveCaptionSegment: Identifiable {
    private var source: CaptionSegment
    let translation: LiveCaptionTranslation
    var id: UUID { source.id }
    var fragments: [SpeechFragment]? { source.fragments }
    mutating func markTopic() { source.startsTopic = true }
    var isChineseSpeech: Bool { source.isChineseSpeech == true }
    var startsTopic: Bool { source.startsTopic == true }
    var originalText: String { source.originalText }
    var startTime: TimeInterval { source.startTime }
    var duration: TimeInterval? { source.duration }
    var speaker: CaptionSpeaker? {
        get { source.speaker }
        set { source.speaker = newValue }
    }

    init(_ segment: CaptionSegment) {
        source = segment
        translation = LiveCaptionTranslation(segment)
    }

    var snapshot: CaptionSegment {
        var result = source
        result.translatedText = translation.content.translated
        result.polishedText = translation.content.polished
        return result
    }
}
