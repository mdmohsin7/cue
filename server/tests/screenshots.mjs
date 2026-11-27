// Run against the disposable model deployment used by tests/provider.mjs.
import assert from "node:assert/strict";
import { once } from "node:events";
import { createServer } from "node:http";
import { randomUUID } from "node:crypto";
import { setTimeout as sleep } from "node:timers/promises";
import test from "node:test";
import { session } from "./sessions.mjs";

const site = new URL(process.env.JOTRING_TEST_SITE || "http://127.0.0.1:3321");
const jpeg = Buffer.from(
  "/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAYEBQYFBAYGBQYHBwYIChAKCgkJChQODwwQFxQYGBcUFhYaHSUfGhsjHBYWICwgIyYnKSopGR8tMC0oMCUoKSj/2wBDAQcHBwoIChMKChMoGhYaKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCj/wAARCAAMABADASIAAhEBAxEB/8QAFQABAQAAAAAAAAAAAAAAAAAAAAb/xAAUEAEAAAAAAAAAAAAAAAAAAAAA/8QAFQEBAQAAAAAAAAAAAAAAAAAABgf/xAAUEQEAAAAAAAAAAAAAAAAAAAAA/9oADAMBAAIRAxEAPwCrADFOf//Z",
  "base64",
);

test("private screenshot upload, visual retrieval, retry, edit and deletion", async () => {
  const a = await session(site),
    b = await session(site);
  const id = "saved-image-" + randomUUID();
  const path = "/v1/screenshot?id=" + id;
  let analyses = 0;
  const model = createServer(async (req, res) => {
    let body = "";
    for await (const bytes of req) body += bytes;
    const prompt = JSON.parse(body);
    let output;
    if (req.url === "/v1/embeddings") {
      output = {
        data: [
          {
            embedding: Array.from({ length: 384 }, (_, i) => (i === 0 ? 1 : 0)),
          },
        ],
      };
    } else if (Array.isArray(prompt.messages.at(-1).content)) {
      const picture = prompt.messages.at(-1).content[0].image_url;
      assert.equal(
        picture.url,
        "data:image/jpeg;base64," + jpeg.toString("base64"),
      );
      analyses++;
      output = {
        choices: [
          {
            message: {
              content: JSON.stringify({
                description: "A coral rectangle on a solid background.",
              }),
            },
          },
        ],
      };
    } else if (prompt.messages[0].content.startsWith("Classify only")) {
      output = { choices: [{ message: { content: JSON.stringify({ intent: "notes", capture: "latest" }) } }] };
    } else {
      output = {
        choices: [
          {
            message: {
              content: JSON.stringify({ answer: "Coral.", citations: [1] }),
            },
          },
        ],
      };
    }
    res
      .writeHead(200, { "Content-Type": "application/json" })
      .end(JSON.stringify(output));
  });
  model.listen(3377, "127.0.0.1");
  await once(model, "listening");
  try {
    const get = (token, body) =>
      fetch(new URL(path, site), {
        method: body ? "POST" : "GET",
        headers: {
          ...(token ? { Authorization: "Bearer " + token } : {}),
          "Content-Type": "image/jpeg",
        },
        body,
      });
    const post = async (url, body, token = a.token) => {
      const res = await fetch(new URL(url, site), {
        method: "POST",
        headers: {
          "Content-Type": "application/json",
          Authorization: "Bearer " + token,
        },
        body: JSON.stringify(body),
      });
      assert.equal(res.status, 200);
      return res.json();
    };
    const n = {
      id,
      text: "Fixture\nFrom Mac",
      created_at: 1,
      updated_at: 1,
      deleted: false,
    };
    await post("/v1/sync", { cursor: 0, changes: [n] });
    assert.equal((await get(null)).status, 401);
    assert.equal((await get(b.token, jpeg)).status, 404);
    assert.equal((await get(a.token, Buffer.from("bad"))).status, 422);
    const sends = await Promise.all([get(a.token, jpeg), get(a.token, jpeg)]);
    assert.deepEqual(
      sends.map((r) => r.status),
      [204, 204],
    );
    const downloaded = await get(a.token);
    assert.equal(downloaded.status, 200);
    assert.deepEqual(Buffer.from(await downloaded.arrayBuffer()), jpeg);
    assert.equal((await get(b.token)).status, 404);
    let row;
    for (let i = 0; i < 25; i++) {
      row = (await post("/v1/sync", { cursor: 0, changes: [] })).changes[0];
      if (row.image_description) break;
      await sleep(350);
    }
    assert.match(row.image_description, /coral/i);
    assert.equal(row.text, n.text);
    assert.equal(analyses, 1);
    const result = await post("/v1/recall", {
      query: "What color is the rectangle?",
    });
    assert.equal(result.sources[0].id, id);
    assert.match(result.sources[0].text, /coral/i);
    const edit = {
      ...n,
      text: n.text + "\n\nYour note\nReview",
      updated_at: 2,
    };
    await post("/v1/sync", { cursor: 0, changes: [edit] });
    assert.equal((await get(a.token)).status, 200);
    assert.match(
      (await post("/v1/sync", { cursor: 0, changes: [] })).changes[0]
        .image_description,
      /coral/i,
    );
    await post("/v1/sync", {
      cursor: 0,
      changes: [{ ...edit, deleted: true, text: "", updated_at: 3 }],
    });
    assert.equal((await get(a.token)).status, 404);
    assert.equal((await get(a.token, jpeg)).status, 404);
    assert.equal(
      (await post("/v1/recall", { query: "What color is the rectangle?" }))
        .sources.length,
      0,
    );
    // A newer save can reach the backend while an older question is being transcribed.
    const ring = await session(site);
    const first = "saved-" + randomUUID(), second = "saved-image-" + randomUUID();
    const time = Date.now() - 10000;
    const capture = (id, stamp) => ({ id, created_at: stamp, updated_at: stamp, text: "Spec sheet", deleted: false });
    await post("/v1/sync", { cursor: 0, changes: [capture(first, time), capture(second, time + 2000)] }, ring.token);
    const ask = ctx => post("/v1/chat", {
      id: randomUUID(), query: "What did I just save?", timezone: "UTC", capture: ctx,
    }, ring.token);
    const delayed = await ask({ at: time + 1000 });
    assert.deepEqual(delayed.sources.map(s => s.id), [first]);
    const exact = await ask({ at: time + 3000, id: first });
    assert.deepEqual(exact.sources.map(s => s.id), [first]);
    const pending = await ask({ at: time + 3000, id: second });
    assert.deepEqual(pending.sources.map(s => s.id), [second]);
    assert.match(pending.answer, /still syncing/i);
    const missing = await ask({ at: time + 5000, after: time + 4000 });
    assert.deepEqual(missing.sources, []);
    assert.match(missing.answer, /hasn’t reached/i);
    const other = await post("/v1/recall", { query: "What did I just save?", capture: { at: time + 3000, id: first } }, b.token);
    assert.deepEqual(other.sources, []);
  } finally {
    model.close();
  }
});
