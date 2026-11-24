import { session } from "./sessions.mjs";
import assert from "node:assert/strict";
import { createHash, randomBytes } from "node:crypto";
import test from "node:test";

// Run against the disposable deployment with fixture Google credentials.
// Provider redirects are inspected locally. The test never contacts Google.
const site = new URL(process.env.JOTRING_TEST_SITE || "http://127.0.0.1:3211");
if (!["localhost", "127.0.0.1", "[::1]"].includes(site.hostname))
  throw Error("Use a loopback deployment.");
const random = () => randomBytes(32).toString("base64url");
const digest = (s) => createHash("sha256").update(s).digest("base64url");
const post = (path, payload, additional = {}) =>
  fetch(new URL(path, site), {
    method: "POST",
    redirect: "manual",
    headers: {
      Origin: site.origin,
      "Content-Type": "application/json",
      ...additional,
    },
    body: JSON.stringify(payload),
  });

test("browser OAuth opens Google and binds a short-lived native grant to the initiating app", async () => {
  const state = random(),
    verifier = random(),
    challenge = digest(verifier);
  const start = await fetch(
    new URL(
      "/v1/login/google?" + new URLSearchParams({ state, challenge }),
      site,
    ),
    { redirect: "manual" },
  );
  assert.equal(start.status, 302);
  const location = new URL(start.headers.get("location"));
  assert.equal(location.origin, "https://accounts.google.com");
  assert.equal(
    location.searchParams.get("redirect_uri"),
    new URL("/api/auth/callback/google", site).href,
  );
  assert.ok(location.searchParams.get("state"));
  const flow = start.headers
    .getSetCookie()
    .find((c) => c.startsWith("jotring-login="));
  assert.ok(flow?.includes("HttpOnly"));
  const { cookie: sessionCookies } = await session(site);
  const finish = random();
  const callback = new URL(
    "/v1/login/complete?" + new URLSearchParams({ state, challenge, finish }),
    site,
  );
  const complete = (cookie) =>
    fetch(callback, { redirect: "manual", headers: { cookie } });
  // The authentic browser handoff requires the nonce returned after Google approval.
  assert.equal(
    (await complete(sessionCookies + "; " + flow.split(";")[0])).status,
    401,
  );
  // Model the browser returning from a successful provider callback with its authorized session.
  const completed = await complete(
    sessionCookies +
      "; jotring-login=" +
      digest(state + "." + challenge + "." + finish),
  );
  assert.equal(completed.status, 302);
  const result = new URL(completed.headers.get("location"));
  assert.equal(result.origin, "null");
  assert.equal(result.protocol, "jotringauth:");
  assert.equal(result.searchParams.get("state"), state);
  const code = result.searchParams.get("code");
  assert.equal(
    (await post("/v1/login/exchange", { code, verifier: random() })).status,
    401,
  );
  const accepted = await post("/v1/login/exchange", { code, verifier });
  assert.equal(accepted.status, 200);
  const signed = accepted.headers.get("set-auth-token");
  assert.ok(signed);
  assert.equal(
    (
      await post(
        "/v1/sync",
        { cursor: 0, changes: [] },
        { Authorization: "Bearer " + signed },
      )
    ).status,
    200,
  );
  assert.equal(
    (await post("/v1/login/exchange", { code, verifier })).status,
    401,
  );
  assert.equal(
    (
      await post(
        "/api/auth/sign-out",
        {},
        { Authorization: "Bearer " + signed },
      )
    ).status,
    200,
  );
});
