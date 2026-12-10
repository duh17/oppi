/**
 * Pure Markdown and plain-text truncation/preview helpers for `rex-panes`:
 * byte/char word-boundary caps, whole-block Markdown cutting, first-sentence drawer previews,
 * and fenced code blocks.
 */

/**
 * Cuts `value` to at most `maxBytes` UTF-8 bytes on a Unicode code-point boundary, ending with
 * `"…"` when truncated.
 */
export function capBytes(value: string, maxBytes: number): string {
  if (Buffer.byteLength(value, "utf8") <= maxBytes) return value;
  const ellipsis = "…";
  const ellipsisBytes = Buffer.byteLength(ellipsis, "utf8");
  if (maxBytes <= ellipsisBytes) return maxBytes >= ellipsisBytes ? ellipsis : "";
  const limit = maxBytes - ellipsisBytes;
  let bytes = 0;
  let end = 0;
  for (const ch of value) {
    const size = Buffer.byteLength(ch, "utf8");
    if (bytes + size > limit) break;
    bytes += size;
    end += ch.length;
  }
  return `${value.slice(0, end).trimEnd()}${ellipsis}`;
}

/** Cuts plain text to at most `maxChars` Unicode code points at a word boundary, with `"…"`. */
export function capPlainChars(text: string, maxChars: number): string {
  const chars = [...text];
  if (chars.length <= maxChars) return text;
  if (maxChars <= 1) return maxChars === 1 ? "…" : "";
  const limit = maxChars - 1;
  let cut = chars.slice(0, limit).join("");
  const nextChar = chars[limit];
  if (nextChar && !/\s/.test(nextChar)) {
    const lastSpace = cut.search(/\s+\S*$/);
    if (lastSpace > 0 && [...cut.slice(0, lastSpace)].length >= Math.min(12, limit / 3)) {
      cut = cut.slice(0, lastSpace);
    }
  }
  return `${cut.trimEnd()}…`;
}

