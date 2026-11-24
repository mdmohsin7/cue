import { encode, similarity } from "./encoder";

const stopwords = new Set(
  "a an am and are as at be by did do does for from had has have i in is it me my of on or our please recall show tell that the there these this to us was we what when where which who with you your about again can could find give how need remember saved say send should something were would that’s that's discussed discussing talk talked said note notes".split(" "),
);
export function terms(text: string) {
  return [...new Set(text.toLowerCase().match(/[\p{L}\p{N}_-]+/gu) ?? [])]
    .filter(word => !stopwords.has(word));
}

function passages(text: string) {
  // Preserve punctuation and offsets so every excerpt is verbatim. Newlines
  // also separate checklist entries that have no terminal punctuation.
  const sentences = Array.from(text.matchAll(/[^\n]+?(?:[.!?]+(?=\s|$)|(?=\n|$))/gu),
    match => ({ text: match[0].trim(), start: match.index! + match[0].length - match[0].trimStart().length }))
    .filter(part => part.text.length);
  return sentences.flatMap(sentence => {
    const pieces = [];
    let offset = 0;
    while (sentence.text.length - offset > 750) {
      let end = sentence.text.lastIndexOf(" ", offset + 750);
      if (end <= offset) end = offset + 750;
      pieces.push({ text: sentence.text.slice(offset, end), start: sentence.start + offset });
      offset = end;
      while (sentence.text[offset] === " ") offset++;
    }
    if (offset < sentence.text.length) pieces.push({ text: sentence.text.slice(offset), start: sentence.start + offset });
    return pieces;
  });
}

export function excerpt(text: string, queryTerms: string[], queryVector: number[]) {
  const parts = passages(text);
  if (!parts.length) return { answer: "", context: "", score: 0 };
  let best = 0, score = -Infinity;
  for (let i = 0; i < parts.length; i++) {
    const part = parts[i].text;
    const words = new Set(terms(part));
    const overlap = queryTerms.filter(term => words.has(term)).length / Math.max(queryTerms.length, 1);
    const relevance = overlap + similarity(queryVector, encode(part.slice(0, 4000)));
    if (relevance > score) { best = i; score = relevance; }
  }
  // Keep corrections and dependent follow-ups together with the statement.
  let first = best, last = best;
  const dependent = /^(?:actually|instead|correction|update\b|it(?:'s| is| was| will)|they\b|this (?:is|was)|moved to|changed to|now (?:at|in|on))\b/i;
  if (first > 0 && dependent.test(parts[first].text)) first--;
  if (last + 1 < parts.length && dependent.test(parts[last + 1].text)) last++;
  const answer = text.slice(parts[first].start, parts[last].start + parts[last].text.length).slice(0, 4000);
  const start = Math.max(0, parts[first].start - Math.floor((4000 - answer.length) / 2));
  return { answer, context: text.slice(start, start + 4000), score };
}
