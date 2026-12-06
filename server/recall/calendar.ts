const formats = new Map<string, Intl.DateTimeFormat>();
export function formatter(zone: string) {
  let value = formats.get(zone);
  if (!value) {
    value = new Intl.DateTimeFormat("en-GB", {
      timeZone: zone,
      year: "numeric",
      month: "2-digit",
      day: "2-digit",
      hour: "2-digit",
      minute: "2-digit",
      hourCycle: "h23",
    });
    if (formats.size >= 64) formats.clear();
    formats.set(zone, value);
  }
  return value;
}
export function localTime(ms: number, zone: string) {
  const parts = Object.fromEntries(
    formatter(zone)
      .formatToParts(ms)
      .map((p) => [p.type, p.value]),
  );
  return (
    parts.year +
    "-" +
    parts.month +
    "-" +
    parts.day +
    "T" +
    parts.hour +
    ":" +
    parts.minute
  );
}
// Round-trip the provider's civil time in the user's zone. A clock-change gap
// or overlap has no unique instant and should prompt a clarification.
export function instant(local: string, zone: string) {
  if (!/^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}$/.test(local)) return null;
  const base = Date.parse(local + "Z");
  if (!Number.isFinite(base)) return null;
  const found = new Set<number>();
  for (const shift of [-86400000, 0, 86400000]) {
    const sample = base + shift;
    const utc = base - (Date.parse(localTime(sample, zone) + "Z") - sample);
    if (localTime(utc, zone) === local) found.add(utc);
  }
  return found.size === 1 ? [...found][0] : null;
}
export type Window =
  "recent" | "today" | "yesterday" | "week" | "month" | "none";
export function noteWindow(kind: Window, zone: string, now: number) {
  const today = Date.parse(localTime(now, zone).slice(0, 10) + "T00:00Z");
  const day = 86400000;
  const startOfDate = (n: number) => dayBoundary(n, zone);
  if (kind === "yesterday")
    return { start: startOfDate(today - day), end: startOfDate(today) };
  if (kind === "today") return { start: startOfDate(today), end: now + 1 };
  const weekday = (new Date(today).getUTCDay() + 6) % 7;
  if (kind === "week")
    return { start: startOfDate(today - weekday * day), end: now + 1 };
  if (kind === "month")
    return {
      start: startOfDate(today - (new Date(today).getUTCDate() - 1) * day),
      end: now + 1,
    };
  return { start: 0, end: now + 1 };
}
export function dayBoundary(n: number, zone: string) {
  const day = 86400000;
  const date = new Date(n).toISOString().slice(0, 10);
  let lo = n - day,
    hi = n + day;
  while (hi - lo > 1) {
    const mid = Math.floor((lo + hi) / 2);
    if (localTime(mid, zone).slice(0, 10) >= date) hi = mid;
    else lo = mid;
  }
  return hi;
}

export function calendarPlan(raw: unknown, zone: string) {
  if (!raw || typeof raw !== "object") return null;
  const e = raw as Record<string, unknown>;
  if (typeof e.title !== "string" || !e.title.trim() || e.title.length > 240 ||
      typeof e.start_local !== "string" || typeof e.all_day !== "boolean" ||
      (e.end_local != null && typeof e.end_local !== "string") ||
      (e.location != null && (typeof e.location !== "string" || e.location.length > 500))) return null;
  // Android all-day calendar rows use UTC midnights. iOS reconstructs these
  // civil dates in the event zone, including days crossing a DST boundary.
  const parse = (s: string) => e.all_day ? instant(s + "T00:00", "UTC") : instant(s, zone);
  const start = parse(e.start_local);
  if (start === null) return null;
  const end = typeof e.end_local === "string" ? parse(e.end_local) : start + (e.all_day ? 86400000 : 3600000);
  if (end === null || end <= start) return null;
  return { title: e.title.trim(), start, end, all_day: e.all_day, zone,
    ...(typeof e.location === "string" && e.location.trim() && {location: e.location.trim()}) };
}
