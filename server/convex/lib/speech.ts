type SpeechResult = { text: string } | { error: string; status: number };

export async function hasWavHeader(audio: Blob): Promise<boolean> {
  if (audio.size <= 44) return false;
  const header = new DataView(await audio.slice(0, 12).arrayBuffer());
  // Match the four-byte RIFF and WAVE tags. Bytes 4–7 are a binary length.
  return header.getUint32(0) === 0x52494646 && header.getUint32(8) === 0x57415645;
}

export async function transcribeRecording(
  audio: Blob,
  env: Record<string, string | undefined>,
  send: typeof fetch = fetch,
  vocabulary: string[] = [],
): Promise<SpeechResult> {
  const provider = env.JOTRING_SPEECH_PROVIDER || "openai";
  const missing = { error: "Hosted transcription is not configured", status: 503 };
  const headers = new Headers();
  let url: URL;
  let body: FormData | Blob;

  const hints: string[] = [];
  let bytes = 0;
  for (const term of new Set(vocabulary)) {
    const size = new TextEncoder().encode(term).length + 2;
    if (size > 100 || !term.trim() || /[<>\r\n]/.test(term)) continue;
    if (bytes + size > 200 || hints.length >= 20) break;
    hints.push(term);
    bytes += size;
  }
  switch (provider) {
    case "deepgram": {
      if (!env.DEEPGRAM_API_KEY) return missing;
      url = new URL("https://api.deepgram.com/v1/listen");
      const model = env.JOTRING_SPEECH_MODEL || "nova-3";
      url.search = new URLSearchParams({ model, smart_format: "true", mip_opt_out: "true" }).toString();
      if (model.startsWith("nova-3")) url.searchParams.set("language", "multi");
      else url.searchParams.set("detect_language", "true");
      if (url.searchParams.get("model")?.startsWith("nova-3")) {
        for (const hint of hints) url.searchParams.append("keyterm", hint);
      }
      headers.set("Authorization", "Token " + env.DEEPGRAM_API_KEY);
      headers.set("Content-Type", "audio/wav");
      body = audio;
      break;
    }
    case "assemblyai": {
      if (!env.ASSEMBLYAI_API_KEY) return missing;
      url = new URL("https://sync.assemblyai.com/v1/transcribe");
      headers.set("Authorization", env.ASSEMBLYAI_API_KEY);
      headers.set("X-AAI-Model", env.JOTRING_SPEECH_MODEL || "universal-3-6-pro");
      body = new FormData();
      body.append("audio", audio, "ring.wav");
      if (hints.length && headers.get("X-AAI-Model") === "universal-3-6-pro")
        body.append("config", JSON.stringify({ keyterms_prompt: hints }));
      break;
    }
    case "openai": {
      const openai = "https://api.openai.com/v1";
      const base = (env.JOTRING_SPEECH_URL || openai).replace(/\/+$/, "");
      const sameOpenAI = base === openai && env.JOTRING_CHAT_URL?.replace(/\/+$/, "") === openai;
      const key = env.JOTRING_SPEECH_KEY || (sameOpenAI ? env.JOTRING_CHAT_KEY : undefined);
      const model = env.JOTRING_SPEECH_MODEL || (base === openai ? "gpt-transcribe" : "");
      if (!model || (base === openai && !key)) return missing;
      url = new URL(base + "/audio/transcriptions");
      if (key) headers.set("Authorization", "Bearer " + key);
      body = new FormData();
      body.append("file", audio, "ring.wav");
      body.append("model", model);
      body.append("response_format", "json");
      if (model === "gpt-transcribe") {
        for (const hint of hints) body.append("keywords[]", hint);
      } else if (hints.length && ["whisper-1", "gpt-4o-transcribe", "gpt-4o-mini-transcribe"].includes(model)) {
        body.append("prompt", hints.join(", "));
      }
      break;
    }
    default: return missing;
  }

  try {
    const response = await send(url, { method: "POST", body, headers, redirect: "error", signal: AbortSignal.timeout(60000) });
    if (!response.ok) return { error: "Speech provider unavailable", status: 503 };
    const result = await response.json();
    const words = provider === "deepgram" ? result?.results?.channels?.[0]?.alternatives?.[0]?.transcript : result?.text;
    if (typeof words !== "string") return { error: "Unreadable speech response", status: 502 };
    return { text: words.trim().replace(/[ \t]+/g, " ") };
  } catch {
    return { error: "Speech provider unavailable", status: 503 };
  }
}
