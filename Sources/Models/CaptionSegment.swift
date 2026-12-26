import Foundation

/// 一条字幕片段：原始识别文本 + 翻译结果 + 时间信息
struct CaptionSegment: Identifiable, Codable, Hashable {
    let id: UUID
    /// 语音识别得到的原始文本
    let originalText: String
    /// 续接后仍保留各识别片段的原文、时间和 ID，允许稍后按说话人拆回。
    var fragments: [SpeechFragment]?
    var startsTopic: Bool?
    /// 英译中录制中穿插的中文，旧记录默认为普通源语言。
    var isChineseSpeech: Bool?
    /// 翻译后的文本（翻译尚未完成时为 nil）
    var translatedText: String?
    /// AI 润色后的译文（未润色时为 nil）
    var polishedText: String?
    var speaker: CaptionSpeaker?

    /// 展示用译文：优先润色结果
    var displayTranslatedText: String? { polishedText ?? translatedText }
    /// 语音开始时间（相对本次会话起点，单位：秒）
    let startTime: TimeInterval
    /// 新记录保留语音时长；旧记录允许缺失。
    let duration: TimeInterval?
    /// 生成时间
    let createdAt: Date

    func shifted(by offset: TimeInterval) -> CaptionSegment {
        var copy = CaptionSegment(id: id, originalText: originalText, translatedText: translatedText,
                                  startTime: startTime + offset, duration: duration, createdAt: createdAt,
                                  speaker: speaker)
        copy.polishedText = polishedText
        copy.startsTopic = startsTopic
        copy.isChineseSpeech = isChineseSpeech
        copy.fragments = fragments?.map { $0.shifted(by: offset) }
        return copy
    }

    init(
        id: UUID = UUID(),
        originalText: String,
        translatedText: String? = nil,
        polishedText: String? = nil,
        startTime: TimeInterval,
        duration: TimeInterval? = nil,
        createdAt: Date = .now,
        speaker: CaptionSpeaker? = nil
    ) {
        self.id = id
        self.originalText = originalText
        self.translatedText = translatedText
        self.polishedText = polishedText
        self.startTime = startTime
        self.duration = duration
        self.createdAt = createdAt
        self.speaker = speaker
    }
}
