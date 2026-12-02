import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import test from "node:test";
import { session } from "./sessions.mjs";

test("lists and note actions stay consistent across devices and retries", async () => {
  const site = new URL(process.env.JOTRING_TEST_SITE || "http://127.0.0.1:3321");
  const first = await session(site);
  const second = await session(site, first.user);
  const other = await session(site);
  async function post(path, body, user = first, status = 200) {
    const response = await fetch(new URL("/v1/" + path, site), {
      method: "POST", headers: {Authorization: "Bearer " + user.token, "Content-Type": "application/json"},
      body: JSON.stringify(body),
    });
    const result = await response.json();
    assert.equal(response.status, status, path + " " + JSON.stringify(result));
    return result;
  }
  const list = {id: randomUUID(), name: "Demo kit", titles: ["Ring", "Tripod"]};
  await Promise.all([post("lists/create", list), post("lists/create", list, second)]);
  await post("lists/create", {...list, id: randomUUID()}, second, 409);
  await post("lists/create", {id: randomUUID(), name: "Empty", titles: []});
  const initial = await post("chat/state", {}, second);
  assert.deepEqual(initial.lists.sort(), ["Demo kit", "Empty"]);
  assert.deepEqual(initial.items.map(i => i.title).sort(), ["Ring", "Tripod"]);
  const tripod = initial.items.find(i => i.title === "Tripod");
  await post("chat/item", {id:tripod.id, done:true});
  const manage = (name, action, newName, user = first, status = 200) =>
    post("lists/manage", {name,action,newName}, user,status);
  const search = async (query,user = first) => (await post("items/search", {query},user)).items;
  await manage("Demo kit", "rename", "Empty", first,409);
  await manage("Demo kit", "rename","Camera bag",other,409);
  await manage("Demo kit", "rename","Camera bag");
  await post("lists/create", list, second);
  assert.deepEqual((await search("CAMERA bag",second)).map(i=>i.title).sort(),["Ring","Tripod"]);
  assert.equal((await search("tripod"))[0].id,tripod.id);
  await manage("Camera bag","archive");
  assert.deepEqual((await post("chat/state",{},second)).archivedLists, ["Camera bag"]);
  assert.deepEqual(await search("tripod"),[]);
  await manage("Camera bag","restore",undefined,second);
  assert.equal((await search("tripod"))[0].done,true);
  assert.deepEqual(await search("tripod",other),[]);
  await manage("Camera bag","rename","Demo kit");
  await manage("Empty","archive");
  await manage("Empty","restore");
  const now = Date.now();
  const note = {id: randomUUID(), text: "Pack the charger for the demo.", created_at: now, updated_at: now, deleted: false};
  await post("sync", {cursor: 0, changes:[note]});
  const request = {id: randomUUID(), title: "Pack the charter", list: "Demo kit", due_at: null, sourceNote: note.id};
  await post("items/create", request, other, 409);
  const item = (await post("items/create", request)).item;
  assert.equal((await post("items/create", request, second)).item.id, item.id);
  const edit = {id: item.id, previousTitle: item.title, previousList: item.list, change:{title:"Pack the charger", list:"Empty"}};
  await post("items/change", edit, other, 404);
  await post("items/change", edit, second);
  await post("items/change", edit);
  await post("items/change", {...edit, change:null}, first, 409);
  const linked = await post("notes/actions", {id:note.id});
  assert.equal(linked.items[0].title, "Pack the charger");
  assert.equal(linked.items[0].list, "Empty");
  assert.equal(linked.items[0].done, false);
  assert.equal(linked.items[0].sourceNote, note.id);
  const reminder = (await post("items/create", {...request, id:randomUUID(), list:"Reminders", due_at:now+3600000}, second)).item;
  await post("reminders/edit", {id:reminder.id, previousTitle:reminder.title, previousDue:reminder.due_at,
    title:"Bring charger", due_at:now+7200000});
  const later = (await post("notes/actions", {id:note.id}, second)).items.find(i => i.id === reminder.id);
  assert.equal(later.due_at, now+7200000);
  assert.equal(later.done, false);
  const notify = (action, expectedDue, user = first, extras = {}) =>
    post("reminders/respond", {id: reminder.id, action, expectedDue, ...extras}, user);
  assert.equal((await notify("done", later.due_at, other)).applied, false);
  assert.equal((await notify("done", reminder.due_at)).applied, false);
  const snoozeUntil = Date.now() + 15 * 60000;
  const responses = await Promise.all([first, second].map(user =>
    notify("snooze", later.due_at, user, {snoozeUntil})));
  assert.equal(responses.filter(r => r.applied).length, 1);
  assert.equal((await post("chat/state", {}, second)).items.find(i => i.id === reminder.id).due_at, snoozeUntil);
  assert.equal((await notify("done", later.due_at)).applied, false);
  assert.equal((await notify("done", snoozeUntil, second)).applied, true);
  assert.equal((await notify("done", snoozeUntil)).applied, false);
  assert.equal((await post("notes/actions", {id:note.id})).items.find(i => i.id === reminder.id).done, true);
  await post("chat/item", {id:reminder.id, done:false});
  const remove = {...edit, previousTitle:edit.change.title, previousList:edit.change.list, change:null};
  await post("items/change", remove);
  await post("items/change", remove, second);
  assert.deepEqual((await post("notes/actions", {id:note.id})).items.map(i => i.id), [reminder.id]);
  assert.deepEqual((await post("notes/actions", {id:note.id}, other)).items, []);
  await post("notes/reminder", {id:note.id, item:reminder.id, due:snoozeUntil, title:later.title});
  assert.deepEqual((await post("notes/actions", {id:note.id})).items, []);
  assert.ok((await post("chat/state", {}, second)).lists.includes("Empty"));
  const capture = {...note, id: randomUUID(), text:"Make a checklist for the demo: ring, charger, tripod.", capture_zone:"UTC"};
  await post("sync", {cursor:0, changes:[capture]});
  let linkedItems = [];
  for (let attempt = 0; attempt < 30 && !linkedItems.length; attempt++) {
    linkedItems = (await post("chat/state", {}, second)).items.filter(i => i.sourceNote === capture.id);
    if (!linkedItems.length) await new Promise(r => setTimeout(r, 100));
  }
  assert.deepEqual(linkedItems.map(i => i.title.toLowerCase()).sort(), ["charger","ring","tripod"]);
  assert.equal((await post("notes/actions", {id:capture.id})).items.length, 3);
  assert.deepEqual((await post("notes/actions", {id:capture.id}, other)).items, []);
  const titles = Array.from({length:42}, (_, i) => "Archive test " + i);
  await post("lists/create",{id:randomUUID(),name:"Past tasks",titles});
  const past = await search("Past tasks");
  for (const item of past) await post("chat/item",{id:item.id,done:true});
  assert.ok(!(await post("chat/state",{},second)).items.some(i => i.id === past[0].id));
  assert.ok((await search(past[0].title,second)).some(i=>i.id === past[0].id));
  await manage("Past tasks","rename","Completed tasks");
  assert.equal((await search("Completed tasks",second)).length,42);
});
