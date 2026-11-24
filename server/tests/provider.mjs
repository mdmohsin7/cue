import { session } from "./sessions.mjs";
// Start only against a disposable deployment configured with the fixture endpoints.
// The ordinary test suite runs against a deployment without model configuration.
import assert from "node:assert/strict";
import { createServer } from "node:http";
import { randomUUID } from "node:crypto";
import { once } from "node:events";
import { setTimeout as sleep } from "node:timers/promises";
import test from "node:test";

const site = new URL(process.env.JOTRING_TEST_SITE || "http://127.0.0.1:3321");
if (!["127.0.0.1", "localhost", "[::1]"].includes(site.hostname))
  throw new Error("Use a loopback test deployment");
const sentence = "The fountain pen lives in the cabinet.";
const question = "Where is my writing instrument?";
test("semantic-only retrieval yields a grounded answer and rejects invalid citations", async () => {
  let invalidCitation = false;
  let indexCalls = 0;
  const fixture = createServer(async (req, res) => {
    let body = "";
    for await (const chunk of req) body += chunk;
    const data = JSON.parse(body);
    let reply;
    if (req.url === "/v1/embeddings" && data.model === "test-embedding") {
      const vector = Array(384).fill(0);
      vector[data.input === sentence || data.input === question ? 0 : 1] = 1;
      if (data.input === sentence) indexCalls++;
      reply = { data: [{ embedding: vector }] };
    } else if (
      req.url === "/v1/chat/completions" &&
      data.model === "test-chat"
    ) {
      const prompt = JSON.parse(data.messages.at(-1).content);
      const source = prompt.notes.find((n) => n.text === sentence);
      const citations = invalidCitation ? [99] : source ? [source.number] : [];
      reply = {
        choices: [
          {
            message: {
              content: JSON.stringify({ answer: "In the cabinet.", citations }),
            },
          },
        ],
      };
    } else {
      res.writeHead(400).end();
      return;
    }
    res
      .writeHead(200, { "Content-Type": "application/json" })
      .end(JSON.stringify(reply));
  });
  fixture.listen(3377, "127.0.0.1");
  await once(fixture, "listening");
  try {
    async function post(path, body, token) {
      const response = await fetch(new URL(path, site), {
        method: "POST",
        headers: {
          Origin: site.origin,
          "Content-Type": "application/json",
          ...(token && { Authorization: "Bearer " + token }),
        },
        body: JSON.stringify(body),
      });
      assert.equal(response.status, 200, path);
      return {
        json: await response.json(),
        token: response.headers.get("set-auth-token"),
      };
    }
    const { token } = await session(site);
    const other = await session(site);
    const entry = {
      id: randomUUID(),
      text: sentence,
      created_at: 1,
      updated_at: 1,
      deleted: false,
    };
    await post("/v1/sync", { cursor: 0, changes: [entry] }, token);
    let result;
    for (let i = 0; i < 12; i++) {
      await sleep(500);
      result = (await post("/v1/recall", { query: question }, token)).json;
      if (result.mode === "model") break;
    }
    assert.ok(indexCalls, "The backend must call the embedding provider");
    assert.equal(result.mode, "model");
    assert.equal(result.answer, "In the cabinet.");
    assert.equal(result.sources[0].id, entry.id);
    assert.equal(
      (await post("/v1/recall", { query: question }, other.token)).json.mode,
      "no_match",
    );
    invalidCitation = true;
    assert.equal(
      (await post("/v1/recall", { query: question }, token)).json.mode,
      "extractive",
    );
    await post(
      "/v1/sync",
      { cursor: 1, changes: [{ ...entry, deleted: true, updated_at: 2 }] },
      token,
    );
    assert.equal(
      (await post("/v1/recall", { query: question }, token)).json.mode,
      "no_match",
    );
  } finally {
    fixture.closeAllConnections();
    fixture.close();
  }
});
