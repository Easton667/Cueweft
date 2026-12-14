import Foundation

/// 只共享广播状态和会话标识，PCM 仍走本机 TCP。
struct BroadcastPresence: Codable {
    let id: UUID
    let isBroadcasting: Bool
    let updatedAt: Date

    static let groupIdentifier = "group.com.example.cueweft"
    private static var fileURL: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupIdentifier)?
            .appendingPathComponent("broadcast-presence.json")
    }

    var isFresh: Bool {
        let age = Date().timeIntervalSince(updatedAt)
        return age >= -1 && age < 7
    }

    static func readForMonitor() async -> Self? {
        await Task.detached(priority: .utility) { Self.read() }.value
    }

    static func read() -> Self? {
        guard let url = fileURL, let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }

    static func write(id: UUID, isBroadcasting: Bool) {
        guard let url = fileURL else { return }
        let status = Self(id: id, isBroadcasting: isBroadcasting, updatedAt: Date())
        guard let data = try? JSONEncoder().encode(status) else { return }
        try? data.write(to: url, options: .atomic)
    }
}
