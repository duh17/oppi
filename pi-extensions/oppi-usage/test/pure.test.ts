// What needs no Pi Roam: a reporter's answer, an address, the pace, the words, and the phone's shape.

import assert from "node:assert/strict";
import { describe, it } from "node:test";
import { placeOf } from "../address.ts";
import type { ProviderUsage, Reading, Window } from "../contract.ts";
import { messages } from "../messages.ts";
import { isShort, paceOf, tightest } from "../pace.ts";
import { quotasForPhone } from "../phone.ts";
import { plain, readingOf, refusalOf } from "../report.ts";
import { budgetOf, moment, paceWord, percent, resetOf } from "../words.ts";

const AT = Date.UTC(2026, 11, 24, 18) as Reading["at"];
const S = AT / 1000;
const HOUR = 3_600;
const window = (used: number, more: Partial<Window> = {}): Window => ({ key: "five", title: "5-hour", usedPercent: used, seconds: 5 * HOUR, resetAt: S + 2.5 * HOUR, ...more });
const provider = (name: string, usage: unknown): ProviderUsage => ({ provider: `t-${name}`, workspace: "w", kind: "made.up", name, usage }) as never;
const ok = (...windows: Window[]) => ({ state: "ok", reading: { at: AT, windows, balance: null, note: null } });
const t = messages.in(undefined);

describe("a reporter's answer", () => {
  const auth = { apiKey: "sk-made-up", headers: { authorization: "Bearer tok-made-up", "x-version": "1" } };
  const read = (answer: unknown) => readingOf(plain(answer), auth, AT);
  it("comes through without what isn't there", () => {
    assert.deepEqual(read({ windows: [window(10, { key: "all", seconds: null, resetAt: null }), window(20)] }).windows.map(({ key }) => key), ["five", "all"]);
    assert.deepEqual(read({ balance: { amount: -1.5, currency: "EUR" } }), { at: AT, windows: [], balance: { amount: -1.5, currency: "EUR" }, note: null });
    assert.equal(read({ note: "Version 1" }).note, "Version 1");
  });
  const circle: Record<string, unknown> = {};
  circle.self = circle;
  for (const [what, answer] of Object.entries({
    nothing: undefined, null: null, "a text": "50%", "an empty one": {}, "no windows": { windows: [] }, "a function": () => 1, "a circle": circle,
    "an unknown field": { note: "Hi", token: "x" }, "an unknown field in a window": { windows: [{ ...window(1), extra: 1 }] },
    "over 100": { windows: [window(101)] }, "below 0": { windows: [window(-1)] }, "no number": { windows: [window(Number.NaN)] },
    "a missing length": { windows: [{ key: "a", title: "A", usedPercent: 1, resetAt: null }] }, "a length of 0": { windows: [window(1, { seconds: 0 })] },
    "milliseconds": { windows: [window(1, { resetAt: AT })] }, "13 windows": { windows: Array.from({ length: 13 }, (_, at) => window(1, { key: `${at}` })) },
    "one key twice": { windows: [window(1), window(2)] }, "a long title": { windows: [window(1, { title: "x".repeat(81) })] }, "a long note": { note: "x".repeat(201) },
    "a hidden character": { note: "a\u202eb" }, "a new line": { note: "a\nb" }, "no currency": { balance: { amount: 1, currency: "dollars" } },
    "the key": { note: "for sk-made-up" }, "a header's token": { windows: [window(1, { title: "tok-made-up" })] },
  }))
    it(`is refused with ${what}, without a word of it`, () => assert.throws(() => read(answer), { message: "usage: the reporter's answer isn't one" }));
  it("is read once", () => {
    let count = 0;
    assert.equal(read({ get note() { return (count += 1) === 1 ? "first" : "sk-made-up"; } }).note, "first");
  });
});

