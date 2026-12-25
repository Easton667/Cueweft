import CoreMedia
import Foundation
import Speech

extension SpeechPreviewRegression {
    static func conversationBoundaries() {
        let a = CaptionSpeaker(number: 1, gender: .unknown)
        let b = CaptionSpeaker(number: 2, gender: .unknown)
        let first = CaptionSegment(originalText: "I think we should.", translatedText: "旧译文",
                                   startTime: 0, duration: 2, speaker: a)
        var next = CaptionSegment(originalText: "go back.", startTime: 3.2, duration: 1, speaker: a)
        precondition(ConversationBoundary.shouldJoin(first, next, probability: 0.1, advice: .automatic))
        precondition(!ConversationBoundary.shouldJoin(first, next, probability: 0.9, advice: .automatic))
        precondition(!ConversationBoundary.shouldJoin(first, next, probability: 0.1, advice: .topic))
        let result = ConversationBoundary.joined(first, next)
        precondition(result.id == first.id && result.originalText == "I think we should go back.")
        precondition(result.duration == 4.2 && result.translatedText == nil)
        precondition(result.fragments?.map(\.text) == [first.originalText, next.originalText])
        let updating = LiveCaptionSegment(result)
        updating.translation.begin(keeping: first.translatedText)
        precondition(updating.translation.content.text == "旧译文" && updating.snapshot.translatedText == nil)
        updating.translation.complete("新译文")
        precondition(updating.snapshot.translatedText == "新译文" && updating.translation.content.provisional == nil)
        next.speaker = b
        precondition(!ConversationBoundary.shouldJoin(first, next, probability: 0.1, advice: .join))
        let question = CaptionSegment(originalText: "一起吃饭吗？", startTime: 0, duration: 3)
        precondition(!ConversationBoundary.shouldJoin(question, next, probability: 0.1, advice: .join))
        for text in ["He asked \"Why?\"", "“可以吗？”", "真的？】", "هل توافق؟"] {
            let quoted = CaptionSegment(originalText: text, startTime: 0, duration: 3)
            precondition(!ConversationBoundary.shouldJoin(quoted, next, probability: 0.1, advice: .join))
        }
        let brief = CaptionSegment(originalText: "好", startTime: 0, duration: 0.08)
        let overlapping = CaptionSegment(originalText: "明白了", startTime: 0, duration: 0.07)
        precondition(!ConversationBoundary.shouldJoin(brief, overlapping, probability: 0.05, advice: .join))
        let response = CaptionSegment(originalText: "明白了", startTime: 5, duration: 1)
        let parts = [first, next, response].map(SpeechFragment.init)
        let rows = ConversationBoundary.regroup(parts, speakers: [a, a, b])
        precondition(rows?.count == 2 && rows?.first?.originalText == result.originalText)
        precondition(rows?.first?.id == first.id && rows?.last?.id == response.id)
        precondition(ConversationBoundary.regroup(parts, speakers: [a, nil, a]) == nil)
        let prefix = CaptionSegment(originalText: "我没告诉你。", startTime: 1, duration: 2)
        let suffix = CaptionSegment(originalText: "是因为怕你担心。", startTime: 3.4, duration: 1)
        precondition(ConversationBoundary.shouldJoin(prefix, suffix, probability: nil, advice: .join))
        precondition(ConversationBoundary.joined(prefix, suffix).originalText == "我没告诉你是因为怕你担心。")
        let late = CaptionSegment(originalText: "好。", startTime: 8, duration: 1)
        precondition(!ConversationBoundary.shouldJoin(prefix, late, probability: 0.2, advice: .join))
        let repeated = CaptionSegment(originalText: "好！", startTime: 9, duration: 1)
        precondition(!ConversationBoundary.shouldJoin(late, repeated, probability: 0.1, advice: .join))
        let shifted = result.shifted(by: 8)
        precondition(shifted.id == result.id && shifted.startTime == 8)
        precondition(shifted.fragments?.first?.start == 8 && result.fragments?.first?.start == 0)
        var memory = ConversationMemory()
        let previous = TranscriptSession(startedAt: Date(), endedAt: Date(), sourceLanguageIdentifier: "en-US",
                                         targetLanguageIdentifier: "zh-Hans", segments: [first], summary: "讨论计划")
        memory.reset(previous: previous)
        let prior = memory.context([], names: [:])
        precondition(prior.contains("讨论计划") && prior.contains(first.originalText))
        var topic = LiveCaptionSegment(next)
        topic.markTopic()
        let current = memory.context([topic], names: [:])
        precondition(current.contains(next.originalText) && !current.contains(first.originalText))
        precondition(!current.contains("讨论计划"))
        let revision = memory.contextID
        memory.startTopic(at: 1)
        let nextContext = memory.context([LiveCaptionSegment(first), topic], names: [:])
        precondition(memory.contextID != revision && !nextContext.contains("讨论计划"))
        precondition(!nextContext.contains(first.originalText) && nextContext.contains(next.originalText))
        memory.didSplitRow(at: 0, additional: 1)
        precondition(memory.topicStart == 2 && memory.summarizedCount == 2)
        memory.reset()
        precondition(memory.context([], names: [:]).isEmpty)
        print("短停顿续接、问答、话题、长停顿与换人保护通过")
    }

