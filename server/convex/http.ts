import { httpRouter } from "convex/server";
import { httpAction } from "./_generated/server";
import { internal } from "./_generated/api";
import { authComponent, createAuth } from "./auth";
import type { ActionCtx } from "./_generated/server";

import { formatter } from "../recall/calendar";
import { ingest } from "./audio";
import { ringRelease, validRingVersion } from "./lib/firmware";
import type { Id } from "./_generated/dataModel";
import { registerNativeLogin } from "./nativeLogin";

import { screenshot } from "./screenshots";

const http = httpRouter();
for (const method of ["GET", "POST"] as const) http.route({path: "/v1/screenshot", method, handler: screenshot});
registerNativeLogin(http);
http.route({ path: "/v1/audio", method: "POST", handler: ingest });
authComponent.registerRoutes(http, createAuth);
// Better Auth's disabledPaths matches literal paths. Reset links include a token in the URL.
http.route({
  method: "GET",
  pathPrefix: "/api/auth/reset-password/",
  handler: httpAction(async () => new Response(null, { status: 404 })),
});
const json = (body: unknown, status = 200) =>
  Response.json(body, { status, headers: { "Cache-Control": "no-store" } });
http.route({
  path: "/v1/ring/firmware", method: "GET",
  handler: httpAction(async (ctx, req) => {
    const params = new URL(req.url).searchParams;
    const hardware = params.get("hardware") ?? "";
    if (!validRingVersion(hardware)) return json({ error: "Invalid hardware revision" }, 400);
    try {
      const release = ringRelease(process.env.JOTRING_RING_RELEASES, hardware);
      const requested = params.get("sha256");
      if (requested === null) {
        return json({ release: release && { hardware, version: release.version, sha256: release.sha256 } });
      }
      if (!release || release.sha256 !== requested) return json({ error: "Release unavailable" }, 404);
      const blob = await ctx.storage.get(release.storageId as Id<"_storage">);
      if (!blob || blob.size === 0 || blob.size > 1024 * 1024) throw Error("Invalid firmware file");
      return new Response(blob, { headers: { "Content-Type": "application/json", "Cache-Control": "no-store" } });
    } catch {
      return json({ error: "Firmware catalog unavailable" }, 503);
    }
  }),
});

http.route({
  path: "/health",
  method: "GET",
  handler: httpAction(async () => json({ ok: true })),
});

