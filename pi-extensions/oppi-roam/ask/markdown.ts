// An agent's Markdown, written anew from what it says: every piece is one we know, all other text is escaped. So what is
// left out (pictures, embeds, files drawn in place, HTML, links to parts of the app) can't come back by a way of writing
// it that one of the two screens reads otherwise. Shared by Roam's page and the app, each with its own copy of Marked.
//
// Bold and the like are written as tags, which both draw. Roam 1.11.0's page shows `**bold**` with its asterisks unless
// Chinese, Japanese or Korean is near (marked-cjk-friendly 0.1.4 under Elanor 0.3.0).

import type { MarkedExtension, Token, Tokens } from "marked";
import { unseenIn } from "../inbox/seen.ts";

/** How a context is read: a link's definition is text like any other, or it would vanish, and `[//]: # (words)` with it. */
export const READING: MarkedExtension = { gfm: true, tokenizer: { def: () => undefined } };

type Options = {
  /** Whether a link to a file in the session's folder leads somewhere here. */
  readonly files: boolean;
};

const ENTITIES: Readonly<Record<string, string>> = { amp: "&", lt: "<", gt: ">", quot: '"', apos: "'", nbsp: "\u00a0" };
/** Character references as the characters they stand for; one that stands for nothing visible stays as written. */
const decoded = (text: string) =>
  text.replace(/&(?:#(\d{1,7})|#x([0-9a-f]{1,6})|(amp|lt|gt|quot|apos|nbsp));/gi, (whole, decimal?: string, hex?: string, name?: string) => {
    if (name) return ENTITIES[name.toLowerCase()] ?? whole;
    const code = decimal ? Number(decimal) : Number.parseInt(hex!, 16);
    const character = code > 0x1f && code <= 0x10ffff && !(code >= 0xd800 && code <= 0xdfff) ? String.fromCodePoint(code) : undefined;
    return character === undefined || unseenIn(`a${character}`) !== undefined ? whole : character;
  });

