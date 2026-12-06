import AVFoundation
import Speech

enum AppleSpeech {
    enum Access {
        case ready, needsPermission, denied, restricted, unsupported

        var explanation: String {
            switch self {
            case .ready: return "Dictation uses this iPhone’s preferred language."
            case .needsPermission: return "Allow Speech Recognition to transcribe ring recordings on this iPhone."
            case .denied: return "Turn on Speech Recognition for Cue in iPhone Settings."
            case .restricted: return "Speech Recognition is restricted on this iPhone."
            case .unsupported: return "On-device recognition is unavailable for this language. Choose another provider."
            }
        }
    }

    private static var locale: Locale {
        let preferred = Locale(identifier: Locale.preferredLanguages.first ?? Locale.current.identifier)
        if preferred.languageCode == "en" && SFSpeechRecognizer(locale: preferred)?.supportsOnDeviceRecognition != true {
            return Locale(identifier: "en-US")
        }
        return preferred
    }

    static var access: Access {
        guard SFSpeechRecognizer(locale: locale)?.supportsOnDeviceRecognition == true else { return .unsupported }
        switch SFSpeechRecognizer.authorizationStatus() {
        case .authorized: return .ready
        case .notDetermined: return .needsPermission
        case .denied: return .denied
        case .restricted: return .restricted
        @unknown default: return .restricted
        }
    }

    static func requestPermission(completion: @escaping () -> Void) {
        guard access == .needsPermission else { completion(); return }
        SFSpeechRecognizer.requestAuthorization { _ in DispatchQueue.main.async { completion() } }
    }

    static func transcribe(_ file: URL, hints: [String]) async throws -> String {
        guard access == .ready else { throw CocoaError(.fileReadNoPermission) }
        guard let recognizer = SFSpeechRecognizer(locale: locale), recognizer.isAvailable else {
            throw CocoaError(.featureUnsupported)
        }
        let audio = try AVAudioFile(forReading: file)
        let duration = Double(audio.length) / audio.processingFormat.sampleRate
        let request = SFSpeechURLRecognitionRequest(url: file)
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = false
        request.taskHint = .dictation
        request.contextualStrings = hints

        let results = AsyncThrowingStream<String, Error> { continuation in
            let timeout = DispatchWorkItem { continuation.finish(throwing: URLError(.timedOut)) }
            let task = recognizer.recognitionTask(with: request) { result, error in
                if let result, result.isFinal {
                    let words = result.bestTranscription.formattedString.trimmingCharacters(in: .whitespacesAndNewlines)
                    if words.isEmpty { continuation.finish(throwing: TranscriptionFailure.noSpeech) }
                    else { continuation.yield(words); continuation.finish() }
                } else if let error = error as NSError? {
                    if error.domain == "kAFAssistantErrorDomain" && error.code == 1110 {
                        continuation.finish(throwing: TranscriptionFailure.noSpeech)
                    } else { continuation.finish(throwing: error) }
                }
            }
            continuation.onTermination = { _ in
                timeout.cancel()
                if task.state != .completed { task.cancel() }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + max(30, duration + 20), execute: timeout)
        }
        for try await words in results { try Task.checkCancellation(); return words }
        throw CancellationError()
    }
}
