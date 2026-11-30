import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import { once } from "node:events";
import { readFileSync } from "node:fs";
import { createServer } from "node:http";
import test from "node:test";
import { setTimeout as wait } from "node:timers/promises";
import { parseEnv } from "node:util";
import { ConvexHttpClient } from "convex/browser";
import { makeFunctionReference } from "convex/server";
import { session } from "./sessions.mjs";

const site = new URL(process.env.JOTRING_TEST_SITE || "http://127.0.0.1:3321");
if (!["localhost", "127.0.0.1", "[::1]"].includes(site.hostname))
  throw Error("Use an isolated loopback test deployment");
async function until(fn) {
  for (let i = 0; i < 80; i++) {
    const value = await fn();
    if (value) return value;
    await wait(100);
  }
  throw Error("Timed out awaiting capture state");
}
test("linked actions recover from real inference failures, validate ownership, and stay invalid after edits or deletion", async () => {
  const fixtures = new Map();
  const server = createServer(async (req, res) => {
    let text = "";
    for await (const c of req) text += c;
    const body = JSON.parse(text);
    const system = body.messages?.[0]?.content ?? "",
      input = JSON.parse(body.messages?.at(-1)?.content ?? "{}");
    const f = fixtures.get(input.message);
    let value = { ops: [] };
    if (system.startsWith("Read the entire") && f) {
      f.calls++;
      if (f.fail) {
        res.writeHead(502).end();
        return;
      }
      if (f.gate) await f.gate;
      value = f.plan ?? (f.missingTime ? { question: "What time?", reminder_title: f.title } : {
        ops: [
          { action: "add", list: "Field", title: f.title, due_local: null },
        ],
      });
    } else if (system.startsWith("Verify each proposed action"))
      value = { allowed: true };
    else if (system.startsWith("Classify") && input.message === "At five tomorrow")
      value = { intent: "change", ops: [{ action: "add", title: "Reply to Eric", list: "Reminders",
        due_local: new Date(Date.now()+86400000).toISOString().slice(0,10)+"T17:00" }] };
    else if (system.startsWith("Classify"))
      value = {
        intent: "change",
        ops: [
          {
            action: "delete",
            ref: input.items.find((i) => i.title === "Glass prism").ref,
          },
        ],
      };
    else if (system.includes('"allowed":true')) value = { allowed: true, specific_time: true, continues_pending: true };
    res
      .writeHead(200, { "Content-Type": "application/json" })
      .end(
        JSON.stringify({
          choices: [{ message: { content: JSON.stringify(value) } }],
        }),
      );
  });
  server.listen(3377, "127.0.0.1");
  await once(server, "listening");
  try {
    const a = await session(site),
      b = await session(site);
    const post = async (path, body, token = a.token, status = 200) => {
      const r = await fetch(new URL(path, site), {
        method: "POST",
        headers: {
          "Content-Type": "application/json",
          ...(token && { Authorization: "Bearer " + token }),
        },
        body: JSON.stringify(body),
      });
      assert.equal(r.status, status, path);
      return r.json();
    };
    const state = (id, token = a.token) =>
      post("/v1/notes/actions", { id }, token);
    const retry = (id, token = a.token) =>
      post("/v1/notes/actions/retry", { id }, token);
    const none = { state: "none", items: [] };
    const sync = (n, token = a.token) =>
      post("/v1/sync", { cursor: 0, changes: [n] }, token);
    const make = (title) => {
      const text = "Add " + title + " to my Field checklist";
      const f = { fail: true, calls: 0, title };
      fixtures.set(text, f);
      const now = Date.now(),
        n = {
          id: randomUUID(),
          text,
          created_at: now,
          updated_at: now,
          deleted: false,
          capture_zone: "UTC",
        };
      return { f, n };
    };
    const { f, n } = make("Glass prism");
    assert.deepEqual(await state(n.id), none);
    await post("/v1/notes/actions/retry", { id: n.id }, null, 401);
    await sync(n);
    assert.deepEqual(await state(n.id), { state: "failed", items: [] });
    assert.deepEqual(await retry(n.id, b.token), none);
    await sync({ ...n, capture_zone: undefined }, b.token);
    assert.deepEqual(await state(n.id, b.token), none);
    f.fail = false;
    let release;
    f.gate = new Promise((resolve) => {
      release = resolve;
    });
    const responses = await Promise.all(
      Array.from({ length: 8 }, () => retry(n.id)),
    );
    assert.ok(responses.every((r) => r.state === "pending"));
    await until(() => f.calls === 2);
    assert.equal((await state(n.id)).state, "pending");
    release();
    const done = await until(async () => {
      const r = await state(n.id);
      return r.state === "done" && r;
    });
    const item = done.items[0];
    assert.deepEqual(done.items, [
      {
        id: item.id,
        title: "Glass prism",
        list: "Field",
        done: false,
        due_at: null,
      },
    ]);
    await post("/v1/chat/item", { id: item.id, done: true });
    assert.deepEqual((await state(n.id)).items, [{ ...item, done: true }]);
    await post("/v1/chat", {
      id: randomUUID(),
      query: "Remove the glass prism",
      timezone: "UTC",
    });
    assert.deepEqual(await retry(n.id), { state: "done", items: [] });
    assert.equal(f.calls, 2);
    for (const deleted of [false, true]) {
      const { f, n } = make(deleted ? "Deletion fixture" : "Edit fixture");
      await sync(n);
      assert.equal((await state(n.id)).state, "failed");
      f.fail = false;
      let release;
      f.gate = new Promise((resolve) => {
        release = resolve;
      });
      await retry(n.id);
      await until(() => f.calls === 2);
      await sync({
        ...n,
        text: deleted ? "" : "Changed the note",
        deleted,
        updated_at: n.updated_at + 1,
        capture_zone: undefined,
      });
      assert.deepEqual(await retry(n.id), none);
      release();
      await wait(150);
      assert.deepEqual(await state(n.id), none);
      assert.ok(
        !(await post("/v1/chat/state", {})).items.some(
          (i) => i.title === f.title,
        ),
      );
    }
    for (const spoke of [false, true]) {
      const { n, f } = make("Reply to Eric");
      n.text = "Remind me to reply to Eric";
      fixtures.set(n.text, f);
      f.missingTime = true;
      f.fail = false;
      await sync(n);
      assert.equal((await state(n.id)).clarification.title, f.title);
      const update = { id: n.id, title: f.title, due: Date.now() + 3600000 };
      const endpoint = "/v1/notes/reminder";
      await post(endpoint, update, b.token, 409);
      if (spoke) await post("/v1/chat", { query: "At five tomorrow", id: randomUUID(), timezone: "UTC" });
      else await Promise.all([post(endpoint, update), post(endpoint, update)]);
      const linked = await state(n.id);
      assert.equal(linked.clarification, undefined);
      assert.equal(linked.items.length, 1);
      const saved = linked.items[0];
      assert.equal(saved.title, f.title);
      const undo = { ...update, item: saved.id, due: saved.due_at };
      await post(endpoint, { ...undo, due: undo.due + 1000 }, a.token, 409);
      await Promise.all([post(endpoint, undo), post(endpoint, undo)]);
      assert.deepEqual((await state(n.id)).items, []);
    }
    const stale = make("Call the supplier");
    stale.f.missingTime = true;
    stale.f.fail = false;
    await sync(stale.n);
    assert.equal((await state(stale.n.id)).clarification.title, stale.f.title);
    await sync({ ...stale.n, text: "Finished the call.", updated_at: stale.n.updated_at + 1, capture_zone: undefined });
    assert.equal((await state(stale.n.id)).clarification, undefined);
    await post("/v1/notes/reminder", { id: stale.n.id, title: stale.f.title, due: Date.now()+60000 }, a.token, 409);
    const checklist = make("checklist regression");
    fixtures.delete(checklist.n.text);
    checklist.n.text = "For the demo I need a checklist with the ring, charger and tripod.";
    fixtures.set(checklist.n.text, { calls: 0, plan: { ops: ["Ring", "Charger", "Tripod"].map((title, index) =>
      ({ action: "add", list: index === 1 ? "demo" : "Demo", title, due_local: null })) } });
    await sync(checklist.n);
    const receipt = await post("/v1/notes/actions", { id: checklist.n.id, receipt: true });
    assert.deepEqual(receipt.items.map(i => [i.title, i.list, i.due_at]),
      [["Ring", "Demo", null], ["Charger", "Demo", null], ["Tripod", "Demo", null]]);
    assert.equal(receipt.receipt.answer, "Added 3 items to Demo.");
    await sync(checklist.n);
    assert.equal((await state(checklist.n.id)).items.length, 3);

    const dictated = make("XR comma regression").n;
    dictated.text = "Make a checklist for the demo, ring, charger and tripod.";
    await sync(dictated);
    const captured = await post("/v1/notes/actions", { id: dictated.id, receipt: true });
    assert.equal(captured.receipt.answer, "Added 3 items to Demo.");
    assert.deepEqual(captured.items.map(i => i.title), ["Ring", "Charger", "Tripod"]);
    await sync(dictated);
    assert.deepEqual((await state(dictated.id)).items, captured.items);
    const observation = make("no checklist intent");
    observation.n.text = "For the demo I used the ring, charger and tripod.";
    fixtures.set(observation.n.text, { calls: 0, plan: { ops: [] } });
    await sync(observation.n);
    assert.deepEqual((await state(observation.n.id)).items, []);
    const legacy = make("Legacy fixture");
    legacy.f.fail = false;
    await sync({ ...legacy.n, capture_zone: undefined });
    const config = parseEnv(
      readFileSync(process.env.JOTRING_TEST_ENV || ".env.self-host", "utf8"),
    );
    const adminURL = new URL(config.CONVEX_SELF_HOSTED_URL);
    assert.ok(["127.0.0.1", "localhost", "[::1]"].includes(adminURL.hostname));
    const admin = new ConvexHttpClient(adminURL.origin);
    admin.setAdminAuth(config.CONVEX_SELF_HOSTED_ADMIN_KEY);
    await admin.mutation(
      makeFunctionReference("sessionFixture:legacyCapture"),
      { owner: a.user, id: legacy.n.id },
    );
    await Promise.all([state(legacy.n.id), state(legacy.n.id)]);
    const source = await until(async () => {
      const r = await state(legacy.n.id);
      return r.state === "done" && r;
    });
    assert.equal(legacy.f.calls, 1);
    assert.equal(source.items[0].title, "Legacy fixture");
  } finally {
    server.closeAllConnections();
    server.close();
  }
});
