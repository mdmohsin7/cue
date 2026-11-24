// Pipe directly to the native test executable. These short-lived test credentials stay off disk.
import { session } from "./sessions.mjs";
const site = new URL(process.env.JOTRING_TEST_URL);
const first = await session(site);
process.stdout.write(JSON.stringify([first, await session(site, first.user), await session(site)]));
