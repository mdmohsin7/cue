import Foundation
import WebKit

// WKWebView provides WebAssembly SIMD on the XR. The publisher's native archive
// targets a newer iOS. Only bundled code and audio are passed to this private view.
@MainActor
final class LocalWhistle {
    static let shared = LocalWhistle()
    private var loading: Task<WKWebView, Error>?

    private func engine() async throws -> WKWebView {
        if let loading { return try await loading.value }
        let task = Task { @MainActor () throws -> WKWebView in
            let config = WKWebViewConfiguration()
            config.websiteDataStore = .nonPersistent()
            let view = WKWebView(frame: .zero, configuration: config)
            func bytes(_ resource: String, _ ext: String) throws -> Data {
                guard let url = Bundle.main.url(forResource: resource, withExtension: ext) else {
                    throw CocoaError(.fileNoSuchFile)
                }
                return try Data(contentsOf: url, options: .mappedIfSafe)
            }
            let js = try bytes("cactus", "js")
            _ = try await view.evaluateJavaScript(String(decoding: js, as: UTF8.self) + "\nvoid 0")
            let wasm = try bytes("cactus", "wasm").base64EncodedString()
            let weights = try bytes("whistle", "cact").base64EncodedString()
            // Call WebKit’s Objective-C entry point directly. Its Swift overlay is missing
            // on some iOS 18 runtimes, which can prevent even the welcome screen from launching.
            _ = try await view.__callAsyncJavaScript("""
                const decode = s => Uint8Array.from(atob(s), c => c.charCodeAt(0));
                const m = await createCactus({wasmBinary: decode(wasm)});
                const data = decode(weights), p = m._malloc(data.length);
                if (!p) throw Error('Model allocation failed');
                m.HEAPU8.set(data,p);
                if (m._cactus_load(p,BigInt(data.length)) !== 0) throw Error('Model load failed');
                window.whistle = m;
                return true;
                """, arguments: ["wasm": wasm, "weights": weights], inFrame: nil, in: .page)
            return view
        }
        loading = task
        do { return try await task.value } catch { loading = nil; throw error }
    }

    func transcribe(_ wav: URL, keywords: String) async throws -> String {
        let view = try await engine()
        // notebookSpeechWav produces a canonical, mono PCM16 WAVE.
        let audio = try Data(contentsOf: wav).base64EncodedString()
        let result: Any?
        do {
            result = try await view.__callAsyncJavaScript("""
                const m = window.whistle;
                const bytes = Uint8Array.from(atob(audio), c => c.charCodeAt(0));
                const d = new DataView(bytes.buffer);
                const rate = d.getUint32(24,true), n = d.getUint32(40,true)/2;
                if (rate < 8000 || rate > 48000 || n*2+44 !== bytes.length ||
                    d.getUint16(22,true) !== 1 || d.getUint16(34,true) !== 16) throw Error('Invalid ring audio');
                const count = Math.floor(n * 16000 / rate);
                if (!count) return '';
                // Give very short button holds acoustic context at both boundaries.
                const pad = count < 24000 ? 4000 : 0, total = count + 2*pad;
                const p = m._malloc(total*4), out = m._malloc(65536);
                try {
                    if (!p || !out) throw Error('Audio allocation failed');
                    const pcm = new Float32Array(m.HEAPU8.buffer, p, total);
                    if (pad) pcm.fill(0);
                    for (let i=0; i<count; i++) {
                        const pos = i*rate/16000, j = Math.floor(pos);
                        const a = d.getInt16(44+j*2,true), b = d.getInt16(44+Math.min(j+1,n-1)*2,true);
                        pcm[pad+i] = (a + (b-a)*(pos-j))/32768;
                    }
                    const rc = m.ccall('cactus_transcribe','number',['number','number','string','string','number','number','number'],[p,total,'en',keywords,0,out,65536]);
                    if (rc < 0) throw Error(m.ccall('cactus_last_error','string',[],[]));
                    const end = m.HEAPU8.indexOf(0,out);
                    if (end < out || end >= out+65536) throw Error('Invalid transcription result');
                    return JSON.parse(new TextDecoder().decode(m.HEAPU8.subarray(out,end))).text;
                } finally { m._free(p); m._free(out); }
                """, arguments: ["audio": audio, "keywords": keywords], inFrame: nil, in: .page)
        } catch { loading = nil; throw error }
        guard let text = result as? String else { throw TranscriptionFailure.unreadable }
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty else { throw TranscriptionFailure.noSpeech }
        return words
    }
}