type Obj = Record<string, unknown>;
function object(x: unknown): x is Obj {
  return typeof x === "object" && x !== null && !Array.isArray(x);
}
function timestamp(x: unknown): x is number {
  return (
    typeof x === "number" &&
    Number.isSafeInteger(x) &&
    x >= 0 &&
    x <= 8640000000000000
  );
}
function nativePost(
  path: string,
  fn: (ctx: ActionCtx, owner: string, body: Obj) => Promise<Response>,
) {
  http.route({
    path,
    method: "POST",
    handler: httpAction(async (ctx, req) => {
      if (!req.headers.get("Authorization")?.startsWith("Bearer "))
        return json({ error: "Session required" }, 401);
      // These native routes accept only a signed bearer. Ignore ambient browser cookies.
      const session = await createAuth(ctx).api.getSession({
        headers: new Headers({
          Authorization: req.headers.get("Authorization")!,
        }),
      });
      if (!session) return json({ error: "Session expired" }, 401);
      if (
        !req.headers
          .get("Content-Type")
          ?.toLowerCase()
          .startsWith("application/json")
      )
        return json({ error: "Expected JSON" }, 415);
      const payload = await req.text();
      if (new TextEncoder().encode(payload).length > 1024 * 1024)
        return json({ error: "Request too large" }, 413);
      let body: unknown;
      try {
        body = JSON.parse(payload);
      } catch {
        return json({ error: "Invalid JSON" }, 400);
      }
      if (!object(body)) return json({ error: "Expected an object" }, 400);
      return fn(ctx, session.user.id, body);
    }),
  });
}
nativePost("/v1/notes/calendar/saved", async (ctx, owner, { id, device }) => {
  if (typeof id !== "string" || typeof device !== "string") return json({error:"Invalid event"}, 400);
  const ok = await ctx.runMutation(internal.capture.calendarSaved, {owner, id, device});
  return ok ? json({saved:true}) : json({error:"Event changed"}, 409);
});
nativePost("/v1/sync", async (ctx, owner, { cursor, changes }) => {
  if (!timestamp(cursor) || !Array.isArray(changes) || changes.length > 100)
    return json({ error: "Invalid cursor or change batch" }, 400);
  const notes = [];
  const captures = [];
  for (const n of changes) {
    if (
      !object(n) ||
      typeof n.id !== "string" ||
      !n.id.trim() ||
      n.id.length > 192 ||
      typeof n.text !== "string" ||
      n.text.length > 32768 ||
      typeof n.deleted !== "boolean" ||
      !timestamp(n.created_at) ||
      !timestamp(n.updated_at) ||
      n.updated_at < n.created_at
    )
      return json({ error: "Invalid note" }, 400);
    if (n.capture_zone !== undefined) {
      if (typeof n.capture_zone !== "string" || !n.capture_zone || n.capture_zone.length > 100)
        return json({ error: "Invalid capture time zone" }, 400);
      try { formatter(n.capture_zone); } catch { return json({ error: "Invalid capture time zone" }, 400); }
      const device = n.calendar_device;
      if (device !== undefined && (typeof device !== "string" || !/^[a-f0-9-]{36}$/i.test(device))) return json({error:"Invalid calendar device"}, 400);
      captures.push({ id: n.id, zone: n.capture_zone, ...(device && {device}) });
    }
    notes.push({
      id: n.id,
      text: n.text,
      created_at: n.created_at,
      updated_at: n.updated_at,
      deleted: n.deleted,
    });
  }
  const reply = await ctx.runMutation(internal.notes.sync, {
    owner,
    cursor,
    changes: notes, captures,
  });
  if ("oversized" in reply)
    return json({ error: "Split the change batch and retry" }, 413);
  if ("invalidCursor" in reply) return json({ error: "Cursor belongs to a different notebook; pull from zero" }, 409);
  const { captureIds, ...page } = reply;
  // Keep bulk sync bounded. Remaining captures already have durable scheduled jobs.
  const processed = await Promise.all(captureIds.slice(0, 3).map(id =>
    ctx.runAction(internal.chat.processCapture, { id, attempt: 0 }).catch(() => null)));
  const receipts = processed.filter(r => r != null);
  return json(receipts.length ? { ...page, capture_replies: receipts } : page);
});
for (const [path, retry] of [
  ["/v1/notes/actions", false],
  ["/v1/notes/actions/retry", true],
] as const) {
  nativePost(path, async (ctx, owner, { id, receipt, answer, question_id }) => {
    if (typeof id !== "string" || !id.trim() || id.length > 192)
      return json({ error: "Invalid note id" }, 400);
    if (answer !== undefined && (!retry || typeof answer !== "string" || !answer.trim() || answer.length > 2000))
      return json({ error: "Enter a clarification of up to 2,000 characters." }, 400);
    if (!retry) return json(await ctx.runMutation(internal.capture.snapshot, { owner, id, receipt: receipt === true }));
    if (answer !== undefined && (typeof question_id !== "string" || !question_id || question_id.length > 200))
      return json({ error: "Refresh the note to answer its latest question. If this persists, update Cue." }, 409);
    const result = await ctx.runMutation(internal.capture.retry, { owner, id, answer: answer?.trim(), question_id: typeof question_id === "string" ? question_id : undefined });
    if ("stale" in result) return json({ error: "The question changed. Check the latest question before answering." }, 409);
    return json(result);
  });
}

