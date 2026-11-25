import { v } from "convex/values";
import { internalQuery, internalMutation } from "./_generated/server";

const provider = v.union(v.literal("Claude"), v.literal("ChatGPT"));
const minute = 60_000;
export const connections = internalQuery({
  args: { owner: v.string() },
  handler: async (ctx, { owner }) => {
    const rows = await ctx.db
      .query("mcpConnections")
      .withIndex("by_owner_provider", (q) => q.eq("owner", owner))
      .collect();
    const now = Date.now();
    return {
      connected: rows
        .filter((row) => (row.refreshUntil ?? 0) > now)
        .map((row) => row.provider),
      pending: rows
        .filter(
          (row) => Math.max(row.pairUntil ?? 0, row.grantUntil ?? 0) > now,
        )
        .map((row) => row.provider),
    };
  },
});
export const manage = internalMutation({
  args: { owner: v.string(), provider, pairing: v.optional(v.string()) },
  handler: async (ctx, args) => {
    const row = await ctx.db
      .query("mcpConnections")
      .withIndex("by_owner_provider", (q) =>
        q.eq("owner", args.owner).eq("provider", args.provider),
      )
      .unique();
    if (!args.pairing) {
      if (row) await ctx.db.delete(row._id);
      return;
    }
    const fields = {
      pairing: args.pairing,
      pairUntil: Date.now() + 10 * minute,
      grant: undefined,
      grantUntil: undefined,
      challenge: undefined,
      grantClient: undefined,
      redirect: undefined,
    };
    if (row) await ctx.db.patch(row._id, fields);
    else
      await ctx.db.insert("mcpConnections", {
        owner: args.owner,
        provider: args.provider,
        ...fields,
      });
  },
});
export const approve = internalMutation({
  args: {
    pairing: v.string(),
    provider,
    client: v.string(),
    challenge: v.string(),
    redirect: v.string(),
    grant: v.string(),
  },
  handler: async (ctx, a) => {
    const row = await ctx.db
      .query("mcpConnections")
      .withIndex("by_pairing", (q) => q.eq("pairing", a.pairing))
      .unique();
    if (
      !row ||
      row.provider !== a.provider ||
      (row.pairUntil ?? 0) <= Date.now()
    )
      return false;
    await ctx.db.patch(row._id, {
      pairing: undefined,
      pairUntil: undefined,
      grant: a.grant,
      grantUntil: Date.now() + 2 * minute,
      grantClient: a.client,
      challenge: a.challenge,
      redirect: a.redirect,
    });
    return true;
  },
});
export const exchange = internalMutation({
  args: {
    client: v.string(),
    input: v.string(),
    grant: v.boolean(),
    challenge: v.string(),
    redirect: v.string(),
    access: v.string(),
    refresh: v.string(),
  },
  handler: async (ctx, a) => {
    const now = Date.now();
    const row = a.grant
      ? await ctx.db
          .query("mcpConnections")
          .withIndex("by_grant", (q) => q.eq("grant", a.input))
          .unique()
      : await ctx.db
          .query("mcpConnections")
          .withIndex("by_refresh", (q) => q.eq("refresh", a.input))
          .unique();
    if (!row) return false;
    if (a.grant) {
      if (
        (row.grantUntil ?? 0) <= now ||
        row.grantClient !== a.client ||
        row.challenge !== a.challenge ||
        row.redirect !== a.redirect
      )
        return false;
      await ctx.db.patch(row._id, {
        grant: undefined,
        grantUntil: undefined,
        grantClient: undefined,
        challenge: undefined,
        redirect: undefined,
      });
    } else if ((row.refreshUntil ?? 0) <= now || row.client !== a.client)
      return false;
    await ctx.db.patch(row._id, {
      client: a.client,
      access: a.access,
      accessUntil: now + 60 * minute,
      refresh: a.refresh,
      refreshUntil: a.grant ? now + 30 * 86400000 : row.refreshUntil,
    });
    return true;
  },
});
export const owner = internalQuery({
  args: { access: v.string() },
  handler: async (ctx, { access }) => {
    const row = await ctx.db
      .query("mcpConnections")
      .withIndex("by_access", (q) => q.eq("access", access))
      .unique();
    return row && (row.accessUntil ?? 0) > Date.now() ? row.owner : null;
  },
});
export const items = internalQuery({
  args: {
    owner: v.string(),
    done: v.boolean(),
    reminders: v.boolean(),
    list: v.optional(v.string()),
    pagination: v.object({
      cursor: v.union(v.string(), v.null()),
      numItems: v.number(),
    }),
  },
  handler: async (ctx, a) => {
    let query = ctx.db
      .query("chatItems")
      .withIndex("by_owner_done_updated", (q) =>
        q.eq("owner", a.owner).eq("done", a.done),
      )
      .order("desc");
    if (a.reminders)
      query = query.filter((q) => q.neq(q.field("due_at"), null));
    if (a.list) query = query.filter((q) => q.eq(q.field("list"), a.list));
    const page = await query.paginate({
      ...a.pagination,
      maximumRowsRead: 256,
    });
    return {
      items: page.page.map((i) => ({
        id: i._id,
        title: i.title,
        list: i.list,
        done: i.done,
        due_at: i.due_at === null ? null : new Date(i.due_at).toISOString(),
      })),
      next_cursor: page.isDone ? null : page.continueCursor,
    };
  },
});
