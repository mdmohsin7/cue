import { v } from "convex/values";
import { internalMutation } from "./_generated/server";
import { internal } from "./_generated/api";

const lifetime = 90_000;
export const create = internalMutation({
  args: { hash: v.string(), challenge: v.string(), token: v.string() },
  handler: async (ctx, args) => {
    const id = await ctx.db.insert("loginGrants", {
      ...args,
      expires: Date.now() + lifetime,
    });
    await ctx.scheduler.runAfter(lifetime, internal.loginGrants.expire, { id });
  },
});
export const expire = internalMutation({
  args: { id: v.id("loginGrants") },
  handler: async (ctx, { id }) => {
    if (await ctx.db.get(id)) await ctx.db.delete(id);
  },
});
export const consume = internalMutation({
  args: { hash: v.string(), challenge: v.string() },
  handler: async (ctx, { hash, challenge }) => {
    const grant = await ctx.db
      .query("loginGrants")
      .withIndex("by_hash", (q) => q.eq("hash", hash))
      .unique();
    if (!grant || grant.challenge !== challenge || grant.expires <= Date.now())
      return null;
    await ctx.db.delete(grant._id);
    return grant.token;
  },
});