    static func segmentationParser() {
        let text = "I agree. Let's go."
        let parsed = AISegmentationParser.parse("NEW CONTEXT\nI agree.\nLet's go.", original: text, smart: true)
        precondition(parsed?.lines == ["I agree.", "Let's go."] && parsed?.needsContext == true)
        precondition(parsed?.advice == .separate)
        precondition(AISegmentationParser.parse("I agree.\nLet's go.", original: text, smart: false) != nil)
        precondition(AISegmentationParser.parse("Iagree. Let's go.", original: text, smart: false) == nil)
        precondition(AISegmentationParser.parse("JO\nIN", original: "JOIN", smart: true) == nil)
        precondition(AISegmentationParser.parse("JOIN\n你好你好", original: "你好", smart: true) == nil)
        precondition(AISegmentationParser.parse("TOPIC\n第一句\n第二句", original: "第一句第二句",
                                                smart: true)?.advice == .topic)
        print("断句标记、英文空格和原文完整性检查通过")
    }

    static func shiftedReplay() {
        var stream = Stream()
        stream.push("Hello everyone.", 0, 2, through: 2)
        stream.push("hello everyone, we are back.", 0.04, 5)
        precondition(stream.pending == ["we are back."])
        stream.push("Hello everyone. We are back.", 0.03, 5, through: 5)
        precondition(stream.committed == ["Hello everyone.", "We are back."])
        stream.push("Hello everyone.", 5, 7, through: 7)
        precondition(stream.committed.count == 3)

        var clamped = Stream()
        var old = AttributedString("开头中间结尾")
        old[AttributeScopes.SpeechAttributes.TimeRangeAttribute.self] = range(0, 6)
        clamped.accept(old, range(0, 6), through: 0, final: false)
        clamped.push("开头", 0, 2, through: 2)
        // 第二次裁剪的粗时间戳中点在后半段，不能让已提交的“开头”复活。
        clamped.push("中间", 2.4, 2.95, through: 2.95)
        precondition(clamped.committed == ["开头", "中间"] && clamped.pending == ["结尾"])
        clamped.push("结尾。", 2.95, 6, through: 6)
        precondition(clamped.committed == ["开头", "中间", "结尾。"])
        precondition(clamped.pending.isEmpty)
    }

    static func untimedReplay() {
        var stream = Stream()
        stream.push("第一", 0, 1, through: 1)
        stream.push("句", 1, 2, through: 2)
        stream.accept(AttributedString("第一句。"), .invalid, through: 2, final: true)
        stream.accept(AttributedString("第一"), .invalid, through: 1, final: true)
        precondition(stream.committed == ["第一", "句"])
        var actualRepeat = AttributedString("第一句。")
        actualRepeat[AttributeScopes.SpeechAttributes.TimeRangeAttribute.self] = range(2, 4)
        stream.accept(actualRepeat, .invalid, through: 4, final: true)
        stream.accept(actualRepeat, .invalid, through: 4, final: true)
        precondition(stream.committed == ["第一", "句", "第一句。"])

        var twice = Stream()
        twice.push("再见", 0, 1, through: 1)
        var repeated = AttributedString("再见")
        repeated[AttributeScopes.SpeechAttributes.TimeRangeAttribute.self] = range(1, 2)
        twice.accept(repeated, range(0, 2), through: 2, final: true)
        precondition(twice.committed == ["再见", "再见"])

        var noTimes = Stream()
        noTimes.accept(AttributedString("有进度"), .invalid, through: 1, final: true)
        noTimes.accept(AttributedString("有进度。"), .invalid, through: 1, final: true)
        precondition(noTimes.committed == ["有进度"])
    }

    static func wordBoundaries() {
        var phrase = AttributedString("I think. ")
        phrase[AttributeScopes.SpeechAttributes.TimeRangeAttribute.self] = range(10, 10.5)
        var second = AttributedString("we should go.")
        second[AttributeScopes.SpeechAttributes.TimeRangeAttribute.self] = range(11.5, 13)
        phrase.append(second)
        let fragment = SpeechPreviewBuffer.Fragment(
            transcription: phrase, range: range(10, 13), text: String(phrase.characters)
        )
        let a = SpeechWordTiming.span(in: fragment.wordTimings, covering: 0..<7)
        let b = SpeechWordTiming.span(in: fragment.wordTimings, covering: 7..<18)
        precondition(a?.start == 0 && a?.duration == 0.5)
        precondition(b?.start == 1.5 && b?.duration == 1.5)
        precondition(SpeechWordTiming.span(in: fragment.wordTimings, covering: 0..<3) == nil)
    }

    static func shortContinuations() {
        let first = CaptionSegment(originalText: "我觉得。", startTime: 0, duration: 0.6)
        let tail = CaptionSegment(originalText: "明天可以早点出发。", startTime: 0.7, duration: 2)
        precondition(ConversationBoundary.shouldJoin(first, tail, probability: 0.15, advice: .automatic))
        precondition(ConversationBoundary.shouldJoin(first, tail, probability: nil, advice: .automatic,
                                                     continuousSpeech: true))
        precondition(!ConversationBoundary.shouldJoin(first, tail, probability: nil, advice: .automatic))
        precondition(!ConversationBoundary.shouldJoin(first, tail, probability: 0.91, advice: .automatic,
                                                      continuousSpeech: true))
        let lead = CaptionSegment(originalText: "I think", startTime: 0, duration: 0.6)
        precondition(ConversationBoundary.shouldJoin(lead, tail, probability: nil, advice: .automatic,
                                                     withinResult: true))
        let afterPause = CaptionSegment(originalText: "Let's move on.", startTime: 2, duration: 1)
        precondition(!ConversationBoundary.shouldJoin(lead, afterPause, probability: nil, advice: .automatic,
                                                      withinResult: true))
        precondition(!ConversationBoundary.shouldJoin(lead, tail, probability: nil, advice: .separate,
                                                      continuousSpeech: true))
        print("重叠回传、词级停顿与短句保护检查通过")
    }
}
