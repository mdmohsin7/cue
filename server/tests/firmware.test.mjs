import test from "node:test";
import assert from "node:assert/strict";
import { ringRelease, validRingVersion } from "../convex/lib/firmware.ts";

test("an empty catalog and other hardware expose no image", () => {
  assert.equal(ringRelease(undefined, "11.0"), null);
  assert.equal(ringRelease('{"10.1":{}}', "11.0"), null);
  assert.equal(validRingVersion("__proto__"), false);
});
test("an operator selects one immutable package per hardware revision", () => {
  const release = { storageId: "fixture", version: "3.87", sha256: "a".repeat(64) };
  assert.deepEqual(ringRelease(JSON.stringify({ "11.0": release }), "11.0"), release);
  for (const changes of [{ version: "3.256" }, { sha256: "" }, { storageId: "" }]) {
    assert.throws(() => ringRelease(JSON.stringify({ "11.0": { ...release, ...changes } }), "11.0"));
  }
});
