import assert from "node:assert/strict";
import { session } from "./sessions.mjs";
import test from "node:test";

const site = new URL(process.env.JOTRING_TEST_SITE || "http://127.0.0.1:3211");
if (!["127.0.0.1", "[::1]", "localhost"].includes(site.hostname)) {
  throw new Error(
    "Integration tests create disposable accounts. Use a loopback test deployment.",
  );
}
async function request(path, { body, token, status = 200 } = {}) {
  const response = await fetch(new URL(path, site), {
    method: body === undefined ? "GET" : "POST",
    headers: {
      Origin: site.origin,
      "Content-Type": "application/json",
      ...(token && { Authorization: "Bearer " + token }),
    },
    ...(body === undefined ? {} : { body: JSON.stringify(body) }),
  });
  assert.equal(response.status, status, path + " returned " + response.status);
  return {
    body: await response.json(),
    token: response.headers.get("set-auth-token"),
  };
}
const note = (id, text, updated_at = 1, deleted = false) => ({
  id,
  text,
  created_at: 1,
  updated_at,
  deleted,
});
const sync = (token, cursor, changes = [], status = 200) =>
  request("/v1/sync", { token, body: { cursor, changes }, status });
const recall = (token, query) =>
  request("/v1/recall", { token, body: { query } });

test("session lifecycle, sync convergence, and private Recall over the real HTTP routes", async () => {
  assert.deepEqual((await request("/health")).body, { ok: true });
  await sync(null, 0, [], 401);
  const a = await session(site);
  const b = await session(site);
  const login = await session(site, a.user);
  assert.equal((await request("/api/auth/get-session", { token: login.token })).body.user.id, a.user);
  const first = note("shared-id", "The zirconium prototype is due Friday");
  const stored = await sync(a.token, 0, [first]);
  assert.deepEqual(stored.body, {
    cursor: 1,
    changes: [first],
    has_more: false,
  });
  assert.deepEqual((await sync(a.token, 1, [first])).body, stored.body);
  assert.deepEqual((await sync(b.token, 0)).body.changes, []);
  assert.equal((await recall(b.token, "zirconium")).body.mode, "no_match");
  await sync(b.token, 0, [note(first.id, "separate private text")]);
  const result = (await recall(a.token, "When is the zirconium prototype due?"))
    .body;
  assert.ok(["extractive", "model"].includes(result.mode));
  assert.deepEqual(result.sources, [
    { id: first.id, text: first.text, created_at: 1 },
  ]);
  const changed = { ...first, updated_at: 2, text: "Zirconium due Monday" };
  await sync(a.token, 1, [changed]);
  assert.deepEqual(
    (await sync(a.token, 2, [first])).body.changes,
    [changed],
    "Return winners even beyond the cursor",
  );
  const removed = { ...changed, text: "", deleted: true };
  await sync(a.token, 2, [removed]);
  assert.deepEqual(
    (await sync(a.token, 3, [changed])).body.changes,
    [removed],
    "Deletion wins equal timestamp",
  );
  assert.equal((await recall(a.token, "zirconium")).body.mode, "no_match");
  assert.equal(
    (await sync(b.token, 0)).body.changes[0].text,
    "separate private text",
  );
  await sync(a.token, 200, [], 409);
  await sync(a.token, 3, [{ ...first, text: 123 }], 400);
  const bulk = Array.from({ length: 65 }, (_, i) =>
    note("page-" + i, "remember entry " + i),
  );
  await sync(a.token, 3, bulk);
  const page = (await sync(a.token, 3)).body;
  assert.equal(page.has_more, true);
  assert.equal(page.changes.length, 50);
  const rest = (await sync(a.token, page.cursor)).body;
  assert.equal(rest.has_more, false);
  assert.equal(
    new Set([...page.changes, ...rest.changes].map((n) => n.id)).size,
    65,
  );
  const text = "Charge the projector. The workshop is in Birch Hall. Correction: it moved to Cedar Hall. Bring a notebook.";
  await sync(b.token, 0, [note("workshop", text)]);
  const { body: workshop } = await recall(b.token, "Where is the workshop?");
  assert.equal(workshop.answer, "The workshop is in Birch Hall. Correction: it moved to Cedar Hall.");
  assert.equal(workshop.sources[0].id, "workshop");
  if (process.env.JOTRING_TEST_BUILTIN === "1") {
    await sync(b.token, 0, [note("paperwork", "The car documents are in the blue folder.")]);
    let result;
    for (let attempt = 0; attempt < 20; attempt++) {
      result = (await recall(b.token, "Automobile paperwork?")).body;
      if (result.sources[0]?.id === "paperwork") break;
      await new Promise(resolve => setTimeout(resolve, 300));
    }
    assert.equal(result.sources[0]?.id, "paperwork");
    assert.equal(result.answer, "The car documents are in the blue folder.");
  }
  await request("/api/auth/sign-out", { body: {}, token: login.token });
  await sync(login.token, 0, [], 401);
});

