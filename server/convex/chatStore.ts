import { recallText } from "./notes";
import { v, type Infer } from "convex/values";
import {
  internalMutation,
  internalQuery,
  type QueryCtx,
  type MutationCtx,
} from "./_generated/server";
import type { Doc } from "./_generated/dataModel";
import { internal } from "./_generated/api";
import { cancelPending, capacityMessage } from "./capture";
import { chatMode, itemChange, source, reminderDraft, calendarEvent, calendarEdit } from "./schema";

function item(row: Doc<"chatItems">) {
  const sourceNote = row.sourceNote ?? row.captureSource;
  return {
    id: row._id,
    ...(sourceNote && { sourceNote }),
    list: row.list,
    title: row.title,
    due_at: row.due_at,
    done: row.done,
  };
}
function turnCalendar(row: Doc<"chatTurns">) {
  if (!row.calendarPlan || !row.calendarDevice) return {};
  const plan = {...row.calendarPlan, key:"chat-" + row._id, device:row.calendarDevice, saved:!!row.calendarSaved};
  // Older clients only understand calendar creation and must never insert a second event for an edit.
  return row.calendarEdit ? {calendar_edit:{...plan, ...row.calendarEdit}} : {calendar:plan};
}
function result(row: Doc<"chatTurns">) {
  return {
    answer: row.answer,
    sources: row.sources,
    mode: row.mode,
    ...turnCalendar(row),
    item_changes: row.item_changes ?? [],
  };
}
async function book(ctx: QueryCtx, owner: string) {
  return ctx.db
    .query("chatBooks")
    .withIndex("by_owner", (q) => q.eq("owner", owner))
    .unique();
}
async function revision(
  ctx: MutationCtx,
  owner: string,
  previous: Doc<"chatBooks"> | null,
) {
  const next = (previous?.revision ?? 0) + 1;
  if (previous) await ctx.db.patch(previous._id, { revision: next });
  else await ctx.db.insert("chatBooks", { owner, revision: next });
  return next;
}
async function getItems(ctx: QueryCtx, owner: string) {
  const query = (done: boolean) =>
    ctx.db
      .query("chatItems")
      .withIndex("by_owner_visible_done", (q) =>
        q.eq("owner", owner).eq("archived", undefined).eq("done", done),
      )
      .order("desc");
  const [active, done] = await Promise.all([
    query(false).take(101),
    query(true).take(40),
  ]);
  return [...active, ...done].map(item);
}
const historyPageSize = 40;
function serializeTurn(row: Doc<"chatTurns">) {
  return { id: row.id, question: row.question, answer: row.answer, sources: row.sources, ...turnCalendar(row),
    item_changes: row.item_changes ?? [], created_at: row.created_at };
}
function historyPage(rows: Doc<"chatTurns">[]) {
  const turns = rows.slice(0, historyPageSize).reverse();
  return { turns: turns.map(serializeTurn),
    older_before: rows.length > historyPageSize ? turns[0].sequence : null };
}
export const history = internalQuery({
  args: { owner: v.string(), before: v.number() },
  handler: async (ctx, { owner, before }) => historyPage(await ctx.db.query("chatTurns")
    .withIndex("by_owner_sequence", q => q.eq("owner", owner).lt("sequence", before))
    .order("desc").take(historyPageSize + 1)),
});
export const snapshot = internalQuery({
  args: { owner: v.string(), context: v.boolean() },
  handler: async (ctx, { owner, context }) => {
    const [current, rows, items, namedLists] = await Promise.all([
      book(ctx, owner),
      ctx.db
        .query("chatTurns")
        .withIndex("by_owner_sequence", (q) => q.eq("owner", owner))
        .order("desc")
        .take(context ? 8 : historyPageSize + 1),
      getItems(ctx, owner),
      context ? [] : ctx.db.query("namedLists").withIndex("by_owner_name", q => q.eq("owner", owner)).collect(),
    ]);
    const recent = current?.lastCalendarCapture;
    const captured = context && recent && recent.at > (rows[0]?.created_at ?? 0) ? await ctx.db.get(recent.note) : null;
    const captureEvent = captured?.owner === owner && !captured.deleted && captured.calendarPlan && captured.calendarDevice
      ? {...captured.calendarPlan, key:captured._id, device:captured.calendarDevice, saved:!!captured.calendarSaved} : undefined;
    return {
      captureEvent,
      revision: current?.revision ?? 0,
      ...historyPage(rows),
      items,
      lists: namedLists.filter(row => !row.archived).map(row => row.name),
      archivedLists: namedLists.filter(row => row.archived).map(row => row.name),
      lastChecklist: !captureEvent && rows[0]?.createdChecklist ? rows[0].item_changes : undefined,
      pending: rows[0]?.pending ?? "",
      calendarAnchor: rows[0]?.calendarAnchor,
      pendingDay: rows[0]?.reminderDraft?.suggested_due,
      pendingCapture: rows[0]?.reminderDraft ? rows[0]?._id : undefined,
    };
  },
});
export const lookup = internalQuery({
  args: { owner: v.string(), id: v.string() },
  handler: async (ctx, { owner, id }) => {
    const row = await ctx.db
      .query("chatTurns")
      .withIndex("by_owner_id", (q) => q.eq("owner", owner).eq("id", id))
      .unique();
    return row ? { question: row.question, ...result(row) } : null;
  },
});
export const datedPage = internalQuery({
  args: { owner: v.string(), start: v.number(), end: v.number(), cursor: v.union(v.string(), v.null()) },
  handler: async (ctx, { owner, start, end, cursor }) => {
    const result = await ctx.db.query("notes").withIndex("by_owner_live_created", q =>
      q.eq("owner", owner).eq("deleted", false).gte("created_at", start).lt("created_at", end))
      .order("desc").paginate({ cursor, numItems: 24 });
    return { cursor: result.continueCursor, done: result.isDone,
      notes: result.page.map(({ id, text, created_at }) => ({ id, text, created_at })) };
  },
});
export const recent = internalQuery({
  args: { owner: v.string(), start: v.number(), end: v.number() },
  handler: async (ctx, { owner, start, end }) => {
    const rows = await ctx.db
      .query("notes")
      .withIndex("by_owner_live_created", (q) =>
        q
          .eq("owner", owner)
          .eq("deleted", false)
          .gte("created_at", start)
          .lt("created_at", end),
      )
      .order("desc")
      .take(13);
    return {
      more: rows.length > 12,
      sources: rows.slice(0, 12).map((n) => ({
        id: n.id,
        text: n.text.slice(0, 1400),
        created_at: n.created_at,
      })),
    };
  },
});
export const op = v.union(
  v.object({
    action: v.literal("add"),
    list: v.string(),
    title: v.string(),
    due_at: v.union(v.null(), v.number()),
  }),
  v.object({ action: v.literal("note"), title: v.string() }),
  v.object({
    action: v.literal("edit"),
    id: v.id("chatItems"),
    done: v.optional(v.boolean()),
    due_at: v.optional(v.number()),
    remove: v.optional(v.boolean()),
  }),
);
export const commit = internalMutation({
  args: {
    owner: v.string(),
    id: v.string(),
    question: v.string(),
    expected: v.number(),
    answer: v.string(),
    sources: v.array(source),
    mode: chatMode,
    operations: v.array(op),
    pending: v.optional(v.string()),
    calendarAnchor: v.optional(v.object({at:v.number(), zone:v.string()})),
    calendarPlan: v.optional(calendarEvent), calendarEdit:v.optional(calendarEdit),
    calendarDevice: v.optional(v.string()),
    reminderDraft: v.optional(reminderDraft),
    captureSource: v.optional(v.string()),
    resolves: v.optional(v.id("chatTurns")),
  },
  handler: async (
    ctx,
    { owner, id, question, expected, operations, resolves, captureSource, ...reply },
  ) => {
    const old = await ctx.db
      .query("chatTurns")
      .withIndex("by_owner_id", (q) => q.eq("owner", owner).eq("id", id))
      .unique();
    if (old)
      return old.question === question
        ? { reply: result(old) }
        : { error: "id" };
    const previous = await book(ctx, owner);
    if ((previous?.revision ?? 0) !== expected) return { error: "race" };
    const now = Date.now();
    const item_changes: Infer<typeof itemChange>[] = [];
    if (operations.length) {
      if (resolves && !captureSource) {
        const parent = await ctx.db.get(resolves);
        if (parent?.owner === owner && parent.id.startsWith("capture-")) {
          const key = ctx.db.normalizeId("notes", parent.id.slice(8));
          const note = key && await ctx.db.get(key);
          if (note && !note.deleted && note.owner === owner && note.captureTurn === resolves) captureSource = note.id;
        }
      }
      const items = await getItems(ctx, owner);
      let active = items.filter((i) => !i.done).length;
      for (const o of operations) {
        if (o.action === "note") continue;
        if ("due_at" in o && typeof o.due_at === "number" && o.due_at <= now)
          return { error: "past" };
        if (o.action === "add") {
          if (o.due_at === null && (await namedList(ctx, owner, o.list))?.archived) return {error: "archived"};
          active++;
          continue;
        }
        const current = items.find((i) => i.id === o.id);
        if (!current) return { error: "race" };
        if (!current.done && (o.remove || o.done === true)) active--;
        if (current.done && o.done === false) active++;
      }
      if (active > 100) return { error: "capacity" };
      for (const o of operations) {
        if (o.action === "add") {
          const newId = await ctx.db.insert("chatItems", {
            owner, captureSource,
            title: o.title,
            list: o.list,
            due_at: o.due_at,
            done: false,
            updated_at: now,
          });
          item_changes.push({
            id: newId,
            ...(captureSource && {sourceNote: captureSource}),
            title: o.title,
            list: o.list,
            due_at: o.due_at,
            done: false,
            removed: false,
          });
        } else if (o.action === "note") {
          const uuid = crypto.randomUUID();
          await ctx.runMutation(internal.notes.sync, {
            owner,
            cursor: 0,
            changes: [
              {
                id: uuid,
                text: o.title,
                created_at: now,
                updated_at: now,
                deleted: false,
              },
            ],
          });
        } else {
          const before = items.find((i) => i.id === o.id)!; // Checked against this owner's items above.
          if (o.remove) {
            await ctx.db.delete(o.id);
            item_changes.push({ ...before, removed: true });
          } else {
            const done = o.done ?? before.done;
            const due_at = o.due_at ?? before.due_at;
            if (done === before.done && due_at === before.due_at) continue;
            await ctx.db.patch(o.id, { done, due_at, updated_at: now });
            item_changes.push({ ...before, done, due_at, removed: false });
          }
        }
      }
    }
    if (resolves && item_changes.some(change => change.due_at !== null && !change.removed)) {
      const parent = await ctx.db.get(resolves);
      if (!parent || parent.owner !== owner || !parent.pending || !parent.reminderDraft) throw Error("Reminder changed");
      await ctx.db.patch(resolves, { pending: undefined, reminderDraft: undefined,
        item_changes: [...(parent.item_changes ?? []), ...item_changes.filter(change => change.due_at !== null && !change.removed)] });
    }
    const sequence = await revision(ctx, owner, previous);
    const turnID = await ctx.db.insert("chatTurns", {
      owner,
      id,
      question,
      ...reply,
      ...(operations.length && operations.every(o => o.action === "add" && o.due_at === null && o.list === item_changes[0]?.list) ? {createdChecklist:true} : {}),
      item_changes,
      sequence,
      created_at: now,
    });
    return {reply: result((await ctx.db.get(turnID))!)};
  },
});
export const saveReply = internalMutation({
  args:{owner:v.string(), id:v.string()},
  handler:async(ctx,{owner,id}) => {
    const turn = await ctx.db.query("chatTurns").withIndex("by_owner_id",q=>q.eq("owner",owner).eq("id",id)).unique();
    if (!turn) return null;
    const noteId = "chat-reply-" + turn._id;
    const find = () => ctx.db.query("notes").withIndex("by_owner_id",q=>q.eq("owner",owner).eq("id",noteId)).unique();
    const prior = await find();
    if (prior && !prior.deleted) return noteId;
    const now = Math.max(Date.now(),(prior?.updated_at ?? 0)+1);
    await ctx.runMutation(internal.notes.sync,{owner,cursor:0,changes:[{id:noteId,text:turn.answer,
      created_at:prior?.created_at ?? now,updated_at:now,deleted:false}]});
    const note = await find();
    if (!note || note.deleted) throw Error("Reply could not be saved");
    if (turn.sources.length) await ctx.db.patch(note._id,{replySources:turn.sources});
    return noteId;
  },
});
export const calendarSaved = internalMutation({
  args: { owner: v.string(), id: v.string(), device: v.string(), locale: v.string() },
  handler: async (ctx, {owner, id, device, locale}) => {
    const row = await ctx.db.query("chatTurns").withIndex("by_owner_id", q => q.eq("owner", owner).eq("id", id)).unique();
    if (!row?.calendarPlan || row.calendarDevice !== device) return null;
    if (row.calendarSaved) return result(row);
    const event = row.calendarPlan;
    const label = new Intl.DateTimeFormat(locale, {timeZone: event.all_day ? "UTC" : event.zone,
      dateStyle: "full", ...(event.all_day ? {} : {timeStyle: "short"})}).format(event.start);
    const answer = row.calendarEdit
      ? event.title + " moved from " + new Intl.DateTimeFormat(locale,{timeZone:event.zone,dateStyle:"full",timeStyle:"short"}).format(row.calendarEdit.previousStart) + " to " + label + "."
      : "Added to Calendar · " + event.title + " · " + label + (event.all_day ? " · All day" : "");
    await ctx.db.patch(row._id, {answer, calendarSaved: true});
    if (row.calendarEdit) {
      const key = ctx.db.normalizeId("notes", row.calendarEdit.originalKey);
      const original = key && await ctx.db.get(key);
      if (original?.owner === owner && !original.deleted && original.calendarPlan?.start === row.calendarEdit.previousStart)
        await ctx.db.patch(original._id,{calendarPlan:event});
    }
    await revision(ctx, owner, await book(ctx, owner));
    return result({...row, answer, calendarSaved:true});
  },
});
// Commit the model result and the processed flag together, even when an upload is retried.
export const finishCapture = internalMutation({
  args: {
    id: v.id("notes"),
    run: v.optional(v.number()),
    lease: v.optional(v.string()),
    text: v.string(),
    recordedAt: v.number(),
    operations: v.array(op),
    answer: v.string(),
    clarify: v.boolean(),
    draft: v.optional(reminderDraft),
  },
  handler: async (
    ctx,
    input,
  ): Promise<{ id: string; question: string; answer: string } | null> => {
    const note = await ctx.db.get(input.id);
    if (
      !note ||
      note.deleted ||
      note.text !== input.text ||
      note.created_at !== input.recordedAt
    )
      return null;
    const id = "capture-" + note._id;
    if (note.captureState !== "pending") {
      const prior = await ctx.runQuery(internal.chatStore.lookup, {
        owner: note.owner,
        id,
      });
      return prior
        ? { id, question: prior.question, answer: prior.answer }
        : null;
    }
    if (note.captureRun !== input.run || note.captureLease !== input.lease)
      return null;
    let answer = input.answer;
    if (answer) {
      const base = {
        owner: note.owner,
        id,
        question: note.text,
        captureSource: note.id,
        expected: (await book(ctx, note.owner))?.revision ?? 0,
        sources: [],
        mode: "model" as const,
      };
      const saved = await ctx.runMutation(internal.chatStore.commit, {
        ...base,
        answer,
        operations: input.operations,
        ...(input.clarify && { pending: note.text, reminderDraft: input.draft }),
      });
      if (!saved.reply) {
        if (saved.error === "capacity") {
          const items = input.operations.filter(op => op.action === "add");
          await cancelPending(ctx, note.captureJob);
          await ctx.db.patch(note._id, { captureState: "failed", captureLease: undefined, captureJob: undefined,
            capacityPlan: { items, answer } });
          return { id: "capacity-" + note._id, question: note.text, answer: capacityMessage };
        }
        if (saved.error !== "past" && saved.error !== "archived") throw Error("Capture changed");
        answer = saved.error === "archived" ? "That list is archived. Restore it to add items." : "That time has passed. What future time should I use?";
        const receipt = await ctx.runMutation(internal.chatStore.commit, {
          ...base,
          answer,
          operations: [],
          ...(saved.error === "past" && { pending: note.text }),
        });
        if (!receipt.reply) throw Error("Capture changed");
      }
    }
    const turn = answer
      ? await ctx.db
          .query("chatTurns")
          .withIndex("by_owner_id", (q) =>
            q.eq("owner", note.owner).eq("id", id),
          )
          .unique()
      : null;
    await cancelPending(ctx, note.captureJob);
    await ctx.db.patch(note._id, {
      captureState: "done",
      capacityPlan: undefined,
      captureQuestion: undefined,
      captureReplies: undefined,
      captureLease: undefined,
      captureJob: undefined,
      captureTurn: turn?._id,
    });
    return answer ? { id, question: note.text, answer } : null;
  },
});

