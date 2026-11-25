import type { HttpRouter } from "convex/server";
import { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import { WebStandardStreamableHTTPServerTransport } from "@modelcontextprotocol/sdk/server/webStandardStreamableHttp.js";
import { z } from "zod";
import { httpAction } from "./_generated/server";
import { internal } from "./_generated/api";
import { digest, origin } from "./mcpOAuth";

const annotations = {
  readOnlyHint: true,
  destructiveHint: false,
  idempotentHint: true,
  openWorldHint: false,
};
const content = (data: unknown) => ({
  content: [{ type: "text" as const, text: JSON.stringify(data) }],
});
export function registerNotebookMcp(http: HttpRouter) {
  for (const method of ["GET", "POST", "DELETE"] as const)
    http.route({
      path: "/mcp",
      method,
      handler: httpAction(async (ctx, req) => {
        if (req.headers.has("Origin") && req.headers.get("Origin") !== origin())
          return new Response(null, { status: 403 });
        const raw = req.headers
          .get("Authorization")
          ?.match(/^Bearer ([-\w]{32})$/i)?.[1];
        const owner =
          raw &&
          (await ctx.runQuery(internal.mcpStore.owner, {
            access: await digest(raw),
          }));
        if (!owner)
          return new Response(null, {
            status: 401,
            headers: {
              "WWW-Authenticate":
                'Bearer resource_metadata="' +
                origin() +
                '/.well-known/oauth-protected-resource/mcp", scope="notebook.read"',
              "Cache-Control": "no-store",
            },
          });
        if (method !== "POST")
          return new Response(null, {
            status: 405,
            headers: { Allow: "POST" },
          });
        const server = new McpServer({ name: "jotring", version: "1.0.0" });
        server.registerTool(
          "search_notes",
          {
            description:
              "Find notes in the user's synced Jotring notebook by keyword. Returns IDs and excerpts. Use get_note for the full transcript.",
            annotations,
            inputSchema: { query: z.string().trim().min(1).max(300) },
          },
          async ({ query }) => {
            const terms = [
              ...new Set(query.toLowerCase().match(/[\p{L}\p{N}]+/gu) ?? []),
            ].slice(0, 8);
            const notes = await ctx.runQuery(internal.notes.lexical, {
              owner,
              terms,
            });
            return content(
              notes.map((n) => ({
                id: n.id,
                excerpt: n.text.slice(0, 900),
                created_at: new Date(n.created_at).toISOString(),
              })),
            );
          },
        );
        server.registerTool(
          "recent_notes",
          {
            description:
              "Read the most recent notebook captures, newest first, with IDs for get_note.",
            annotations,
            inputSchema: {},
          },
          async () => {
            const result = await ctx.runQuery(internal.chatStore.recent, {
              owner,
              start: 0,
              end: 8640000000000000,
            });
            return content(
              result.sources.map((n) => ({
                id: n.id,
                excerpt: n.text,
                created_at: new Date(n.created_at).toISOString(),
              })),
            );
          },
        );
        server.registerTool(
          "get_note",
          {
            description: "Read a complete note by its notebook ID.",
            annotations,
            inputSchema: { id: z.string().min(1).max(192) },
          },
          async ({ id }) => {
            const n = await ctx.runQuery(internal.notes.recording, {
              owner,
              id,
            });
            if (!n || n.deleted)
              return {
                isError: true,
                content: [{ type: "text", text: "Note not found." }],
              };
            return content({
              id: n.id,
              text: n.text,
              created_at: new Date(n.created_at).toISOString(),
              updated_at: new Date(n.updated_at).toISOString(),
            });
          },
        );
        const fields = {
          list: z
            .string()
            .min(1)
            .max(80)
            .optional()
            .describe("Exact list name. Omit to include all lists."),
          done: z.boolean().default(false),
          cursor: z
            .string()
            .max(8192)
            .optional()
            .describe("Pass next_cursor from the previous page."),
        };
        for (const reminders of [false, true]) {
          server.registerTool(
            reminders ? "list_reminders" : "list_items",
            {
              description: reminders
                ? "Read scheduled reminders with due times in UTC."
                : "Read checklist items across lists, optionally filtered by list name.",
              annotations,
              inputSchema: fields,
            },
            async ({ list, done, cursor }) => {
              const result = await ctx.runQuery(internal.mcpStore.items, {
                owner,
                done,
                reminders,
                ...(list && { list }),
                pagination: { cursor: cursor ?? null, numItems: 30 },
              });
              return content(result);
            },
          );
        }
        const transport = new WebStandardStreamableHTTPServerTransport({
          sessionIdGenerator: undefined,
          enableJsonResponse: true,
          maxRequestBodySize: 64 * 1024,
        });
        await server.connect(transport);
        try {
          const res = await transport.handleRequest(req);
          res.headers.set("Cache-Control", "no-store");
          return res;
        } finally {
          await server.close();
        }
      }),
    });
}
