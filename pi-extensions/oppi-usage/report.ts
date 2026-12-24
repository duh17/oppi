// Takes a reporter's answer apart: only what is known, bounded and free of the sign-in gets through.

import { checkValue, type EpochMs } from "@earendil-works/pi-roam/v1";
import { Report } from "./contract.server.ts";
import type { Reading } from "./contract.ts";
import type { Auth } from "./request.ts";

/** Shorter values, such as a header's "1", would match by chance. */
const SECRET_MIN = 6;
/** Control and invisible characters, and those that turn the writing direction. */
const HIDDEN = /[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]/u;

const refused = () => new Error("usage: the reporter's answer isn't one");

/** The secrets in `auth`, also the part after "Bearer". */
const secretsOf = ({ apiKey, headers }: Auth) => [apiKey ?? "", ...Object.values(headers)].flatMap((value) => [value, ...value.split(/\s+/)]).filter(({ length }) => length >= SECRET_MIN);

/** `answer` as a reading at `at`; throws for anything else, never with a word of the answer. */
export function readingOf(answer: unknown, auth: Auth, at: EpochMs): Reading {
  let report: unknown;
  try {
    // A copy: an answer could read differently a second time.
    report = JSON.parse(JSON.stringify(answer));
  } catch {
    throw refused();
  }
  if (checkValue(Report, report) !== undefined) throw refused();
  const { windows = [], balance = null, note = null } = report as Report;
  const texts = [...windows.flatMap(({ key, title }) => [key, title]), note ?? ""];
  const secrets = secretsOf(auth);
  if (texts.some((text) => HIDDEN.test(text) || secrets.some((secret) => text.includes(secret)))) throw refused();
  if (new Set(windows.map(({ key }) => key)).size !== windows.length) throw refused();
  if (windows.length === 0 && balance === null && note === null) throw refused();
  return { at, windows: windows.toSorted((a, b) => (a.seconds ?? Infinity) - (b.seconds ?? Infinity) || 0), balance, note };
}