it("a refusal says how long to wait, within a minute and six hours", () => {
  const wait = (refused: unknown, retryAfter?: unknown) => {
    const { state, ms } = refusalOf({ refused, ...(retryAfter === undefined ? {} : { retryAfter }) }, AT) ?? {};
    return [state, ms === undefined ? undefined : ms / 60_000];
  };
  assert.deepEqual([wait(401), wait(403, null), wait(429, "words"), wait(503)], [["refused", 10], ["refused", 10], ["refused", 10], ["failed", 1]]);
  assert.deepEqual([wait(429, "1800"), wait(503, " 120 "), wait(429, new Date(AT + 7_200_000).toUTCString())], [["refused", 30], ["failed", 2], ["refused", 120]]);
  assert.deepEqual([wait(429, "0"), wait(429, new Date(AT - 1).toUTCString()), wait(429, "999999999999")], [["refused", 1], ["refused", 1], ["refused", 360]]);
  for (const none of [undefined, 200, 600, "429"]) assert.equal(refusalOf({ refused: none }, AT), undefined);
  assert.equal(refusalOf({ refused: 429, note: "Hi" }, AT), undefined);
});

it("an address is told by its host", () => {
  const at = (address: string) => placeOf(address, ["api.orchard.example"]);
  for (const own of ["https://api.orchard.example/v1", "https://API.orchard.example:443"]) assert.equal(at(own), "own", own);
  for (const local of ["http://localhost:11434", "http://127.0.0.1/v1", "http://127.1", "http://[::1]:1", "http://10.0.0.5", "http://172.31.0.1", "https://192.168.1.2", "http://[fd00::1]", "http://[fe80::1]", "http://0.0.0.0:80"]) assert.equal(at(local), "local", local);
  for (const other of ["", "http://api.orchard.example", "https://api.orchard.example:8443", "https://api.orchard.example.evil.example", "https://evil.example/api.orchard.example", "https://api.orchard.example@evil.example", "https://localhost.evil.example", "https://10.0.0.5.evil.example", "http://172.32.0.1", "http://11.0.0.1", "ftp//x", "https://[2001:db8::1]"]) assert.equal(at(other), "other", other);
});

describe("the pace", () => {
  it("is what is left over the time left, as Oppi's docs have it", () => {
    for (const [used, status, supply] of [[50, "on", 1], [35, "ahead", 1.3], [70, "behind", 0.6], [40, "on", 1.2], [60, "on", 0.8]] as const) {
      const pace = paceOf(window(used), AT)!;
      assert.deepEqual([pace.status, +pace.supply.toFixed(6), pace.even], [status, supply, 50]);
    }
    for (const none of [window(1, { seconds: null }), window(1, { resetAt: null }), window(1, { resetAt: S })]) assert.equal(paceOf(none, AT), undefined);
    assert.deepEqual([isShort(window(80), paceOf(window(80), AT)), isShort(window(70), paceOf(window(70), AT)), isShort(window(95, { seconds: null }), undefined)], [true, false, false]);
  });
  it("puts the limit behind its pace first, then the one with the least left, and none that has reset", () => {
    const behind = window(65, { key: "behind" });
    const low = window(90, { key: "low", resetAt: S + 0.1 * HOUR });
    const gone = window(100, { key: "gone", resetAt: S - 1 });
    const of = (...windows: Window[]) => tightest([provider("A", ok(...windows)), provider("B", { state: "failed", reading: null })], AT)?.window.key;
    assert.deepEqual([of(low, behind, gone), of(low, window(20)), of(gone), of()], ["behind", "low", undefined, undefined]);
  });
});

