import assert from "node:assert/strict";
import { it } from "node:test";
import type { AddressNow, Checked } from "../pairing/contract.ts";
import { connectionOf, HELP, isOnlyHere, nextOf, stepsOf } from "../pairing/connection.ts";
import { inForce } from "../pairing/settings.ts";
import { Questions } from "../pairing/reach.ts";
import { servedOf, statusOf } from "../pairing/tailscale.ts";
import { serving } from "./front.ts";

const NAME = "orchard-mac.example.ts.net";
const served = (value: unknown, wanted?: string) => servedOf(typeof value === "string" ? value : JSON.stringify(value), { name: NAME, gate: 8798, ...(wanted ? { wanted } : {}) });

it("reads what Tailscale says of itself, and names what it doesn't know as such", () => {
  const status = { Version: "1.92.1", BackendState: "Running", Self: { DNSName: "Orchard-Mac.example.ts.net." }, CurrentTailnet: { MagicDNSEnabled: true }, CertDomains: [NAME] };
  const says = (more: object) => statusOf({ ok: true, out: JSON.stringify({ ...status, ...more }), words: "" });
  assert.deepEqual(says({}), { name: NAME });
  assert.deepEqual(
    [{ BackendState: "Stopped" }, { BackendState: "NeedsLogin" }, { BackendState: "NeedsMachineAuth" }, { BackendState: "Starting" }, { BackendState: "NoState" }, { Version: "1.50.0" }, { CurrentTailnet: { MagicDNSEnabled: false } }, { CertDomains: null }, { CertDomains: ["other.example.ts.net"] }].map(says),
    ["stopped", "signedOut", "needsApproval", "starting", "notRunning", "old", "noNames", "noCertificates", "noCertificates"],
  );
  assert.deepEqual([{ BackendState: "Dreaming" }, { Version: "soon" }, { Self: { DNSName: "x; rm -rf /" } }].map(says), ["odd", "odd", "odd"]);
  assert.equal(statusOf({ ok: false, out: "", words: "failed to connect to local Tailscale service; is Tailscale running?" }), "notRunning");
  assert.deepEqual([statusOf({ ok: false, out: "", words: "" }), statusOf({ ok: true, out: "[]", words: "" }), statusOf({ ok: true, out: "<html>", words: "" })], ["odd", "odd", "odd"]);
});

it("offers a port nothing is served at, and none when it can't tell", () => {
  assert.equal(served({})?.free, 8443);
  assert.equal(served("null")?.free, 8443);
  // Another program's address, one of a terminal's, a plain forward and somebody else's name all count.
  assert.equal(served(serving({ 8443: "http://127.0.0.1:3000" }))?.free, 443);
  assert.equal(served({ ...serving({ 443: "http://127.0.0.1:3000" }), TCP: { 8443: { TCPForward: "127.0.0.1:22" }, 443: { HTTPS: true } }, Foreground: { s1: serving({ 10000: "http://127.0.0.1:1" }) } })?.free, 8444);
  assert.equal(served(serving({ 8443: "http://127.0.0.1:3000" }, [], "other.example.ts.net"))?.free, 443);
  // Something at a path of the port: to serve ours there would come beside it.
  assert.deepEqual(served({ TCP: { 8443: { HTTPS: true } }, Web: { [`${NAME}:8443`]: { Handlers: { "/notes": { Proxy: "http://127.0.0.1:8798" } } } } }), { open: false, free: 443 });
  assert.deepEqual([served({ Teleport: {} }), served("not json"), served("[1]")], [undefined, undefined, undefined]);
});

it("finds the address that leads to the gate, the one in use before others, and whether the internet can come too", () => {
  const both = serving({ 443: "http://localhost:8798", 8443: "http://127.0.0.1:8798/" }, [443]);
  assert.deepEqual([served(both)?.url, served(both)?.open], [`https://${NAME}:8443`, false]);
  assert.deepEqual([served(both, `https://${NAME}`)?.url, served(both, `https://${NAME}`)?.open], [`https://${NAME}`, true]);
  assert.equal(served(serving({ 8443: "http://127.0.0.1:8795" }), `https://${NAME}:8443`)?.elsewhere, "8795");
  assert.equal(served(serving({ 8443: "http://10.0.0.1:8798" }))?.url, undefined);
});

const now: AddressNow = { url: null, from: "none", file: null, port: 8798, roam: 8799, portTaken: false, pages: false };
const here = (url: string, result: Checked["result"] = "here"): Checked => ({ url, result, at: 1 });