export const createItem = internalMutation({
  args: {
    owner: v.string(),
    id: v.string(),
    sourceNote: v.optional(v.string()),
    title: v.string(),
    list: v.string(),
    due_at: v.union(v.number(), v.null()),
  },
  handler: async (ctx, { owner, id, title, list, due_at, sourceNote }) => {
    const receipt = await ctx.db
      .query("itemCreations")
      .withIndex("by_owner_request", (q) =>
        q.eq("owner", owner).eq("requestId", id),
      )
      .unique();
    if (receipt) {
      if (
        receipt.title !== title ||
        receipt.list !== list ||
        receipt.due_at !== due_at || receipt.sourceNote !== sourceNote
      )
        return { error: "conflict" };
      return { item: { id: receipt.itemId, title, list, due_at, done: false } };
    }
    if (due_at === null && (await namedList(ctx, owner, list))?.archived) return {error: "archived"};
    if (sourceNote) {
      const note = await ctx.db.query("notes").withIndex("by_owner_id", q => q.eq("owner", owner).eq("id", sourceNote)).unique();
      if (!note || note.deleted) return {error: "note"};
    }
    const now = Date.now();
    if (due_at !== null && due_at <= now) return { error: "past" };
    const open = await ctx.db
      .query("chatItems")
      .withIndex("by_owner_visible_done", (q) =>
        q.eq("owner", owner).eq("archived", undefined).eq("done", false),
      )
      .take(100);
    if (open.length >= 100) return { error: "capacity" };
    const itemId = await ctx.db.insert("chatItems", {
      owner,
      title,
      list,
      due_at,
      done: false,
      updated_at: now,
      sourceNote,
    });
    await ctx.db.insert("itemCreations", {
      owner,
      requestId: id,
      sourceNote,
      itemId,
      title,
      list,
      due_at,
    });
    await revision(ctx, owner, await book(ctx, owner));
    return { item: { id: itemId, title, list, due_at, done: false } };
  },
});
// Existing captures already record the exact item IDs created by each voice request.
export const linkExistingCaptures = internalMutation({
  args: {cursor: v.optional(v.string())},
  handler: async (ctx, {cursor}) => {
    const page = await ctx.db.query("notes").paginate({cursor: cursor ?? null, numItems: 32});
    let linked = 0;
    for (const note of page.page) {
      if (note.deleted || note.captureState !== "done") continue;
      const turn = note.captureTurn ? await ctx.db.get(note.captureTurn) :
        await ctx.db.query("chatTurns").withIndex("by_owner_id", q => q.eq("owner", note.owner).eq("id", "capture-" + note._id)).unique();
      if (!turn || turn.owner !== note.owner || turn.id !== "capture-" + note._id) continue;
      for (const change of turn.item_changes ?? []) {
        if (change.removed) continue;
        const row = await ctx.db.get(change.id);
        if (row && row.owner === note.owner && !row.sourceNote && !row.captureSource) {
          await ctx.db.patch(row._id, {captureSource: note.id});
          linked++;
        }
      }
    }
    if (!page.isDone) await ctx.scheduler.runAfter(0, internal.chatStore.linkExistingCaptures, {cursor: page.continueCursor});
    return linked;
  },
});

