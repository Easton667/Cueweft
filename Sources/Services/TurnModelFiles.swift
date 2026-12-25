import CryptoKit
import Foundation

/// 固定仓库版本及每个文件的 SHA-256，模型只存放在系统可回收的缓存中。
actor TurnModelFiles {
    static let shared = TurnModelFiles()
    struct Asset: Sendable {
        let source: String
        let folder: String
        let hashes: [String: String]
    }

    private static let vad = Asset(
        source: "https://huggingface.co/FluidInference/silero-vad-coreml/resolve/b419383c55c110e2c9271fa6ee0ea83d03c70d96",
        folder: "silero-vad-unified-256ms-v6.2.1.mlmodelc",
        hashes: [
            "analytics/coremldata.bin": "8067594eb3126ab8318af507f0c00cabfed40d5fedb8a0ee5075dd02e903d909",
            "coremldata.bin": "7db35a4fd995222a7fb0129713473b15d1462572ab4a2e5e4d56bcaad9e40f41",
            "metadata.json": "2740be542c611e1ba358e1849b4e265c65cdf0b17192767e1e5de86a31ac94d6",
            "model.mil": "c6a9d1bf22d413265da0a07a1d14151c3ea2fad296b3aa5859275b33ef1c3270",
            "weights/weight.bin": "53ecc8b5081146140ab654c89109cf001f2183abddd7a2411c5081feeffff063",
        ]
    )

    private static let turn = Asset(
        source: "https://huggingface.co/aufklarer/Smart-Turn-v3.2-CoreML/resolve/75f069717f500947195fa1945c46ddb472559cff",
        folder: "smart_turn.mlmodelc",
        hashes: [
            "analytics/coremldata.bin": "1646746d0029e78d26be065e62602d4f89e51013ec238b653adf7d7d21057f89",
            "coremldata.bin": "9245ac99889c9d738cba6c89da9e851fd16488bf8effbc15a109d06b401c9383",
            "model.mil": "41a6d9ac0f7d01d738e56ecdf4435e55f139591541b7cf1a4dba6b9ce2f1c9ef",
            "weights/weight.bin": "b6295316741a0149e1fcab7cdf030e1b9bfb0eef778207accee91a2a9703a39c",
        ]
    )

    func prepare() async throws -> (vad: URL, turn: URL) {
        let root = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("CueweftTurns-v1", isDirectory: true)
        let vad = try await install(Self.vad, in: root)
        let turn = try await install(Self.turn, in: root)
        return (vad, turn)
    }

    private func install(_ asset: Asset, in root: URL) async throws -> URL {
        let directory = root.appendingPathComponent(asset.folder, isDirectory: true)
        for (name, expected) in asset.hashes.sorted(by: { $0.key < $1.key }) {
            try Task.checkCancellation()
            let file = directory.appendingPathComponent(name)
            if let data = try? Data(contentsOf: file, options: .mappedIfSafe), digest(data) == expected { continue }
            guard let url = URL(string: "\(asset.source)/\(asset.folder)/\(name)") else { throw URLError(.badURL) }
            let data = try await download(url, expected: expected)
            try Task.checkCancellation()
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: file, options: .atomic)
        }
        return directory
    }

    // 用临时文件接收权重，避免整份下载和 URL 缓存同时占用内存。
    private func download(_ url: URL, expected: String) async throws -> Data {
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        for attempt in 0...2 {
            do {
                try Task.checkCancellation()
                let (temporary, response) = try await URLSession.shared.download(for: request)
                defer { try? FileManager.default.removeItem(at: temporary) }
                guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
                let data = try Data(contentsOf: temporary, options: .mappedIfSafe)
                guard digest(data) == expected else { throw URLError(.cannotDecodeContentData) }
                return data
            } catch {
                try Task.checkCancellation()
                guard attempt < 2 else { throw error }
                try await Task.sleep(for: .seconds(attempt + 1))
            }
        }
        throw URLError(.cannotLoadFromNetwork)
    }

    private func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
