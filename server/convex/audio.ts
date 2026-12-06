import { httpAction } from "./_generated/server";
import { internal } from "./_generated/api";
import { createAuth } from "./auth";
import { hasWavHeader, transcribeRecording } from "./lib/speech";
import { formatter } from "../recall/calendar";

const limit = 16 * 1024 * 1024;
const json = (body: object, status = 200) => Response.json(body, { status, headers: { "Cache-Control": "no-store" } });

export const ingest = httpAction(async (ctx, req) => {
  const bearer = req.headers.get("Authorization");
  if (!bearer?.startsWith("Bearer ")) return json({ error: "Session required" }, 401);
  const session = await createAuth(ctx).api.getSession({ headers: new Headers({ Authorization: bearer }) });
  if (!session) return json({ error: "Session expired" }, 401);
  const owner = session.user.id;
  const background = req.headers.get("Prefer") === "respond-async";
  const mode = req.headers.get("X-Jotring-Destination");
  const id = req.headers.get("X-Jotring-Recording") ?? "";
  const zone = req.headers.get("X-Jotring-Timezone") ?? "";
  const device = req.headers.get("X-Cue-Calendar-Device") || undefined;
  if (device && !/^[a-f0-9-]{36}$/i.test(device)) return json({ error: "Invalid calendar device" }, 400);
  const at = Number(req.headers.get("X-Jotring-Recorded-At"));
  if (mode !== "notebook" && mode !== "text") return json({ error: "Unknown destination" }, 400);
  if (mode === "notebook") {
    if (!id.trim() || id.length > 192 || !Number.isSafeInteger(at) || at <= 0 || at > Date.now() + 300000 || !zone || zone.length > 100)
      return json({ error: "Invalid recording details" }, 400);
    try { formatter(zone); } catch { return json({ error: "Invalid time zone" }, 400); }
    const saved = await ctx.runQuery(internal.notes.recording, { owner, id });
    if (saved && (saved.deleted || saved.created_at !== at)) return json({ error: "Recording changed" }, 409);
    if (saved?.captureState && saved.text) {
      if (background) return json({ text: saved.text, analysis_queued: true });
      const receipt = await ctx.runAction(internal.chat.processCapture, { id: saved._id, attempt: 0 });
      return json({ text: saved.text, receipt });
    }
  }
  if (req.headers.get("Content-Type")?.split(";")[0] !== "audio/wav") return json({ error: "Expected WAV audio" }, 415);
  const size = Number(req.headers.get("Content-Length"));
  if (size > limit) return json({ error: "Recording exceeds 16 MiB" }, 413);
  if (!await ctx.runMutation(internal.notes.allowRecall, { owner })) return json({ error: "Try again in a minute" }, 429);
  const audio = await req.blob();
  if (audio.size > limit) return json({ error: "Recording exceeds 16 MiB" }, 413);
  if (!await hasWavHeader(audio)) return json({ error: "Unreadable WAV recording" }, 422);
  const rules = await ctx.runMutation(internal.notes.vocabulary, { owner, rules: [] });
  const hints = (rules ?? []).filter(r => r.spelling).sort((a, b) => b.updated - a.updated).map(r => r.spelling);
  const speech = await transcribeRecording(audio, process.env, fetch, hints);
  if ("error" in speech) return json({ error: speech.error }, speech.status);
  let { text } = speech;
  if (text.length > 32768) return json({ error: "Transcript exceeds the notebook limit" }, 422);
  if (text) {
    const spellings = new Map(rules?.filter(r => r.spelling).map(r => [r.heard.toLowerCase(), r.spelling]));
    if (spellings.size) {
      const phrases = [...spellings.keys()].sort((a, b) => b.length - a.length)
        .map(word => word.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")).join("|");
      const edge = "[\\p{L}\\p{M}\\p{N}_'’\\-]";
      text = text.replace(new RegExp("(?<!" + edge + ")(?:" + phrases + ")(?!" + edge + ")", "giu"),
        word => spellings.get(word.toLowerCase()) ?? word);
    }
  }
  if (!text || mode === "text") return json({ text });
  const stored = await ctx.runMutation(internal.notes.sync, { owner, cursor: 0,
    background, changes: [{ id, text, created_at: at, updated_at: at, deleted: false }], captures: [{ id, zone, ...(device && {device}) }] });
  if (!("captureIds" in stored) || !stored.captureIds?.length) return json({ error: "Recording changed" }, 409);
  if (background) return json({ text, analysis_queued: true });
  const receipt = await ctx.runAction(internal.chat.processCapture, { id: stored.captureIds[0], attempt: 0 });
  return json({ text, receipt });
});
