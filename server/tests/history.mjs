import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { parseEnv } from "node:util";
import test from "node:test";
import { ConvexHttpClient } from "convex/browser";
import { makeFunctionReference } from "convex/server";
import { session } from "./sessions.mjs";

test("chat pages keep their boundary when a new message arrives, including equal timestamps and separate accounts", async () => {
  const site = new URL(process.env.JOTRING_TEST_SITE || "http://127.0.0.1:3321");
  const owner = await session(site), other = await session(site);
  const config = parseEnv(readFileSync(process.env.JOTRING_TEST_ENV || ".env.self-host", "utf8"));
  const admin = new ConvexHttpClient(config.CONVEX_SELF_HOSTED_URL);
  admin.setAdminAuth(config.CONVEX_SELF_HOSTED_ADMIN_KEY);
  const seed = (first, last) => admin.mutation(makeFunctionReference("sessionFixture:seedHistory"), {owner: owner.user, first, last});
  async function post(path, body, token = owner.token, status = 200) {
    const reply = await fetch(new URL("/v1/chat/" + path, site), { method: "POST",
      headers: {"Content-Type": "application/json", Authorization: "Bearer " + token}, body: JSON.stringify(body) });
    assert.equal(reply.status, status);
    return reply.json();
  }
  await seed(1, 85);
  const latest = await post("state", {});
  await seed(86, 86);
  const previous = await post("history", {before: latest.older_before});
  const earliest = await post("history", {before: previous.older_before});
  assert.deepEqual([earliest, previous, latest].map(p => p.turns.length), [5, 40, 40]);
  assert.deepEqual([...earliest.turns, ...previous.turns, ...latest.turns].map(t => t.id),
    Array.from({length: 85}, (_, i) => "turn-" + (i + 1)));
  assert.equal(earliest.older_before, null);
  assert.equal((await post("state", {})).turns.at(-1).id, "turn-86");
  assert.deepEqual(await post("history", {before: latest.older_before}, other.token), {turns: [], older_before: null});
  await post("history", {before: "46"}, owner.token, 400);
});
