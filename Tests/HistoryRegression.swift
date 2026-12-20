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
