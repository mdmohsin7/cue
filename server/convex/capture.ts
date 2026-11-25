import { v } from "convex/values";
import {
  internalMutation,
  type MutationCtx,
  type QueryCtx,
} from "./_generated/server";
import type { Doc, Id } from "./_generated/dataModel";
import { internal } from "./_generated/api";

const byWireID = (ctx: QueryCtx, owner: string, id: string) =>
  ctx.db
    .query("notes")
    .withIndex("by_owner_id", (q) => q.eq("owner", owner).eq("id", id))
    .unique();
async function view(ctx: QueryCtx, note: Doc<"notes"> | null) {
  if (
    !note ||
    note.deleted ||
    !note.captureState ||
    note.captureState === "cancelled"
  )
    return { state: "none" as const, items: [] };
  const state = note.captureState;
  if (state !== "done") return { state, items: [] };
  // Captures from older deployments already have the deterministic turn id.
  const id = "capture-" + note._id;
  const turn = note.captureTurn
    ? await ctx.db.get(note.captureTurn)
    : await ctx.db
        .query("chatTurns")
        .withIndex("by_owner_id", (q) => q.eq("owner", note.owner).eq("id", id))
        .unique();
  if (!turn || turn.owner !== note.owner || turn.id !== id)
    return { state, items: [] };
  const ids = [
    ...new Set(
      (turn.item_changes ?? []).filter((c) => !c.removed).map((c) => c.id),
    ),
  ];
  const rows = await Promise.all(ids.map((id) => ctx.db.get(id)));
  return {
    state,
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
export const snapshot = internalMutation({
  args: { owner: v.string(), id: v.string() },
  handler: async (ctx, { owner, id }) => {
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
    return view(ctx, note);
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
  args: { owner: v.string(), id: v.string() },
  handler: async (ctx, { owner, id }) => {
    const note = await byWireID(ctx, owner, id);
    if (
      !note ||
      note.deleted ||
      note.captureState !== "failed" ||
      !note.captureZone
    )
      return view(ctx, note);
    await cancelPending(ctx, note.captureJob);
    const run = (note.captureRun ?? 0) + 1;
    const job = await ctx.scheduler.runAfter(0, internal.chat.processCapture, {
      id: note._id,
      attempt: 0,
      run,
    });
    await ctx.db.patch(note._id, {
      captureState: "pending",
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
    if (!note || note.deleted || !note.captureZone || note.captureLease)
      return null;
    const generation = note.captureRun ?? 0;
    // Previously scheduled jobs did not carry a generation. They may claim an
    // old pending record, but cannot reopen a newer manual retry.
    if (
      run !== undefined ? run !== generation : attempt > 0 && generation !== 0
    )
      return null;
    const auto =
      note.captureState === "failed" && attempt > 0 && run !== undefined;
    if (note.captureState !== "pending" && !auto) return null;
    await cancelPending(ctx, note.captureJob);
    const lease = crypto.randomUUID();
    const job = await ctx.scheduler.runAfter(180000, internal.capture.failed, {
      id,
      run: generation,
      lease,
      attempt,
    });
    await ctx.db.patch(id, {
      captureRun: generation,
      captureState: "pending",
      captureLease: lease,
      captureJob: job,
    });
    return {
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
  },
  handler: async (ctx, { id, run, lease, attempt }) => {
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
      attempt < 10
        ? await ctx.scheduler.runAfter(
            Math.min(3600000, 60000 * 2 ** attempt),
            internal.chat.processCapture,
            { id, run, attempt: attempt + 1 },
          )
        : undefined;
    await ctx.db.patch(id, {
      captureState: "failed",
      captureLease: undefined,
      captureJob: job,
    });
  },
});
