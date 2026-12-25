import Foundation

@main
@MainActor
struct HistoryRegression {
    static func main() async throws {
        try await translationCancellation()
        let files = FileManager.default
        let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: directory) }

        let old = recording("旧记录")
        let fresh = recording("刚结束的录音")
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let oldURL = directory.appendingPathComponent("\(old.id).json")
        let newURL = directory.appendingPathComponent("\(fresh.id).json")
        try encoder.encode(old).write(to: oldURL)
        let store = TranscriptStore(directoryURL: directory)
        store.save(fresh)
        try await waitUntil { !store.isLoading }
        precondition(Set(store.sessions.map(\.id)) == [old.id, fresh.id] && store.sessions.count == 2)

        // 连续回填同一条记录的译文，同时删除另一条有在途修改的记录。
        for i in 0..<200 {
            store.updateSegment(fresh.segments[0].id, in: fresh.id) { $0.translatedText = "译文\(i)" }
            store.update(old.id) { $0.summary = "摘要\(i)" }
        }
        store.delete(old)
        store.update(old.id) { $0.summary = "迟到结果" }
        store.update(fresh.id) { $0.summary = "结束" }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        try await waitUntil {
            guard !files.fileExists(atPath: oldURL.path), let data = try? Data(contentsOf: newURL),
                  let value = try? decoder.decode(TranscriptSession.self, from: data) else { return false }
            return value.summary == "结束" && value.segments[0].translatedText == "译文199"
        }
        precondition(!files.fileExists(atPath: oldURL.path))
        let reopened = TranscriptStore(directoryURL: directory)
        try await waitUntil { !reopened.isLoading }
        precondition(reopened.sessions.count == 1 && reopened.sessions.first?.id == fresh.id)
        let subsequent = recording("继续识别")
        let combined = reopened.archive(subsequent, continuing: fresh.id)
        precondition(combined.id == fresh.id && combined.segments.count == 2)
        precondition(combined.summary == nil && combined.continuations?.first?.previousSummary == "结束")
        precondition(combined.containsRecording(subsequent.id))
        precondition(combined.exportText().contains("继续录制"))
        reopened.setSummary("过期摘要", for: fresh, overwrite: true)
        precondition(reopened.sessions[0].summary == nil)
        reopened.updateSegment(subsequent.segments[0].id, in: subsequent.id) { $0.translatedText = "tail" }
        reopened.updateSpeakerNames([2: "Alice"], for: subsequent.id)
        let duplicate = reopened.archive(subsequent, continuing: fresh.id)
        precondition(duplicate.segments.count == 2 && duplicate.segments.last?.translatedText == "tail")
        precondition(duplicate.nextSpeakerNumber == 3)
        try await waitUntil {
            guard let data = try? Data(contentsOf: newURL),
                  let record = try? decoder.decode(TranscriptSession.self, from: data) else { return false }
            return record.segments.last?.translatedText == "tail" && record.speakerNames?[2] == "Alice"
        }
        let again = TranscriptStore(directoryURL: directory)
        try await waitUntil { !again.isLoading }
        precondition(again.sessions.count == 1 && again.sessions[0].containsRecording(subsequent.id))
        precondition(again.sessions[0].continuations?.first?.previousSummary == "结束")
        var detached: UUID?
        again.onDelete = { detached = $0 }
        again.delete(again.sessions[0])
        precondition(detached == fresh.id)
        let newBatch = recording("原会话已被删除")
        let independent = again.archive(newBatch, continuing: fresh.id)
        precondition(independent.id == newBatch.id && !independent.containsRecording(fresh.id))
        let independentURL = directory.appendingPathComponent("\(newBatch.id).json")
        try await waitUntil { files.fileExists(atPath: independentURL.path) }
        precondition(!files.fileExists(atPath: newURL.path))
        print("历史续录、去重、迟到译文、已删除记录及旧摘要隔离检查通过")
        print("历史加载、连续回填、删除与重启检查通过")
    }

    /// 不注入系统翻译会话，验证排队、合并和取消，不下载模型。
    private static func translationCancellation() async throws {
        let service = TranslationService()
        let zh = Locale.Language(identifier: "zh-Hans")
        let en = Locale.Language(identifier: "en-US")
        let pair = TranslationLanguagePair(source: zh, target: en)
        service.setLanguagePair(source: zh, target: en)
        var completed: Set<Int> = []
        let requests = (0..<8).map { index in
            Task { @MainActor in
                let result = await service.translate("同一句", for: pair)
                precondition(result == nil)
                completed.insert(index)
            }
        }
        try await Task.sleep(for: .milliseconds(20))
        requests[2].cancel()
        requests[5].cancel()
        try await waitUntil { completed.count >= 2 }
        precondition(completed == [2, 5])
        service.setLanguagePair(source: en, target: en)
        try await waitUntil { completed.count == requests.count }
        let passthrough = await service.translate("test", for: TranslationLanguagePair(source: en, target: en))
        precondition(passthrough == "test")
        print("翻译排队和单独取消检查通过")
    }

    private static func recording(_ text: String) -> TranscriptSession {
        TranscriptSession(
            startedAt: Date(), endedAt: Date(), sourceLanguageIdentifier: "zh-Hans",
            targetLanguageIdentifier: "en-US", segments: [CaptionSegment(originalText: text, startTime: 0)]
        )
    }

    private static func waitUntil(_ ready: () -> Bool) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(10))
        while !ready() {
            precondition(clock.now < deadline, "历史记录读写超时")
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}
