// Only the deployment operator selects releases. Storage IDs are never taken from a client.
type Release = { version: string; sha256: string; storageId: string };
const version = /^(?:0|[1-9]\d{0,2})\.(?:0|[1-9]\d{0,2})$/;
export function validRingVersion(value: string): boolean {
  return version.test(value) && value.split(".").every(n => Number(n) <= 255);
}
export function ringRelease(catalog: string | undefined, hardware: string): Release | null {
  if (!validRingVersion(hardware)) throw Error("Invalid hardware");
  const entries = JSON.parse(catalog ?? "{}");
  if (!entries || typeof entries !== "object" || Array.isArray(entries)) throw Error("Invalid catalog");
  if (!Object.hasOwn(entries, hardware)) return null;
  const r = entries[hardware];
  if (!r || typeof r.version !== "string" || !validRingVersion(r.version) ||
      typeof r.sha256 !== "string" || !/^[a-f0-9]{64}$/.test(r.sha256) ||
      typeof r.storageId !== "string" || !r.storageId.length) throw Error("Invalid release");
  return { version: r.version, sha256: r.sha256, storageId: r.storageId };
}
