import assert from "node:assert/strict";
import test from "node:test";
import { spokenChecklist } from "../convex/lib/checklist.ts";

test("handles the XR transcript, including its spoken list separator", () => {
  const expected = ["Ring", "Charger", "Tripod"].map(title => ({ action: "add", list: "Demo", title, due_local: null }));
  for (const text of ["Make a checklist for the demo, ring, charger and tripod.",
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
