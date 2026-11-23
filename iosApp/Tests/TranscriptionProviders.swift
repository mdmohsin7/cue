import Foundation

@main
enum TranscriptionProvidersCheck {
    static func main() throws {
        let wav = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        let bytes = Data([0, 1, 2, 255, 5])
        try bytes.write(to: wav)
        defer { try? FileManager.default.removeItem(at: wav) }
        let (deepgram, raw) = try TranscriptionProvider.deepgram.upload(key: "sample", wav: wav)
        precondition(raw == wav && deepgram.url?.host == "api.deepgram.com")
        precondition(deepgram.value(forHTTPHeaderField: "Authorization") == "Token sample")
        let (assembly, encoded) = try TranscriptionProvider.assemblyai.upload(key: "sample", wav: wav)
        defer { try? FileManager.default.removeItem(at: encoded) }
        precondition(assembly.url?.absoluteString == "https://sync.assemblyai.com/v1/transcribe")
        precondition(assembly.value(forHTTPHeaderField: "Authorization") == "sample")
        precondition(assembly.value(forHTTPHeaderField: "X-AAI-Model") == "universal-3-6-pro")
        let body = try Data(contentsOf: encoded)
        let boundary = String(assembly.value(forHTTPHeaderField: "Content-Type")!.split(separator: "=").last!)
        precondition(body.starts(with: Data(("--" + boundary).utf8)))
        precondition(body.range(of: Data(#"{"language_codes":["en"]}"#.utf8)) != nil)
        precondition(body.range(of: Data("Content-Type: audio/wav\r\n\r\n".utf8) + bytes) != nil)
        precondition(body.suffix(boundary.utf8.count + 6) == Data(("--" + boundary + "--\r\n").utf8))
        let transcript = try TranscriptionProvider.assemblyai.transcript(data: Data(#"{"text":" notebook "}"#.utf8), status: 200)
        precondition(transcript == "notebook")
        do {
            _ = try TranscriptionProvider.assemblyai.transcript(data: Data(#"{"text":" "}"#.utf8), status: 200)
            fatalError("Expected silent recording")
        } catch Deepgram.Failure.noSpeech {}
        for provider in [TranscriptionProvider.onDevice, .appleSpeech] {
            precondition(provider.isLocal)
            do {
                _ = try provider.upload(key: "", wav: wav)
                fatalError("Offline providers cannot upload")
            } catch let error as URLError { precondition(error.code == .unsupportedURL) }
        }
        precondition(TranscriptionProvider(rawValue: "onDevice") == .onDevice)
        print("Swift provider request and response checks passed")
    }
}
