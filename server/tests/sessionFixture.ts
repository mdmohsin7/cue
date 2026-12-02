// Copy into convex/ only in a disposable loopback checkout (see Test in README).
import { internalAction, internalMutation } from "./_generated/server";
import { v } from "convex/values";
import { betterAuth } from "better-auth/minimal";
import { testUtils } from "better-auth/plugins";
import { createAuth } from "./auth";

export const issue = internalAction({
  args: { existingUser: v.optional(v.string()) },
  handler: async (ctx, { existingUser }) => {
    const server = process.env.CONVEX_SITE_URL!;
    if (!["localhost", "127.0.0.1", "[::1]"].includes(new URL(server).hostname))
      throw new Error("Disposable loopback deployments only");
    const options = createAuth(ctx).options;
    const auth = betterAuth({ ...options, plugins: [...options.plugins, testUtils()] });
    const { test } = await auth.$context;
    const userId = existingUser ?? (await test.saveUser(test.createUser({
      email: crypto.randomUUID() + "@example.invalid", emailVerified: true,
    }))).id;
    const { user, cookies } = await test.login({ userId });
    const cookie = cookies[0];
    return { server, user: user.id, email: user.email, token: cookie.value,
      cookie: cookie.name + "=" + cookie.value };
  },
});

// Recreate the pending metadata written by deployments that predate job tracking.
export const legacyCapture = internalMutation({
  args: { owner: v.string(), id: v.string(), completed: v.optional(v.boolean()), capacity: v.optional(v.boolean()) },
  handler: async (ctx, { owner, id, completed, capacity }) => {
    if (
      !["localhost", "127.0.0.1", "[::1]"].includes(
        new URL(process.env.CONVEX_SITE_URL!).hostname,
      )
    )
      throw Error("Disposable loopback deployments only");
    const note = await ctx.db
      .query("notes")
      .withIndex("by_owner_id", (q) => q.eq("owner", owner).eq("id", id))
      .unique();
    if (!note || note.captureState)
      throw Error("Expected a plain fixture note");
    const turn = capacity ? await ctx.db.insert("chatTurns", {
      owner, id:"capture-"+note._id, question:note.text, answer:"Your notebook has 100 open items. Complete or remove some before adding more.",
      sources:[], item_changes:[], mode:"model", sequence:0, created_at:note.created_at,
    }) : undefined;
    await ctx.db.patch(note._id, {
      captureTurn: turn,
      captureState: completed ? "done" : "pending",
      captureZone: "UTC",
    });
  },
});

export const clearCaptureLink = internalMutation({
  args: {id: v.id("chatItems")},
  handler: async (ctx, {id}) => {
    if (!["localhost", "127.0.0.1", "[::1]"].includes(new URL(process.env.CONVEX_SITE_URL!).hostname))
      throw Error("Disposable loopback deployments only");
    await ctx.db.patch(id, {captureSource: undefined});
  },
});

export const seedHistory = internalMutation({
  args: { owner: v.string(), first: v.number(), last: v.number() },
  handler: async (ctx, { owner, first, last }) => {
    if (!["localhost", "127.0.0.1", "[::1]"].includes(new URL(process.env.CONVEX_SITE_URL!).hostname))
      throw Error("Disposable loopback deployments only");
    for (let sequence = first; sequence <= last; sequence++) {
      await ctx.db.insert("chatTurns", { owner, sequence, id: "turn-" + sequence,
        question: "Message " + sequence, answer: "Reply", created_at: 123456789, sources: [], mode: "model" });
    }
  },
});