it("the words", () => {
  const say = (each: Window) => [paceWord(each, paceOf(each, AT), t), budgetOf(each, paceOf(each, AT), t, "en-US"), resetOf(each, AT, t, "en-US")];
  assert.deepEqual(say(window(70)), ["Behind pace", "≈12%/hour to last until reset", "Resets in 2 hours 30 minutes"]);
  assert.deepEqual(say(window(80, { seconds: 7 * 86_400, resetAt: S + 5 * 86_400 })), ["Behind pace", "≈4%/day to last until reset", "Resets Tue, Dec 29, 10:00 AM"]);
  assert.deepEqual(say(window(0)), ["", "", "Resets in 2 hours 30 minutes"]);
  assert.deepEqual(say(window(100)), ["Behind pace", "", "Resets in 2 hours 30 minutes"]);
  assert.deepEqual([S - 1, S + 30, S + 60, S + HOUR, null].map((resetAt) => resetOf(window(1, { resetAt }), AT, t, "en-US")), ["It has reset since", "Resets in less than a minute", "Resets in 1 minute", "Resets in 1 hour", ""]);
  assert.deepEqual([100, 99.9, 41.7, 0.4, 0].map((value) => percent(value, "en-US")), ["100%", "99%", "41%", "<1%", "0%"]);
  assert.deepEqual([moment(AT, AT, "en-US"), moment(AT - 86_400_000, AT, "en-US")], ["10:00 AM", "Wed, Dec 23, 10:00 AM"]);
});

it("the phone gets Oppi's own shape", () => {
  const id = ({ name }: ProviderUsage) => (name === "Elsewhere" ? undefined : name.toLowerCase());
  const weekly = window(12, { key: "week", title: "Weekly", seconds: 7 * 86_400, resetAt: null });
  const { providers, fetchedAt } = quotasForPhone(
    [
      provider("Plan", { state: "ok", reading: { at: AT, windows: [window(70), weekly], balance: { amount: 12.345, currency: "USD" }, note: "Team" } }),
      provider("Euro", { state: "ok", reading: { at: AT + 1, windows: [], balance: { amount: 3, currency: "EUR" }, note: null } }),
      provider("Old", { state: "old", reading: { at: AT - 5_000, windows: [window(10), window(20, { key: "gone", resetAt: S - 1 })], balance: null, note: "Team" } }),
      provider("Down", { state: "failed", reading: null }),
      provider("Shed", { state: "local", reading: null }),
      provider("Elsewhere", { state: "ok", reading: null }),
    ],
    id,
    AT + 2_000,
  );
  const nothing = { authenticated: true, planType: null, windows: [], credits: null, prepaidBalanceCents: null };
  const unknown = { recentBurnPercentPerHour: null, paceRatio: null, projectedExhaustionAt: null, projectedRemainingPercent: null };
  assert.deepEqual(providers[0], {
    ...nothing,
    providerId: "plan",
    displayName: "Plan",
    windows: [
      { key: "five", shortLabel: "5h", title: "5-hour", usedPercent: 70, remainingPercent: 30, limitWindowSeconds: 18_000, resetAt: S + 9_000, includeWeekdayInReset: false, pacing: { source: "snapshot", status: "conserve", timeRemainingSeconds: 9_000, supplyRatio: 0.6, targetBurnPercentPerHour: 12, ...unknown } },
      { key: "week", shortLabel: "7d", title: "Weekly", usedPercent: 12, remainingPercent: 88, limitWindowSeconds: 604_800, resetAt: null, includeWeekdayInReset: true, pacing: { source: "unknown", status: "unknown", timeRemainingSeconds: null, supplyRatio: null, targetBurnPercentPerHour: null, ...unknown } },
    ],
    prepaidBalanceCents: 1235,
    fetchedAt: AT,
    note: "Team",
  });
  assert.deepEqual(providers[1], { ...nothing, providerId: "euro", displayName: "Euro", credits: { hasCredits: true, unlimited: false, balance: "3.00 EUR" }, fetchedAt: AT + 1 });
  assert.deepEqual([providers[2]!.windows.length, providers[2]!.error, providers[2]!.note], [1, t("failed"), undefined]);
  assert.deepEqual(providers[3], { ...nothing, providerId: "down", displayName: "Down", fetchedAt: AT + 2_000, error: t("failed") });
  assert.deepEqual(providers[4], { ...nothing, providerId: "shed", displayName: "Shed", fetchedAt: AT + 2_000, note: "Runs on your computer, no limit" });
  assert.deepEqual([providers.length, fetchedAt], [5, AT - 5_000]);
});
