import CoreMedia
import Dispatch
import Foundation
import Observation
import Speech

// 在 macOS 26+ 上运行：
// xcrun swiftc -target "$(uname -m)-apple-macos26.0" Sources/Models/CaptionText.swift Sources/Models/ConversationBoundary.swift \
//   Sources/Models/CaptionSpeaker.swift Sources/Models/CaptionSegment.swift Sources/Models/LiveCaptionSegment.swift \
//   Sources/Models/TranscriptSession.swift Sources/Services/ConversationMemory.swift \
//   Sources/Services/SpeechPreviewBuffer.swift Sources/Views/LiveCaptionReveal.swift \
//   Tests/SpeechPreviewRegression.swift -o /tmp/cueweft-preview && /tmp/cueweft-preview
@main
struct SpeechPreviewRegression {
    private static func time(_ seconds: Double) -> CMTime {
        CMTime(seconds: seconds, preferredTimescale: 1000)
    }

    private static func range(_ start: Double, _ end: Double) -> CMTimeRange {
        CMTimeRange(start: time(start), end: time(end))
    }

    private struct Stream {
        var buffer = SpeechPreviewBuffer()
        var committed: [String] = []
        var pending: [String] { buffer.fragments.map(\.text) }

        mutating func push(_ text: String, _ start: Double, _ end: Double, through: Double = 0) {
            accept(AttributedString(text), range(start, end), through: through, final: through >= end)
        }

        mutating func accept(_ text: AttributedString, _ span: CMTimeRange, through: Double, final: Bool) {
            let batch = buffer.apply(text, range: span, finalizedTo: time(through), isFinal: final)
            committed.append(contentsOf: batch.map(\.text))
        }
    }

    static func main() {
        repeatedResults()
        implicitFinalization()
        overlappingResults()
        crossingWord()
        singleTimestamp()
        missingTiming()
        clearDuringSpeech()
        cumulativeCorrections()
        untimedPunctuation()
        sameWordsAtDifferentTimes()
        overlappingWithoutWordTimes()
        randomizedRevisions()
        longSpeech()
        translationReveal()
        conversationBoundaries()
        segmentationParser()
        independentTranslationUpdates()
        previewHandoff()
        print("字幕时间线回归检查通过")
    }

    private static func repeatedResults() {
        var stream = Stream()
        stream.push("试", 0, 1)
        stream.push("试一下", 0, 2)
        stream.push("试一下", 0, 2, through: 2)
        stream.push("试一下", 0, 2, through: 2)
        stream.push("试一", 0, 1.5)
        precondition(stream.committed == ["试一下"] && stream.pending.isEmpty)
        // 同样的文字来自下一段音频，必须保留。
        stream.push("试一下", 2, 4, through: 4)
        precondition(stream.committed == ["试一下", "试一下"] && stream.pending.isEmpty)
    }

    private static func implicitFinalization() {
        var stream = Stream()
        stream.push("甲", 0, 1)
        stream.push("乙", 1, 2)
        stream.push("丙", 2, 3, through: 1)
        precondition(stream.committed == ["甲"] && stream.pending == ["乙", "丙"])
        stream.push("丙。", 2, 3, through: 3)
        precondition(stream.committed == ["甲", "乙", "丙。"] && stream.pending.isEmpty)
        stream.push("旧稿", 0, 3)
        precondition(stream.pending.isEmpty)
    }

    private static func overlappingResults() {
        var stream = Stream()
        stream.push("甲乙丙", 0, 3)
        stream.push("甲乙", 0, 2, through: 2)
        precondition(stream.committed == ["甲乙"] && stream.pending == ["丙"])
        stream.push("甲乙丙丁", 0, 4, through: 4)
        precondition(stream.committed == ["甲乙", "丙丁"] && stream.pending.isEmpty)
        stream.push("戊", 4, 5)
        stream.push(".", 5, 6, through: 6)
        precondition(stream.committed.last == "戊" && stream.pending.isEmpty)
    }

    private static func crossingWord() {
        var stream = Stream()
        var phrase = AttributedString("")
        for (word, start, end) in [("甲", 0.0, 1.1), ("乙", 1.1, 2.1), ("丙", 2.1, 3.0)] {
            var part = AttributedString(word)
            part[AttributeScopes.SpeechAttributes.TimeRangeAttribute.self] = range(start, end)
            phrase.append(part)
        }
        stream.accept(phrase, range(0, 3), through: 0, final: false)
        stream.push("乙改", 1, 2.2, through: 2.2)
        precondition(stream.committed == ["甲", "乙改"] && stream.pending == ["丙"])
    }