/** What could start something: anywhere, before `//` or `::`, after `www`, or first in a line. */
const MARKS = /[\\`*_[\]<>&~$|@]|:(?=[/:])|(?<=\bwww)\.|(?<=^[^\S\n]*)[#+=-]|(?<=^[^\S\n]*\d{1,9})[.)]/gim;
/**
 * `text` as it is, where Markdown is read. By character references, not backslashes: Roam's page reads `\(` and `\[` as
 * a formula. The app finds `[[file]]` in the text it has decoded, so two brackets are set apart.
 */
export const plain = (text: string): string => text.replace(/\[(?=\[)/g, "[ ").replace(MARKS, (mark) => `&#${mark.charCodeAt(0)};`);

/** Text of several lines where Markdown is read, each line and its indent as they are. */
export const asWritten = (text: string): string =>
  plain(text)
    .replace(/^[ \t]+/gm, (indent) => "\u00a0".repeat(indent.length))
    .replace(/(?<=\S)\n(?=\S)/g, "  \n");

const SIMPLE_TAG = /^<(?:\/?(?:b|strong|i|em|s|del|strike|u|sub|sup|kbd|mark)|br\s*\/?)>$/i;
const DRAWN_FENCES = new Set(["vega-lite", "vega", "geojson", "topojson"]);

/** What an address leads to: a website, a file in the session's folder, or nothing we follow. */
function follow(href: string, { files }: Options): { readonly to: string; readonly host?: string } | undefined {
  if (/^https:\/\//i.test(href)) {
    if (!URL.canParse(href)) return undefined;
    const { href: whole, host, username, password } = new URL(href);
    return username || password ? undefined : { to: whole.replace(/[()<>\\]/g, (mark) => `%${mark.charCodeAt(0).toString(16)}`), host };
  }
  const [path = ""] = href.split(/[?#]/, 1);
  const steps = path.replace(/^\.\//, "").split("/");
  if (!files || /[:\\]/.test(href) || steps.some((step) => step === "" || step === "." || step === "..")) return undefined;
  return { to: steps.map((step) => encodeURIComponent(safelyDecoded(step))).join("/").replace(/[()]/g, (mark) => `%${mark.charCodeAt(0).toString(16)}`) };
}
/** The host of an address as it is written. */
const hostIn = (href: string) => /^https:\/\/([^/?#\\]*)/i.exec(href)?.[1]?.toLowerCase();
function safelyDecoded(step: string): string {
  try {
    return decodeURIComponent(step);
  } catch {
    return step;
  }
}

const wordsOf = (tokens: readonly Token[]): string => tokens.map((token) => ("tokens" in token && token.tokens ? wordsOf(token.tokens) : "text" in token ? String(token.text) : "")).join("");

function inline(tokens: readonly Token[], options: Options): string {
  let out = "";
  // Neighbouring texts are one to a reader, so they are escaped as one.
  let text = "";
  const add = (words: string) => {
    out += plain(text) + words;
    text = "";
  };
  const link = (label: string, words: string, href: string, title?: string | null) => {
    const leads = follow(href, options);
    const said = words.trim();
    // Where it leads is said, unless its words are just that: they are the agent's.
    if (leads === undefined) add(`${label}${said === href ? "" : plain(` (${href})`)}`);
    else {
      // An address with letters outside ASCII can pass for another: its words don't say its host as it is looked up.
      const says = leads.host === undefined || said === leads.to || said === leads.host || (said === href && hostIn(href) === leads.host);
      add(`[${label}](${leads.to})${says ? "" : plain(` (${leads.host})`)}`);
    }
    if (title) add(plain(` “${decoded(title)}”`));
  };
  for (const token of tokens) {
    switch (token.type) {
      case "strong":
      case "em":
      case "del":
        add(`<${token.type}>${inline(token.tokens ?? [], options)}</${token.type}>`);
        break;
      case "codespan":
        add(codeSpan((token as Tokens.Codespan).text));
        break;
      case "br":
        add("<br>");
        break;
      case "link": {
        const { tokens: inner, href, title } = token as Tokens.Link;
        link(inline(inner, options), decoded(wordsOf(inner)), decoded(href), title);
        break;
      }
      case "image": {
        const { text: alt, href, title } = token as Tokens.Image;
        const words = decoded(alt).trim() || "Picture";
        link(plain(words), words, decoded(href), title);
        break;
      }
      case "html":
        if (SIMPLE_TAG.test(token.raw)) add(token.raw);
        else text += token.raw;
        break;
      case "checkbox":
        break;
      case "escape":
        text += (token as Tokens.Escape).text;
        break;
      case "text":
        if ("tokens" in token && token.tokens) add(inline(token.tokens, options));
        else text += decoded(token.raw);
        break;
      default:
        text += token.raw;
    }
  }
  return out + plain(text);
}

function codeSpan(code: string): string {
  const fence = "`".repeat(1 + Math.max(0, ...(code.match(/`+/g) ?? []).map(({ length }) => length)));
  const pad = /^`|`$|^ .* $/.test(code) ? " " : "";
  return `${fence}${pad}${code.replaceAll("\n", " ")}${pad}${fence}`;
}

/** `text` with `first` before its first line and as much space before the others, or `rest`. */
const hung = (text: string, first: string, rest = " ".repeat(first.length)) => text.split("\n").map((line, at) => (at === 0 ? first + line : line === "" ? rest.trimEnd() : rest + line)).join("\n");

function block(token: Token, options: Options): string {
  switch (token.type) {
    case "space":
    case "checkbox":
      return "";
    case "heading":
      return `${"#".repeat(token.depth)} ${inline(token.tokens ?? [], options).replaceAll("\n", " ")}`;
    case "paragraph":
    case "text":
      return inline(token.tokens ?? [token], options).trim();
    case "hr":
      return "***";
    case "blockquote":
      return hung(blocks(token.tokens ?? [], options), "> ", "> ");
    case "code": {
      const { text, lang = "" } = token as Tokens.Code;
      const word = /^[\w+#-]{1,20}/.exec(lang)?.[0] ?? "";
      const fence = "`".repeat(Math.max(3, 1 + Math.max(0, ...(text.match(/`+/g) ?? []).map(({ length }) => length))));
      const more = lang.slice(word.length).trim();
      return `${more ? `${plain(decoded(more))}\n\n` : ""}${fence}${DRAWN_FENCES.has(word.toLowerCase()) ? "json" : word}\n${text}\n${fence}`;
    }
    case "list": {
      const { items, ordered, start, loose } = token as Tokens.List;
      return items
        .map((item, at) => hung(`${item.task ? `[${item.checked ? "x" : " "}] ` : ""}${blocks(item.tokens, options, loose ? "\n\n" : "\n")}`, ordered ? `${Number(start) + at}. ` : "- "))
        .join(loose ? "\n\n" : "\n");
    }
    case "table": {
      const { header, align, rows } = token as Tokens.Table;
      const cell = ({ tokens }: Tokens.TableCell) => inline(tokens, options).replaceAll("\n", " ").replaceAll("|", "\\|");
      const row = (cells: readonly string[]) => `| ${cells.join(" | ")} |`;
      const rule = align.map((side) => (side === "center" ? ":-:" : side === "right" ? "--:" : side === "left" ? ":--" : "---"));
      return [row(header.map(cell)), row(rule), ...rows.map((cells) => row(cells.map(cell)))].join("\n");
    }
    default:
      return plain(token.raw.trim()).replace(/^[^\S\n]+/gm, "");
  }
}
const blocks = (tokens: readonly Token[], options: Options, between = "\n\n"): string =>
  tokens
    .map((token) => block(token, options))
    .filter((words) => words !== "")
    .join(between);

/** The Markdown of `tokens` (Marked's lexer's) that is safe to draw. */
export const safeMarkdown = (tokens: readonly Token[], options: Options): string => blocks(tokens, options);

/** A pipe between two cells: an odd number of backslashes before it makes it one of the words. */
const BORDER = /(?<=(?<!\\)(?:\\\\)*)\|/;
const OUTER = new RegExp(`^\\||${BORDER.source}$`, "g");
/** A row of a table in `tokens` with more cells than its header, which Markdown leaves out; undefined without one. */
export function surplusRow(tokens: readonly Token[]): string | undefined {
  for (const token of tokens) {
    if (token.type === "table") {
      const { header, raw } = token as Tokens.Table;
      const long = raw.trim().split("\n").slice(2).find((row) => row.trim().replace(OUTER, "").split(BORDER).length > header.length);
      if (long !== undefined) return long.trim();
    }
    const inside = token.type === "list" ? (token as Tokens.List).items : "tokens" in token ? token.tokens : undefined;
    const found = inside && surplusRow(inside);
    if (found !== undefined) return found;
  }
  return undefined;
}

/** One line of Markdown `text`, read into `tokens`, as words alone; as it is written where that would lose an address. */
export const wordsIn = (tokens: readonly Token[], text: string): string => (tokens.some(hidesAddress) ? text : decoded(shownOf(tokens)));
const hidesAddress = (token: Token): boolean =>
  token.type === "image" || (token.type === "link" && token.text !== token.href) || ("tokens" in token && Boolean(token.tokens?.some(hidesAddress)));

/** Whether `text` reads the same where Markdown is drawn and where it isn't. */
export const readsAsWritten = (tokens: readonly Token[], text: string): boolean => decoded(shownOf(tokens)) === text;
const shownOf = (tokens: readonly Token[]): string => tokens.map((token) => (token.type === "html" ? token.raw : token.type !== "codespan" && "tokens" in token && token.tokens ? shownOf(token.tokens) : "text" in token ? String(token.text) : "")).join("");