export const respondToReminder = internalMutation({
  args: {owner: v.string(), id: v.string(), expectedDue: v.number(), action: v.union(v.literal("done"), v.literal("snooze")), snoozeUntil: v.optional(v.number())},
  handler: async (ctx, {owner, id, expectedDue, action, snoozeUntil}) => {
    const key = ctx.db.normalizeId("chatItems", id);
    const row = key && await ctx.db.get(key);
    if (!row || row.owner !== owner || row.done || row.due_at !== expectedDue) return {applied: false};
    const now = Date.now();
    if (action === "snooze" && (!snoozeUntil || snoozeUntil <= now)) return {applied: false, expired: true};
    await ctx.db.patch(row._id, action === "done" ? {done: true, updated_at: now} : {due_at: snoozeUntil!, updated_at: now});
    await revision(ctx, owner, await book(ctx, owner));
    return {applied: true};
  },
});

export const changeListItem = internalMutation({
  args: {owner: v.string(), id: v.string(), previousTitle: v.string(), previousList: v.string(),
    change: v.union(v.null(), v.object({title: v.string(), list: v.string()}))},
  handler: async (ctx, {owner, id, previousTitle, previousList, change}) => {
    const key = ctx.db.normalizeId("chatItems", id);
    const row = key && await ctx.db.get(key);
    if (!row) return change ? "missing" : null;
    if (row.owner !== owner || row.due_at !== null) return "missing";
    if (change && (row.archived || (await namedList(ctx, owner, change.list))?.archived)) return "changed";
    if (change && row.title === change.title && row.list === change.list) return null;
    if (row.title !== previousTitle || row.list !== previousList) return "changed";
    if (change) await ctx.db.patch(row._id, {...change, updated_at: Date.now()});
    else await ctx.db.delete(row._id);
    await revision(ctx, owner, await book(ctx, owner));
    return null;
  },
});

