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
test("linked actions recover from real inference failures, validate ownership, and stay invalid after edits or deletion", async t => {
  const fixtures = new Map();
  let summaryCalls = 0;
  const server = createServer(async (req, res) => {
    let text = "";
    for await (const c of req) text += c;
    const body = JSON.parse(text);
    const system = body.messages?.[0]?.content ?? "",
      input = JSON.parse(body.messages?.at(-1)?.content ?? "{}");
    const f = fixtures.get(input.message);
    let value = { ops: [] };
    if (system.startsWith("Edit the supplied text")) {
      if (input.text === "We are planning to ship on Monday." && input.instruction === "Make this shorter.")
        value = {replacement: "We plan to ship Monday."};
    } else if (system.startsWith("Summarize this single")) { summaryCalls++; value = {summary:"Summary of " + input.text}; }
    else if (system.startsWith("Read the entire") && f) {
      f.calls++;
      if (f.fail) {
        res.writeHead(502).end();
        return;
      }
      if (f.gate) await f.gate;
      value = (input.clarification?.length && f.afterReply) || f.plan || (f.missingTime ? { question: "What time?", reminder_title: f.title } : {
        ops: [
          { action: "add", list: "Field", title: f.title, due_local: null },
        ],
      });
    } else if (system.startsWith("Verify that the speaker directly asked"))
      value = {allowed:f?.allowed === true};
    else if (system.startsWith("Verify the current user explicitly asks")) value = {allowed:f?.allowed === true};
    else if (system.startsWith("Verify each proposed action"))
      value = { allowed: f?.allowed !== false || !!input.clarification?.length };
    else if (system.startsWith("Classify") && f?.chat) {
      if (f.pending) assert.equal(input.pending, f.pending);
      value = f.chat;
    }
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
    const edit = {text: "We are planning to ship on Monday.", instruction: "Make this shorter."};
    assert.equal((await post("/v1/dictation/rewrite", edit)).replacement, "We plan to ship Monday.");
    await post("/v1/dictation/rewrite", edit, null, 401);
    await post("/v1/dictation/rewrite", {...edit, text: " "}, a.token, 400);
    await post("/v1/dictation/rewrite", {...edit, text: "x".repeat(16385)}, a.token, 400);
    await post("/v1/dictation/rewrite", {...edit, instruction: ""}, a.token, 400);
    await post("/v1/dictation/rewrite", {...edit, text: "Invalid model reply"}, a.token, 503);
    const state = (id, token = a.token) =>
      post("/v1/notes/actions", { id }, token);
    const retry = (id, token = a.token) =>
      post("/v1/notes/actions/retry", { id }, token);
    const none = { state: "none", items: [] };
    const sync = (n, token = a.token) =>
      post("/v1/sync", { cursor: 0, changes: [n] }, token);
    const calendarUser = await session(site);
    const recordingDevice = randomUUID();
    const text = "明日の午後三時から四時まで、歯医者の予定をカレンダーに入れて";
    const start = "2031-06-05T15:00";
    fixtures.set(text, {calls:0, allowed:true, plan:{request:"calendar", event:{
      title:"歯医者", start_local:start, end_local:"2031-06-05T16:00", all_day:false}, ops:[]}});
    const capture = { id:randomUUID(), text, created_at:Date.parse("2031-06-04T02:00Z"),
      updated_at:Date.parse("2031-06-04T02:00Z"), deleted:false, capture_zone:"Asia/Tokyo", calendar_device:recordingDevice };
    await sync(capture, calendarUser.token);
    const planned = await state(capture.id, calendarUser.token);
    assert.deepEqual(planned.items, []);
    assert.equal(planned.calendar.title, "歯医者");
    assert.equal(planned.calendar.start, Date.parse("2031-06-05T06:00Z"));
    assert.equal(planned.calendar.saved, false);
    const ack = {id:capture.id, device:recordingDevice};
    await post("/v1/notes/calendar/saved", ack, b.token, 409);
    await post("/v1/notes/calendar/saved", {...ack,device:randomUUID()}, calendarUser.token, 409);
    await post("/v1/notes/calendar/saved", ack, calendarUser.token);
    await post("/v1/notes/calendar/saved", ack, calendarUser.token);
    await sync(capture, calendarUser.token);
    assert.equal((await state(capture.id,calendarUser.token)).calendar.saved,true);
    const captureMove = {id:randomUUID(), query:"Move the dentist to five", timezone:"Asia/Tokyo",
      calendar_device:recordingDevice, calendar_edits:true};
    fixtures.set(captureMove.query,{allowed:true,chat:{intent:"move_event",start_local:"2031-06-05T17:00"}});
    const movePlan = await post("/v1/chat",captureMove,calendarUser.token);
    assert.equal(movePlan.calendar_edit.originalKey,planned.calendar.key);
    await post("/v1/chat/calendar/saved",{id:captureMove.id,device:recordingDevice},calendarUser.token);
    assert.equal((await state(capture.id,calendarUser.token)).calendar.start,Date.parse("2031-06-05T08:00Z"));
    await t.test("mobile Chat clarifies, schedules once, and confirms only the owning phone’s save", async () => {
      const question = "Schedule lunch with Maya on Friday";
      const followup = "One PM";
      fixtures.set(question, {allowed:true, chat:{request:"calendar",question:"What time on Friday?"}});
      fixtures.set(followup, {pending:question, chat:{request:"calendar",continues_pending:true,event:{
        title:"Lunch with Maya", start_local:"2031-06-06T13:00", end_local:null, all_day:false}}});
      const chat = {id:randomUUID(), query:question, timezone:"Asia/Tokyo", calendar_device:recordingDevice};
      assert.equal((await post("/v1/chat",chat,calendarUser.token)).answer,"What time on Friday?");
      const follow = {...chat,id:randomUUID(),query:followup};
      const eventReply = await post("/v1/chat",follow,calendarUser.token);
      assert.equal(eventReply.calendar.saved,false);
      assert.equal(eventReply.calendar.start,Date.parse("2031-06-06T04:00Z"));
      assert.deepEqual((await post("/v1/chat",follow,calendarUser.token)).calendar,eventReply.calendar);
      const chatReceipt = {id:follow.id,device:recordingDevice,locale:"ja-JP"};
      await post("/v1/chat/calendar/saved", chatReceipt, b.token, 409);
      await post("/v1/chat/calendar/saved", {...chatReceipt,device:randomUUID()}, calendarUser.token,409);
      const added = await post("/v1/chat/calendar/saved",chatReceipt,calendarUser.token);
      assert.equal(added.calendar.saved,true);
      assert.match(added.answer,/Lunch with Maya/);
      assert.match(added.answer,/13:00/);
      assert.deepEqual(await post("/v1/chat/calendar/saved",chatReceipt,calendarUser.token), added);
      assert.equal((await post("/v1/chat",follow,calendarUser.token)).answer,added.answer);
      const timeline = await post("/v1/chat/state",{},calendarUser.token);
      assert.equal(timeline.turns.filter(t=>t.calendar).length,1);
      assert.equal(timeline.turns.at(-1).answer,added.answer);
      assert.deepEqual(timeline.items,[]);
      const correction = "Actually, make that two";
      fixtures.set(correction,{allowed:true,chat:{intent:"move_event",start_local:"2031-06-06T14:00"}});
      const change = {...chat,id:randomUUID(),query:correction,calendar_edits:true};
      const proposed = await post("/v1/chat",change,calendarUser.token);
      assert.equal(proposed.calendar,undefined);
      assert.equal(proposed.calendar_edit.originalKey,added.calendar.key);
      assert.equal(proposed.calendar_edit.previousStart,added.calendar.start);
      assert.equal(proposed.calendar_edit.end,added.calendar.end + 3600000);
      assert.equal(proposed.calendar_edit.saved,false);
      const acknowledgment = {...chatReceipt,id:change.id};
      await post("/v1/chat/calendar/saved",{...acknowledgment,device:randomUUID()},calendarUser.token,409);
      const moved = await post("/v1/chat/calendar/saved",acknowledgment,calendarUser.token);
      assert.equal(moved.calendar_edit.saved,true);
      assert.deepEqual(await post("/v1/chat",change,calendarUser.token),moved);
      const holiday = "Add a holiday to my calendar on June 8";
      fixtures.set(holiday, {allowed:true, chat:{request:"calendar",event:{
        title:"Holiday",start_local:"2031-06-08",all_day:true}}});
      const legacy = await post("/v1/chat",{id:randomUUID(),query:holiday,timezone:"Asia/Tokyo"},calendarUser.token);
      assert.equal(legacy.calendar, undefined);
      const allDay = await post("/v1/chat",{...chat,id:randomUUID(),query:holiday},calendarUser.token);
      assert.equal(allDay.calendar.all_day,true);
      const hypothetical = "What if I asked you to book lunch on Friday?";
      fixtures.set(hypothetical, {allowed:false,chat:{request:"calendar",event:{
        title:"Lunch",start_local:"2031-06-06T13:00",all_day:false}}});
      const declined = await post("/v1/chat",{...chat,id:randomUUID(),query:hypothetical},calendarUser.token);
      assert.equal(declined.calendar,undefined);
    });
    const note = {id:randomUUID(), text:"Ship on Monday", created_at:Date.now(), updated_at:Date.now(), deleted:false};
    const firstPage = await sync(note);
    const secondSession = await session(site, a.user);
    const summary = (generate, token, text = note.text, code = 200) => post("/v1/notes/summary", {id:note.id, text, generate}, token, code);
    await summary(false,b.token,note.text,404);
    assert.equal((await summary(false,a.token)).saved,null);
    const [generated,joined] = await Promise.all([summary(true,a.token), summary(true,secondSession.token)]);
    const saved = generated.saved;
    assert.deepEqual(joined.saved,saved);
    assert.equal(saved.summary,"Summary of Ship on Monday");
    assert.deepEqual((await summary(true,secondSession.token)).saved,saved);
    assert.equal(summaryCalls,1);
    let changes = await post("/v1/sync",{cursor:firstPage.cursor,changes:[]},secondSession.token);
    assert.deepEqual(changes.changes.find(n => n.id === note.id)?.savedSummary,saved);
    const edited = {...note,text:"Ship on Tuesday", updated_at:note.updated_at+1};
    await sync(edited);
    assert.deepEqual((await summary(false,a.token)).saved,saved);
    await summary(true,a.token,note.text,409);
    assert.equal((await summary(true,secondSession.token,edited.text)).saved.sourceText,edited.text);
    await sync({...edited,deleted:true,updated_at:edited.updated_at+1});
    await summary(false,a.token,edited.text,404);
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
    assert.equal((await post("/v1/notes/actions", {id:n.id,receipt:true})).retry_scheduled, true);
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
      const library = await post("/v1/chat/state", {});
      assert.equal(library.items.find(i => i.id === saved.id)?.sourceNote, n.id);
      const undo = { ...update, item: saved.id, due: saved.due_at };
      await post(endpoint, { ...undo, due: undo.due + 1000 }, a.token, 409);
      await Promise.all([post(endpoint, undo), post(endpoint, undo)]);
      assert.deepEqual((await state(n.id)).items, []);
    }
    const stale = make("Call the supplier");
    stale.n.text = "Remind me to call the supplier";
    fixtures.set(stale.n.text, stale.f);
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
    fixtures.set(dictated.text, {calls: 0, plan: { ops: ["Ring", "Charger", "Tripod"].map(title =>
      ({ action: "add", title, list: "Demo", due_local: null })) }});
    await sync(dictated);
    const captured = await post("/v1/notes/actions", { id: dictated.id, receipt: true });
    assert.equal(captured.receipt.answer, "Added 3 items to Demo.");
    assert.deepEqual(captured.items.map(i => i.title), ["Ring", "Charger", "Tripod"]);
    await sync(dictated);
    assert.deepEqual((await state(dictated.id)).items, captured.items);
    fixtures.set("Undo that checklist",{allowed:true,chat:{intent:"undo_checklist"}});
    const undo = {id:randomUUID(),query:"Undo that checklist",timezone:"UTC"};
    const undone = await post("/v1/chat",undo);
    assert.deepEqual(undone.item_changes.map(i=>i.id),captured.items.map(i=>i.id));
    assert.ok(undone.item_changes.every(i=>i.removed));
    assert.deepEqual((await state(checklist.n.id)).items.map(i=>i.id),receipt.items.map(i=>i.id));
    assert.deepEqual(await post("/v1/chat",undo),undone);
    const observation = make("no checklist intent");
    observation.n.text = "For the demo I used the ring, charger and tripod.";
    fixtures.set(observation.n.text, { calls: 0, plan: { ops: [] } });
    await sync(observation.n);
    assert.deepEqual((await state(observation.n.id)).items, []);
    const other = await session(site);
    const lunch = ["Apples", "Mac and cheese"].map(title => ({ action: "add", title, list: "Lunch", due_local: null }));
    for (const [initialPlan, allowed, expected] of [
      [{ ops: [] }, true, "Which items should I add to your list?"],
      [{ ops: lunch }, false, "Which items should I add to your list?"],
      [{ ops: [{action:"add", title:"Apples", list:"", due_local:null}] }, true, "Which list should I add these items to?"],
    ]) {
      const n = make("Lunch").n;
      n.text = "Make a checklist for lunch: apples, mac and cheese.";
      const f = {calls:0, plan:initialPlan, allowed, afterReply:{ops:lunch}};
      fixtures.set(n.text, f);
      await sync(n, other.token);
      const snapshot = await state(n.id, other.token);
      assert.ok(snapshot.question_id);
      const unresolved = await post("/v1/chat/state",{},other.token);
      assert.deepEqual(unresolved.attention.find(i=>i.id===n.id),{id:n.id,question:expected});
      assert.deepEqual(snapshot, {state:"failed", items:[], question:expected, question_id:snapshot.question_id});
      assert.equal((await post("/v1/notes/actions", {id:n.id,receipt:true}, other.token)).receipt.answer, expected);
      const reply = {id:n.id, question_id:snapshot.question_id, answer:"The list is Lunch. The two items are Apples and Mac and cheese."};
      await post("/v1/notes/actions/retry", reply, other.token, 200);
      const resolved = await until(async () => {
        const r = await state(n.id, other.token);
        return r.state === "done" && r;
      });
      assert.deepEqual(resolved.items.map(i => i.title), ["Apples", "Mac and cheese"]);
      assert.equal(resolved.question, undefined);
      assert.ok(!(await post("/v1/chat/state",{},other.token)).attention?.some(i=>i.id===n.id));
      await post("/v1/notes/actions/retry", reply, other.token, 409);
      assert.deepEqual(await state(n.id, other.token), resolved);
      assert.equal(f.calls, 2);
    }
    const phone = await session(site);
    const mac = await session(site, phone.user);
    const q = make("Question race").n;
    q.text = "Make a checklist for lunch.";
    const planner = {calls:0, plan:{question:"Which list?"}, afterReply:{question:"Which items?"}};
    fixtures.set(q.text, planner);
    await sync(q, phone.token);
    const first = await state(q.id, phone.token);
    assert.equal(first.question, "Which list?");
    await post("/v1/notes/actions/retry", {id:q.id, answer:"Lunch"}, mac.token, 409);
    await post("/v1/notes/actions/retry", {id:q.id, question_id:first.question_id, answer:"Lunch"}, mac.token);
    const second = await until(async () => {
      const s = await state(q.id, phone.token);
      return s.question === "Which items?" && s;
    });
    assert.notEqual(second.question_id, first.question_id);
    await post("/v1/notes/actions/retry", {id:q.id, question_id:first.question_id, answer:"Dinner"}, phone.token, 409);
    assert.deepEqual(await state(q.id, phone.token), second);
    planner.afterReply = {ops:lunch};
    await post("/v1/notes/actions/retry", {id:q.id, question_id:second.question_id, answer:"Apples and mac and cheese"}, phone.token);
    await until(async () => (await state(q.id, phone.token)).items.length === 2);
    const full = await session(site);
    let firstItem;
    for (let i=0; i<99; i++) {
      const {item} = await post("/v1/items/create", {id:randomUUID(), title:"Slot "+i, list:"Existing", due_at:null}, full.token);
      firstItem ??= item.id;
    }
    const limited = make("Capacity").n;
    limited.text = "Make a checklist for camp: tent, rope.";
    await sync(limited, full.token);
    const blocked = await state(limited.id, full.token);
    assert.equal(blocked.state, "failed");
    assert.match(blocked.problem, /100 open items/);
    assert.deepEqual(blocked.items, []);
    assert.equal((await post("/v1/notes/actions", {id:limited.id,receipt:true},full.token)).receipt.answer, blocked.problem);
    await post("/v1/chat/item", {id:firstItem,done:true},full.token);
    await Promise.all([retry(limited.id,full.token), retry(limited.id,full.token)]);
    const completed = await until(async () => {
      const s = await state(limited.id,full.token);
      return s.state === "done" && s;
    });
    assert.deepEqual(completed.items.map(i=>i.title), ["Tent","Rope"]);
    assert.deepEqual(await retry(limited.id,full.token), completed);
    assert.equal((await post("/v1/chat/state", {},full.token)).items.filter(i=>i.list==="Camp").length, 2);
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
    const legacyItem = source.items[0].id;
    await admin.mutation(makeFunctionReference("sessionFixture:clearCaptureLink"), {id: legacyItem});
    const libraryLink = async () => (await post("/v1/chat/state", {})).items.find(i => i.id === legacyItem)?.sourceNote;
    assert.equal(await libraryLink(), undefined);
    await admin.mutation(makeFunctionReference("chatStore:linkExistingCaptures"), {});
    assert.equal(await until(libraryLink), legacy.n.id);
    const missed = { ...legacy.n, id: randomUUID(), text:"Make a checklist for camp: tent, rope, lamp." };
    await sync({ ...missed, capture_zone: undefined }, other.token);
    await admin.mutation(makeFunctionReference("sessionFixture:legacyCapture"),
      { owner:other.user, id:missed.id, completed:true });
    assert.equal((await state(missed.id, other.token)).state, "failed");
    await retry(missed.id, other.token);
    const restored = await until(async () => {
      const s = await state(missed.id, other.token);
      return s.state === "done" && s;
    });
    assert.deepEqual(restored.items.map(i=>i.title), ["Tent", "Rope", "Lamp"]);
    const oldLimit = {...missed, id:randomUUID(), text:"Make a checklist for the stage: lights, microphone."};
    await sync({...oldLimit, capture_zone:undefined}, other.token);
    await admin.mutation(makeFunctionReference("sessionFixture:legacyCapture"),
      {owner:other.user, id:oldLimit.id, completed:true, capacity:true});
    assert.match((await state(oldLimit.id, other.token)).problem, /100 open items/);
    await retry(oldLimit.id, other.token);
    const oldResult = await until(async () => {
      const s = await state(oldLimit.id, other.token);
      return s.state === "done" && s;
    });
    assert.deepEqual(oldResult.items.map(i => i.title), ["Lights","Microphone"]);
  } finally {
    server.closeAllConnections();
    server.close();
  }
});