nativePost("/v1/notes/reminder", async (ctx, owner, { id, title, due, item }) => {
  if (typeof id !== "string" || !id || id.length > 192 || typeof title !== "string" || !title.trim() ||
      title.length > 240 || !timestamp(due) || (item !== undefined && (typeof item !== "string" || !item)))
    return json({error:"Invalid reminder"}, 400);
  const result = await ctx.runMutation(internal.capture.updateReminder, {owner, id, title, due, item});
  if (result === "past") return json({error:"Choose a future time."}, 400);
  if (result === "capacity") return json({error:"Complete an open item before adding another reminder."}, 409);
  return result ? json({error:"This reminder has changed. Refresh the note."}, 409) : json({ok:true});
});
function parseCapture(raw: unknown) {
  if (raw === undefined || raw === null) return undefined;
  if (!object(raw) || !timestamp(raw.at) || raw.at === 0 || raw.at > Date.now() + 300000 ||
      (raw.after !== undefined && (!timestamp(raw.after) || raw.after > raw.at || raw.at - raw.after > 120001)) ||
      (raw.id !== undefined && (typeof raw.id !== "string" || !/^saved-(?:image-)?[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/i.test(raw.id)))) return null;
  return { at: raw.at, ...(typeof raw.id === "string" && { id: raw.id }), ...(typeof raw.after === "number" && { after: raw.after }) };
}
nativePost("/v1/recall", async (ctx, owner, { query, capture: raw }) => {
  const capture = parseCapture(raw);
  if (capture === null) return json({error:"Invalid capture reference"}, 400);
  if (typeof query !== "string" || !query.trim() || query.length > 2000)
    return json({ error: "Query must be 1–2000 characters" }, 400);
  if (!(await ctx.runMutation(internal.notes.allowRecall, { owner })))
    return json({ error: "Try again in a minute" }, 429);
  return json(
    await ctx.runAction(internal.models.recall, { owner, query: query.trim(), capture }),
  );
});
nativePost("/v1/vocabulary", async (ctx, owner, { rules }) => {
  if (!Array.isArray(rules) || rules.length > 1024) return json({ error: "Too many spellings" }, 400);
  const phrase = /^[\p{L}\p{M}\p{N}_]+(?:['’\-][\p{L}\p{M}\p{N}_]+)*(?: [\p{L}\p{M}\p{N}_]+(?:['’\-][\p{L}\p{M}\p{N}_]+)*){0,2}$/u;
  const validated = [];
  for (const rule of rules) {
    if (!object(rule) || typeof rule.heard !== "string" || rule.heard.length > 80 ||
        !phrase.test(rule.heard) || rule.heard !== rule.heard.toLowerCase() ||
        typeof rule.spelling !== "string" || rule.spelling.length > 80 ||
        (rule.spelling !== "" && !phrase.test(rule.spelling)) || !timestamp(rule.updated))
      return json({ error: "Invalid spelling" }, 400);
    validated.push({ heard: rule.heard, spelling: rule.spelling, updated: rule.updated });
  }
  const result = await ctx.runMutation(internal.notes.vocabulary, { owner, rules: validated });
  return result ? json({ rules: result }) : json({ error: "Vocabulary has reached its limit" }, 409);
});
nativePost("/v1/chat/state", async (ctx, owner) => {
  const {turns,items,lists,archivedLists,older_before}=await ctx.runQuery(internal.chatStore.snapshot,{owner,context:false});
  const attention = await ctx.runQuery(internal.capture.attention,{owner});
  return json({turns,items,lists,archivedLists,...(attention.length && {attention}),...(older_before != null && {older_before})});
});
nativePost("/v1/chat/history", async (ctx, owner, {before}) => {
  if (typeof before !== "number" || !Number.isSafeInteger(before) || before <= 0)
    return json({error: "Invalid history cursor"}, 400);
  return json(await ctx.runQuery(internal.chatStore.history, {owner, before}));
});
nativePost("/v1/items/create",async(ctx,owner,{id,title,list,due_at,sourceNote})=>{
  if(sourceNote !== undefined && (typeof sourceNote !== "string" || !sourceNote || sourceNote.length > 192)) return json({error:"Invalid source note"},400);
  if(typeof id!=="string"||!id.trim()||id.length>192||typeof title!=="string"||!title.trim()||title.trim().length>240||
     typeof list!=="string"||!list.trim()||list.trim().length>80||!(due_at===null||timestamp(due_at))) return json({error:"Invalid item"},400);
  const result=await ctx.runMutation(internal.chatStore.createItem,{owner,id,title:title.trim(),list:list.trim(),due_at,sourceNote});
  if(result.error==="archived")return json({error:"Restore the list before adding items"},409);
  if(result.error==="note")return json({error:"Sync the source note before adding this item"},409);
  if(result.item)return json({item:result.item});
  if(result.error==="past")return json({error:"Choose a future time"},400);
  return json({error:result.error==="capacity"?"Open item limit reached":"This ID already belongs to another item request"},409);
});
nativePost("/v1/items/change", async (ctx, owner, {id, previousTitle, previousList, change}) => {
  if (typeof id !== "string" || id.length > 192 || typeof previousTitle !== "string" || typeof previousList !== "string" ||
    (change !== null && (!object(change) || typeof change.title !== "string" || !change.title.trim() || change.title.trim().length > 240 ||
      typeof change.list !== "string" || !change.list.trim() || change.list.trim().length > 80))) return json({error:"Invalid list item"}, 400);
  const result = await ctx.runMutation(internal.chatStore.changeListItem, {owner, id, previousTitle, previousList,
    change: change === null ? null : {title: String(change.title).trim(), list: String(change.list).trim()}});
  if (result === "missing") return json({error:"Item no longer available"}, 404);
  if (result === "changed") return json({error:"Item changed on another device. Reopen it to edit."}, 409);
  return json({ok:true});
});
nativePost("/v1/items/search", async (ctx, owner, {query}) => {
  if (typeof query !== "string" || !query.trim() || query.length > 240) return json({error:"Enter a search term"},400);
  const items = [];
  let cursor: string | null = null;
  do {
    const page: {items: {id:string; title:string; list:string; due_at:number|null; done:boolean; sourceNote?:string}[]; cursor:string|null} = await ctx.runQuery(internal.chatStore.searchItems, {owner, query:query.trim(), cursor});
    items.push(...page.items);
    cursor = page.cursor;
  } while (cursor && items.length < 100);
  return json({items: items.slice(0,100)});
});
nativePost("/v1/lists/manage", async (ctx, owner, {name, action, newName}) => {
  if (typeof name !== "string" || !name.trim() || name.length > 80 ||
      (action !== "rename" && action !== "archive" && action !== "restore") ||
      (action === "rename" && (typeof newName !== "string" || !newName.trim() || newName.length > 80)))
    return json({error:"Invalid list change"},400);
  const error = await ctx.runMutation(internal.chatStore.manageList, {owner, name, action, ...(typeof newName === "string" && {newName:newName.trim()})});
  return error ? json({error},409) : json({ok:true});
});
nativePost("/v1/lists/create", async (ctx, owner, {id, name, titles}) => {
  if (typeof id !== "string" || !id || id.length > 192 || typeof name !== "string" || !name.trim() || name.trim().length > 80 ||
    !Array.isArray(titles) || titles.length > 100 || titles.some(t => typeof t !== "string" || !t.trim() || t.trim().length > 240))
    return json({error:"Use a list name up to 80 characters and items up to 240 characters each"}, 400);
  const error = await ctx.runMutation(internal.chatStore.createList, {owner, id, name: name.trim(), titles: titles.map(t => t.trim())});
  return error ? json({error}, 409) : json({ok:true});
});
nativePost("/v1/reminders/respond", async (ctx, owner, {id, expectedDue, action, snoozeUntil}) => {
  if (typeof id !== "string" || !id || id.length > 192 || !timestamp(expectedDue) ||
      (action !== "done" && action !== "snooze") || (action === "snooze" && !timestamp(snoozeUntil)))
    return json({error: "Invalid reminder action"}, 400);
  const result = await ctx.runMutation(internal.chatStore.respondToReminder, {
    owner, id, expectedDue, action, ...(action === "snooze" && timestamp(snoozeUntil) && {snoozeUntil}),
  });
  return json(result);
});
nativePost("/v1/reminders/edit", async (ctx, owner, {id, title, due_at, previousTitle, previousDue}) => {
  if (typeof id !== "string" || !id || id.length > 192 || typeof title !== "string" || !title.trim() ||
      title.trim().length > 240 || !timestamp(due_at) || typeof previousTitle !== "string" || !timestamp(previousDue))
    return json({error: "Invalid reminder"}, 400);
  const result = await ctx.runMutation(internal.chatStore.editReminder,
    {owner, id, title: title.trim(), due_at, previousTitle, previousDue});
  if (result.item) return json({item: result.item});
  if (result.error === "past") return json({error: "Choose a future time"}, 400);
  if (result.error === "changed") return json({error: "This reminder changed on another device. Reopen it to edit the latest version."}, 409);
  return json({error: "Reminder not found"}, 404);
});
nativePost("/v1/chat/item", async (ctx, owner, {id,done}) => {
  if(typeof id!=="string"||id.length>192||typeof done!=="boolean")return json({error:"Invalid item"},400);
  const r=await ctx.runMutation(internal.chatStore.setDone,{owner,id,done});
  if(r.error==="capacity")return json({error:"Open item limit reached"},409);
  return r.item?json(r.item):json({error:"Item not found"},404);
});
nativePost("/v1/chat/save-note", async(ctx,owner,{id})=>{
  if(typeof id!=="string" || !id || id.length>192) return json({error:"Invalid message"},400);
  const note = await ctx.runMutation(internal.chatStore.saveReply,{owner,id});
  return note ? json({id:note}) : json({error:"Message unavailable"},404);
});
nativePost("/v1/chat/calendar/saved", async(ctx,owner,{id,device,locale})=>{
  if (typeof id !== "string" || id.length > 192 || typeof device !== "string" || !/^[a-f0-9-]{36}$/i.test(device)) return json({error:"Invalid calendar acknowledgement"},400);
  let language = "en";
  if (typeof locale === "string" && locale.length <= 100) {
    try { language = Intl.getCanonicalLocales(locale)[0] || "en"; } catch { /* Use default formatting. */ }
  }
  const reply = await ctx.runMutation(internal.chatStore.calendarSaved,{owner,id,device,locale:language});
  return reply ? json(reply) : json({error:"Calendar event unavailable on this phone"},409);
});
nativePost("/v1/chat", async(ctx,owner,{id,query,timezone,capture:raw,calendar_device:device,calendar_edits})=>{
  if (device !== undefined && (typeof device !== "string" || !/^[a-f0-9-]{36}$/i.test(device))) return json({error:"Invalid calendar device"},400);
  const capture = parseCapture(raw);
  if (capture === null) return json({error:"Invalid capture reference"}, 400);
  if(typeof id!=="string"||!id.trim()||id.startsWith("capture-")||id.length>192||typeof query!=="string"||!query.trim()||query.length>2000||typeof timezone!=="string"||timezone.length>100||!timezone.trim())return json({error:"Invalid id, message or timezone"},400);
  try{formatter(timezone);}catch{return json({error:"Use an IANA time zone"},400);}
  const result=await ctx.runAction(internal.chat.respond,{owner,id,query:query.trim(),timezone,capture,...(device && {device}),calendarEdits:calendar_edits === true});
  if("reply" in result)return json(result.reply);
  if(result.error==="rate")return json({error:"Try again in a minute"},429);
  if(result.error==="changed")return json({error:"The last action changed. Review it before asking again."},412);
  if(result.error==="unavailable")return json({error:"The chat model is unavailable. Please retry."},503);
  return json({error:result.error==="id"?"This ID already belongs to another message":"Conversation updated. Retry this message."},409);
});
nativePost("/v1/notes/summary", async (ctx, owner, {id, text, generate}) => {
  if (typeof id !== "string" || !id || id.length > 192 || typeof generate !== "boolean") return json({error:"Invalid note"},400);
  const note = await ctx.runQuery(internal.notes.recording, {owner,id});
  if (!note || note.deleted) return json({error:"Sync the note before summarizing it"},404);
  if (!generate) return json({saved:note.savedSummary ?? null});
  if (text !== note.text || !note.text.trim()) return json({error:"Save and sync the current text before updating the summary"},409);
  if (note.savedSummary?.sourceText === text) return json({saved:note.savedSummary});
  const lease = crypto.randomUUID();
  const claim = await ctx.runMutation(internal.notes.claimSummary,{id:note._id,owner,text,lease});
  if (claim === "changed") return json({error:"The note changed. Reopen it to update the summary."},409);
  if (claim === "busy" || claim === "ready") {
    // Join an in-flight request from another device instead of paying for a second generation.
    for (let attempt = 0; attempt < 24; attempt++) {
      const row = await ctx.runQuery(internal.notes.readNote, {id:note._id});
      if (!row || row.deleted || row.text !== text) break;
      if (row.savedSummary?.sourceText === text) return json({saved:row.savedSummary});
      if (!row.summaryLease) break;
      await new Promise(resolve => setTimeout(resolve,500));
    }
    return json({error:"The summary isn’t ready yet. Reopen the note in a moment."},409);
  }
  try {
    if (!await ctx.runMutation(internal.notes.allowRecall,{owner})) return json({error:"Try again in a minute"},429);
    const result = await ctx.runAction(internal.chat.summary, {text});
    if (!result) return json({error:"The summary model is unavailable. Please retry."},503);
    const saved = await ctx.runMutation(internal.notes.saveSummary,{owner,id:note._id,text,summary:result.summary,lease});
    return saved ? json({saved}) : json({error:"The note changed while the summary was being written"},409);
  } finally {
    await ctx.runMutation(internal.notes.releaseSummary,{id:note._id,lease});
  }
});
nativePost("/v1/dictation/rewrite", async (ctx, owner, {text, instruction}) => {
  if (typeof text !== "string" || !text.trim() || text.length > 16384 ||
      typeof instruction !== "string" || !instruction.trim() || instruction.length > 2048)
    return json({error: "Select a shorter passage or shorten the edit instruction."}, 400);
  if (!await ctx.runMutation(internal.notes.allowRecall, {owner}))
    return json({error: "Try again in a minute."}, 429);
  const replacement = await ctx.runAction(internal.chat.rewriteSelection, {text, instruction});
  return replacement === null ? json({error: "Couldn’t rewrite the selection."}, 503) : json({replacement});
});
nativePost("/v1/summary",async(ctx,owner,{text})=>{
  if(typeof text!=="string"||!text.trim()||text.length>32768)return json({error:"Provide a note of up to 32768 characters"},400);
  if(!await ctx.runMutation(internal.notes.allowRecall,{owner}))return json({error:"Try again in a minute"},429);
  const result=await ctx.runAction(internal.chat.summary,{text:text.trim()});
  return result?json(result):json({error:"The summary model is unavailable. Please retry."},503);
});
export default http;
