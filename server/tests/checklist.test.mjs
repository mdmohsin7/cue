import assert from "node:assert/strict";
import test from "node:test";
import { explicitCaptureRequest, spokenChecklist } from "../convex/lib/checklist.ts";

test("handles unambiguous comma-separated speech", () => {
  const expected = ["Ring", "Charger", "Tripod"].map(title => ({ action: "add", list: "Demo", title, due_local: null }));
  for (const text of ["Make a checklist for the demo, ring, charger, tripod.",
    "Could you make a checklist for my demo: ring, charger, and tripod?"]) {
    assert.deepEqual(spokenChecklist(text), expected);
  }
});

test("leaves observations, mixed instructions, and ambiguous requests for the model", () => {
  for (const text of ["I packed a ring, charger and tripod.", "He said make a checklist for the demo, ring and charger.",
    "Make a checklist for the demo, ring, charger, then remind me at five.", "Make a checklist for the demo, ring or tripod.",
    "Make a checklist for the demo, ring and tripod. Actually don't.", "Make a checklist for the demo,",
    "Make a checklist for the demo, ring,,tripod.", "Make a checklist for Reminders, milk and bread."]) {
    assert.equal(spokenChecklist(text), null, text);
  }
});

test("a conjunction inside a label goes to semantic analysis", () => {
  for (const text of ["Make a checklist for lunch: apples, mac and cheese.",
    "Make a checklist for lunch: mac and cheese, apples.", "Make a checklist: fish and chips.",
    "Make a checklist for the demo, ring, charger and tripod."]) {
    assert.equal(spokenChecklist(text), null);
    assert.equal(explicitCaptureRequest(text), "list");
  }
  assert.equal(explicitCaptureRequest("Can you please remind me to bring lunch?"), "reminder");
  assert.equal(explicitCaptureRequest("She said, make a checklist for lunch"), undefined);
  assert.equal(explicitCaptureRequest("Could you make a list if we go?"), undefined);
});