    private static func singleTimestamp() {
        var stream = Stream()
        var phrase = AttributedString("开头中间结尾")
        phrase[AttributeScopes.SpeechAttributes.TimeRangeAttribute.self] = range(0, 6)
        stream.accept(phrase, range(0, 6), through: 0, final: false)
        stream.push("中间", 2, 4, through: 4)
        precondition(stream.committed == ["开头", "中间"] && stream.pending == ["结尾"])
        stream.push("结尾", 4, 6, through: 6)
        stream.accept(AttributedString("结尾"), .invalid, through: 6, final: true)
        precondition(stream.committed == ["开头", "中间", "结尾"] && stream.pending.isEmpty)
    }

    private static func missingTiming() {
        var stream = Stream()
        stream.push("尾句", 0, 1)
        stream.accept(AttributedString("尾句"), .invalid, through: 0, final: true)
        precondition(stream.committed == ["尾句"] && stream.pending.isEmpty)
        stream.accept(AttributedString("下句"), .invalid, through: 0, final: false)
        precondition(stream.pending == ["下句"])
        stream.accept(AttributedString("下句"), .invalid, through: 0, final: true)
        precondition(stream.committed == ["尾句", "下句"] && stream.pending.isEmpty)
    }

    private static func clearDuringSpeech() {
        var stream = Stream()
        stream.push("之前说的", 0, 2)
        stream.buffer.discardPreview()
        stream.push("之前说的。", 0, 2, through: 2)
        precondition(stream.pending.isEmpty && stream.committed.isEmpty)
        stream.push("之前说的后半句", 0, 4, through: 4)
        precondition(stream.committed == ["后半句"])
        stream.push("之前说的", 4, 5, through: 5)
        precondition(stream.committed == ["后半句", "之前说的"])
    }

    private static func cumulativeCorrections() {
        var stream = Stream()
        stream.push("今天", 0, 1, through: 1)
        stream.push("天气", 1, 2, through: 2)
        stream.push("今天天气很", 0, 3)
        precondition(stream.pending == ["很"])
        stream.push("今天天气很好", 0, 4, through: 4)
        stream.push("今天天气很好。", 0, 4, through: 4)
        precondition(stream.committed == ["今天", "天气", "很好"] && stream.pending.isEmpty)
        stream.push("今天，天气很好。明天呢？", 0, 6, through: 6)
        precondition(stream.committed.last == "明天呢？" && stream.pending.isEmpty)
    }

    private static func untimedPunctuation() {
        var stream = Stream()
        stream.push("第一", 0, 1)
        stream.push("句", 1, 2)
        stream.accept(AttributedString("第一句。"), .invalid, through: 2, final: true)
        stream.accept(AttributedString("第一句"), .invalid, through: 2, final: true)
        precondition(stream.committed == ["第一句。"] && stream.pending.isEmpty)
        stream.push("第二句", 2, 4)
        stream.accept(AttributedString("第二句！"), .invalid, through: 0, final: true)
        precondition(stream.committed == ["第一句。", "第二句！"] && stream.pending.isEmpty)
    }

    private static func sameWordsAtDifferentTimes() {
        var stream = Stream()
        for i in 0..<100 {
            let start = Double(i)
            stream.push("好", start, start + 1)
            stream.push("好", start, start + 1, through: start + 1)
            stream.push("好", start, start + 1, through: start + 1)
        }
        precondition(stream.committed == Array(repeating: "好", count: 100))
        precondition(stream.pending.isEmpty)
    }

    private static func overlappingWithoutWordTimes() {
        var stream = Stream()
        stream.push("Hello.", 0, 1, through: 1)
        stream.push("Hello, everyone!", 0, 2, through: 2)
        stream.push("Next", 1.99, 3, through: 3)
        precondition(stream.committed == ["Hello.", "everyone!", "Next"])
        precondition(stream.pending.isEmpty)
    }

    private static func randomizedRevisions() {
        var seed: UInt64 = 1927
        func next(_ upper: Int) -> Int {
            seed = seed &* 6364136223846793005 &+ 1
            return Int(seed >> 32) % upper
        }

        for _ in 0..<100 {
            var stream = Stream()
            var expected: [String] = []
            for i in 0..<50 {
                let start = Double(i)
                let word = ["甲", "甲", "丙", "丁"][next(4)]
                stream.push("待修改", start, start + 1)
                stream.push(word, start, start + 1)
                expected.append(word)
                let marker = Double(next(i + 2))
                stream.push(word, start, start + 1, through: marker)
                if marker > 0 { stream.push("过期", 0, marker, through: marker) }
                precondition(stream.committed + stream.pending == expected)
            }
        }
    }

