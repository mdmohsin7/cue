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
  const remove = {...edit, previousTitle:edit.change.title, previousList:edit.change.list, change:null};
  await post("items/change", remove);
  await post("items/change", remove, second);
  assert.deepEqual((await post("notes/actions", {id:note.id})).items.map(i => i.id), [reminder.id]);
  assert.deepEqual((await post("notes/actions", {id:note.id}, other)).items, []);
  await post("notes/reminder", {id:note.id, item:reminder.id, due:later.due_at, title:later.title});
  assert.deepEqual((await post("notes/actions", {id:note.id})).items, []);
  assert.ok((await post("chat/state", {}, second)).lists.includes("Empty"));
});
