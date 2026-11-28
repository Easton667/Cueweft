import Foundation

/// 同一场会话内稳定的说话人编号和声别；显示姓名变化时编号保持不变。
struct CaptionSpeaker: Codable, Hashable {
    let number: Int
    let gender: SpeakerGender

    var fallbackName: String { "说话人 \(number)" }

    func describedName(_ name: String) -> String {
        gender == .unknown ? name : "\(name) · \(gender.title)"
    }
}

enum SpeakerGender: String, Codable, Hashable {
    case male
    case female
    case unknown

    var title: String {
        switch self {
        case .male: return "男声"
        case .female: return "女声"
        case .unknown: return ""
        }
    }
}
