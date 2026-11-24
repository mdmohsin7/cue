// Install the application and its internal test fixture on a dedicated local deployment.
import { cpSync, mkdtempSync, readFileSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { parseEnv } from "node:util";
import { execFileSync } from "node:child_process";

const root = fileURLToPath(new URL("../", import.meta.url));
const config = parseEnv(readFileSync(process.env.JOTRING_TEST_ENV || ".env.self-host", "utf8"));
const url = new URL(config.CONVEX_SELF_HOSTED_URL);
const key = config.CONVEX_SELF_HOSTED_ADMIN_KEY;
if (!["127.0.0.1", "localhost", "[::1]"].includes(url.hostname) || !key || /\s/.test(key))
  throw Error("Provide the admin env file for a disposable loopback deployment");
const dir = mkdtempSync(join(tmpdir(), "jotring-tests-"));
try {
  for (const item of ["convex", "recall", "package.json"])
    cpSync(join(root, item), join(dir, item), { recursive: true });
  cpSync(join(root, "tests/sessionFixture.ts"), join(dir, "convex/sessionFixture.ts"));
  symlinkSync(join(root, "node_modules"), join(dir, "node_modules"), "dir");
  const envFile = join(dir, ".env.self-host");
  writeFileSync(envFile, `CONVEX_SELF_HOSTED_URL=${url.origin}\nCONVEX_SELF_HOSTED_ADMIN_KEY=${key}\n`, { mode: 0o600 });
  execFileSync(join(root, "node_modules/.bin/convex"), ["dev", "--once", "--env-file", envFile], { cwd: dir, stdio: "inherit" });
} finally {
  rmSync(dir, { recursive: true, force: true });
}
