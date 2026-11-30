// Speech recognizers often put a comma where a written checklist would have a colon.
// Handle only a complete, explicit command with a short name and enumerated items.
// Other phrasing (including compound sentences and reminders) goes to inference.
export function spokenChecklist(text: string) {
  const command = /^(?:(?:could|can|would) you )?(?:please )?(?:make|create|start) (?:a new |a |my |the )?checklist(?: for (?:the |my )?([\p{L}\p{N} -]+?))?\s*[:,]\s*(.+?)[.!?]?$/iu.exec(text.trim());
  if (!command) return null;
  const name = command[1]?.trim() ?? "Checklist";
  const body = command[2].trim();
  if (name.length > 80 || name.split(/\s+/).length > 6 || /[.!?:"“”;]/u.test(body) ||
      /\b(?:if|unless|maybe|actually|instead|except|or|but|then|don't|don’t|do not|remind|reminder|cancel)\b/i.test(text)) return null;
  const parts = body.split(/\s*,\s*/);
  const titles = parts.map((part, index) =>
    index === parts.length - 1 ? part.replace(/^and\s+/i, "") : part);
  // A conjunction inside an item needs semantic interpretation ("mac and cheese").
  if (titles.some(title => /\band\b/i.test(title))) return null;
  if (titles.length < 2 || titles.length > 16 || titles.some(title =>
    !/^[\p{L}\p{N}][\p{L}\p{N} '&’/-]*$/u.test(title) || title.trim().split(/\s+/).length > 6)) return null;
  const list = name[0].toLocaleUpperCase() + name.slice(1);
  if (/^reminders?$/i.test(list)) return null;
  return titles.map(title => ({ action: "add" as const, list, title: title[0].toLocaleUpperCase() + title.slice(1), due_local: null }));
}

// This guard can request clarification, never authorize a write.
export function explicitCaptureRequest(text: string): "list" | "reminder" | undefined {
  const command = text.trim().replace(/^(?:(?:can|could|would) you\s+)?(?:please\s+)?/i, "");
  if (/\b(?:if|unless|pretend|hypothetically|don't|don’t|do not|never mind|actually cancel)\b/i.test(command)) return;
  if (/^(?:remind me\b|(?:set|create|schedule) (?:me )?(?:a |an? new )?reminder\b)/i.test(command)) return "reminder";
  if (/^(?:make|create|start)\s+(?:(?:a|my|the|new|me)\s+){0,3}(?:[\p{L}-]+ ){0,3}(?:checklist|list)\b/iu.test(command) ||
      /^add .+ to (?:my |the |a )?(?:[\p{L}-]+ ){0,3}(?:list|checklist)\b/iu.test(command)) return "list";
}