test("large notes stay pageable and an oversized conflict receipt leaves the atomic batch untouched", async () => {
  const { token } = await session(site);
  const text = "界".repeat(32768);
  const notes = Array.from({ length: 16 }, (_, i) =>
    note("large-" + i, text, 2),
  );
  await sync(token, 0, notes, 413);
  await Promise.all([
    sync(token, 0, notes.slice(0, 8)),
    sync(token, 0, notes.slice(8)),
  ]);
  const pulled = new Set();
  let cursor = 0;
  let pageCount = 0;
  for (;;) {
    const page = (await sync(token, cursor)).body;
    assert.ok(page.cursor > cursor);
    page.changes.forEach((n) => pulled.add(n.id));
    cursor = page.cursor;
    pageCount++;
    if (!page.has_more) break;
  }
  assert.equal(cursor, 16);
  assert.equal(pulled.size, 16);
  assert.ok(pageCount > 1);
  const stale = notes.map((n) => ({ ...n, updated_at: 1, text: "" }));
  await sync(
    token,
    cursor,
    [note("uncommitted", "atomically rejected"), ...stale],
    413,
  );
  assert.deepEqual((await sync(token, cursor)).body.changes, []);
  const retried = (await sync(token, cursor, stale.slice(0, 8))).body;
  assert.equal(retried.changes.length, 8);
  assert.ok(retried.changes.every((n) => n.text === text));
});

test("password routes are unavailable, including for an authenticated user", async () => {
  const reset = await fetch(new URL("/api/auth/reset-password/obsolete", site), { redirect: "manual" });
  assert.equal(reset.status, 404);
  const { token } = await session(site);
  for (const path of ["sign-up/email", "sign-in/email", "request-password-reset", "reset-password",
    "verify-password", "set-password", "change-password"]) {
    const response = await fetch(new URL("/api/auth/" + path, site), {
      method: "POST",
      headers: { Origin: site.origin, Authorization: "Bearer " + token, "Content-Type": "application/json" },
      body: "{}",
    });
    assert.equal(response.status, 404, path);
    assert.equal(response.headers.get("set-auth-token"), null);
  }
});

test("remembered spellings sync between sessions, survive stale retries and stay private", async () => {
  const phone = await session(site), mac = await session(site, phone.user), other = await session(site);
  const sync = (token, rules, status = 200) => request("/v1/vocabulary", { token, body: { rules }, status });
  const rule = { heard: "jot ring", spelling: "Jotring", updated: 1 };
  await sync(null, [], 401);
  await sync(phone.token, [rule]);
  assert.deepEqual((await sync(mac.token, [])).body.rules, [rule]);
  assert.deepEqual((await sync(other.token, [])).body.rules, []);
  const removed = { ...rule, spelling: "", updated: 2 };
  await sync(mac.token, [removed]);
  assert.deepEqual((await sync(phone.token, [rule])).body.rules, [removed]);
  await sync(phone.token, [{ ...rule, heard: ".*" }], 400);
});
