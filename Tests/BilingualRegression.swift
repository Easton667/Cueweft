import CoreMedia
import Foundation
import Speech

extension SpeechPreviewRegression {
    static func bilingualRecognition() {
        let original = CaptionLanguagePolicy(source: "en-US", target: "zh-Hans", mode: .original)
        precondition(original.additionalLocale != nil)
        precondition(original.direction(for: "用 Swift 写的。") == nil)
        precondition(original.direction(for: "How are you?")?.target == "zh-Hans")
        let reverse = CaptionLanguagePolicy(source: "en-GB", target: "zh-TW", mode: .reverse)
        precondition(reverse.direction(for: "可以嗎？")?.source == "zh-TW")
        precondition(reverse.direction(for: "可以嗎？")?.target == "en-GB")
        let disabled = CaptionLanguagePolicy(source: "en-US", target: "zh-Hans", mode: .disabled)
        precondition(disabled.additionalLocale == nil)
        let normal = CaptionLanguagePolicy(source: "zh-Hans", target: "en-US", mode: .original)
        precondition(normal.additionalLocale == nil && normal.direction(for: "你好")?.target == "en-US")

        let now = ContinuousClock().now
        let later = now.advanced(by: .seconds(1))
        func word(_ text: String, _ start: Double, _ end: Double, strong: Bool) -> AttributedString {
            var value = AttributedString(text)
            value[AttributeScopes.SpeechAttributes.TimeRangeAttribute.self] = range(start, end)
            value[AttributeScopes.SpeechAttributes.ConfidenceAttribute.self] = strong ? 0.9 : 0.2
            return value
        }
        var timeline = SpeechResultTimeline()
        @discardableResult
        func push(_ text: String, _ start: Double, _ end: Double, chinese: Bool,
                  strong: Bool = true, final: Bool = true) -> SpeechResultTimeline.Update {
            timeline.accept(word(text, start, end, strong: strong), range: range(start, end),
                            boundary: time(final ? end : start), final: final, secondary: chinese, now: now)
        }

        // 单语直接提交。双语按时间而非回调顺序决定，真正重复的话仍保留。
        precondition(push("Welcome", 0, 1, chinese: false).committed.map(\.text) == ["Welcome"])
        timeline.bilingual = true
        precondition(push("欢迎", 0, 1, chinese: true).preview.isEmpty)
        precondition(push("knee how", 1, 2, chinese: false, strong: false).committed.isEmpty)
        precondition(push("你好", 1, 2, chinese: true).committed.map(\.text) == ["你好"])
        precondition(push("你好", 2, 3, chinese: true).preview == "你好")
        precondition(push("knee how", 2, 3, chinese: false, strong: false).committed.map(\.text) == ["你好"])
        push("古德", 3, 4, chinese: true, strong: false)
        precondition(push("Good", 3, 4, chinese: false).committed.map(\.text) == ["Good"])

        // 单边结果有等待上限，慢到的另一轨不能复写字幕。
        precondition(push("谢谢", 4, 5, chinese: true).deadline != nil)
        precondition(timeline.resolve(now: later).committed.map(\.text) == ["谢谢"])
        precondition(push("she she", 4, 5, chinese: false).committed.isEmpty)
        precondition(timeline.resolve(now: later).committed.isEmpty)

        // 英语识别器给长句、中文识别器分两句。按词界拆开，避免丢掉后半句。
        var long = word("knee how ", 5, 6, strong: false)
        long.append(word("Welcome", 6, 7, strong: true))
        _ = timeline.accept(long, range: range(5, 7), boundary: time(7), final: true, secondary: false, now: now)
        precondition(push("你好", 5, 6, chinese: true).committed.map(\.text) == ["你好"])
        precondition(push("歪", 6, 7, chinese: true, strong: false).committed.map(\.text) == ["Welcome"])

        // 较早的草稿停更时，后面的定稿仍能落库。
        push("再见", 7, 8, chinese: true, final: false)
        precondition(push("Bye", 8, 9, chinese: false).deadline != nil)
        precondition(timeline.resolve(now: later).committed.map(\.text) == ["再见", "Bye"])
        push("清空", 9, 10, chinese: true, final: false)
        timeline.discardPreview()
        precondition(push("clear", 9, 10, chinese: false).preview.isEmpty)
        push("fine", 10, 11, chinese: false, strong: false, final: false)
        push("行", 10, 11, chinese: true, final: false)
        precondition(timeline.resolve(flush: true).committed.map(\.text) == ["行"])
        precondition(timeline.resolve(flush: true).committed.isEmpty)
        push("Here", 11, 12, chinese: false)
        precondition(timeline.disableSecondary().committed.map(\.text) == ["Here"])

        timeline.bilingual = true
        var mixed = word("Hello ", 12, 13, strong: true)
        mixed.append(word("knee how", 13, 14, strong: false))
        _ = timeline.accept(mixed, range: range(12, 14), boundary: time(14), final: true, secondary: false, now: now)
        push("你好", 13, 14, chinese: true)
        precondition(timeline.resolve(now: later).committed.map(\.text) == ["Hello", "你好"])
        precondition(original.separateLanguages(in: "用 Swift 写的。") == ["用 Swift 写的。"])

        push("慢一点", 14, 15, chinese: true)
        precondition(timeline.resolve(now: later).committed.map(\.text) == ["慢一点"])
        _ = timeline.disableSecondary()
        precondition(push("late", 14, 15, chinese: false).committed.isEmpty)
        precondition(push("New", 15, 16, chinese: false).committed.map(\.text) == ["New"])

        let first = CaptionSegment(originalText: "I think", startTime: 0, duration: 1)
        var reply = CaptionSegment(originalText: "可以", startTime: 1.1, duration: 1)
        reply.isChineseSpeech = true
        precondition(!ConversationBoundary.shouldJoin(first, reply, probability: 0.1, advice: .join))
        let part = SpeechFragment(reply).shifted(by: 1).segment(speaker: nil)
        precondition(part.isChineseSpeech == true)
        let data = try! JSONEncoder().encode([first, reply.shifted(by: 3)])
        let saved = try! JSONDecoder().decode([CaptionSegment].self, from: data)
        precondition(saved.first?.isChineseSpeech == nil && saved.last?.isChineseSpeech == true)
    }
}
