import test from "node:test";
import assert from "node:assert/strict";
import { hasWavHeader, transcribeRecording } from "../convex/lib/speech.ts";

const audio = new Blob(["test audio"], { type: "audio/wav" });
for (const provider of ["deepgram", "assemblyai"]) {
  test(provider + " uses its server credential and decodes the transcript", async () => {
    const env = { JOTRING_SPEECH_PROVIDER: provider, DEEPGRAM_API_KEY: "dg-fixture", ASSEMBLYAI_API_KEY: "aai-fixture" };
    const result = await transcribeRecording(audio, env, async (url, req) => {
      assert.equal(req.redirect, "error");
      if (provider === "deepgram") {
        assert.equal(url.hostname, "api.deepgram.com");
        assert.equal(url.searchParams.get("language"), "multi");
        assert.equal(url.searchParams.get("model"), "nova-3");
        assert.equal(req.headers.get("Authorization"), "Token dg-fixture");
        assert.deepEqual(url.searchParams.getAll("keyterm"), ["Jotring"]);
        assert.equal(req.body, audio);
        return Response.json({ results: { channels: [{ alternatives: [{ transcript: " Hello  world " }] }] } });
      }
      assert.equal(url.href, "https://sync.assemblyai.com/v1/transcribe");
      assert.equal(req.headers.get("Authorization"), "aai-fixture");
      assert.equal(req.headers.get("X-AAI-Model"), "universal-3-6-pro");
      assert.deepEqual(JSON.parse(req.body.get("config")), { keyterms_prompt: ["Jotring"] });
      assert.equal(await req.body.get("audio").text(), "test audio");
      return Response.json({ text: " Hello  world " });
    }, ["Jotring", "Jotring", "<invalid>"]);
    assert.deepEqual(result, { text: "Hello world" });
    const missing = await transcribeRecording(audio, { JOTRING_SPEECH_PROVIDER: provider, JOTRING_CHAT_KEY: "chat-only" },
      () => { throw Error("Unexpected request"); });
    assert.equal(missing.error, "Hosted transcription is not configured");
  });
}

test("OpenAI speech receives bounded literal hints for saved spellings", async () => {
  const words = Array.from({ length: 30 }, (_, i) => "Alias" + i);
  const result = await transcribeRecording(audio, { JOTRING_SPEECH_KEY: "fixture" }, async (_, req) => {
    assert.deepEqual(req.body.getAll("keywords[]"), words.slice(0, 20));
    return Response.json({ text: words[0] });
  }, words);
  assert.equal(result.text, words[0]);
});

test("WAV signatures use byte offsets independent of the binary length field", async () => {
  const file = Buffer.alloc(36092);
  file.write("RIFF", 0);
  file.writeUInt32LE(file.length - 8, 4);
  file.write("WAVE", 8);
  assert.equal(await hasWavHeader(new Blob([file])), true);
  assert.equal(await hasWavHeader(new Blob([file.subarray(0, 44)])), false);
  file.write("JUNK", 8);
  assert.equal(await hasWavHeader(new Blob([file])), false);
});
