import Foundation

enum TranscriptionProvider: String {
    case hosted, onDevice, appleSpeech

    var name: String {
        switch self {
        case .hosted: return "Jotring Cloud"
        case .onDevice: return "Cactus Whistle"
        case .appleSpeech: return "Apple Speech"
        }
    }

    var isLocal: Bool { self != .hosted }

    static func selection(for storedValue: String?) -> Self {
        storedValue.flatMap(Self.init(rawValue:)) ?? .onDevice
    }

    static var selected: Self {
        selection(for: UserDefaults.standard.string(forKey: "voice.provider"))
    }
}

enum TranscriptionFailure: Error {
    case noSpeech, unreadable

    var message: String {
        switch self {
        case .noSpeech: return "No speech was recognized in this recording."
        case .unreadable: return "Couldn’t read the transcription."
        }
    }
}
