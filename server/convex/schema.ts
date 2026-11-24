import { defineSchema, defineTable } from "convex/server";
import { v } from "convex/values";

export const noteFields = {
  id: v.string(),
  text: v.string(),
  created_at: v.number(),
  updated_at: v.number(),
  deleted: v.boolean(),
};
export const noteValidator = v.object(noteFields);
export const DIMENSIONS = 384;
// Convex vector filters accept equality or disjunction. Combining both values
// into one key restricts the candidate set before ranking during a reindex.
export function embeddingPartition(owner: string, model: string) {
  return JSON.stringify([owner, model]);
}

export default defineSchema({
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
  notes: defineTable({ ...noteFields, owner: v.string(), revision: v.number() })
    .index("by_owner_id", ["owner", "id"])
    .index("by_owner_revision", ["owner", "revision"])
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
