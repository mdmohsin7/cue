import { v, type Infer } from "convex/values";
import { internalMutation, internalQuery } from "./_generated/server";
import { cancelPending } from "./capture";
import { internal } from "./_generated/api";
import { paginationOptsValidator } from "convex/server";
import type { Doc } from "./_generated/dataModel";
import { embeddingPartition, noteValidator, spellingValidator } from "./schema";

type Note = Infer<typeof noteValidator>;
function wire(n: Note & {image_description?: string}) {
  return {
    id: n.id,
    text: n.text,
    created_at: n.created_at,
    updated_at: n.updated_at,
    deleted: n.deleted,
    ...(n.image_description ? {image_description: n.image_description} : {}),
  };
}
function syncWire(n: Note & {image_description?: string; savedSummary?: {summary:string; sourceText:string}}) {
  return {...wire(n), ...(!n.deleted && n.savedSummary && {savedSummary:n.savedSummary})};
}
export function recallText(note: Note & {image_description?: string}) {
  return note.image_description ? note.text + "\n\nWindow screenshot: " + note.image_description : note.text;
}
// A deterministic ordering makes repeat requests and equal-clock edits converge.
function newer(a: Note, b: Note) {
  if (a.updated_at !== b.updated_at) return a.updated_at > b.updated_at;
  if (a.deleted !== b.deleted) return a.deleted;
  if (a.text !== b.text) return a.text > b.text;
  return a.created_at < b.created_at;
}
export const sync = internalMutation({
  args: {
    owner: v.string(),
    cursor: v.number(),
    changes: v.array(noteValidator),
    background: v.optional(v.boolean()),
    captures: v.optional(
      v.array(v.object({ id: v.string(), zone: v.string(), device: v.optional(v.string()) })),
    ),
  },
  handler: async (ctx, { owner, cursor, changes, captures, background }) => {
    const book = await ctx.db
      .query("notebooks")
      .withIndex("by_owner", (q) => q.eq("owner", owner))
      .unique();
    let revision = book?.revision ?? 0;
    if (cursor > revision) return { invalidCursor: true as const };
    const zones = new Map(captures?.map((c) => [c.id, c]));
    const captureIds = [];
    const winners = new Map<string, Note>();
    // Read conflicts before writing. Receipts can be larger than the submitted
    // changes, for example when an offline client sends many stale tombstones.
    const incoming = new Map<string, Note>();
    for (const change of changes) {
      const n = change.deleted ? { ...change, text: "" } : change;
      const other = incoming.get(n.id);
      if (!other || newer(n, other)) incoming.set(n.id, n);
    }
    const storedNotes = new Map<string, Doc<"notes">>();
    let receiptBytes = 0;
    const encoder = new TextEncoder();
    for (const n of incoming.values()) {
      const existing = await ctx.db
        .query("notes")
        .withIndex("by_owner_id", (q) => q.eq("owner", owner).eq("id", n.id))
        .unique();
      if (existing) storedNotes.set(n.id, existing);
      const winner = existing && !newer(n, existing) ? existing : n;
      receiptBytes += encoder.encode(JSON.stringify(syncWire(winner))).length;
      if (receiptBytes > 1024 * 1024) return { oversized: true as const };
    }
    for (const n of incoming.values()) {
      const stored = storedNotes.get(n.id);
      const changed = !stored || newer(n, stored);
      const current = changed ? n : stored;
      const capture = zones.get(n.id);
      const zone = capture?.zone;
      const eligible =
        !!zone &&
        !current.deleted &&
        !!n.text.trim() &&
        current.text === n.text &&
        current.created_at === n.created_at;
      const startCapture = eligible && !stored?.captureState;
      // Text edits and deletions invalidate outstanding inference. An edit never rearms a capture.
      const invalidated =
        !!stored?.captureState &&
        changed &&
        (n.deleted ||
          ((stored.captureState === "pending" ||
            stored.captureState === "failed") &&
            (n.text !== stored.text || n.created_at !== stored.created_at)));
      if (invalidated) await cancelPending(ctx, stored.captureJob);
      if (stored?.captureTurn && changed && (n.deleted || n.text !== stored.text)) {
        const turn = await ctx.db.get(stored.captureTurn);
        if (turn?.owner === owner && turn.reminderDraft) {
          await ctx.db.patch(turn._id, { pending: undefined, reminderDraft: undefined });
          const book = await ctx.db.query("chatBooks").withIndex("by_owner", q => q.eq("owner", owner)).unique();
          if (book) await ctx.db.patch(book._id, { revision: book.revision + 1 });
        }
      }
      const captureState = startCapture
        ? ("pending" as const)
        : invalidated
          ? ("cancelled" as const)
          : stored?.captureState;
      const metadata: Partial<Doc<"notes">> = captureState
        ? {
            captureState,
            calendarDevice: startCapture ? capture?.device : stored?.calendarDevice,
            calendarPlan: !n.deleted && (n.text === stored?.text || stored?.calendarSaved) ? stored?.calendarPlan : undefined,
            calendarSaved: !n.deleted ? stored?.calendarSaved : undefined,
            captureZone: stored?.captureZone ?? zone!,
            capacityPlan: invalidated ? undefined : stored?.capacityPlan,
            captureQuestion: invalidated ? undefined : stored?.captureQuestion,
            captureReplies: invalidated ? undefined : stored?.captureReplies,
            captureRun: startCapture ? 1 : stored?.captureRun,
            captureJob: invalidated ? undefined : stored?.captureJob,
            captureLease: invalidated ? undefined : stored?.captureLease,
            captureTurn: invalidated ? undefined : stored?.captureTurn,
          }
        : {};
      const docId =
        stored?._id ??
        (await ctx.db.insert("notes", {
          ...n,
          owner,
          revision: revision + 1,
          ...metadata,
        }));
      if (startCapture) {
        // The scheduler takes over if the phone disconnects before the inline action.
        metadata.captureJob = await ctx.scheduler.runAfter(
          background ? 0 : 45000,
          internal.chat.processCapture,
          { id: docId, attempt: 0, run: 1 },
        );
        await ctx.db.patch(docId, metadata);
      }
      if (eligible) captureIds.push(docId);
      if (!changed) {
        winners.set(n.id, syncWire(current));
        continue;
      }
      revision++;
      if (stored) {
        if (n.deleted && stored.windowImage) await ctx.storage.delete(stored.windowImage);
        await ctx.db.replace(stored._id, {
          ...n,
          ...(!n.deleted && stored.replySources && {replySources:stored.replySources}),
          ...(!n.deleted && stored.savedSummary && {savedSummary: stored.savedSummary}),
          ...(!n.deleted && stored.windowImage ? {windowImage: stored.windowImage, image_description: stored.image_description} : {}),
          revision,
          owner,
          ...metadata,
        });
        const emb = await ctx.db
          .query("embeddings")
          .withIndex("by_note", (q) => q.eq("note", docId))
          .unique();
        if (emb) await ctx.db.delete(emb._id);
      }
      if (n.text.trim() && process.env.JOTRING_EMBED_MODEL) {
        await ctx.scheduler.runAfter(0, internal.models.indexNote, {
          id: docId,
          revision,
          attempt: 0,
        });
      }
      winners.set(n.id, syncWire({ ...n, savedSummary: stored?.savedSummary, image_description: n.deleted ? undefined : stored?.image_description }));
    }
    if (revision !== (book?.revision ?? 0)) {
      if (book) await ctx.db.patch(book._id, { revision });
      else await ctx.db.insert("notebooks", { owner, revision });
    }
    const rows = await ctx.db
      .query("notes")
      .withIndex("by_owner_revision", (q) =>
        q.eq("owner", owner).gt("revision", cursor),
      )
      .take(51);
    let pageBytes = 0;
    const page = [];
    for (const row of rows.slice(0, 50)) {
      const bytes = encoder.encode(JSON.stringify(syncWire(row))).length;
      if (page.length && pageBytes + bytes > 512 * 1024) break;
      pageBytes += bytes;
      page.push(row);
    }
    for (const row of page) winners.set(row.id, syncWire(row));
    return {
      cursor: page.at(-1)?.revision ?? cursor,
      captureIds,
      changes: [...winners.values()],
      has_more: rows.length > page.length,
    };
  },
});

