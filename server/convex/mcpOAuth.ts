import type { HttpRouter } from "convex/server";
import { httpAction } from "./_generated/server";
import { internal } from "./_generated/api";

export const origin = () => new URL(process.env.CONVEX_SITE_URL!).origin;
const base = () => origin() + "/mcp";
const scope = "notebook.read";
const noStore = {
  "Cache-Control": "no-store",
  "Referrer-Policy": "no-referrer",
};
const json = (body: unknown, status = 200) =>
  Response.json(body, { status, headers: noStore });
const fail = (error: string, status = 400) => json({ error }, status);
const encode = (bytes: Uint8Array) =>
  btoa(String.fromCharCode(...bytes))
    .replaceAll("+", "-")
    .replaceAll("/", "_")
    .replaceAll("=", "");
export const random = () => encode(crypto.getRandomValues(new Uint8Array(24)));
export const digest = async (raw: string) =>
  encode(
    new Uint8Array(
      await crypto.subtle.digest("SHA-256", new TextEncoder().encode(raw)),
    ),
  );
const escape = (s: string) =>
  s
    .replaceAll("&", "&amp;")
    .replaceAll('"', "&quot;")
    .replaceAll("<", "&lt;")
    .replaceAll(">", "&gt;");
function provider(uri: string) {
  if (uri === "https://claude.ai/api/mcp/auth_callback")
    return "Claude" as const;
  if (
    /^https:\/\/chatgpt\.com\/(?:connector_platform_oauth_redirect|connector\/oauth\/[A-Za-z0-9_-]{1,192})$/.test(
      uri,
    )
  )
    return "ChatGPT" as const;
  return null;
}
const methods = ["none", "client_secret_post", "client_secret_basic"];
type Client = { uris: string[]; method: string; nonce: string };
async function sign(domain: string, value: string) {
  const secret = process.env.BETTER_AUTH_SECRET;
  if (!secret)
    throw new Error(
      "MCP authorization requires the server's Better Auth secret",
    );
  const key = await crypto.subtle.importKey(
    "raw",
    new TextEncoder().encode(secret),
    { name: "HMAC", hash: "SHA-256" },
    false,
    ["sign"],
  );
  return encode(
    new Uint8Array(
      await crypto.subtle.sign(
        "HMAC",
        key,
        new TextEncoder().encode(
          "Jotring MCP/" + domain + "/" + origin() + "/" + value,
        ),
      ),
    ),
  );
}
// Registration is stateless. Public metadata is signed and bound to this issuer.
// No callback is fetched, and client-supplied display names never enter consent UI.
async function client(id: string): Promise<Client | null> {
  const [body, mac, extra] = id.split(".");
  if (
    !body ||
    !mac ||
    extra !== undefined ||
    id.length > 4096 ||
    (await sign("client", body)) !== mac
  )
    return null;
  try {
    return JSON.parse(
      atob(body.replaceAll("-", "+").replaceAll("_", "/")),
    ) as Client;
  } catch {
    return null;
  }
}
function allowedScope(s: string | null) {
  return (
    !s ||
    (s.split(" ").includes(scope) &&
      s.split(" ").every((x) => x === scope || x === "offline_access"))
  );
}
async function params(req: Request) {
  if (
    !req.headers
      .get("Content-Type")
      ?.startsWith("application/x-www-form-urlencoded")
  )
    return null;
  const text = await req.text();
  return text.length <= 16_384 ? new URLSearchParams(text) : null;
}
export function registerOAuth(http: HttpRouter) {
  for (const path of [
    "/.well-known/oauth-protected-resource/mcp",
    "/.well-known/oauth-protected-resource",
  ]) {
    http.route({
      path,
      method: "GET",
      handler: httpAction(async () =>
        json({
          resource: base(),
          authorization_servers: [origin()],
          scopes_supported: [scope],
          bearer_methods_supported: ["header"],
        }),
      ),
    });
  }
  http.route({
    path: "/.well-known/oauth-authorization-server",
    method: "GET",
    handler: httpAction(async () =>
      json({
        issuer: origin(),
        authorization_endpoint: base() + "/authorize",
        token_endpoint: base() + "/token",
        registration_endpoint: base() + "/register",
        response_types_supported: ["code"],
        grant_types_supported: ["authorization_code", "refresh_token"],
        scopes_supported: [scope, "offline_access"],
        token_endpoint_auth_methods_supported: methods,
        code_challenge_methods_supported: ["S256"],
        authorization_response_iss_parameter_supported: true,
      }),
    ),
  });
  http.route({
    path: "/mcp/register",
    method: "POST",
    handler: httpAction(async (_ctx, req) => {
      const raw = await req.text();
      if (raw.length > 8192) return fail("invalid_client_metadata");
      let m;
      try {
        m = JSON.parse(raw);
      } catch {
        return fail("invalid_client_metadata");
      }
      const uris = m?.redirect_uris,
        method = m?.token_endpoint_auth_method ?? "client_secret_basic";
      if (
        !Array.isArray(uris) ||
        !uris.length ||
        uris.length > 4 ||
        !uris.every(
          (u) =>
            typeof u === "string" &&
            provider(u) &&
            provider(u) === provider(uris[0]),
        )
      )
        return fail("invalid_redirect_uri");
      if (!methods.includes(method)) return fail("invalid_client_metadata");
      const body = encode(
        new TextEncoder().encode(
          JSON.stringify({ uris, method, nonce: random() }),
        ),
      );
      const id = body + "." + (await sign("client", body));
      return json(
        {
          client_id: id,
          redirect_uris: uris,
          token_endpoint_auth_method: method,
          grant_types: ["authorization_code", "refresh_token"],
          response_types: ["code"],
          ...(method !== "none" && {
            client_secret: await sign("secret", id),
            client_secret_expires_at: 0,
          }),
        },
        201,
      );
    }),
  });
  for (const method of ["GET", "POST"] as const)
    http.route({
      path: "/mcp/authorize",
      method,
      handler: httpAction(async (ctx, req) => {
        const p =
          method === "GET" ? new URL(req.url).searchParams : await params(req);
        if (!p) return fail("invalid_request");
        const id = p.get("client_id") ?? "",
          redirect = p.get("redirect_uri") ?? "",
          challenge = p.get("code_challenge") ?? "";
        const app = provider(redirect),
          c = await client(id);
        if (!app || !c?.uris.includes(redirect))
          return fail("invalid_redirect_uri");
        if (
          p.get("response_type") !== "code" ||
          !/^[\w-]{43}$/.test(challenge) ||
          p.get("code_challenge_method") !== "S256" ||
          (p.has("resource") && p.get("resource") !== base()) ||
          !allowedScope(p.get("scope"))
        )
          return fail("invalid_request");
        const redirectBack = (fields: Record<string, string>) => {
          const url = new URL(redirect);
          for (const [k, v] of Object.entries(fields))
            url.searchParams.set(k, v);
          if (p.has("state")) url.searchParams.set("state", p.get("state")!);
          url.searchParams.set("iss", origin());
          return new Response(null, {
            status: 303,
            headers: { ...noStore, Location: url.href },
          });
        };
        let message = "";
        if (method === "POST") {
          if (req.headers.get("Origin") !== origin())
            return fail("invalid_origin", 403);
          if (p.get("decision") === "deny")
            return redirectBack({ error: "access_denied" });
          const code = p.get("pairing")?.trim() ?? "",
            grant = random();
          if (
            p.get("decision") === "allow" &&
            /^[\w-]{32}$/.test(code) &&
            (await ctx.runMutation(internal.mcpStore.approve, {
              provider: app,
              client: id,
              redirect,
              challenge,
              pairing: await digest(code),
              grant: await digest(grant),
            }))
          )
            return redirectBack({ code: grant });
          message =
            "That connection code is invalid or expired. Get a new code in Jotring.";
        }
        const hidden = [
          "client_id",
          "redirect_uri",
          "state",
          "code_challenge",
          "code_challenge_method",
          "response_type",
          "resource",
          "scope",
        ]
          .filter((k) => p.has(k))
          .map(
            (k) =>
              '<input type="hidden" name="' +
              k +
              '" value="' +
              escape(p.get(k)!) +
              '">',
          )
          .join("");
        const html =
          '<!doctype html><html lang="en"><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>Connect ' +
          app +
          " to Jotring</title><style>html{color-scheme:light dark;font:17px system-ui}body{max-width:28rem;margin:12vh auto;padding:1.5rem}input,button{font:inherit;padding:.6rem}input:not([type=hidden]){display:block;margin:.5rem 0 1.25rem;width:90%}button{margin-right:.5rem}</style><main><h1>Connect " +
          app +
          " to Jotring</h1><p>" +
          app +
          " will be able to read your synced notes, lists and reminders. You can disconnect it in Jotring at any time.</p><p>In Jotring, open Account → AI connections and create a code for " +
          app +
          '. Paste it here.</p><p role="alert">' +
          message +
          '</p><form method="post" action="/mcp/authorize">' +
          hidden +
          '<label>One-time code<input name="pairing" autocomplete="off" spellcheck="false"></label><button name="decision" value="allow">Allow read access</button><button name="decision" value="deny">Cancel</button></form></main></html>';
        return new Response(html, {
          headers: {
            ...noStore,
            "Content-Type": "text/html; charset=utf-8",
            "X-Frame-Options": "DENY",
            "Content-Security-Policy":
              "default-src 'none'; style-src 'unsafe-inline'; form-action 'self' https://claude.ai https://chatgpt.com; frame-ancestors 'none'; base-uri 'none'",
          },
        });
      }),
    });
  http.route({
    path: "/mcp/token",
    method: "POST",
    handler: httpAction(async (ctx, req) => {
      const p = await params(req);
      if (!p) return fail("invalid_request");
      let id = p.get("client_id") ?? "",
        secret = p.get("client_secret") ?? "",
        method = secret ? "client_secret_post" : "none";
      const basic = req.headers.get("Authorization");
      if (basic) {
        if (!basic.startsWith("Basic ") || secret)
          return fail("invalid_client", 401);
        try {
          const [i, s] = atob(basic.slice(6)).split(":");
          if (id && id !== decodeURIComponent(i))
            return fail("invalid_client", 401);
          id = decodeURIComponent(i);
          secret = decodeURIComponent(s);
          method = "client_secret_basic";
        } catch {
          return fail("invalid_client", 401);
        }
      }
      const c = await client(id);
      if (
        !c ||
        c.method !== method ||
        (method !== "none" && secret !== (await sign("secret", id)))
      )
        return fail("invalid_client", 401);
      if (p.has("resource") && p.get("resource") !== base())
        return fail("invalid_target");
      if (!allowedScope(p.get("scope"))) return fail("invalid_scope");
      const grant = p.get("grant_type") === "authorization_code";
      if (!grant && p.get("grant_type") !== "refresh_token")
        return fail("unsupported_grant_type");
      const input = p.get(grant ? "code" : "refresh_token") ?? "",
        verifier = p.get("code_verifier") ?? "",
        redirect = p.get("redirect_uri") ?? "";
      if (
        !/^[\w-]{32}$/.test(input) ||
        (grant &&
          (!c.uris.includes(redirect) || !/^[-.\w~]{43,128}$/.test(verifier)))
      )
        return fail("invalid_grant");
      const access = random(),
        refresh = random();
      const ok = await ctx.runMutation(internal.mcpStore.exchange, {
        client: id,
        grant,
        input: await digest(input),
        challenge: await digest(verifier),
        redirect,
        access: await digest(access),
        refresh: await digest(refresh),
      });
      return ok
        ? json({
            access_token: access,
            token_type: "Bearer",
            expires_in: 3600,
            refresh_token: refresh,
            scope,
          })
        : fail("invalid_grant");
    }),
  });
}
