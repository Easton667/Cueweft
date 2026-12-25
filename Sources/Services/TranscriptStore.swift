import Combine
import Foundation
import OSLog

/// 字幕会话持久化存储（JSON 文件，位于 Documents/Transcripts）
@MainActor
final class TranscriptStore: ObservableObject {

    @Published private(set) var sessions: [TranscriptSession] = []
    @Published private(set) var isLoading = true
    var onDelete: ((UUID) -> Void)?

    private var changedDuringLoad: Set<UUID> = []
    private var queuedWrites: [UUID: TranscriptWrite] = [:]

    private let directoryURL: URL
    private let diskQueue = DispatchQueue(label: "com.example.cueweft.transcripts", qos: .utility)
    private let logger = Logger(subsystem: "com.example.cueweft", category: "TranscriptStore")

    convenience init() {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        self.init(directoryURL: documents.appendingPathComponent("Transcripts", isDirectory: true))
    }

    init(directoryURL: URL) {
        self.directoryURL = directoryURL
        loadSessions()
    }

    func save(_ session: TranscriptSession) {
        upsert(session)
        enqueueWrite(session)
    }

    private func enqueueWrite(_ session: TranscriptSession) {
        if isLoading { changedDuringLoad.insert(session.id) }
        let id = session.id
        if queuedWrites[id]?.replaceIfPending(session) == true { return }
        let write = TranscriptWrite(session)
        queuedWrites[id] = write
        let url = fileURL(for: session)
        diskQueue.async { [weak self, logger] in
            guard let snapshot = write.take() else { return }
            defer {
                Task { @MainActor [weak self] in
                    guard self?.queuedWrites[id] === write else { return }
                    self?.queuedWrites.removeValue(forKey: id)
                }
            }
            do {
                let encoder = JSONEncoder()
                encoder.dateEncodingStrategy = .iso8601
                let data = try encoder.encode(snapshot)
                try data.write(to: url, options: .atomic)
            } catch {
                logger.error("保存记录失败：\(error.localizedDescription)")
            }
        }
    }

    /// 只更新尚在历史中的记录。异步字幕结果不能重建已删除的会话。
    func update(_ id: UUID, _ change: (inout TranscriptSession) -> Void) {
        guard let original = sessions.first(where: { $0.id == id }) else { return }
        var updated = original
        change(&updated)
        guard updated != original else { return }
        save(updated)
    }

    /// 续录期间旧译文可能刚写回，必须基于最新记录追加。原记录已删除时另存本批。
    @discardableResult
    func archive(_ batch: TranscriptSession, continuing parent: UUID?) -> TranscriptSession {
        if let existing = sessions.first(where: { $0.containsRecording(batch.id) }) { return existing }
        let record = sessions.first(where: { $0.id == parent })?.appending(batch) ?? batch
        save(record)
        return record
    }

    func updateSpeakerNames(_ names: [Int: String], for recordingID: UUID) {
        guard let session = sessions.first(where: { $0.containsRecording(recordingID) }) else { return }
        update(session.id) { record in
            record.speakerNames = (record.speakerNames ?? [:]).merging(names) { _, latest in latest }
        }
    }

    func setSummary(_ summary: String, for snapshot: TranscriptSession, overwrite: Bool) {
        update(snapshot.id) { record in
            guard record.segments.last?.id == snapshot.segments.last?.id,
                  record.segments.count == snapshot.segments.count,
                  overwrite || record.summary == nil else { return }
            record.summary = summary
        }
    }

    func updateSegment(_ segmentID: UUID, in sessionID: UUID, _ change: (inout CaptionSegment) -> Void) {
        guard let row = sessions.firstIndex(where: { $0.containsRecording(sessionID) }),
              let index = sessions[row].segments.lastIndex(where: { $0.id == segmentID }) else { return }
        var updated = sessions[row].segments[index]
        change(&updated)
        guard updated != sessions[row].segments[index] else { return }
        sessions[row].segments[index] = updated
        enqueueWrite(sessions[row])
    }

