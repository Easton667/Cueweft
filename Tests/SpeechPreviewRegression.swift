import CoreMedia
import Dispatch
import Foundation
import Observation
import Speech

// 在 macOS 26+ 上运行：
// xcrun swiftc -target "$(uname -m)-apple-macos26.0" Sources/Models/CaptionText.swift Sources/Models/ConversationBoundary.swift \
//   Sources/Models/CaptionSpeaker.swift Sources/Models/CaptionSegment.swift Sources/Models/LiveCaptionSegment.swift \
//   Sources/Models/TranscriptSession.swift Sources/Services/ConversationMemory.swift \
//   Sources/Models/CaptionLanguagePolicy.swift Sources/Services/SpeechResultTimeline.swift Tests/BilingualRegression.swift \
//   Sources/Services/SpeechPreviewBuffer.swift Sources/Views/LiveCaptionReveal.swift \
//   Tests/ConversationRegression.swift Tests/SpeechPreviewRegression.swift -o /tmp/cueweft-preview && /tmp/cueweft-preview
@main
struct SpeechPreviewRegression {
    static func time(_ seconds: Double) -> CMTime {
        CMTime(seconds: seconds, preferredTimescale: 1000)
    }

    static func range(_ start: Double, _ end: Double) -> CMTimeRange {
        CMTimeRange(start: time(start), end: time(end))
    }

    struct Stream {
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
        bilingualRecognition()
        repeatedResults()
        shiftedReplay()
        untimedReplay()
        wordBoundaries()
        shortContinuations()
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