function namedList(ctx: QueryCtx, owner: string, name: string) {
  return ctx.db.query("namedLists").withIndex("by_owner_name", q => q.eq("owner", owner).eq("name", name)).unique();
}

export const manageList = internalMutation({
  args: {owner: v.string(), name: v.string(), action: v.union(v.literal("rename"), v.literal("archive"), v.literal("restore")), newName: v.optional(v.string())},
  handler: async (ctx, {owner, name, action, newName}) => {
    const named = await namedList(ctx, owner, name);
    const members = (list: string) => ctx.db.query("chatItems").withIndex("by_owner_list", q => q.eq("owner", owner).eq("list", list).eq("due_at", null));
    const rows = await members(name).collect();
    if (!named && !rows.length) return "List no longer exists";
    const destination = action === "rename" ? newName! : name;
    if (action === "rename") {
      if (named?.archived) return "Restore this list before renaming it";
      if (destination === name) return null;
      if (await namedList(ctx, owner, destination) || await members(destination).first()) return "A list with this name already exists";
    } else if (!!named?.archived === (action === "archive")) return null;
    if (action === "restore") {
      const active = (await getItems(ctx, owner)).filter(i => !i.done).length;
      if (active + rows.filter(i => !i.done).length > 100) return "Complete or archive other items before restoring this list";
    }
    const archived = action === "archive" ? true : undefined;
    if (named) await ctx.db.patch(named._id, {originalName: named.originalName ?? name, name: destination, archived});
    else await ctx.db.insert("namedLists", {owner, name: destination, archived, requestId: crypto.randomUUID(), initialTitles: []});
    for (const row of rows) await ctx.db.patch(row._id, {list: destination, archived});
    await revision(ctx, owner, await book(ctx, owner));
    return null;
  },
});

