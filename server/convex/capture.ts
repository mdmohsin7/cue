import { v } from "convex/values";
import {
  internalMutation, internalQuery,
  type MutationCtx,
  type QueryCtx,
} from "./_generated/server";
import type { Doc, Id } from "./_generated/dataModel";
import { explicitCaptureRequest } from "./lib/checklist";
import { calendarEvent } from "./schema";
import { localTime } from "../recall/calendar";
import { internal } from "./_generated/api";

export const capacityMessage = "Adding these items would exceed the limit of 100 open items. Complete or remove some, then retry.";
const oldCapacityMessage = "Your notebook has 100 open items. Complete or remove some before adding more.";
const questionID = (note: Doc<"notes">) => "capture-question-" + note._id + "-" + note.captureRun;
const byWireID = (ctx: QueryCtx, owner: string, id: string) =>
  ctx.db
    .query("notes")
    .withIndex("by_owner_id", (q) => q.eq("owner", owner).eq("id", id))
    .unique();
async function view(ctx: QueryCtx, note: Doc<"notes"> | null, includeReceipt = false) {
  if (
    !note ||
    note.deleted ||
    !note.captureState ||
    note.captureState === "cancelled"
  )
    return { state: "none" as const, items: [] };
  const state = note.captureState;
  if (state === "done" && note.calendarPlan) return {state, items: [],
    calendar: {...note.calendarPlan, device: note.calendarDevice, key: note._id, saved: !!note.calendarSaved}};

  if (state === "failed" && note.capacityPlan && !note.captureQuestion && !note.captureJob) return {
    state, items: [], problem: capacityMessage,
    ...(includeReceipt && { receipt: { id: "capacity-" + note._id, question: note.text, answer: capacityMessage } }),
  };
  if (state !== "done") return {
    state, items: [], ...(includeReceipt && state === "failed" && { retry_scheduled: !!note.captureJob }), ...(state === "failed" && note.captureQuestion && {
      question: note.captureQuestion, question_id: questionID(note),
      ...(includeReceipt && { receipt: { id: questionID(note), question: note.text, answer: note.captureQuestion } }),
    }),
  };
  // Captures from older deployments already have the deterministic turn id.
  const id = "capture-" + note._id;
  const turn = note.captureTurn
    ? await ctx.db.get(note.captureTurn)
    : await ctx.db
        .query("chatTurns")
        .withIndex("by_owner_id", (q) => q.eq("owner", note.owner).eq("id", id))
        .unique();
  if (!turn && !note.captureTurn && note.created_at === note.updated_at && explicitCaptureRequest(note.text)) {
    // Older versions completed some explicit requests without creating a receipt.
    // Let the owner retry on demand. Never recreate items from a completed turn.
    return { state: "failed" as const, items: [], ...(includeReceipt && { retry_scheduled: false }) };
  }
  if (!turn || turn.owner !== note.owner || turn.id !== id)
    return { state, items: [] };
  if (turn.answer === oldCapacityMessage && !turn.item_changes?.length && turn.question === note.text)
    return { state: "failed" as const, items: [], problem: capacityMessage,
      ...(includeReceipt && { receipt: { id: "capacity-" + note._id, question: note.text, answer: capacityMessage } }) };
  const ids = [
    ...new Set(
      (turn.item_changes ?? []).filter((c) => !c.removed).map((c) => c.id),
    ),
  ];
  const rows = await Promise.all(ids.map((id) => ctx.db.get(id)));
  return {
    state,
    ...(includeReceipt && { receipt: { id: turn.id, question: turn.question, answer: turn.answer } }),
    ...(turn.pending && turn.reminderDraft && { clarification: { question: turn.answer, ...turn.reminderDraft } }),
    items: rows.flatMap((row) =>
      row && row.owner === note.owner
        ? [
            {
              id: row._id,
              list: row.list,
              title: row.title,
              due_at: row.due_at,
              done: row.done,
            },
          ]
        : [],
    ),
  };
}
// Only mutate reminders linked to this user's note, in the same transaction as its receipt.
export const updateReminder = internalMutation({
  args: { owner: v.string(), id: v.string(), due: v.number(), item: v.optional(v.string()), title: v.string() },
  handler: async (ctx, { owner, id, due, item, title }): Promise<string | null> => {
    const note = await byWireID(ctx, owner, id);
    if (!note || note.deleted) return "missing";
    if (item) {
      const key = ctx.db.normalizeId("chatItems", item);
      const manual = key && await ctx.db.get(key);
      if (manual?.sourceNote === id && manual.owner === owner) {
        if (manual.done || manual.due_at !== due || manual.title !== title) return "changed";
        await ctx.db.delete(manual._id);
        const book = await ctx.db.query("chatBooks").withIndex("by_owner", q => q.eq("owner", owner)).unique();
        if (book) await ctx.db.patch(book._id, {revision: book.revision + 1});
        return null;
      }
    }
    if (!note.captureTurn) return "missing";
    const turn = await ctx.db.get(note.captureTurn);
    if (!turn || turn.owner !== owner) return "missing";
    if (item) {
      const link = turn.item_changes?.find(c => c.id === item && c.due_at !== null && !c.removed);
      if (!link) return "missing";
      const row = await ctx.db.get(link.id);
      if (!row) return null;
      if (row.owner !== owner || row.due_at !== due || row.title !== title || row.done) return "changed";
      const previous = await ctx.db.query("chatBooks").withIndex("by_owner", q => q.eq("owner", owner)).unique();
      await ctx.db.delete(row._id);
      if (previous) await ctx.db.patch(previous._id, { revision: previous.revision + 1 });
      return null;
    }
    if (!turn.pending || turn.reminderDraft?.title !== title) {
      return turn.item_changes?.some(c => c.title === title && c.due_at === due) ? null : "changed";
    }
    const result = await ctx.runMutation(internal.chatStore.createItem, {
      owner, id: "capture-time-" + note._id, title, list: "Reminders", due_at: due,
    });
    if (!result.item) return result.error ?? "changed";
    await ctx.db.patch(result.item.id, {captureSource: note.id});
    await ctx.db.patch(turn._id, { pending: undefined, reminderDraft: undefined,
      answer: "Reminder set for " + localTime(due, note.captureZone ?? "UTC") + " · " + title,
      item_changes: [...(turn.item_changes ?? []), { ...result.item, removed: false }] });
    return null;
  },
});
export const finishCalendar = internalMutation({
  args: { id: v.id("notes"), run: v.number(), lease: v.string(), event: calendarEvent },
  handler: async (ctx, {id, run, lease, event}) => {
    const note = await ctx.db.get(id);
    if (!note || note.deleted || !note.calendarDevice || note.captureState !== "pending" ||
        note.captureRun !== run || note.captureLease !== lease) return;
    await cancelPending(ctx, note.captureJob);
    await ctx.db.patch(id, {calendarPlan:event, captureState:"done", captureReplies:undefined, captureQuestion:undefined,
      captureLease:undefined, captureJob:undefined});
  },
});
export const calendarSaved = internalMutation({
  args: { owner:v.string(), id:v.string(), device:v.string() },
  handler: async (ctx, {owner,id,device}) => {
    const note = await byWireID(ctx,owner,id);
    if (!note || note.deleted || !note.calendarPlan || note.calendarDevice !== device) return false;
    if (!note.calendarSaved) {
      await ctx.db.patch(note._id,{calendarSaved:true});
      const book = await ctx.db.query("chatBooks").withIndex("by_owner", q => q.eq("owner", owner)).unique();
      const lastCalendarCapture = {note:note._id, at:Date.now()};
      if (book) await ctx.db.patch(book._id,{revision:book.revision + 1, lastCalendarCapture});
      else await ctx.db.insert("chatBooks",{owner, revision:1, lastCalendarCapture});
    }
    return true;
  },
});
export const attention = internalQuery({
  args: {owner:v.string()},
  handler: async (ctx, {owner}) => {
    const [questions, drafts] = await Promise.all([
      ctx.db.query("notes").withIndex("by_owner_question", q => q.eq("owner",owner).eq("deleted",false).eq("captureState","failed").gt("captureQuestion",undefined)).order("desc").take(200),
      ctx.db.query("chatTurns").withIndex("by_owner_draft", q => q.eq("owner",owner).gt("reminderDraft",undefined)).order("desc").take(200),
    ]);
    const result = questions.map(n => ({id:n.id, question:n.captureQuestion!}));
    for (const t of drafts) {
      if (!t.pending || !t.id.startsWith("capture-")) continue;
      const key = ctx.db.normalizeId("notes",t.id.slice(8));
      const n = key && await ctx.db.get(key);
      if (n && n.owner === owner && !n.deleted && n.captureState === "done" && n.captureTurn === t._id)
        result.push({id:n.id, question:t.answer});
    }
    return result;
  },
});
export const snapshot = internalMutation({
  args: { owner: v.string(), id: v.string(), receipt: v.optional(v.boolean()) },
  handler: async (ctx, { owner, id, receipt }) => {
    const note = await byWireID(ctx, owner, id);
    // Some old deployments exhausted their last retry while the row still read
    // pending. Admit one tracked job the first time that note is opened.
    if (
      note &&
      !note.deleted &&
      note.captureZone &&
      note.captureState === "pending" &&
      note.captureRun === undefined &&
      !note.captureJob
    ) {
      const run = 1;
      const job = await ctx.scheduler.runAfter(
        0,
        internal.chat.processCapture,
        { id: note._id, attempt: 0, run },
      );
      await ctx.db.patch(note._id, { captureRun: run, captureJob: job });
    }
    const result = await view(ctx, note, receipt);
    if (!note || note.deleted) return result;
    const manual = await ctx.db.query("chatItems").withIndex("by_owner_note", q => q.eq("owner", owner).eq("sourceNote", id)).collect();
    return {...result, ...(note.replySources?.length && {sources:note.replySources}), items: [...result.items, ...manual.map(row => ({
      id: row._id, title: row.title, list: row.list, due_at: row.due_at, done: row.done, sourceNote: id,
    }))]};

  },
});
export async function cancelPending(
  ctx: MutationCtx,
  job: Id<"_scheduled_functions"> | undefined,
) {
  if (job && (await ctx.db.system.get(job))?.state.kind === "pending")
    await ctx.scheduler.cancel(job);
}
export const retry = internalMutation({
  args: { owner: v.string(), id: v.string(), answer: v.optional(v.string()), question_id: v.optional(v.string()) },
  handler: async (ctx, { owner, id, answer, question_id }) => {
    const note = await byWireID(ctx, owner, id);
    if (!note || !note.captureZone || note.deleted)
      return view(ctx, note);
    if (answer !== undefined && (!note.captureQuestion || question_id !== questionID(note)))
      return { stale: true as const };
    if (note.captureState !== "failed") {
      const previous = await view(ctx, note);
      if (previous.state !== "failed") return previous;
      if ("problem" in previous && previous.problem) {
        // Retain the historical failure in Chat and release the idempotency key for the actual result.
        const old = await ctx.db.query("chatTurns").withIndex("by_owner_id", q =>
          q.eq("owner", owner).eq("id", "capture-" + note._id)).unique();
        if (old) await ctx.db.patch(old._id, { id: "capacity-" + note._id });
      }
    }
    await cancelPending(ctx, note.captureJob);
    const run = (note.captureRun ?? 0) + 1;
    const job = await ctx.scheduler.runAfter(0, internal.chat.processCapture, {
      id: note._id,
      attempt: 0,
      run,
    });
    await ctx.db.patch(note._id, {
      captureState: "pending",
      captureQuestion: undefined,
      captureTurn: undefined,
      ...(answer && note.captureQuestion && { captureReplies: [...(note.captureReplies ?? []).slice(-7), { question: note.captureQuestion, answer }] }),
      captureRun: run,
      captureLease: undefined,
      captureJob: job,
    });
    return { state: "pending" as const, items: [] };
  },
});
export const claim = internalMutation({
  args: { id: v.id("notes"), attempt: v.number(), run: v.optional(v.number()) },
  handler: async (ctx, { id, attempt, run }) => {
    const note = await ctx.db.get(id);
    if (!note || note.deleted || !note.captureZone || note.captureLease || note.captureQuestion)
      return null;
    const generation = note.captureRun ?? 0;
    // Previously scheduled jobs did not carry a generation. They may claim an
    // old pending record, but cannot reopen a newer manual retry.
    if (
      run !== undefined ? run !== generation : attempt > 0 && generation !== 0
    )
      return null;
    const auto =
      note.captureState === "failed" && !!note.captureJob && attempt > 0 && run !== undefined;
    if (note.captureState !== "pending" && !auto) return null;
    await cancelPending(ctx, note.captureJob);
    const lease = crypto.randomUUID();
    const job = await ctx.scheduler.runAfter(180000, internal.capture.failed, {
      id,
      run: generation,
      lease,
      attempt,
    });
    const now = Date.now();
    const planExpired = note.capacityPlan?.items.some(item => item.due_at !== null && item.due_at <= now);
    await ctx.db.patch(id, {
      ...(planExpired && { capacityPlan: undefined }),
      captureRun: generation,
      captureState: "pending",
      captureLease: lease,
      captureJob: job,
    });
    const recentItems = await ctx.db.query("chatItems")
      .withIndex("by_owner_visible_done", q => q.eq("owner", note.owner).eq("archived", undefined).eq("done", false))
      .order("desc").take(100);
    return {
      capacityPlan: planExpired ? undefined : note.capacityPlan,
      replies: note.captureReplies,
      lists: [...new Set(recentItems.filter(item => item.due_at === null).map(item => item.list))],
      owner: note.owner,
      text: note.text,
      created_at: note.created_at,
      zone: note.captureZone,
      run: generation,
      lease,
    };
  },
});
export const failed = internalMutation({
  args: {
    id: v.id("notes"),
    run: v.number(),
    lease: v.string(),
    attempt: v.number(),
    question: v.optional(v.string()),
  },
  handler: async (ctx, { id, run, lease, attempt, question }) => {
    const note = await ctx.db.get(id);
    if (
      !note ||
      note.deleted ||
      note.captureState !== "pending" ||
      note.captureRun !== run ||
      note.captureLease !== lease
    )
      return;
    await cancelPending(ctx, note.captureJob);
    const job =
      !question && attempt < 10
        ? await ctx.scheduler.runAfter(
            Math.min(3600000, 60000 * 2 ** attempt),
            internal.chat.processCapture,
            { id, run, attempt: attempt + 1 },
          )
        : undefined;
    await ctx.db.patch(id, {
      captureState: "failed",
      captureQuestion: question,
      ...(question && { capacityPlan: undefined }),
      captureLease: undefined,
      captureJob: job,
    });
    return question ? { id: "capture-question-" + id + "-" + run, question: note.text, answer: question } : null;
  },
});
