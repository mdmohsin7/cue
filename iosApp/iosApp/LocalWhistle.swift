import Foundation
import WebKit

// Commit a document before installing the model. The initial empty page can be
// replaced between JavaScript calls, taking its window and its WASM instance with it.
@MainActor
private final class WhistlePage: WKWebView, WKNavigationDelegate {
    private var ready: CheckedContinuation<Void, Error>?

    func open() async throws {
        navigationDelegate = self
        try await withCheckedThrowingContinuation { continuation in
            ready = continuation
            loadHTMLString("<!doctype html><title>Whistle</title>", baseURL: nil)
        }
    }

    private func finish(_ result: Result<Void, Error>) {
        ready?.resume(with: result)
        ready = nil
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finish(.success(())) }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { finish(.failure(error)) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { finish(.failure(error)) }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { finish(.failure(WKError(.webContentProcessTerminated))) }
}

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
            let view = WhistlePage(frame: .zero, configuration: config)
            try await view.open()
            return view
        }
        loading = task
        do { return try await task.value } catch { loading = nil; throw error }
    }

    func transcribe(_ wav: URL, keywords: String) async throws -> String {
        let view = try await engine()
        // notebookSpeechWav produces a canonical, mono PCM16 WAVE.
        let audio = try Data(contentsOf: wav).base64EncodedString()
        func recognize(loadModel: Bool) async throws -> Any? {
            var arguments: [String: Any] = ["audio": audio, "keywords": keywords]
            var initialize = "if (!m) return false;"
            if loadModel {
                func resource(_ name: String, _ ext: String) throws -> Data {
                    guard let url = Bundle.main.url(forResource: name, withExtension: ext) else {
                        throw CocoaError(.fileNoSuchFile)
                    }
                    return try Data(contentsOf: url, options: .mappedIfSafe)
                }
                arguments["wasm"] = try resource("cactus", "wasm").base64EncodedString()
                arguments["weights"] = try resource("whistle", "cact").base64EncodedString()
                let factory = String(decoding: try resource("cactus", "js"), as: UTF8.self)
                initialize = """
                    if (!m) {
                        \(factory)
                        const decode = s => Uint8Array.from(atob(s), c => c.charCodeAt(0));
                        m = await createCactus({wasmBinary: decode(wasm)});
                        if (!m || typeof m._malloc !== 'function') throw Error('Whistle module did not initialize');
                        const data = decode(weights), p = m._malloc(data.length);
                        if (!p) throw Error('Whistle model allocation failed');
                        m.HEAPU8.set(data,p);
                        if (m._cactus_load(p,BigInt(data.length)) !== 0) throw Error('Whistle model load failed');
                        globalThis.jotringWhistle = m;
                    }
                    """
            }
            // WebKit can discard a page's JS globals while the native view still exists.
            // In that case load the model and recognize this very clip in the same call.
            return try await view.__callAsyncJavaScript("""
                let m = globalThis.jotringWhistle;
                \(initialize)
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
                """, arguments: arguments, inFrame: nil, in: .page)
        }
        let result: Any?
        do {
            let cached = try await recognize(loadModel: false)
            if cached is NSNumber {
                result = try await recognize(loadModel: true)
            } else {
                result = cached
            }
        } catch { loading = nil; throw error }
        guard let text = result as? String else { throw TranscriptionFailure.unreadable }
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty else { throw TranscriptionFailure.noSpeech }
        return words
    }
}
