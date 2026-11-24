import { readFileSync } from "node:fs";
import { parseEnv } from "node:util";
import { ConvexHttpClient } from "convex/browser";
import { makeFunctionReference } from "convex/server";

export async function session(site, existingUser) {
  const settings = parseEnv(readFileSync(process.env.JOTRING_TEST_ENV || ".env.self-host", "utf8"));
  const adminURL = new URL(settings.CONVEX_SELF_HOSTED_URL);
  if (![site, adminURL].every(url => ["localhost", "127.0.0.1", "[::1]"].includes(url.hostname)))
    throw Error("Test sessions require a disposable loopback deployment");
  const client = new ConvexHttpClient(adminURL.origin);
  client.setAdminAuth(settings.CONVEX_SELF_HOSTED_ADMIN_KEY);
  const result = await client.action(makeFunctionReference("sessionFixture:issue"), existingUser ? { existingUser } : {});
  if (new URL(result.server).origin !== site.origin) throw Error("The test site and deployment do not match");
  return result;
}
