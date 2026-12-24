// Takes a reporter's answer apart: only what is known, bounded and free of the sign-in gets through.

import { checkValue, type EpochMs } from "@earendil-works/pi-roam/v1";
import { Refusal, Report } from "./contract.server.ts";
import type { Reading } from "./contract.ts";
import type { Auth } from "./request.ts";

/** Shorter values, such as a header's "1", would match by chance. */
const SECRET_MIN = 6;
/** Control and invisible characters, and those that turn the writing direction. */
const HIDDEN = /[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]/u;

const refused = () => new Error("usage: the reporter's answer isn't one");

/** The secrets in `auth`, also the part after "Bearer". */
const secretsOf = ({ apiKey, headers }: Auth) => [apiKey ?? "", ...Object.values(headers)].flatMap((value) => [value, ...value.split(/\s+/)]).filter(({ length }) => length >= SECRET_MIN);

/** A copy of `answer`, which could read differently a second time. */
export function plain(answer: unknown): unknown {
  try {
    return JSON.parse(JSON.stringify(answer));
  } catch {
    throw refused();
  }
}

const MINUTE = 60_000;
const HOUR = 60 * MINUTE;
/** The statuses that say no; the others say that something is broken. */
const NO = [401, 403, 429];

/** What a refusal comes to, and how long the provider isn't asked with the same sign-in; `undefined`: `answer` is none. */
export function refusalOf(answer: unknown, now: number): { readonly state: "refused" | "failed"; readonly ms: number } | undefined {
  if (checkValue(Refusal, answer) !== undefined) return undefined;
  const { refused: status, retryAfter } = answer as Refusal;
  const state = NO.includes(status) ? "refused" : "failed";
  const said = retryAfter?.trim() ?? "";
  // Seconds, or a date.
  const asked = /^\d+$/.test(said) ? Number(said) * 1_000 : Date.parse(said) - now;
  return { state, ms: Math.min(6 * HOUR, Math.max(MINUTE, Number.isNaN(asked) ? (state === "refused" ? 10 * MINUTE : MINUTE) : asked)) };
}

/** `report` as a reading at `at`; throws for anything else, never with a word of it. */
export function readingOf(report: unknown, auth: Auth, at: EpochMs): Reading {
  if (checkValue(Report, report) !== undefined) throw refused();
  const { windows = [], balance = null, note = null } = report as Report;
  const texts = [...windows.flatMap(({ key, title }) => [key, title]), note ?? ""];
  const secrets = secretsOf(auth);
  if (texts.some((text) => HIDDEN.test(text) || secrets.some((secret) => text.includes(secret)))) throw refused();
  if (new Set(windows.map(({ key }) => key)).size !== windows.length) throw refused();
  if (windows.length === 0 && balance === null && note === null) throw refused();
  return { at, windows: windows.toSorted((a, b) => (a.seconds ?? Infinity) - (b.seconds ?? Infinity) || 0), balance, note };
}
