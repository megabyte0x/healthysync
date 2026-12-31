import type { ReactNode } from "react";
import { assert } from "@/lib/assert";

// Colors JSON keys, strings, and numbers in a sample. Text between tokens stays plain. Each span is
// keyed by its offset in the source, which is unique and stable across renders.
export function CodeSample({ source }: { source: string }) {
  const parts: ReactNode[] = highlightPieces(source).map((piece) =>
    piece.kind === null
      ? piece.text
      : <span className={`tok-${piece.kind}`} key={piece.offset}>{piece.text}</span>
  );
  return <code>{parts}</code>;
}

type HighlightPiece = { text: string; kind: "key" | "str" | "num" | null; offset: number };

// The samples are ours, so their highlighted pieces have a fixed upper bound well above the
// current count. Raising a sample past it is a programmer error that fails the build.
const highlightPieceCountMax = 512;

function highlightPieces(source: string): HighlightPiece[] {
  assert(source.length > 0, "the highlighted source must not be empty");

  const pieces: HighlightPiece[] = [];
  const token = /("[^"]*")(\s*:)?|\b\d+(?:\.\d+)?\b/g;
  let last = 0;
  for (const match of source.matchAll(token)) {
    assert(pieces.length + 3 <= highlightPieceCountMax, "the highlighted source is too long");
    pieces.push({ text: source.slice(last, match.index), kind: null, offset: last });
    pieces.push({
      text: match[1] ?? match[0], kind: highlightKind(match), offset: match.index
    });
    if (match[2]) {
      pieces.push({ text: match[2], kind: null, offset: match.index + match[1].length });
    }
    last = match.index + match[0].length;
  }
  pieces.push({ text: source.slice(last), kind: null, offset: last });

  assert(pieces.map((piece) => piece.text).join("") === source, "pieces must cover the source");
  return pieces;
}

function highlightKind(match: RegExpMatchArray): "key" | "str" | "num" {
  if (!match[1]) return "num";
  return match[2] ? "key" : "str";
}
