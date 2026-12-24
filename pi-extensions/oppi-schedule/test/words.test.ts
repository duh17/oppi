// Times in words against the times themselves, over random expressions: the list and the question (`often`), and the form
// (`daysAndTimes`, saved with `cronOf`).

import assert from "node:assert/strict";
import { it } from "node:test";
import { cronOf, daysAndTimes } from "../cron.ts";
import { messages } from "../messages.ts";
import { whenOf } from "../proposal-text.ts";
import { between, wrongWith } from "../times.ts";
import { often } from "../words.ts";

const DAY = 86_400_000;
const FROM = Date.UTC(2027, 0, 1);
/** A year: every date falls on its weekday, and every month comes. */
const YEAR = 365 * DAY;
const DAYS = ["Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"];
const listed = (items: string[]) => (items.length < 3 ? items.join(" and ") : `${items.slice(0, -1).join(", ")}, and ${items.at(-1)}`);
const cron = (expression: string) => ({ type: "cron", expression, timeZone: "UTC" }) as const;
const timesOf = (expression: string) => between(cron(expression), 0, FROM, FROM + YEAR, 0, Number.POSITIVE_INFINITY).at;

/** The same numbers in each run of the tests. */
let seed = 20_261_223;
const random = (below: number) => {
  seed = (Math.imul(seed, 1_103_515_245) + 12_345) >>> 0;
  return Math.floor((seed / 2 ** 32) * below);
};
const pick = (...of: string[]) => of[random(of.length)]!;
const day = () => pick("*", "*", "*", "1-31", "*/1", "1-31/1", "1-15,16-31", `${1 + random(28)}`, "*/2", "1-30");
const weekday = () => pick("*", "0-6", "0-7", "1-7", "1", "1-5", "0,6", "6,7", "*/2", "*/7", `${random(8)}`, "1,3,5");
const one = () =>
  [pick("0", "30", `${random(60)}`, "*/15", "0,30", "*", "0-59/20", "5-59/15"), pick("9", "*", `${random(24)}`, "9,17", "*/6", "0-23"), day(), pick("*", "*", "*", "1-12", "*/1", "3", "*/2"), weekday()].join(" ");

it("says what a schedule does, or its expression, never something else", () => {
  let said = 0;
  const wrong: string[] = [];
  const expressions = ["0 9 1-31 * 1", "0 9 1-31 * *", "0 9 * * 0-7", ...Array.from({ length: 1_500 }, () => (random(5) === 0 ? `${one()}; ${one()}` : one()))];
  for (const expression of expressions) {
    if (wrongWith(cron(expression)) !== undefined) continue;
    const words = whenOf(cron(expression), FROM);
    assert.equal(often(cron(expression), FROM, messages.in(undefined), "en", "UTC"), words.replace(/, UTC$/, ""));
    const simple = daysAndTimes(expression);
    if (words === `${expression}, UTC`) {
      assert.equal(simple, undefined);
      continue;
    }
    said += 1;
    const at = timesOf(expression);
    let does: string;
    if (words.startsWith("Every ") && !words.startsWith("Every day")) {
      const minutes = (at[1]! - at[0]!) / 60_000;
      const even = at.length === YEAR / 60_000 / minutes;
      does = !even ? "at uneven times" : minutes === 60 ? "Every hour" : minutes === 1 ? "Every minute" : `Every ${minutes} minutes`;
    } else {
      const days = [...new Set(at.map((ms) => new Date(ms).getUTCDay()))].sort();
      const times = [...new Set(at.map((ms) => ms % DAY))].sort((a, b) => a - b);
      const whole = Array.from({ length: YEAR / DAY }, (_, index) => FROM + index * DAY).filter((ms) => days.includes(new Date(ms).getUTCDay())).length * times.length;
      const on = days.length === 7 ? "Every day" : days.join() === "1,2,3,4,5" ? "Weekdays" : days.join() === "0,6" ? "Weekends" : listed(days.map((each) => DAYS[each]!));
      const clock = (ms: number) => `${Math.floor(ms / 3_600_000) % 12 || 12}:${String((ms / 60_000) % 60).padStart(2, "0")} ${ms < DAY / 2 ? "AM" : "PM"}`;
      does = at.length === whole ? `${on} at ${listed(times.map(clock))}, UTC` : "on some of those days only";
    }
    if (words.replaceAll("\u202F", " ") !== does) wrong.push(`${expression}: "${words}", but ${does}`);
    if (simple !== undefined && timesOf(cronOf(simple)).join() !== at.join()) wrong.push(`${expression}: the form would save ${cronOf(simple)}`);
  }
  assert.deepEqual(wrong.slice(0, 5), []);
  assert.ok(said > 200, `${said} said in words`);
});