/** Strips common Markdown syntax to plain text for safe word-boundary truncation. */
export function stripMarkdownToPlainText(markdown: string): string {
  return markdown
    .replace(/\r\n/g, "\n")
    .replace(/[\p{Cc}\u2028\u2029]+/gu, (match) => (match.includes("\n") ? "\n" : " "))
    .replace(/^ {0,3}(?:`{3,}|~{3,})[^\n]*$/gm, " ")
    .replace(/!\[([^\]]*)\]\([^)]*\)/g, "$1")
    .replace(/\[([^\]]+)\]\([^)]*\)/g, "$1")
    .replace(/`+([^`]+)`+/g, "$1")
    .replace(/`+/g, "")
    .replace(/^ {0,3}#{1,6}\s+/gm, "")
    .replace(/^ {0,3}>\s?/gm, "")
    .replace(/(?:\*\*|~~)/g, "")
    .replace(/(^|[\s(])__(?=\S)|(?<=\S)__(?=$|[\s.,;:!?)])/g, "$1")
    .replace(/(^|[\s(])[*_](?=\S)|(?<=\S)[*_](?=$|[\s.,;:!?)])/g, "$1")
    .replace(/\s+/g, " ")
    .trim();
}

/** Cuts plain text to at most `maxBytes` UTF-8 bytes at a word boundary (or code-point boundary), with `"…"`. */
export function capPlainText(text: string, maxBytes: number): string {
  if (Buffer.byteLength(text, "utf8") <= maxBytes) return text;
  const ellipsis = "…";
  const ellipsisBytes = Buffer.byteLength(ellipsis, "utf8");
  if (maxBytes <= ellipsisBytes) return maxBytes >= ellipsisBytes ? ellipsis : "";
  const limit = maxBytes - ellipsisBytes;
  let bytes = 0;
  let end = 0;
  for (const ch of text) {
    const size = Buffer.byteLength(ch, "utf8");
    if (bytes + size > limit) break;
    bytes += size;
    end += ch.length;
  }
  let cut = text.slice(0, end);
  // If we landed mid-word, back up to the last whitespace boundary when that keeps meaningful text.
  const nextChar = text.slice(end, end + 1);
  if (nextChar && !/\s/.test(nextChar)) {
    const lastSpace = cut.search(/\s+\S*$/);
    if (
      lastSpace > 0 &&
      Buffer.byteLength(cut.slice(0, lastSpace), "utf8") >= Math.min(12, limit / 4)
    ) {
      cut = cut.slice(0, lastSpace);
    }
  }
  return `${cut.trimEnd()}${ellipsis}`;
}

/** Cuts a multi-line list (such as tool steps) on whole line boundaries within `maxBytes`. */
export function capLines(lines: readonly string[], maxBytes: number): string {
  const full = lines.join("\n");
  if (Buffer.byteLength(full, "utf8") <= maxBytes) return full;
  const suffix = "\n• …";
  const suffixBytes = Buffer.byteLength(suffix, "utf8");
  const kept: string[] = [];
  let bytes = 0;
  for (const line of lines) {
    const sep = kept.length > 0 ? 1 : 0;
    const lineBytes = Buffer.byteLength(line, "utf8");
    if (bytes + sep + lineBytes + suffixBytes > maxBytes) break;
    kept.push(line);
    bytes += sep + lineBytes;
  }
  if (kept.length > 0) return `${kept.join("\n")}${suffix}`;
  return capPlainText(lines[0] ?? "", maxBytes);
}

/** Splits Markdown into top-level blocks without splitting inside fenced code blocks. */
function splitMarkdownBlocks(markdown: string): string[] {
  const lines = markdown.replace(/\r\n/g, "\n").trim().split("\n");
  const blocks: string[] = [];
  let current: string[] = [];
  let fenceChar: string | undefined;
  let fenceLen = 0;

  const flush = (): void => {
    if (current.length > 0) {
      blocks.push(current.join("\n").trimEnd());
      current = [];
    }
  };

  for (const line of lines) {
    if (fenceChar !== undefined) {
      current.push(line);
      const closeMatch = /^ {0,3}(`{3,}|~{3,})\s*$/.exec(line);
      if (closeMatch?.[1]?.[0] === fenceChar && closeMatch[1].length >= fenceLen) {
        fenceChar = undefined;
        fenceLen = 0;
        flush();
      }
      continue;
    }

    if (line.trim() === "") {
      flush();
      continue;
    }

    const openMatch = /^ {0,3}(`{3,}|~{3,})/.exec(line);
    if (openMatch?.[1]) {
      flush();
      fenceChar = openMatch[1][0];
      fenceLen = openMatch[1].length;
      current.push(line);
      continue;
    }

    if (/^ {0,3}#{1,6}(?:\s|$)/.test(line)) {
      flush();
      blocks.push(line.trimEnd());
      continue;
    }

    current.push(line);
  }
  flush();
  return blocks;
}

function isHeadingBlock(block: string): boolean {
  return /^ {0,3}#{1,6}(?:\s|$)/.test(block);
}

function isFencedBlock(block: string): boolean {
  return /^ {0,3}(?:`{3,}|~{3,})/.test(block);
}

function hasUnclosedFence(text: string): boolean {
  let fenceChar: string | undefined;
  let fenceLen = 0;
  for (const line of text.replace(/\r\n/g, "\n").split("\n")) {
    if (fenceChar === undefined) {
      const open = /^ {0,3}(`{3,}|~{3,})/.exec(line);
      if (open?.[1]) {
        fenceChar = open[1][0];
        fenceLen = open[1].length;
      }
    } else {
      const close = /^ {0,3}(`{3,}|~{3,})\s*$/.exec(line);
      if (close?.[1]?.[0] === fenceChar && close[1].length >= fenceLen) {
        fenceChar = undefined;
        fenceLen = 0;
      }
    }
  }
  return fenceChar !== undefined;
}

/**
 * Cuts Markdown to at most `maxBytes` UTF-8 bytes only between whole top-level blocks, ending
 * with `"\n\n…"` when blocks are omitted (and never ending on a dangling heading). If even the
 * first block exceeds `maxBytes`, falls back to plain text cut at a word boundary with `"…"`.
 */
export function capMarkdownBlocks(markdown: string, maxBytes: number): string {
  const trimmed = markdown.replace(/\r\n/g, "\n").trim();
  if (!trimmed) return "";
  if (Buffer.byteLength(trimmed, "utf8") <= maxBytes) return trimmed;

  const blocks = splitMarkdownBlocks(trimmed);
  const first = blocks[0];
  if (!first) return "";

  const suffix = "\n\n…";
  const suffixBytes = Buffer.byteLength(suffix, "utf8");
  const kept: string[] = [];
  let usedBytes = 0;

  for (const block of blocks) {
    const sepBytes = kept.length > 0 ? 2 : 0;
    const blockBytes = Buffer.byteLength(block, "utf8");
    if (usedBytes + sepBytes + blockBytes + suffixBytes > maxBytes) break;
    kept.push(block);
    usedBytes += sepBytes + blockBytes;
  }

  // Drop trailing dangling headings whose body was cut.
  while (kept.length > 1 && isHeadingBlock(kept[kept.length - 1] ?? "")) {
    kept.pop();
  }

  // If only a heading fit and a body follows, keep the heading + word-capped plain body.
  if (kept.length === 1 && isHeadingBlock(first) && blocks[1] !== undefined) {
    const prefix = `${first}\n\n`;
    const remaining = maxBytes - Buffer.byteLength(prefix, "utf8");
    if (remaining >= 40) {
      const plainBody = stripMarkdownToPlainText(blocks[1]);
      if (plainBody) return `${prefix}${capPlainText(plainBody, remaining)}`;
    }
    return capPlainText(stripMarkdownToPlainText(blocks.join("\n\n")), maxBytes);
  }

  if (kept.length > 0) {
    return `${kept.join("\n\n")}${suffix}`;
  }

  return capPlainText(stripMarkdownToPlainText(first), maxBytes);
}

/**
 * Extracts the first sentence of a Markdown block without breaking inside inline code, links,
 * or emphasis spans. Reports whether non-whitespace text remains after the sentence.
 */
function extractFirstSentence(block: string): { sentence: string; hasMore: boolean } {
  let codeTicks = 0;
  let bracketDepth = 0;
  let inLinkUrl = false;
  let linkParenDepth = 0;
  let boldStars = false;
  let boldUnders = false;
  let italicStar = false;
  let italicUnder = false;

  const isBalanced = (): boolean =>
    codeTicks === 0 &&
    bracketDepth === 0 &&
    !inLinkUrl &&
    !boldStars &&
    !boldUnders &&
    !italicStar &&
    !italicUnder;

  for (let i = 0; i < block.length; i += 1) {
    const ch = block[i] ?? "";

    // Inline code spans (`...`).
    if (ch === "`") {
      let run = 1;
      while (block[i + run] === "`") run += 1;
      if (codeTicks === 0) codeTicks = run;
      else if (codeTicks === run) codeTicks = 0;
      i += run - 1;
      continue;
    }
    if (codeTicks > 0) continue;

    // Link URLs `(...)` immediately after `]`.
    if (inLinkUrl) {
      if (ch === "(") linkParenDepth += 1;
      else if (ch === ")") {
        linkParenDepth -= 1;
        if (linkParenDepth <= 0) inLinkUrl = false;
      }
      continue;
    }

    if (ch === "[") {
      bracketDepth += 1;
      continue;
    }
    if (ch === "]" && bracketDepth > 0) {
      bracketDepth -= 1;
      if (bracketDepth === 0 && block[i + 1] === "(") {
        inLinkUrl = true;
        linkParenDepth = 1;
        i += 1;
      }
      continue;
    }
    if (bracketDepth > 0) continue;

    // Emphasis markers (`**`, `__`, `*`, `_`).
    if (ch === "*" && block[i + 1] === "*") {
      boldStars = !boldStars;
      i += 1;
      continue;
    }
    if (ch === "_" && block[i + 1] === "_") {
      const prev = block[i - 1] ?? "";
      const next = block[i + 2] ?? "";
      if (!boldUnders && (i === 0 || /[\s(]/.test(prev)) && /\S/.test(next)) {
        boldUnders = true;
        i += 1;
        continue;
      }
      if (boldUnders && /\S/.test(prev) && (next === "" || /[\s.,;:!?)]/.test(next))) {
        boldUnders = false;
        i += 1;
        continue;
      }
    }
    if (ch === "*") {
      italicStar = !italicStar;
      continue;
    }
    if (ch === "_") {
      const prev = block[i - 1] ?? "";
      const next = block[i + 1] ?? "";
      if (!italicUnder && (i === 0 || /[\s(]/.test(prev)) && /\S/.test(next)) {
        italicUnder = true;
        continue;
      }
      if (italicUnder && /\S/.test(prev) && (next === "" || /[\s.,;:!?)]/.test(next))) {
        italicUnder = false;
        continue;
      }
    }

    if (!isBalanced()) continue;

    // CJK sentence-ending punctuation.
    if (ch === "。" || ch === "！" || ch === "？") {
      let end = i + 1;
      while (end < block.length && /[”」』）)]/.test(block[end] ?? "")) end += 1;
      return {
        sentence: block.slice(0, end).trimEnd(),
        hasMore: block.slice(end).trim().length > 0,
      };
    }

    // Latin sentence-ending punctuation followed by whitespace or end-of-block.
    if (ch === "." || ch === "!" || ch === "?") {
      if (ch === "." && (block[i + 1] === "." || block[i - 1] === ".")) continue;
      let end = i + 1;
      while (end < block.length && /["')\]”’]/.test(block[end] ?? "")) end += 1;
      const after = block[end];
      if (after !== undefined && !/\s/.test(after)) continue;
      if (ch === "." && /(?:^|\s)(?:e\.g|i\.e)\.$/i.test(block.slice(0, i + 1))) continue;
      return {
        sentence: block.slice(0, end).trimEnd(),
        hasMore: block.slice(end).trim().length > 0,
      };
    }
  }

  return { sentence: block.trimEnd(), hasMore: false };
}

function appendPreviewEllipsis(text: string): string {
  const trimmed = text.trimEnd();
  if (trimmed.endsWith("…")) return trimmed;
  return /[。！？]$/u.test(trimmed) ? `${trimmed}…` : `${trimmed} …`;
}

/**
 * Previews the answer's first sentence (or heading + first sentence if it starts with a heading),
 * staying within `maxBytes` (default 160 B), Markdown-safe, and ending with `"…"` whenever
 * content is omitted. If the first sentence exceeds `maxBytes`, falls back to plain text cut at
 * a word boundary with `"…"`.
 */
export function markdownPreview(answer: string, maxBytes: number): string {
  const blocks = splitMarkdownBlocks(answer);
  const first = blocks[0];
  if (!first) return "";

  if (isHeadingBlock(first) && blocks[1] !== undefined) {
    const body = blocks[1];
    if (isFencedBlock(body)) {
      return capPlainText(stripMarkdownToPlainText(`${first} ${body}`), maxBytes);
    }
    const { sentence, hasMore } = extractFirstSentence(body);
    const truncated = hasMore || blocks.length > 2;
    const candidateBody = truncated ? appendPreviewEllipsis(sentence) : sentence;
    const combined = `${first}\n\n${candidateBody}`;
    if (Buffer.byteLength(combined, "utf8") <= maxBytes) return combined;
    const prefix = `${first}\n\n`;
    const remaining = maxBytes - Buffer.byteLength(prefix, "utf8");
    if (remaining >= 40) {
      const plainBody = stripMarkdownToPlainText(sentence);
      return plainBody ? `${prefix}${capPlainText(plainBody, remaining)}` : first;
    }
    return capPlainText(stripMarkdownToPlainText(`${first} ${sentence}`), maxBytes);
  }

  if (isFencedBlock(first)) {
    if (blocks.length === 1 && Buffer.byteLength(first, "utf8") <= maxBytes) return first;
    const plain = stripMarkdownToPlainText(first);
    if (!plain) return "…";
    return blocks.length > 1 && Buffer.byteLength(plain, "utf8") <= maxBytes
      ? capPlainText(appendPreviewEllipsis(plain), maxBytes)
      : capPlainText(plain, maxBytes);
  }

  const { sentence, hasMore } = extractFirstSentence(first);
  const truncated = hasMore || blocks.length > 1;
  const candidate = truncated ? appendPreviewEllipsis(sentence) : sentence;
  if (Buffer.byteLength(candidate, "utf8") <= maxBytes) return candidate;
  return capPlainText(stripMarkdownToPlainText(sentence), maxBytes);
}

/** Previews a launch brief to at most `maxLines` lines and `maxBytes` UTF-8 bytes, Markdown-safe. */
export function briefPreview(brief: string, maxBytes: number, maxLines: number): string {
  const lines = brief.replace(/\r\n/g, "\n").trim().split("\n");
  const clipped = lines.slice(0, maxLines).join("\n").trim();
  const truncatedLines = lines.length > maxLines;
  if (
    !truncatedLines &&
    !hasUnclosedFence(clipped) &&
    Buffer.byteLength(clipped, "utf8") <= maxBytes
  ) {
    return clipped;
  }
  const plain = stripMarkdownToPlainText(clipped) || stripMarkdownToPlainText(brief);
  if (!plain) return "";
  if (truncatedLines) {
    const withEllipsis = appendPreviewEllipsis(plain);
    if (Buffer.byteLength(withEllipsis, "utf8") <= maxBytes) return withEllipsis;
  }
  return capPlainText(plain, maxBytes);
}

/** Wraps `code` in a Markdown fenced code block whose fence never collides with `code`. */
export function fencedCodeBlock(code: string, lang = "bash"): string {
  let fence = "```";
  while (code.includes(fence)) fence += "`";
  return `${fence}${lang}\n${code}\n${fence}`;
}
