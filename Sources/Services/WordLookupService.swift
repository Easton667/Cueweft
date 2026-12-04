import Foundation

/// 单词释义结果
struct WordLookupResult {
    let word: String
    let definition: String
    let source: String
    var sourceURL: URL? = nil
    var licenseName: String? = nil
    var licenseURL: URL? = nil
}

/// 单词释义：优先用当前 AI 引擎解释，用户也可主动选择在线词典。
struct WordLookupService {
    let aiService: AIService

    func lookupUsingAI(word: String, sentence: String) async -> WordLookupResult? {
        guard let explanation = await aiService.explainWord(word, sentence: sentence) else { return nil }
        return WordLookupResult(word: word, definition: explanation, source: "AI 解释")
    }

    static func canLookUpOnline(_ word: String) -> Bool {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz-'")
        return !word.isEmpty && word.unicodeScalars.allSatisfy(allowed.contains)
    }

    // MARK: - 免费在线词典

    /// dictionaryapi.dev：免费、无需 API Key，提供英文释义
    static func lookupOnline(word: String) async -> WordLookupResult? {
        guard canLookUpOnline(word), let encoded = word.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let url = URL(string: "https://api.dictionaryapi.dev/api/v2/entries/en/\(encoded)") else {
            return nil
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { return nil }
            let entries = try JSONDecoder().decode([Entry].self, from: data)
            guard let entry = entries.first,
                  let meaning = entry.meanings.first,
                  let definition = meaning.definitions.first else { return nil }

            var lines: [String] = []
            if let phonetic = entry.phonetic ?? entry.phonetics?.compactMap(\.text).first, !phonetic.isEmpty {
                lines.append(phonetic)
            }
            var meaningLine = ""
            if let partOfSpeech = meaning.partOfSpeech, !partOfSpeech.isEmpty {
                meaningLine += "\(partOfSpeech). "
            }
            meaningLine += definition.definition
            lines.append(meaningLine)
            if let example = definition.example, !example.isEmpty {
                lines.append("例句：\(example)")
            }
            return WordLookupResult(
                word: word,
                definition: lines.joined(separator: "\n"),
                source: "Free Dictionary（英文释义）",
                sourceURL: entry.sourceUrls?.compactMap(httpsURL).first ?? URL(string: "https://dictionaryapi.dev/"),
                licenseName: entry.license?.name,
                licenseURL: (entry.license?.url).flatMap(httpsURL)
            )
        } catch {
            return nil
        }
    }

    private static func httpsURL(_ value: String) -> URL? {
        guard let url = URL(string: value), url.scheme == "https", url.host != nil else { return nil }
        return url
    }

    private struct Entry: Decodable {
        struct License: Decodable {
            let name: String?
            let url: String?
        }

        let sourceUrls: [String]?
        let license: License?
        struct Phonetic: Decodable {
            let text: String?
        }
        struct Meaning: Decodable {
            struct Definition: Decodable {
                let definition: String
                let example: String?
            }
            let partOfSpeech: String?
            let definitions: [Definition]
        }
        let phonetic: String?
        let phonetics: [Phonetic]?
        let meanings: [Meaning]
    }
}
