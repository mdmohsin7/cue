import assert from "node:assert/strict";
import { createHash, randomBytes, randomUUID } from "node:crypto";
import test from "node:test";
import { Client } from "@modelcontextprotocol/sdk/client/index.js";
import { StreamableHTTPClientTransport } from "@modelcontextprotocol/sdk/client/streamableHttp.js";
import { session } from "./sessions.mjs";

const site = new URL(process.env.JOTRING_TEST_SITE || "http://127.0.0.1:3321");
const resource = site.origin + "/mcp";
const post = (p, obj, bearer) =>
  fetch(new URL(p, site), {
    method: "POST",
    headers: {
      "Content-Type": "application/json",
      ...(bearer && { Authorization: "Bearer " + bearer }),
    },
    body: JSON.stringify(obj),
  });
const form = (p, data) =>
  fetch(new URL(p, site), {
    method: "POST",
    redirect: "manual",
    headers: {
      "Content-Type": "application/x-www-form-urlencoded",
      Origin: site.origin,
    },
    body: new URLSearchParams(data),
  });
test("OAuth approval, SDK tool reads, notebook isolation, refresh and disconnection", async () => {
  const a = await session(site),
    b = await session(site),
    id = randomUUID(),
    foreign = randomUUID(),
    now = Date.now();
  const check = async (r) => {
    assert.equal(r.status, 200, await r.clone().text());
    return r.json();
  };
  for (const [owner, n, text] of [
    [a, id, "Supplier samples arrive Friday"],
    [b, foreign, "Supplier account private"],
  ])
    await check(
      await post(
        "/v1/sync",
        {
          cursor: 0,
          changes: [
            { id: n, text, created_at: now, updated_at: now, deleted: false },
          ],
        },
        owner.token,
      ),
    );
  for (const due_at of [null, now + 3600000])
    await check(
      await post(
        "/v1/items/create",
        {
          id: randomUUID(),
          list: "Samples",
          title: due_at ? "Email supplier" : "Send bands",
          due_at,
        },
        a.token,
      ),
    );
  const anonymous = await post("/mcp", {});
  assert.equal(anonymous.status, 401);
  assert.match(anonymous.headers.get("WWW-Authenticate"), /resource_metadata=/);
  assert.equal((await post("/mcp", {}, a.token)).status, 401);
  const metadata = await check(
    await fetch(site.origin + "/.well-known/oauth-protected-resource/mcp"),
  );
  assert.equal(metadata.resource, resource);
  const oauth = await check(
    await fetch(
      metadata.authorization_servers[0] +
        "/.well-known/oauth-authorization-server",
    ),
  );
  assert.equal(
    (
      await post(oauth.registration_endpoint, {
        redirect_uris: ["https://example.com/oauth"],
      })
    ).status,
    400,
  );
  for (const [provider, redirect_uri, method] of [
    ["Claude", "https://claude.ai/api/mcp/auth_callback", "none"],
    [
      "ChatGPT",
      "https://chatgpt.com/connector_platform_oauth_redirect",
      "client_secret_post",
    ],
  ]) {
    const r = await post(oauth.registration_endpoint, {
      redirect_uris: [redirect_uri],
      token_endpoint_auth_method: method,
    });
    assert.equal(r.status, 201);
    const { client_id, client_secret } = await r.json();
    const base = { client_id, ...(client_secret && { client_secret }) };
    const verifier = randomBytes(32).toString("base64url");
    const auth = {
      redirect_uri,
      client_id,
      code_challenge: createHash("sha256").update(verifier).digest("base64url"),
      code_challenge_method: "S256",
      response_type: "code",
      state: randomUUID(),
      scope: "notebook.read",
      resource,
    };
    const page = await fetch(
      oauth.authorization_endpoint + "?" + new URLSearchParams(auth),
    );
    assert.equal(page.status, 200);
    assert.match(await page.text(), /Allow read access/);
    assert.equal(
      new URL(
        (
          await form(oauth.authorization_endpoint, {
            ...auth,
            decision: "deny",
          })
        ).headers.get("Location"),
      ).searchParams.get("error"),
      "access_denied",
    );
    const manage = async (action) =>
      check(await post("/v1/mcp/connections", { action, provider }, a.token));
    const { code: pairing } = await manage("connect");
    assert.equal(
      (
        await form(oauth.authorization_endpoint, {
          ...auth,
          decision: "allow",
          pairing,
          redirect_uri: "https://example.com/oauth",
        })
      ).status,
      400,
    );
    const approval = await form(oauth.authorization_endpoint, {
      ...auth,
      decision: "allow",
      pairing,
    });
    assert.equal(approval.status, 303);
    const cb = new URL(approval.headers.get("Location"));
    assert.equal(cb.searchParams.get("state"), auth.state);
    const grant = {
      ...base,
      redirect_uri,
      code: cb.searchParams.get("code"),
      code_verifier: verifier,
      grant_type: "authorization_code",
      resource,
    };
    assert.equal(
      (
        await form(oauth.token_endpoint, {
          ...grant,
          code_verifier: "x".repeat(43),
        })
      ).status,
      400,
    );
    const token = await check(await form(oauth.token_endpoint, grant));
    assert.equal((await form(oauth.token_endpoint, grant)).status, 400);
    assert.deepEqual((await manage("list")).connected, [provider]);
    assert.equal(
      (await post("/v1/sync", { cursor: 0, changes: [] }, token.access_token))
        .status,
      401,
    );
    const client = new Client({ name: "notebook-test", version: "1" });
    await client.connect(
      new StreamableHTTPClientTransport(new URL(resource), {
        requestInit: {
          headers: { Authorization: "Bearer " + token.access_token },
        },
      }),
    );
    try {
      const { tools } = await client.listTools();
      assert.equal(tools.length, 5);
      assert.ok(tools.every((t) => t.annotations.readOnlyHint));
      const call = async (name, args = {}) =>
        JSON.parse(
          (await client.callTool({ name, arguments: args })).content[0].text,
        );
      assert.deepEqual(
        (await call("search_notes", { query: "supplier" })).map((n) => n.id),
        [id],
      );
      assert.equal(
        (await call("get_note", { id })).text,
        "Supplier samples arrive Friday",
      );
      assert.equal(
        (
          await client.callTool({
            name: "get_note",
            arguments: { id: foreign },
          })
        ).isError,
        true,
      );
      assert.equal((await call("recent_notes"))[0].id, id);
      assert.equal(
        (await call("list_items", { list: "Samples" })).items.length,
        2,
      );
      assert.equal(
        (await call("list_reminders")).items[0].title,
        "Email supplier",
      );
    } finally {
      await client.close();
    }
    const rotate = {
      ...base,
      grant_type: "refresh_token",
      refresh_token: token.refresh_token,
      resource,
    };
    const renewed = await check(await form(oauth.token_endpoint, rotate));
    assert.equal((await form(oauth.token_endpoint, rotate)).status, 400);
    assert.equal((await post("/mcp", {}, token.access_token)).status, 401);
    await manage("disconnect");
    assert.equal((await post("/mcp", {}, renewed.access_token)).status, 401);
    assert.equal(
      (
        await form(oauth.token_endpoint, {
          ...rotate,
          refresh_token: renewed.refresh_token,
        })
      ).status,
      400,
    );
  }
});
