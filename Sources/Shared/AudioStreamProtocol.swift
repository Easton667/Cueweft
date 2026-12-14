import Foundation

/// 主 App 与广播扩展之间的本地音频流协议（音频通过 localhost TCP 传输）
enum AudioStreamProtocol {
    /// 本地环回端口
    static let port: UInt16 = 51235
    static let broadcastExtensionID = "com.example.cueweft.broadcast"
    /// 统一音频格式：44.1 kHz / 16-bit / 单声道
    static let sampleRate: Double = 44100
    /// 单包长度上限（字节）
    static let maxPacketBytes = 1 << 20
    /// 广播扩展心跳间隔：长度为 0 的包只用于证明广播仍存活
    static let heartbeatInterval: TimeInterval = 1
    /// 超过该时间没有收到任何包（音频或心跳）即认为连接已失效
    static let streamTimeout: TimeInterval = 5
    /// 广播结束标记：用户停止共享时由扩展立即发送，主 App 收到后立刻收尾
    /// 不使用长度 0（那是心跳），用固定 4 字节负载与音频区分
    static let stopPayload = Data("STOP".utf8)
    static let stopPacket = Data([0, 0, 0, 4]) + stopPayload
}

/// 主 App 和广播扩展各自串行使用。容量耗尽时覆盖最旧的音频，出队后立即释放引用。
struct AudioBacklog<Element> {
    private var storage: [Element?]
    private var head = 0
    private var count = 0

    init(capacity: Int) {
        precondition(capacity > 0)
        storage = Array(repeating: nil, count: capacity)
    }

    var first: Element? { count == 0 ? nil : storage[head] }
    var isEmpty: Bool { count == 0 }

    mutating func append(_ element: Element) {
        let index = (head + count) % storage.count
        storage[index] = element
        if count == storage.count {
            head = (head + 1) % storage.count
        } else {
            count += 1
        }
    }

    mutating func popFirst() -> Element? {
        guard count > 0 else { return nil }
        let element = storage[head]
        storage[head] = nil
        head = (head + 1) % storage.count
        count -= 1
        return element
    }

    mutating func removeAll() {
        guard count > 0 else { return }
        self = Self(capacity: storage.count)
    }
}
