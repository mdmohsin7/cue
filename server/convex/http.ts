import { httpRouter } from "convex/server";
import { httpAction } from "./_generated/server";
import { internal } from "./_generated/api";
import { authComponent, createAuth } from "./auth";
import type { ActionCtx } from "./_generated/server";

import { registerNativeLogin } from "./nativeLogin";

const http = httpRouter();
registerNativeLogin(http);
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
nativePost("/v1/sync", async (ctx, owner, { cursor, changes }) => {
  if (!timestamp(cursor) || !Array.isArray(changes) || changes.length > 100)
    return json({ error: "Invalid cursor or change batch" }, 400);
  const notes = [];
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
    changes: notes,
  });
  if ("oversized" in reply)
    return json({ error: "Split the change batch and retry" }, 413);
  return "invalidCursor" in reply
    ? json(
        { error: "Cursor belongs to a different notebook; pull from zero" },
        409,
      )
    : json(reply);
});
nativePost("/v1/recall", async (ctx, owner, { query }) => {
  if (typeof query !== "string" || !query.trim() || query.length > 2000)
    return json({ error: "Query must be 1–2000 characters" }, 400);
  if (!(await ctx.runMutation(internal.notes.allowRecall, { owner })))
    return json({ error: "Try again in a minute" }, 429);
  return json(
    await ctx.runAction(internal.models.recall, { owner, query: query.trim() }),
  );
});
export default http;
