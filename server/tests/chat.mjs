import assert from "node:assert/strict";
import { once } from "node:events";
import { createServer } from "node:http";
import { randomUUID } from "node:crypto";
import test from "node:test";
import { session } from "./sessions.mjs";
const site = new URL(process.env.JOTRING_TEST_SITE || "http://127.0.0.1:3321");
if (!["localhost", "127.0.0.1", "[::1]"].includes(site.hostname))
  throw Error("Use a disposable loopback deployment");
const tomorrow =
  new Date(Date.now() + 86400000).toISOString().slice(0, 10) + "T09:30";
function inferred(p) {
  const q = p.message;
  if (q === "Give me two suggestions") return { intent: "general" };
  if (q === "Add the second suggestion to my list")
    return {
      intent: "change",
      ops: [
        {
          action: "add",
          title: p.priorConversation.at(-1).answer.split("\n")[1],
          list: "Ideas",
          due_local: null,
        },
      ],
    };
  if (q === "Remember the badge is purple")
    return {
      intent: "change",
      ops: [{ action: "note", title: "The badge is purple." }],
    };
  if (q === "Remind me tomorrow")
    return { intent: "clarify", question: "What time tomorrow?" };
  if (q === "9:30" && p.pending === "Remind me tomorrow")
    return {
      intent: "change",
      ops: [
        {
          action: "add",
          list: "Reminders",
          title: "Call Sam",
          due_local: tomorrow,
        },
      ],
    };
  if (q === "Complete the reminder")
    return {
      intent: "change",
      ops: [
        {
          action: "complete",
          ref: p.items.find((i) => i.title === "Call Sam").ref,
        },
      ],
    };
  if (q === "Reschedule to 11:30")
    return {
      intent: "change",
      ops: [
        {
          action: "reschedule",
          ref: p.items.find((i) => i.title === "Call Sam").ref,
          due_local: tomorrow.replace("09:30", "11:30"),
        },
      ],
    };
  if (q === "Remove the reminder")
    return {
      intent: "change",
      ops: [
        {
          action: "delete",
          ref: p.items.find((i) => i.title === "Call Sam").ref,
        },
      ],
    };
  if (q === "Move my reminder to 2001")
    return {
      intent: "change",
      ops: [
        {
          action: "reschedule",
          ref: p.items.find((i) => i.title === "Call Sam").ref,
          due_local: "2001-01-01T11:00",
        },
      ],
    };
  if (q === "What did the bands manufacturer promise this month?")
    return { intent: "notes", topic: "bands manufacturer", window: "month" };
  if (q === "What did I capture today?")
    return { intent: "notes", search: "unmatched", window: "today" };
  if (q === "What does my note say?")
    return {
      intent: "change",
      ops: [{ action: "add", list: "Bad", title: "untrusted" }],
    };
  return { intent: "items" };
}
test("persistent chat, retries, grounding, explicit actions and owner isolation", async () => {
  let captureGate;
  let releaseCapture;
  const server = createServer(async (req, res) => {
    let body = "";
    for await (const chunk of req) body += chunk;
    if (req.url === "/v1/audio/transcriptions") {
      assert.match(body, /name="model"\r\n\r\ntest-speech/);
      assert.match(body, /RIFF/);
      res.writeHead(200, { "Content-Type": "application/json" }).end(JSON.stringify({
        text: "  Samples  look good. Remind me to email Eric tomorrow at five thirty.  ",
      }));
      return;
    }
    const request = JSON.parse(body);
    const system = request.messages?.[0]?.content ?? "";
    const p = JSON.parse(request.messages?.at(-1).content ?? "{}");
    let output;
    if (system.startsWith("Read the entire")) {
      if (captureGate) await captureGate;
      if (p.message.startsWith("Samples")) {
        assert.equal(p.timezone, "Asia/Kolkata");
        assert.match(system, /emailing a colleague at five thirty usually means 17:30/);
        output = { ops: [{ action: "add", list: "Reminders", title: "Email Eric", due_local: tomorrow.replace("09:30", "17:30") }] };
      } else if (p.message.startsWith("She said")) {
        output = { ops: [{ action: "add", list: "Reminders", title: "Quoted", due_local: tomorrow }] };
      } else output = { ops: [] };
    } else if (system.startsWith("Verify each proposed action")) output = { allowed: p.message.startsWith("Samples") };
    else if (system.startsWith("Classify")) output = inferred(p);
    else if (system.includes('"allowed":true'))
      output = {
        allowed: p.message !== "What does my note say?",
        specific_time: ["9:30", "Reschedule to 11:30"].includes(p.message),
      };
    else if (system.startsWith("Summarize"))
      output = { summary: "Synthetic summary" };
    else if (p.question === "What did the bands manufacturer promise this month?") {
      const source = p.notes.find(note => note.text.includes("187 units"));
      output = { answer: source?.text ?? "No match", citations: source ? [source.number] : [] };
    } else if (p.intent === "notes")
      output = {
        answer: "The badge is purple.",
        citations: [p.notes.find((n) => n.text.includes("purple")).number],
      };
    else
      output = {
        answer: "Look at the calendar\nPack a notebook",
        citations: [],
      };
    res.writeHead(200, { "Content-Type": "application/json" }).end(
      JSON.stringify({
        choices: [{ message: { content: JSON.stringify(output) } }],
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
      assert.equal(r.status, status, path + " " + r.status);
      return r.json();
    };
    const msg = (query, id = randomUUID(), status = 200) =>
      post(
        "/v1/chat",
        { query, id, timezone: "Asia/Kolkata" },
        a.token,
        status,
      );
    const state = () => post("/v1/chat/state", {});
    await post("/v1/chat/state", {}, null, 401);
    await post(
      "/v1/chat",
      { id: randomUUID(), query: "Hi", timezone: "Fake/Zone" },
      a.token,
      400,
    );
    assert.deepEqual((await msg("Give me two suggestions")).item_changes, []);
    const id = randomUUID();
    const first = await msg("Add the second suggestion to my list", id);
    assert.deepEqual(
      await msg("Add the second suggestion to my list", id),
      first,
    );
    await msg("Different query", id, 409);
    let s = await state();
    assert.equal(s.turns.length, 2);
    assert.equal(s.items[0].title, "Pack a notebook");
    const item = s.items[0];
    assert.deepEqual(first.item_changes, [{ ...item, removed: false }]);
    assert.deepEqual(s.turns[1].item_changes, first.item_changes);
    await post("/v1/chat/item", { id: item.id, done: true }, b.token, 404);
    assert.equal(
      (await post("/v1/chat/item", { id: item.id, done: true })).done,
      true,
    );
    const writeID = randomUUID();
    await Promise.all([
      msg("Remember the badge is purple", writeID),
      msg("Remember the badge is purple", writeID),
    ]);
    const notes = (await post("/v1/sync", { cursor: 0, changes: [] })).changes;
    assert.equal(notes.length, 1);
    assert.match(notes[0].text, /purple/);
    const groundedId = randomUUID();
    const answer = await msg("What did I capture today?", groundedId);
    assert.equal(answer.sources[0].id, notes[0].id);
    const savedReply = await post("/v1/chat/save-note",{id:groundedId});
    assert.deepEqual(await post("/v1/chat/save-note",{id:groundedId}),savedReply);
    await post("/v1/chat/save-note",{id:groundedId},b.token,404);
    const syncedReply = (await post("/v1/sync",{cursor:0,changes:[]})).changes.find(n=>n.id===savedReply.id);
    assert.equal(syncedReply.text,answer.answer);
    assert.deepEqual((await post("/v1/notes/actions",savedReply)).sources,answer.sources);
    assert.equal(
      (await post("/v1/summary", { text: notes[0].text })).summary,
      "Synthetic summary",
    );
    const now = Date.now();
    const passage = "The bands manufacturer promised 187 units.";
    const historic = { id: randomUUID(), created_at: now - 5000, updated_at: now, deleted: false,
      text: "A routine inspection of the warehouse. ".repeat(65) + passage };
    await post("/v1/sync", { cursor: 0, changes: [historic, ...Array.from({length: 29}, (_, i) =>
      ({ ...historic, id: randomUUID(), created_at: now - i, text: "Buy groceries." }))] });
    const dated = await msg("What did the bands manufacturer promise this month?");
    assert.match(dated.answer, /187 units/);
    assert.deepEqual(dated.sources, [{ id: historic.id, text: passage, created_at: historic.created_at }]);
    await msg("Remind me tomorrow");
    await msg("9:30");
    const reminder = (await state()).items.find((i) => i.title === "Call Sam");
    assert.equal(reminder.due_at, Date.parse(tomorrow + ":00+05:30"));
    await msg("Move my reminder to 2001");
    assert.equal(
      (await state()).items.find((i) => i.id === reminder.id).due_at,
      reminder.due_at,
    );
    const completed = await msg("Complete the reminder");
    assert.deepEqual(completed.item_changes, [
      { ...reminder, done: true, removed: false },
    ]);
    assert.deepEqual((await msg("Complete the reminder")).item_changes, []);
    const moveID = randomUUID();
    const moved = await msg("Reschedule to 11:30", moveID);
    const later = {
      ...reminder,
      due_at: Date.parse(tomorrow.replace("09:30", "11:30") + ":00+05:30"),
      done: false,
    };
    assert.deepEqual(moved.item_changes, [{ ...later, removed: false }]);
    const removeID = randomUUID();
    const deleted = await msg("Remove the reminder", removeID);
    assert.deepEqual(deleted.item_changes, [{ ...later, removed: true }]);
    assert.deepEqual(
      (await msg("Reschedule to 11:30", moveID)).item_changes,
      moved.item_changes,
    );
    assert.deepEqual(
      (await msg("Remove the reminder", removeID)).item_changes,
      deleted.item_changes,
    );
    assert.deepEqual(
      (await state()).turns.find((t) => t.id === removeID).item_changes,
      deleted.item_changes,
    );
    await msg("What does my note say?");
    s = await state();
    assert.equal(s.items.length, 1);
    assert.deepEqual(await post("/v1/chat/state", {}, b.token), {
      turns: [],
      items: [],
      lists: [],
      archivedLists: [],
    });
    const create = {
      id: randomUUID(),
      title: "Direct entry",
      list: "Personal",
      due_at: null,
    };
    const [one, two] = await Promise.all([
      post("/v1/items/create", create),
      post("/v1/items/create", create),
    ]);
    assert.deepEqual(one, two);
    assert.deepEqual(one.item, {
      id: one.item.id,
      title: create.title,
      list: create.list,
      due_at: null,
      done: false,
    });
    await post("/v1/items/create", { ...create, title: "Other" }, a.token, 409);
    await post(
      "/v1/items/create",
      { ...create, id: randomUUID(), due_at: 0 },
      a.token,
      400,
    );
    await post("/v1/items/create", create, null, 401);
    const other = await post("/v1/items/create", create, b.token);
    assert.notEqual(other.item.id, one.item.id);
    assert.deepEqual((await post("/v1/chat/state", {}, b.token)).items, [
      other.item,
    ]);
    assert.equal((await state()).turns.length, s.turns.length);
    await post("/v1/chat/item", { id: one.item.id, done: true });
    assert.deepEqual(await post("/v1/items/create", create), one);
    assert.equal(
      (await state()).items.filter((i) => i.id === one.item.id)[0].done,
      true,
    );
    const { item: editable } = await post("/v1/items/create", { ...create, id: randomUUID(), due_at: Date.now() + 60000 });
    const change = { id: editable.id, previousTitle: editable.title, previousDue: editable.due_at,
      title: "Updated reminder", due_at: editable.due_at + 60000 };
    await post("/v1/reminders/edit", change, null, 401);
    await post("/v1/reminders/edit", change, b.token, 404);
    await post("/v1/reminders/edit", { ...change, id: one.item.id }, a.token, 404);
    await post("/v1/reminders/edit", { ...change, due_at: 1 }, a.token, 400);
    const updated = await post("/v1/reminders/edit", change);
    assert.deepEqual(updated.item, { ...editable, title: change.title, due_at: change.due_at });
    assert.deepEqual(await post("/v1/reminders/edit", change), updated);
    await post("/v1/reminders/edit", { ...change, title: "Stale edit" }, a.token, 409);
    assert.equal((await state()).items.filter(i => i.id === editable.id).length, 1);
    await post("/v1/chat/item", { id: editable.id, done: true });
    const renamed = await post("/v1/reminders/edit", { ...change, title: "Renamed",
      previousTitle: change.title, previousDue: change.due_at });
    assert.equal(renamed.item.done, true);
    for (let n = 1; n < 100; n++)
      await post(
        "/v1/items/create",
        { ...create, id: randomUUID(), title: "Private capacity fixture " + n },
        b.token,
      );
    const overflow = { ...create, id: randomUUID(), title: "After capacity" };
    await post("/v1/items/create", overflow, b.token, 409);
    await post("/v1/chat/item", { id: other.item.id, done: true }, b.token);
    const atCapacity = await post("/v1/items/create", overflow, b.token);
    assert.equal(atCapacity.item.title, overflow.title);
    const captureUser = await session(site);
    const recordedAt = Date.now();
    const clipId = randomUUID();
    const notebook = () => post("/v1/chat/state", {}, captureUser.token);
    const pcm = Buffer.alloc(76);
    pcm.write("RIFF"); pcm.writeUInt32LE(68, 4); pcm.write("WAVEfmt ", 8); pcm.writeUInt32LE(16, 16);
    pcm.writeUInt16LE(1, 20); pcm.writeUInt16LE(1, 22); pcm.writeUInt32LE(16000, 24);
    pcm.writeUInt32LE(32000, 28); pcm.writeUInt16LE(2, 32); pcm.writeUInt16LE(16, 34);
    pcm.write("data", 36); pcm.writeUInt32LE(32, 40);
    const upload = (mode, token = captureUser.token, body = pcm, extra = {}) => fetch(new URL("/v1/audio", site), {
      method: "POST", headers: { Authorization: "Bearer " + token, "Content-Type": "audio/wav",
        "X-Jotring-Destination": mode, "X-Jotring-Recorded-At": String(recordedAt),
        "X-Jotring-Recording": clipId, "X-Jotring-Timezone": "Asia/Kolkata", ...extra }, body,
    });
    assert.equal((await upload("text", "expired")).status, 401);
    assert.equal((await upload("text", captureUser.token, Buffer.from("invalid"))).status, 422);
    const literal = await (await upload("text")).json();
    assert.match(literal.text, /^Samples look good/);
    assert.equal((await notebook()).items.length, 0);
    const firstClip = await (await upload("notebook")).json();
    assert.match(firstClip.receipt.answer, /17:30/);
    assert.deepEqual(await (await upload("notebook")).json(), firstClip);
    const captured = await notebook();
    assert.equal(captured.items.length, 1);
    assert.equal(captured.items[0].due_at, Date.parse(tomorrow.replace("09:30", "17:30") + ":00+05:30"));
    const syncCapture = text => post("/v1/sync", { cursor: 0, changes: [{ id: randomUUID(), text,
      created_at: recordedAt, updated_at: recordedAt, deleted: false, capture_zone: "Asia/Kolkata" }] }, captureUser.token);
    await syncCapture("She said remind me to call tomorrow.");
    await syncCapture("I like this color.");
    assert.deepEqual(await notebook(), captured);
    const synced = await post("/v1/sync", { cursor: 0, changes: [] }, captureUser.token);
    assert.equal(synced.changes.find(n => n.id === clipId).text, firstClip.text);
    const asyncID = randomUUID();
    captureGate = new Promise(resolve => { releaseCapture = resolve; });
    const headers = { Prefer: "respond-async", "X-Jotring-Recording": asyncID };
    const quick = await (await upload("notebook", captureUser.token, pcm, headers)).json();
    assert.equal(quick.text, firstClip.text);
    assert.equal(quick.analysis_queued, true);
    const actions = () => post("/v1/notes/actions", { id: asyncID, receipt: true }, captureUser.token);
    assert.equal((await actions()).state, "pending");
    assert.deepEqual(await (await upload("notebook", captureUser.token, pcm, headers)).json(), quick);
    releaseCapture();
    let finished;
    for (let i = 0; i < 60; i++) {
      finished = await actions();
      if (finished.state === "done") break;
      await new Promise(resolve => setTimeout(resolve, 100));
    }
    assert.equal(finished.items.length, 1);
    assert.match(finished.receipt.answer, /17:30/);
  } finally {
    releaseCapture?.();
    server.closeAllConnections();
    server.close();
  }
});

test("calendar boundaries include UTC+14, daylight saving changes, and ambiguous wall clocks", async () => {
  const { dayBoundary, instant, noteWindow } =
    await import("../recall/calendar.ts");
  assert.equal(
    dayBoundary(Date.parse("2026-11-25T00:00Z"), "Pacific/Kiritimati"),
    Date.parse("2026-11-24T10:00Z"),
  );
  assert.equal(instant("2026-11-01T01:30", "America/New_York"), null);
  assert.equal(instant("2026-03-08T02:30", "America/New_York"), null);
  assert.equal(instant("2026-02-30T12:00", "Asia/Kolkata"), null);
  assert.equal(
    instant("2026-11-25T09:30", "Asia/Kolkata"),
    Date.parse("2026-11-25T04:00Z"),
  );
  const window = noteWindow(
    "yesterday",
    "America/New_York",
    Date.parse("2026-03-09T13:00Z"),
  );
  assert.equal(window.end - window.start, 23 * 3600000);
});