// Scan newest first in small pages so older captures work without a migration.
export const latestSavePage = internalQuery({
  args: { owner: v.string(), at: v.number(), after: v.number(), cursor: v.union(v.string(), v.null()) },
  handler: async (ctx, { owner, at, after, cursor }) => {
    if (cursor === null && after === 0) {
      const any = await ctx.db.query("notes").withIndex("by_owner_id", q => q.eq("owner", owner)
        .gte("id", "saved-").lt("id", "saved.")).first();
      if (!any) return { id: null, cursor: null };
    }
    const page = await ctx.db.query("notes").withIndex("by_owner_live_created", q => q.eq("owner", owner)
      .eq("deleted", false).gte("created_at", after).lte("created_at", at)).order("desc")
      .paginate({ cursor, numItems: 40 });
    return { id: page.page.find(n => n.id.startsWith("saved-"))?.id ?? null, cursor: page.isDone ? null : page.continueCursor };
  },
});

export const lexical = internalQuery({
  args: { owner: v.string(), terms: v.array(v.string()) },
  handler: async (ctx, { owner, terms }) => {
    const ranked = new Map<string, { row: Doc<"notes">; score: number }>();
    for (const term of terms) {
      const hits = await ctx.db
        .query("notes")
        .withSearchIndex("by_text", (q) =>
          q.search("text", term).eq("owner", owner).eq("deleted", false),
        )
        .take(8);
      const visual = await ctx.db.query("notes").withSearchIndex("by_image_description", q =>
        q.search("image_description", term).eq("owner", owner).eq("deleted", false)).take(8);
      [...hits, ...visual].forEach((row, index) =>
        ranked.set(row.id, {
          row,
          score: (ranked.get(row.id)?.score ?? 0) + 1 / (10 + index),
        }),
      );
    }
    return [...ranked.values()]
      .sort((a, b) => b.score - a.score)
      .slice(0, 8)
      .map(({row}) => ({...wire(row), text: recallText(row)}));
  },
});
export const recording = internalQuery({
  args: { owner: v.string(), id: v.string() },
  handler: (ctx, { owner, id }) => ctx.db.query("notes")
    .withIndex("by_owner_id", q => q.eq("owner", owner).eq("id", id)).unique(),
});
export const claimSummary = internalMutation({
  args: {id: v.id("notes"), owner: v.string(), text:v.string(), lease:v.string()},
  handler: async (ctx, {id, owner, text, lease}) => {
    const row = await ctx.db.get(id);
    if (!row || row.owner !== owner || row.deleted || row.text !== text) return "changed";
    if (row.savedSummary?.sourceText === text) return "ready";
    if (row.summaryLease && row.summaryLease.expires > Date.now()) return "busy";
    await ctx.db.patch(id, {summaryLease:{id:lease, expires:Date.now()+120_000}});
    return "claimed";
  },
});
export const releaseSummary = internalMutation({
  args: {id: v.id("notes"), lease:v.string()},
  handler: async (ctx, {id,lease}) => {
    const row = await ctx.db.get(id);
    if (row?.summaryLease?.id === lease) await ctx.db.patch(id,{summaryLease:undefined});
  },
});
export const saveSummary = internalMutation({
  args: {id: v.id("notes"), owner: v.string(), text: v.string(), summary: v.string(), lease:v.string()},
  handler: async (ctx, {id, owner, text, summary, lease}) => {
    const note = await ctx.db.get(id);
    if (!note || note.deleted || note.owner !== owner || note.text !== text) return null;
    if (note.savedSummary?.sourceText === text) return note.savedSummary;
    if (note.summaryLease?.id !== lease) return null;
    const savedSummary = {summary, sourceText: text};
    const book = await ctx.db.query("notebooks").withIndex("by_owner", q => q.eq("owner", owner)).unique();
    if (!book) return null;
    const revision = book.revision + 1;
    await ctx.db.patch(book._id, {revision});
    await ctx.db.patch(id, {savedSummary, revision, summaryLease:undefined});
    if (process.env.JOTRING_EMBED_MODEL) {
      const embedding = await ctx.db.query("embeddings").withIndex("by_note", q => q.eq("note", id)).unique();
      if (embedding?.revision === note.revision && embedding.model === process.env.JOTRING_EMBED_MODEL)
        await ctx.db.patch(embedding._id, {revision});
      else await ctx.scheduler.runAfter(0, internal.models.indexNote, {id, revision, attempt:0});
    }
    return savedSummary;
  },
});
export const readNote = internalQuery({
  args: { id: v.id("notes") },
  handler: (ctx, { id }) => ctx.db.get(id),
});
export const saveEmbedding = internalMutation({
  args: {
    id: v.id("notes"),
    revision: v.number(),
    model: v.string(),
    vector: v.array(v.float64()),
  },
  handler: async (ctx, { id, revision, model, vector }) => {
    const row = await ctx.db.get(id);
    if (
      !row ||
      row.deleted ||
      row.revision !== revision ||
      model !== process.env.JOTRING_EMBED_MODEL
    )
      return;
    const old = await ctx.db
      .query("embeddings")
      .withIndex("by_note", (q) => q.eq("note", id))
      .unique();
    const data = {
      owner: row.owner,
      partition: embeddingPartition(row.owner, model),
      note: id,
      revision,
      model,
      vector,
    };
    if (old) await ctx.db.replace(old._id, data);
    else await ctx.db.insert("embeddings", data);
  },
});
export const resolveEmbeddings = internalQuery({
  args: {
    owner: v.string(),
    ids: v.array(v.id("embeddings")),
    model: v.string(),
  },
  handler: async (ctx, { owner, ids, model }) => {
    const result: Note[] = [];
    for (const id of ids) {
      const e = await ctx.db.get(id);
      if (e?.owner !== owner || e.model !== model) continue;
      const note = await ctx.db.get(e.note);
      if (
        note?.owner === owner &&
        !note.deleted &&
        note.revision === e.revision
      )
        result.push({...wire(note), text: recallText(note)});
    }
    return result;
  },
});
export const allowRecall = internalMutation({
  args: { owner: v.string() },
  handler: async (ctx, { owner }) => {
    const window = Math.floor(Date.now() / 60000);
    const row = await ctx.db
      .query("recallUsage")
      .withIndex("by_owner", (q) => q.eq("owner", owner))
      .unique();
    if (row?.window === window && row.count >= 20) return false;
    const data = {
      owner,
      window,
      count: row?.window === window ? row.count + 1 : 1,
    };
    if (row) await ctx.db.replace(row._id, data);
    else await ctx.db.insert("recallUsage", data);
    return true;
  },
});