export const searchItems = internalQuery({
  args: {owner: v.string(), query: v.string(), cursor: v.union(v.null(), v.string())},
  handler: async (ctx, {owner, query, cursor}) => {
    const page = await ctx.db.query("chatItems").withIndex("by_owner_visible_done", q => q.eq("owner", owner).eq("archived", undefined))
      .paginate({cursor, numItems: 200});
    const needle = query.toLocaleLowerCase();
    return {items: page.page.filter(row => row.title.toLocaleLowerCase().includes(needle) || row.list.toLocaleLowerCase().includes(needle)).map(item),
      cursor: page.isDone ? null : page.continueCursor};
  },
});
export const createList = internalMutation({
  args: {owner: v.string(), id: v.string(), name: v.string(), titles: v.array(v.string())},
  handler: async (ctx, {owner, id, name, titles}) => {
    const receipt = await ctx.db.query("namedLists").withIndex("by_owner_request", q => q.eq("owner", owner).eq("requestId", id)).unique();
    if (receipt) return (receipt.originalName ?? receipt.name) === name && JSON.stringify(receipt.initialTitles) === JSON.stringify(titles) ? null : "Request changed";
    const existing = await ctx.db.query("namedLists").withIndex("by_owner_name", q => q.eq("owner", owner).eq("name", name)).unique();
    const legacy = await ctx.db.query("chatItems").withIndex("by_owner_list", q => q.eq("owner", owner).eq("list", name).eq("due_at", null)).first();
    if (existing || legacy) return "A list with this name already exists";
    const open = await ctx.db.query("chatItems").withIndex("by_owner_visible_done", q => q.eq("owner", owner).eq("archived", undefined).eq("done", false)).take(100);
    if (open.length + titles.length > 100) return "Open item limit reached";
    await ctx.db.insert("namedLists", {owner, name, requestId: id, initialTitles: titles});
    for (const title of titles) await ctx.db.insert("chatItems", {owner, title, list: name, due_at: null, done: false, updated_at: Date.now()});
    await revision(ctx, owner, await book(ctx, owner));
    return null;
  },
});

