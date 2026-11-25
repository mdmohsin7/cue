import Foundation

@main
enum TranscriptionProvidersCheck {
    static func main() {
        for legacy in ["deepgram", "assemblyai", "unknown", nil] {
            precondition(TranscriptionProvider.selection(for: legacy) == .onDevice)
        }
        for current in [TranscriptionProvider.onDevice, .appleSpeech, .hosted] {
            precondition(TranscriptionProvider.selection(for: current.rawValue) == current)
        }
    }
}