// Administrator-only maintenance. Run after switching embedding models or
// configuring embeddings on an existing deployment. Each job has bounded reads.
export const reindex = internalMutation({
  args: { paginationOpts: paginationOptsValidator },
  handler: async (ctx, { paginationOpts }) => {
    if (!process.env.JOTRING_EMBED_MODEL)
      throw new Error("Configure JOTRING_EMBED_MODEL first");
    const batch = await ctx.db
      .query("notes")
      .paginate({ cursor: paginationOpts.cursor, numItems: 20 });
    for (const note of batch.page) {
      if (!note.deleted && note.text.trim()) {
        await ctx.scheduler.runAfter(0, internal.models.indexNote, {
          id: note._id,
          revision: note.revision,
          attempt: 0,
        });
      }
    }
    if (!batch.isDone) {
      await ctx.scheduler.runAfter(0, internal.notes.reindex, {
        paginationOpts: { cursor: batch.continueCursor, numItems: 20 },
      });
    }
  },
});

export const vocabulary = internalMutation({
  args: { owner: v.string(), rules: v.array(spellingValidator) },
  handler: async (ctx, { owner, rules }) => {
    const saved = await ctx.db.query("vocabularies").withIndex("by_owner", q => q.eq("owner", owner)).unique();
    const merged = new Map(saved?.rules.map(rule => [rule.heard, rule]));
    let changed = false;
    for (const rule of rules) {
      const old = merged.get(rule.heard);
      if (!old || old.updated < rule.updated || (old.updated === rule.updated && old.spelling < rule.spelling)) {
        merged.set(rule.heard, rule);
        changed = true;
      }
    }
    if (merged.size > 1024) return null;
    const result = Array.from(merged.values());
    if (changed) {
      if (saved) await ctx.db.patch(saved._id, { rules: result });
      else await ctx.db.insert("vocabularies", { owner, rules: result });
    }
    return result;
  },
});