export const editReminder = internalMutation({
  args: { owner: v.string(), id: v.string(), title: v.string(), due_at: v.number(),
    previousTitle: v.string(), previousDue: v.number() },
  handler: async (ctx, { owner, id, title, due_at, previousTitle, previousDue }) => {
    const key = ctx.db.normalizeId("chatItems", id);
    const row = key && await ctx.db.get(key);
    if (!row || row.owner !== owner || row.due_at === null) return { error: "missing" };
    if (row.title === title && row.due_at === due_at) return { item: item(row) };
    if (row.title !== previousTitle || row.due_at !== previousDue) return { error: "changed" };
    if (due_at !== row.due_at && due_at <= Date.now()) return { error: "past" };
    await ctx.db.patch(row._id, { title, due_at, updated_at: Date.now() });
    await revision(ctx, owner, await book(ctx, owner));
    return { item: { ...item(row), title, due_at } };
  },
});
export const setDone = internalMutation({
  args: { owner: v.string(), id: v.string(), done: v.boolean() },
  handler: async (ctx, { owner, id, done }) => {
    const key = ctx.db.normalizeId("chatItems", id);
    const row = key && (await ctx.db.get(key));
    if (!row || row.owner !== owner) return { error: "missing" };
    if (row.done !== done) {
      if (
        !done &&
        (await getItems(ctx, owner)).filter((i) => !i.done).length >= 100
      )
        return { error: "capacity" };
      await ctx.db.patch(row._id, { done, updated_at: Date.now() });
      await revision(ctx, owner, await book(ctx, owner));
    }
    return { item: { ...item(row), done } };
  },
});
export const cited = internalQuery({
  args: { owner: v.string(), ids: v.array(v.string()) },
  handler: async (ctx, { owner, ids }) => {
    const rows = await Promise.all(
      ids.slice(0, 5).map((id) =>
        ctx.db
          .query("notes")
          .withIndex("by_owner_id", (q) => q.eq("owner", owner).eq("id", id))
          .unique(),
      ),
    );
    return rows.flatMap((n) =>
      n && !n.deleted
        ? [{ id: n.id, text: recallText(n).slice(0, 4000), created_at: n.created_at }]
        : [],
    );
  },
});
