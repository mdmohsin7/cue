// Distilled English WordPiece vectors. Keep the model in the action bundle so
// indexing a private notebook never needs a network request to a model host.
import data from "./potion.json";

export const builtinModel = "jotring-potion-2m-int8-v1";
const width = 64;
const vocab = new Map(data.vocab.map((word, id) => [word, id]));
let table: { weights: Int8Array; scales: DataView } | undefined;
function bytes(base64: string) {
  return Uint8Array.from(atob(base64), char => char.charCodeAt(0));
}
export function encode(text: string): number[] {
  table ??= { weights: new Int8Array(bytes(data.weights).buffer), scales: new DataView(bytes(data.scales).buffer) };
  const vector = Array<number>(width).fill(0);
  const cleaned = text.toLowerCase().normalize("NFD").replace(/\p{M}/gu, "");
  for (const match of cleaned.matchAll(/[\p{L}\p{N}]+|[^\s\p{C}]/gu)) {
    const word = match[0];
    if (word.length > 100) continue;
    const pieces: number[] = [];
    for (let start = 0; start < word.length;) {
      let end = word.length;
      let id: number | undefined;
      while (end > start) {
        id = vocab.get((start ? "##" : "") + word.slice(start, end));
        if (id !== undefined) break;
        end--;
      }
      if (id === undefined) { pieces.length = 0; break; }
      pieces.push(id);
      start = end;
    }
    for (const id of pieces) {
      const scale = table.scales.getFloat32(id * 4, true);
      for (let i = 0; i < width; i++) vector[i] += table.weights[id * width + i] * scale;
    }
  }
  const norm = Math.hypot(...vector);
  return norm ? vector.map(x => x / norm) : vector;
}
export function similarity(a: number[], b: number[]) {
  return a.reduce((sum, x, i) => sum + x * b[i], 0);
}
