// What the pages of a place's Settings share: how long a section is, and words people, files and plugins wrote, made safe.

import { redactLogString } from "../core/oppi.js";
import { cut } from "./text.ts";

/** Rows a section of the page has before it shows only the first of them, and the way to all. */
export const FULL = 5;
export const SHORT = 4;
/** Rows of a page behind a section, and of each part after it. */
export const PART = 100;
/** An address without its login, also one with a "/" or "?" in the password, and without what follows "?" or "#": each can be a key. */
const bare = (address: string): string => address.replace(/^([^/]*:\/\/)(?:[^/?#]*@|[^/?#:]*:(?!\d*(?:[/?#]|$)).*@)/, "$1").replace(/[?#].*$/, "");
/** `text` in one line, without what looks like a key and with its addresses `bare`, at most `max` long. */
export const plain = (text: string, max = 160): string => cut(redactLogString(text.replace(/\s+/g, " ").trim()).replace(/[a-z][a-z\d+.-]*:\/\/\S+/gi, bare), max);
export const words = (...parts: (string | false | undefined)[]): string => parts.filter(Boolean).join(" · ");
export const count = (many: number, one: string): string => `${many.toLocaleString("en")} ${many === 1 ? one : `${one}s`}`;