it("says one thing to do at a time, to a person and in the same words to an agent, without a device's name", () => {
  const url = `https://${NAME}:8443`;
  const offer = { url, command: "tailscale serve --bg --https=8443 http://127.0.0.1:8798" };
  const absent = connectionOf(now, { kind: "absent" }, null);
  assert.deepEqual([absent.tone, absent.help, stepsOf(absent, 0, 0, false).map(({ state }) => state)], ["todo", "download", ["next", "later", "later"]]);
  const ready = connectionOf(now, { kind: "ready", name: NAME, offer }, null);
  const [step] = stepsOf(ready, 0, 0, false);
  assert.deepEqual([step?.command, step?.words], [offer.command, `Tailscale runs here as ${NAME}. One command is missing. It gives this Pi an address that only devices in your tailnet can reach.`]);
  // One that leads here already is no step anybody just did: it waits for a press, and an agent says so.
  const left = connectionOf(now, { kind: "ready", name: NAME, served: { url, open: false } }, here(url));
  assert.deepEqual([left.tone, left.use, left.wants], ["todo", url, undefined]);
  assert.match(nextOf(left, 0, 0), /presses Use this address/);
  const inUse = { ...now, url, from: "page" as const };
  assert.deepEqual(stepsOf(connectionOf(inUse, undefined, here(url)), 2, 0, true).map(({ state, words }) => [state, words]), [["done", "Your phone can reach this Pi"], ["done", "2 devices are paired."], ["done", "Alerts are on for this Pi."]]);
  assert.equal(stepsOf(connectionOf(inUse, undefined, here(url)), 1, 1, true)[1]?.state, "next");
  const older = connectionOf(inUse, { kind: "ready", name: NAME, offer, elsewhere: "8795" }, here(url, "nothing"));
  assert.match(stepsOf(older, 1, 0, true)[0]!.words, /Tailscale sends it to port 8795 on this computer, but phones come in by port 8798\./);
  // A try of another address says nothing about the one in use.
  assert.equal(connectionOf(inUse, undefined, here("https://other.example")).tone, "wait");
  const open = connectionOf(inUse, { kind: "ready", name: NAME, served: { url, open: true }, offer }, here(url));
  assert.deepEqual([open.tone, open.command, open.help], ["bad", offer.command, "funnel"]);
  for (const result of ["name", "unreachable", "slow", "certificate", "noHttps", "nothing", "roam", "elsewhere", "port"] as const) assert.ok(stepsOf(connectionOf(inUse, undefined, here(url, result)), 0, 0, false)[0]?.words.length, result);
  assert.deepEqual(["https://localhost.", "https://a.localhost:1", "https://127.0.0.1", "https://localhost.example"].map(isOnlyHere), [true, true, true, false]);
  assert.ok(Object.values(HELP).every((each) => each.startsWith("https://")));
});

it("has the file's value apply until a choice, and again once that value changes", () => {
  const row = (chosen: unknown, file: unknown) => [{ field: "relay" as const, chosen: JSON.stringify(chosen), file: file === undefined ? "" : JSON.stringify(file) }];
  assert.equal(inForce({ relay: "https://a.example" }, []).relay, "https://a.example");
  assert.equal(inForce({ relay: "https://a.example" }, row("https://b.example", "https://a.example")).relay, "https://b.example");
  const off = row({ off: "https://b.example" }, "https://a.example");
  assert.deepEqual([inForce({ relay: "https://a.example" }, off).relay, inForce({ relay: "https://a.example" }, off).lastRelay], [undefined, "https://b.example"]);
  assert.equal(inForce({ relay: "https://c.example" }, off).relay, "https://c.example");
  // Gone from the file, there is nothing to go back to.
  assert.equal(inForce({}, row("https://b.example", "https://a.example")).relay, "https://b.example");
  assert.equal(inForce({ relay: "https://a.example" }, row("https://b.example", undefined)).relay, "https://a.example");
});

it("answers a question of its own once, by the gate alone, while it is asked", async () => {
  const questions = new Questions();
  let value = "";
  await questions.during(async (asked, question) => {
    value = asked;
    assert.match(asked, /^[\w-]{43}$/);
    assert.equal(questions.answer("b".repeat(43), true), undefined);
    assert.equal(questions.answer(asked, true), questions.proof(asked));
    assert.equal(questions.answer(asked, true), undefined);
    assert.equal(question.straight, false);
  });
  await questions.during(async (asked, question) => {
    assert.equal(questions.answer(asked, false), undefined);
    assert.equal(question.straight, true);
  });
  let late = "";
  await questions.during(async (asked) => void (late = asked));
  assert.equal(questions.answer(late, true), undefined);
  // Another start has another key.
  assert.notEqual(new Questions().proof(value), questions.proof(value));
});
