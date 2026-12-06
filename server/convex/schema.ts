import { defineSchema, defineTable } from "convex/server";
import { v } from "convex/values";

export const noteFields = {
  id: v.string(),
  text: v.string(),
  created_at: v.number(),
  updated_at: v.number(),
  deleted: v.boolean(),
};
export const captureContext = v.object({ at: v.number(), id: v.optional(v.string()), after: v.optional(v.number()) });
export const noteValidator = v.object(noteFields);
export const spellingValidator = v.object({ heard: v.string(), spelling: v.string(), updated: v.number() });
export const source = v.object({ id: v.string(), text: v.string(), created_at: v.number() });
export const itemChange = v.object({
  id: v.id("chatItems"), list: v.string(), title: v.string(),
  due_at: v.union(v.number(), v.null()), done: v.boolean(), removed: v.boolean(), sourceNote: v.optional(v.string()),
});
export const calendarEvent = v.object({ title: v.string(), start: v.number(), end: v.number(), zone: v.string(), all_day: v.boolean(), location: v.optional(v.string()) });
export const calendarEdit = v.object({originalKey:v.string(), previousStart:v.number(), previousEnd:v.number()});
export const reminderDraft = v.object({ title: v.string(), suggested_due: v.optional(v.number()) });
export const chatMode = v.union(v.literal("model"), v.literal("extractive"), v.literal("no_match"));
export const DIMENSIONS = 384;
// Convex vector filters accept equality or disjunction. Combining both values
// into one key restricts the candidate set before ranking during a reindex.
export function embeddingPartition(owner: string, model: string) {
  return JSON.stringify([owner, model]);
}

export default defineSchema({
  chatBooks: defineTable({owner:v.string(), revision:v.number(), lastCalendarCapture:v.optional(v.object({note:v.id("notes"), at:v.number()}))}).index("by_owner", ["owner"]),
  chatTurns: defineTable({
    owner:v.string(), id:v.string(), question:v.string(), answer:v.string(), sources:v.array(source),
    createdChecklist:v.optional(v.boolean()), calendarEdit:v.optional(calendarEdit),
    calendarAnchor: v.optional(v.object({at:v.number(), zone:v.string()})),
    calendarPlan: v.optional(calendarEvent), calendarDevice: v.optional(v.string()), calendarSaved: v.optional(v.boolean()),
    item_changes:v.optional(v.array(itemChange)), mode:chatMode, created_at:v.number(), sequence:v.number(), pending:v.optional(v.string()), reminderDraft:v.optional(reminderDraft),
  }).index("by_owner_id", ["owner","id"]).index("by_owner_sequence", ["owner","sequence"]).index("by_owner_draft", ["owner","reminderDraft"]),
  namedLists: defineTable({
    owner: v.string(), name: v.string(), originalName: v.optional(v.string()), archived: v.optional(v.boolean()), requestId: v.string(), initialTitles: v.array(v.string()),
  }).index("by_owner_name", ["owner", "name"]).index("by_owner_request", ["owner", "requestId"]),
  itemCreations: defineTable({
    owner:v.string(), requestId:v.string(), itemId:v.id("chatItems"),
    title:v.string(), list:v.string(), due_at:v.union(v.number(),v.null()), sourceNote: v.optional(v.string()),
  }).index("by_owner_request",["owner","requestId"]),
  chatItems: defineTable({ owner:v.string(), list:v.string(), title:v.string(), due_at:v.union(v.number(),v.null()), done:v.boolean(), updated_at:v.number(), sourceNote: v.optional(v.string()), captureSource: v.optional(v.string()), archived: v.optional(v.boolean()) })
    .index("by_owner_list", ["owner", "list", "due_at"])
    .index("by_owner_note", ["owner", "sourceNote"])
    .index("by_owner_visible_done", ["owner","archived","done","updated_at"])
    .index("by_owner_done_updated", ["owner","done","updated_at"]),
  vocabularies: defineTable({ owner: v.string(), rules: v.array(spellingValidator) }).index("by_owner", ["owner"]),
  loginGrants: defineTable({
    hash: v.string(),
    challenge: v.string(),
    token: v.string(),
    expires: v.number(),
  }).index("by_hash", ["hash"]),
  notebooks: defineTable({ owner: v.string(), revision: v.number() }).index(
    "by_owner",
    ["owner"],
  ),
  notes: defineTable({ ...noteFields, owner: v.string(), revision: v.number(),
    replySources:v.optional(v.array(source)),
    summaryLease: v.optional(v.object({id:v.string(), expires:v.number()})),
    savedSummary: v.optional(v.object({summary: v.string(), sourceText: v.string()})),
    windowImage: v.optional(v.id("_storage")), image_description: v.optional(v.string()),
    calendarDevice: v.optional(v.string()), calendarPlan: v.optional(calendarEvent), calendarSaved: v.optional(v.boolean()),
    captureZone: v.optional(v.string()), captureState: v.optional(v.union(v.literal("pending"), v.literal("done"),v.literal("failed"),v.literal("cancelled"))),
    capacityPlan: v.optional(v.object({
      answer: v.string(), items: v.array(v.object({action:v.literal("add"), list:v.string(), title:v.string(), due_at:v.union(v.number(), v.null())})),
    })),
    captureQuestion: v.optional(v.string()),
    captureReplies: v.optional(v.array(v.object({ question: v.string(), answer: v.string() }))),
    captureRun:v.optional(v.number()),captureLease:v.optional(v.string()),captureJob:v.optional(v.id("_scheduled_functions")),captureTurn:v.optional(v.id("chatTurns")),
  })
    .index("by_owner_id", ["owner", "id"])
    .index("by_owner_revision", ["owner", "revision"])
    .index("by_owner_question", ["owner","deleted","captureState","captureQuestion"])
    .index("by_owner_live_created", ["owner","deleted","created_at"])
    .searchIndex("by_image_description", { searchField: "image_description", filterFields: ["owner", "deleted"] })
    .searchIndex("by_text", {
      searchField: "text",
      filterFields: ["owner", "deleted"],
    }),
  embeddings: defineTable({
    owner: v.string(),
    note: v.id("notes"),
    revision: v.number(),
    model: v.string(),
    partition: v.optional(v.string()),
    vector: v.array(v.float64()),
  })
    .index("by_note", ["note"])
    .vectorIndex("by_vector", {
      vectorField: "vector",
      dimensions: DIMENSIONS,
      filterFields: ["partition"],
    }),
  recallUsage: defineTable({
    owner: v.string(),
    window: v.number(),
    count: v.number(),
  }).index("by_owner", ["owner"]),
});