    private static func translationReveal() {
        let now = ContinuousClock().now
        let firstFrame = now.advanced(by: .milliseconds(16))
        for text in ["好", "你好，世界！", "Hello 👋🏽", String(repeating: "长句翻译", count: 300)] {
            // 缓存命中时译文与气泡同帧出现，仍应与随后回填的字幕共用同一渐显进度。
            var cached = LiveCaptionReveal(visibleText: text, startedAt: now, now: firstFrame)
            var regular = LiveCaptionReveal()
            regular.update(text, at: now)
            precondition(!cached.batches.isEmpty && cached.batches.count <= 6)
            precondition(cached.batches.map(\.range) == regular.batches.map(\.range))
            precondition(cached.batches.map(\.start) == regular.batches.map(\.start))
            precondition(cached.batches.flatMap { $0.range } == Array(0..<text.count))
            cached.finish()
            cached.update(text, at: firstFrame)
            precondition(cached.batches.isEmpty && cached.text == text)
        }

        let past = now.advanced(by: LiveCaptionReveal.maximumDuration)
        let old = LiveCaptionReveal(visibleText: "旧译文", startedAt: now, now: past)
        precondition(old.batches.isEmpty && old.text == "旧译文")
        var corrected = LiveCaptionReveal(visibleText: "甲乙丙")
        corrected.update("甲丁丙", at: now)
        precondition(corrected.batches.map(\.range) == [1..<2])
        corrected.showImmediately("甲丁丙")
        precondition(corrected.deadline == nil)
    }

    private static func independentTranslationUpdates() {
        let now = ContinuousClock().now
        let row = LiveCaptionSegment(CaptionSegment(originalText: "你好", startTime: 1))
        let other = LiveCaptionSegment(CaptionSegment(originalText: "你好", startTime: 2))
        let id = row.id
        withObservationTracking {
            _ = row.originalText
            _ = row.speaker
            _ = other.translation.content
        } onChange: {
            preconditionFailure("译文更新影响了原文或另一句")
        }
        row.translation.begin()
        precondition(row.translation.content.status == .pending)
        row.translation.complete(nil)
        precondition(row.translation.content.status == .failed)
        row.translation.begin()
        let refreshed = DispatchSemaphore(value: 0)
        withObservationTracking {
            _ = row.translation.content
        } onChange: {
            refreshed.signal()
        }
        row.translation.complete("Hello", at: now)
        precondition(refreshed.wait(timeout: .now()) == .success)
        let archived = row.snapshot
        row.translation.complete("Hello", at: now.advanced(by: .seconds(1)))
        precondition(row.translation.content.startedAt == now)
        row.translation.polish("Hi")
        precondition(row.id == id && row.originalText == "你好" && row.snapshot.displayTranslatedText == "Hi")
        precondition(archived.displayTranslatedText == "Hello" && other.snapshot.translatedText == nil)
    }

    private static func previewHandoff() {
        let preview = LivePreviewState()
        preview.update("Hello", awaitingSegmentation: false)
        let draft = preview.drafts[0]
        let changed = DispatchSemaphore(value: 0)
        withObservationTracking {
            _ = preview.drafts
        } onChange: {
            changed.signal()
        }
        preview.update("Hello world", awaitingSegmentation: true)
        precondition(changed.wait(timeout: .now()) == .timedOut)
        precondition(preview.drafts[0] === draft && draft.awaitingSegmentation)
        preview.update("", awaitingSegmentation: false)
        precondition(changed.wait(timeout: .now()) == .success)
        precondition(preview.drafts.isEmpty && draft.text == "Hello world")

        var reveal = LiveCaptionReveal(visibleText: "Hello ")
        let now = ContinuousClock().now
        reveal.update("Hello world", at: now)
        precondition(reveal.portion("Hello ", startingAt: 0) == nil)
        let part = reveal.portion("world", startingAt: 6)
        precondition(part?.batches.first?.start == now)
        precondition(part?.batches.flatMap { $0.range } == Array(0..<5))
    }

    private static func conversationBoundaries() {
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

    private static func segmentationParser() {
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

    private static func longSpeech() {
        var stream = Stream()
        let text = String(repeating: "连续发言", count: 500)
        stream.push(text, 0, 7.9)
        precondition(stream.buffer.finalizationBoundary(after: 0) == nil)
        stream.push(text, 0, 8.2)
        precondition(stream.buffer.finalizationBoundary(after: 0) != nil)
        stream.push(text, 0, 8.2, through: 8.2)
        precondition(stream.committed == [text] && stream.pending.isEmpty)
    }
}