    /// 按 id 覆盖或插入，并维持按开始时间倒序
    private func upsert(_ session: TranscriptSession) {
        if let index = sessions.firstIndex(where: { $0.id == session.id }) {
            sessions[index] = session
            return
        }
        let index = sessions.firstIndex(where: { $0.startedAt < session.startedAt }) ?? sessions.endIndex
        sessions.insert(session, at: index)
    }

    func delete(_ session: TranscriptSession) {
        guard let index = sessions.firstIndex(where: { $0.id == session.id }) else { return }
        let removed = sessions.remove(at: index)
        onDelete?(removed.id)
        if isLoading { changedDuringLoad.insert(removed.id) }
        // 后续同 ID 的保存也必须排在删除之后，不能更新删除之前的待写快照。
        queuedWrites.removeValue(forKey: removed.id)
        let url = fileURL(for: removed)
        // 删除与写盘按同样的提交顺序执行，避免在途写入重新创建文件。
        diskQueue.async { [weak self, logger] in
            do {
                try FileManager.default.removeItem(at: url)
            } catch let error as CocoaError where error.code == .fileNoSuchFile {
                return
            } catch {
                logger.error("删除记录失败：\(error.localizedDescription)")
                Task { @MainActor [weak self] in
                    guard let self, !self.sessions.contains(where: { $0.id == removed.id }) else { return }
                    self.upsert(removed)
                }
            }
        }
    }

    private func loadSessions() {
        let directory = directoryURL
        diskQueue.async { [weak self, logger] in
            let loaded = Self.readSessions(in: directory, logger: logger)
            Task { @MainActor [weak self] in
                guard let self else { return }
                // 启动期间刚保存或已删除的记录优先于读盘之前的状态。
                let previous = loaded.filter { !self.changedDuringLoad.contains($0.id) }
                self.sessions = self.sessions.isEmpty
                    ? previous
                    : (self.sessions + previous).sorted { $0.startedAt > $1.startedAt }
                self.changedDuringLoad.removeAll()
                self.isLoading = false
            }
        }
    }

    private nonisolated static func readSessions(in directory: URL, logger: Logger) -> [TranscriptSession] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let urls = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            var result: [TranscriptSession] = []
            for url in urls where url.pathExtension == "json" {
                autoreleasepool {
                    do {
                        let data = try Data(contentsOf: url)
                        let session = try decoder.decode(TranscriptSession.self, from: data)
                        result.append(session)
                        try removeLegacyLocation(from: data, at: url)
                    } catch {
                        logger.error("读取或整理单条历史记录失败：\(error.localizedDescription)")
                    }
                }
            }
            return result.sorted { $0.startedAt > $1.startedAt }
        } catch {
            logger.error("打开历史目录失败：\(error.localizedDescription)")
            return []
        }
    }

    // 在读盘队列原地完成旧字段清理，不能另排写入任务覆盖更新后的内容。
    private nonisolated static func removeLegacyLocation(from data: Data, at url: URL) throws {
        guard data.range(of: Data("\"locationName\"".utf8)) != nil,
              var json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              json.removeValue(forKey: "locationName") != nil else { return }
        let sanitized = try JSONSerialization.data(withJSONObject: json)
        try sanitized.write(to: url, options: .atomic)
    }

    private func fileURL(for session: TranscriptSession) -> URL {
        directoryURL.appendingPathComponent("\(session.id.uuidString).json")
    }
}
/// 写盘前只保留该记录的最新快照。取走后不能再替换，后续修改会排到串行队列末尾。
private final class TranscriptWrite: @unchecked Sendable {
    private let lock = NSLock()
    private var snapshot: TranscriptSession?

    init(_ session: TranscriptSession) { snapshot = session }

    func replaceIfPending(_ session: TranscriptSession) -> Bool {
        lock.withLock {
            guard snapshot != nil else { return false }
            snapshot = session
            return true
        }
    }

    func take() -> TranscriptSession? {
        lock.withLock {
            defer { snapshot = nil }
            return snapshot
        }
    }
}
