import assert from "node:assert/strict";
import { readdirSync, readFileSync, rmSync, statSync, writeFileSync } from "node:fs";
import { type AddressInfo, connect, createServer, type Socket } from "node:net";
import { join } from "node:path";
import { after, before, describe, it } from "node:test";
import type { PiRoamPrincipal } from "@earendil-works/pi-roam/v1";
import { type Browser, BROWSER_SKIP, person } from "@earendil-works/pi-roam/v1/testing";
import { BACKGROUND_CONTEXT as context } from "@earendil-works/pi-roam/v1";
import { OPEN_TOOL, SetupHelp, STATUS_TOOL } from "../pairing/help-contract.ts";
import { certificate, httpsFront, namedFront, names, serving } from "./front.ts";
import { GLOBAL } from "./roam.ts";
import { freePort } from "./port.ts";
import { calls, chat, inviteIn, openPage, oppiPair, otherOwner, type Pi, pi, scripted, state, until, wait } from "./setup.ts";

// The agent that helps to set up Oppi, on a real Pi Roam with a scripted model: what it reads, what it can't, and the card
// it opens (`PI_ROAM_BROWSER_TESTS=1 CHROMIUM_BIN=…`; else that part is skipped).

const REFUSED = /Only the person this Pi was set up for can do this\./;
/** Nobody gets in at `port`. */
const closed = (port: number) => until("the gate closed", () => new Promise<boolean>((resolve) => connect(port, "127.0.0.1").once("connect", function (this: Socket) { this.destroy(); resolve(false); }).once("error", () => resolve(true))));
const NAME = "orchard-mac.example.ts.net";
/** What the helper answers `session`'s worker, for a call that `senders` led to. */
const asks = (its: Pi, session: string, senders: object = { people: [its.ann.person], sessions: [] }, who: PiRoamPrincipal = { kind: "worker", session: session as never }) =>
  its.roam.as(who, async (ctx) => (await ctx.get(SetupHelp, { session: session as never })).status({ senders: senders as never }, ctx));

describe("an agent that helps to set up Oppi", () => {
  let its: Pi;
  let gate = 0;
  let front: Awaited<ReturnType<typeof httpsFront>>;
  before(async () => {
    gate = await freePort();
    its = await pi({ mobile: { port: gate } });
    front = await namedFront(() => gate);
  });
  after(async () => {
    await front.close();
    await its.roam.close();
    assert.deepEqual(its.roam.errors(), []);
  });

  it("is told one step at a time by looks that change nothing, and what the person sees in the card", async () => {
    its.tailscale.there(true);
    const talk = await chat(its, "Set up my phone", [calls(STATUS_TOOL), calls(OPEN_TOOL), "Done."]);
    await talk.say("Set up Oppi on my phone.");
    const [status, opened] = await talk.came(2);
    const { steps, next } = JSON.parse(status!.slice(status!.indexOf("{")));
    assert.deepEqual(steps.map(({ step, state }: any) => [step, state]), [["address", "next"], ["phone", "later"], ["alerts", "later"]]);
    assert.match(steps[0].command, new RegExp(`serve --bg --https=8443 http://127\\.0\\.0\\.1:${gate}$`));
    assert.match(next, /ask whether you may run it/);
    assert.match(opened!, /The card is open\. The person sees what is still missing/);
    // Tailscale's address leads here already: the owner's page would try and save it. An agent's look doesn't.
    its.tailscale.serve(serving({ 8443: `http://127.0.0.1:${gate}` }));
    assert.match((await asks(its, talk.session)).next, /^Open the card: it checks the address/);
    assert.equal((await its.settings())?.address, undefined);
    assert.equal(await state(its, "address", "checked", (checked) => ({ checked })).then(({ checked }) => checked), null);
    assert.deepEqual([...new Set(its.tailscale.asked())], ["status --json --peers=false", "serve status --json"]);
    its.tailscale.serve({});
    its.tailscale.there(false);
  });

  it("learns how many devices there are and never which, nor a code while one is open", async () => {
    await its.page(({ address, ctx }) => address.check({ url: front.url, take: true }, ctx));
    const { session } = await chat(its, "Later", ["Hello."]);
    assert.match((await asks(its, session)).next, /presses Show code/);
    const { link, code } = await its.page(({ pairing, ctx }) => pairing.newCode(ctx));
    const open = JSON.stringify(await asks(its, session));
    assert.equal((await scripted(its, "Ann's iPhone").pair(link)).status, 200);
    const paired = await asks(its, session);
    assert.equal(paired.steps[1]?.words, "1 device is paired.");
    await scripted(its, "Ann's iPad").pair((await oppiPair(its)).url);
    const waits = await asks(its, session);
    assert.deepEqual([waits.steps[1]?.state, waits.next], ["next", "Open the card: a device waits there for the person's yes or no, which only they can give."]);
    for (const answer of [open, JSON.stringify(paired), JSON.stringify(waits)]) assert.doesNotMatch(answer, new RegExp(`${inviteIn(link).pairingToken}|${code}|oppi://|iPhone|iPad|\\b\\d{6}\\b`));
  });

  it("helps nobody but the machine's owner, whoever's chat it is and whoever wrote", async () => {
    const mine = await chat(its, "Mine", [calls(STATUS_TOOL), "Done."]);
    const bob = await otherOwner(its);
    const eve = await person(its.roam.server, { name: "Eve", in: [mine.project as never], role: "admin" }, context);
    // Written by nobody, as by a plugin's clock.
    await assert.rejects(asks(its, mine.session, { people: [], sessions: [] }), REFUSED);
    // A guest's agents aren't even told of the tools; Roam doesn't say which chats are another owner's.
    for (const [by, told] of [[bob, REFUSED], [eve, /does not exist/]] as const) {
      const theirs = await chat(its, "Theirs", [calls(STATUS_TOOL), "Done."], { by, inside: mine.project });
      await theirs.say("Set up Oppi.");
      assert.match((await theirs.came())[0]!, told);
      await assert.rejects(asks(its, theirs.session, { people: [by.person], sessions: [] }), REFUSED);
      await assert.rejects(asks(its, mine.session, { people: [its.ann.person, by.person], sessions: [] }), REFUSED);
    }
    const guests = await chat(its, "A guest's", ["Hello."], { by: eve, inside: mine.project });
    await assert.rejects(asks(its, guests.session), REFUSED);
    // What a guest's agent wrote into the turn counts too.
    await assert.rejects(asks(its, mine.session, { people: [its.ann.person], sessions: [guests.session] }), REFUSED);
    // Written by somebody else in the owner's own chat.
    await mine.say("Set up Oppi.", eve);
    assert.match((await mine.came())[0]!, REFUSED);
    await assert.rejects(asks(its, mine.session, { people: [its.ann.person], sessions: ["gone"] }));
    // Only the session's own worker holds it.
    for (const who of [its.browser, { kind: "worker", session: "other" } as unknown as PiRoamPrincipal]) await assert.rejects(asks(its, mine.session, undefined, who), /own agents only/);
  });
});

describe("the page's own checks", () => {
  it("asks before it takes a first address the whole internet reaches", async (test) => {
    const gate = await freePort();
    const its = await pi({ mobile: { port: gate } });
    const named = certificate(NAME);
    named.trust();
    const front = await httpsFront(named, () => gate);
    names.set(NAME, front.port);
    test.after(async () => {
      await front.close();
      await its.roam.close();
    });
    const url = `https://${NAME}:8443`;
    const check = () => its.page(({ address, ctx }) => address.check({ url, take: true }, ctx));
    its.tailscale.there(true);
    its.tailscale.serve(serving({ 8443: `http://127.0.0.1:${gate}` }, [8443]));
    const { at: _at, ...open } = await check();
    assert.deepEqual(open, { url, result: "here", open: "yes" });
    assert.equal((await its.settings())?.address, undefined);
    // Closed, the next look takes it, as any first address.
    its.tailscale.serve(serving({ 8443: `http://127.0.0.1:${gate}` }));
    assert.equal((await check()).open, undefined);
    assert.equal((await its.settings())?.address?.url, url);
    // Open once more, it is taken by a press.
    await its.page(({ address, ctx }) => address.useFile(ctx));
    its.tailscale.serve(serving({ 8443: `http://127.0.0.1:${gate}` }, [8443]));
    await check();
    await its.page(({ address, ctx }) => address.save({ url }, ctx));
    assert.equal((await its.settings())?.address?.url, url);
  });

  it("says so when Tailscale can't tell whether the internet reaches an address, asks about the very one typed, and drops a last dot", async (test) => {
    const gate = await freePort();
    const its = await pi({ mobile: { port: gate } });
    const named = certificate(NAME);
    named.trust();
    const front = await httpsFront(named, () => gate);
    names.set(NAME, front.port);
    test.after(async () => {
      await front.close();
      await its.roam.close();
    });
    const check = (url: string) => its.page(({ address, ctx }) => address.check({ url, take: true }, ctx));
    const open = async (url: string) => (await check(url)).open;
    // Not here at all, then without an answer: neither is a no.
    assert.equal(await open(`https://${NAME}:10000`), "unknown");
    its.tailscale.there(true);
    writeFileSync(join(its.tailscale.dir, "fails"), "timeout");
    assert.equal(await open(`https://${NAME}:10000`), "unknown");
    rmSync(join(its.tailscale.dir, "fails"));
    const to = `http://127.0.0.1:${gate}`;
    its.tailscale.serve(serving({ 8443: to, 10000: to }, [10000]));
    assert.equal(await open(`https://${NAME}:10000`), "yes");
    assert.equal(await open(`https://${NAME}.:10000`), "yes");
    assert.equal((await its.settings())?.address, undefined);
    assert.equal(await open(`https://${NAME}.:8443`), undefined);
    assert.equal((await its.settings())?.address?.url, `https://${NAME}:8443`);
  });

  it("saves nothing at an agent's look, though the address goes while it is tried", async (test) => {
    const gate = await freePort();
    const holds = Promise.withResolvers<void>();
    let asked = 0;
    // A front that takes its time.
    const slow = createServer((outside) => {
      asked += 1;
      outside.on("error", () => {});
      void holds.promise.then(() => {
        const inside = connect(gate, "127.0.0.1").on("error", () => outside.destroy());
        outside.pipe(inside).pipe(outside);
      });
    }).listen(0, "127.0.0.1");
    await new Promise((resolve) => slow.once("listening", resolve));
    const front = await namedFront(() => (slow.address() as AddressInfo).port, "slow.orchard.example");
    const its = await pi({ mobile: { port: gate, url: front.url } });
    test.after(async () => {
      await front.close();
      slow.close();
      await its.roam.close();
    });
    const { session } = await chat(its, "Look", ["Hello."]);
    const look = asks(its, session);
    await until("the try", () => asked > 0);
    await its.write("oppi.mobile.json", { port: gate });
    await until("the address gone", async () => (await its.settings())?.address === undefined);
    holds.resolve();
    await look;
    assert.equal(await state(its, "address", "checked", (checked) => checked?.result), "here");
    assert.equal((await its.settings())?.address, undefined);
    await closed(gate);
  });

  it("answers two devices of one name each by its own request", async (test) => {
    const its = await pi({ mobile: { url: "https://pi.example", port: await freePort() } });
    test.after(() => its.roam.close());
    assert.equal((await scripted(its, "First").pair((await oppiPair(its)).url)).status, 200);
    const [one, two] = [scripted(its, "Ann's iPad"), scripted(its, "Ann's iPad")];
    assert.equal((await one.pair((await oppiPair(its)).url)).status, 202);
    const [first] = await state(its, "pairing", "waiting", (all) => all.length === 1 && all);
    assert.equal((await two.pair((await oppiPair(its)).url)).status, 202);
    const second = (await state(its, "pairing", "waiting", (all) => all.length === 2 && all)).find(({ approval }: any) => approval !== first.approval);
    const answer = (approval: string, yes: boolean) => its.page(({ pairing, ctx }) => pairing.answer({ approval, yes }, ctx));
    await answer(second.approval, true);
    await until("the yes", async () => (await two.poll()) === 200);
    assert.equal(await one.poll(), 202);
    await answer(first.approval, false);
    await until("the no", async () => ![200, 202].includes(await one.poll()));
    await assert.rejects(answer(first.approval, true), /deviceGone/);
  });
});

describe("the card in a chat", { skip: BROWSER_SKIP }, () => {
  let its: Pi;
  let gate = 0;
  let down = false;
  let front: Awaited<ReturnType<typeof httpsFront>>;
  const pages: Browser[] = [];
  /** `talk` in a browser of `who`'s, with all it hears of Pi Roam kept in the page as `heard`. */
  const open = async (path: string, options: Parameters<typeof openPage>[1] = {}) => {
    const page = await openPage(its, { ...options, path });
    pages.push(page);
    await page.call("Page.addScriptToEvaluateOnNewDocument", {
      source: "globalThis.heard = []; globalThis.WebSocket = class extends WebSocket { constructor(...all) { super(...all); this.addEventListener('message', async ({ data }) => heard.push(typeof data === 'string' ? data : new TextDecoder().decode(await new Response(data).arrayBuffer()))); } send(data) { globalThis.slow ? setTimeout(() => super.send(data), globalThis.slow) : super.send(data); } }",
    });
    await page.reload();
    await page.wait("document.querySelector('[data-oppi-card]') !== null");
    return page;
  };
  const has = (words: string) => `document.querySelector('[data-oppi-card]')?.textContent.includes(${JSON.stringify(words)})`;
  /** What a page keeps, and with that all it heard. */
  const kept = (page: Browser) => page.evaluate<string>("document.documentElement.outerHTML + location.href + document.title + JSON.stringify([history.state, { ...localStorage }, { ...sessionStorage }])");
  const all = async (page: Browser) => (await kept(page)) + (await page.evaluate<string>("heard.join()"));
  /** Presses a button by the page itself: what comes in above one moves it from under a mouse. */
  const press = async (page: Browser, selector: string) => {
    const it = `document.querySelector(${JSON.stringify(selector)})`;
    await page.wait(`${it} !== null && !${it}.disabled`);
    await page.evaluate(`${it}.click()`);
  };
  const reached = () => its.page(({ address, ctx }) => address.check({ url: front.url, take: true }, ctx));
  const opens = (name: string, more: string[] = []) => chat(its, name, [calls(OPEN_TOOL), "The card is here.", ...more]);
  /** Everything under `folder`, as text. */
  const filesIn = (folder: string): [string, string][] =>
    readdirSync(folder, { recursive: true, withFileTypes: true }).flatMap((each) => (each.isFile() ? [[join(each.parentPath, each.name), readFileSync(join(each.parentPath, each.name), "latin1")] as [string, string]] : []));
  before(async () => {
    gate = await freePort();
    its = await pi({ mobile: { port: gate } });
    front = await namedFront(() => (down ? "HTTP/1.1 502 Bad Gateway\r\nConnection: close\r\n\r\n" : gate));
  });
  after(async () => {
    for (const page of pages) await page.close();
    await front.close();
    await its.roam.close();
  });

  it("goes from one missing thing to a paired phone, and its code is nowhere but in the tab where it was asked for", async () => {
    const logged: string[] = [];
    const [write, writeError] = [process.stdout.write, process.stderr.write];
    process.stdout.write = ((words: string | Uint8Array, ...more: []) => (logged.push(String(words)), write.call(process.stdout, words, ...more))) as never;
    process.stderr.write = ((words: string | Uint8Array, ...more: []) => (logged.push(String(words)), writeError.call(process.stderr, words, ...more))) as never;
    try {
      const talk = await opens("Set up my phone", [calls(STATUS_TOOL), "One phone is paired."]);
      const eve = await person(its.roam.server, { name: "Eve", in: [talk.project as never], role: "admin" }, context);
      await talk.say("Set up Oppi on my phone.");
      await talk.came();
      const [mine, second, theirs] = [await open(talk.path), await open(talk.path), await open(talk.path, { who: eve })];
      await mine.wait(has("The agent of “Set up my phone” opened this."));
      await mine.wait(has("Tailscale isn't on this computer."));
      assert.equal(await mine.evaluate("document.querySelector('[data-oppi-card] [data-oppi-new-code]')"), null);
      await theirs.wait(has("Only the person this Pi was set up for can do this."));
      assert.equal(await theirs.evaluate("document.querySelectorAll('[data-oppi-card] button, [data-oppi-card] a').length"), 0);
      await press(mine, "[data-oppi-card] [data-oppi-own]");
      await mine.type("[data-oppi-card] [data-oppi-address]", front.url);
      await mine.enter();
      await mine.wait("document.querySelector('[data-oppi-card] [data-oppi-new-code]')?.disabled === false");
      // Nothing is made before the press.
      assert.equal(await state(its, "pairing", "code", (code) => ({ code })).then(({ code }) => code), null);
      await press(mine, "[data-oppi-card] [data-oppi-new-code]");
      await mine.wait("document.querySelector('[data-oppi-card] [data-oppi-code] svg') !== null");
      await second.wait(has("it can't be shown again"));
      await mine.evaluate("void (navigator.clipboard.writeText = async (text) => void (globalThis.copied = text))");
      await press(mine, "[data-oppi-stuck]");
      await press(mine, "[data-oppi-link]");
      await mine.wait("globalThis.copied !== undefined");
      const link = await mine.evaluate<string>("globalThis.copied");
      const secrets = [inviteIn(link).pairingToken, new URL(link).searchParams.get("invite")!.slice(0, 40)];
      const nowhere = (what: string, text: string) => {
        for (const secret of secrets) assert.ok(!text.includes(secret), `the code is in ${what}`);
      };
      // The device store has the one-use word of an unused invite, whoever made it, in a file only its owner may read.
      const store = join(its.data(), "oppi.mobile/devices.json");
      assert.equal(statSync(store).mode & 0o077, 0);
      const look = async (unused: boolean) => {
        nowhere("the page of somebody who reads the chat", await all(theirs));
        nowhere("another tab of the owner's", await all(second));
        for (const who of [its.ann, eve]) nowhere("the chat", JSON.stringify(await talk.entries(who)));
        for (const [file, text] of [...filesIn(its.data()), ...filesIn(its.roam.server.home)]) if (!unused || file !== store) nowhere(file, text);
        nowhere("a log", logged.join(""));
      };
      // What is kept of a page's wire is really read here.
      assert.match(await all(theirs), /The card is here/);
      assert.ok(filesIn(its.data()).some(([, text]) => text.includes("The card is here")));
      await look(true);
      const phone = await scripted(its, "Ann's iPhone").pair(link);
      assert.equal(phone.status, 200);
      await mine.wait(has("“Ann's iPhone” is paired."));
      await mine.wait(has("Turn on Alerts in Settings, Oppi."));
      assert.equal(await mine.evaluate("document.querySelector('[data-oppi-code]')"), null);
      assert.doesNotMatch(await all(theirs), /Ann's iPhone/);
      // The agent looks once more, with the code used a moment ago.
      await talk.say("Is it done?");
      const [, again] = await talk.came(2);
      assert.match(again!, /1 device is paired\./);
      assert.doesNotMatch(again!, /iPhone/);
      await look(false);
      nowhere("what the tab keeps after it was used", await kept(mine));
      // The one place it went: the answer to the press.
      assert.ok((await all(mine)).includes(secrets[1]!));
      // On the phone the call is a line, with nothing of the card.
      const shown = await fetch(`http://127.0.0.1:${its.roam.server.port}/x/oppi.mobile/workspaces/${talk.project}/sessions/${talk.session}/trace-outline`, { headers: { authorization: `Bearer ${phone.json.accessToken}` } });
      const outline = await shown.text();
      assert.equal(shown.status, 200, outline);
      nowhere("the phone's chat", outline);
      for (const page of [mine, second, theirs]) {
        await page.leave();
        assert.deepEqual(page.errors, []);
      }
    } finally {
      [process.stdout.write, process.stderr.write] = [write, writeError];
    }
  });

  it("shows an old card as things are now, waits for a code that takes long, and lets the owner answer a device there", async () => {
    await reached();
    const talk = await opens("Another day");
    await talk.say("Pair my iPad.");
    await talk.came();
    const page = await open(talk.path);
    await page.wait("document.querySelector('[data-oppi-card] [data-oppi-new-code]')?.textContent === 'Show code'");
    assert.equal(await page.evaluate("document.querySelector('[data-oppi-card] [data-oppi-code]')"), null);
    // Right after a start of Pi Roam a code can take some seconds: the button waits, and says nothing is wrong.
    await page.evaluate("void (globalThis.slow = 2000)");
    await press(page, "[data-oppi-card] [data-oppi-new-code]");
    await page.wait("document.querySelector('[data-oppi-card] [data-oppi-new-code]')?.getAttribute('aria-busy') === 'true'");
    assert.equal(await page.evaluate("document.querySelector('[data-oppi-card] [role=alert]')"), null);
    await page.evaluate("void (globalThis.slow = 0)");
    await page.wait("document.querySelector('[data-oppi-card] [data-oppi-code] svg') !== null");
    const tablet = scripted(its, "Ann's iPad", { showsApprovalCode: true });
    const { json } = await tablet.pair((await oppiPair(its)).url);
    await page.wait(has(`Say yes only if your new device shows ${json.approvalCode.slice(0, 3)} ${json.approvalCode.slice(3)}.`));
    await press(page, "[data-oppi-card] [data-oppi-yes]");
    await until("the yes", async () => (await tablet.poll()) === 200);
    await page.wait("document.querySelector('[data-oppi-card] [data-oppi-waiting]') === null");
    await page.leave();
    assert.deepEqual(page.errors, []);
  });

  it("says when the address answers again, and leaves what another card came to with that one", async () => {
    await reached();
    const talk = await opens("Doesn't connect", [calls(OPEN_TOOL), "Another card."]);
    await talk.say("Pair my phone.");
    await talk.came();
    await talk.say("It doesn't connect any more.");
    await talk.came(2);
    const page = await open(talk.path);
    await page.wait("document.querySelectorAll('[data-oppi-card] [data-oppi-new-code]').length === 2");
    const words = (at: number) => page.evaluate<string>(`document.querySelectorAll('[data-oppi-card]')[${at}].textContent`);
    await press(page, "[data-oppi-card] [data-oppi-new-code]");
    await page.wait("document.querySelector('[data-oppi-card] [data-oppi-code] svg') !== null");
    await page.evaluate("void (navigator.clipboard.writeText = async (text) => void (globalThis.copied = text))");
    await press(page, "[data-oppi-stuck]");
    await press(page, "[data-oppi-link]");
    await page.wait("globalThis.copied !== undefined");
    const phone = scripted(its, "Ann's old iPhone");
    if ((await phone.pair(await page.evaluate<string>("globalThis.copied"))).status === 202) {
      const [waiting] = await state(its, "pairing", "waiting", (all) => all.length && all);
      await its.page(({ pairing, ctx }) => pairing.answer({ approval: waiting.approval, yes: true }, ctx));
      await until("the yes", async () => (await phone.poll()) === 200);
    }
    await page.wait(has("“Ann's old iPhone” is paired."));
    await page.wait(has("Turn on Alerts in Settings, Oppi."));
    assert.doesNotMatch(await words(1), /is paired\.\s*Not you|Turn on Alerts|again/);
    down = true;
    await its.page(({ address, ctx }) => address.check({}, ctx));
    await page.wait("document.querySelectorAll('[data-oppi-card] [data-oppi-status=bad]').length === 2");
    assert.doesNotMatch(await words(0), /Turn on Alerts/);
    down = false;
    await page.wait("[...document.querySelectorAll('[data-oppi-card]')].every(({ textContent }) => textContent.includes('Your phone can reach this Pi again.'))");
    assert.equal(await page.evaluate("document.querySelectorAll('[data-oppi-card] [data-oppi-new-code]')[1].textContent"), "Show code");
    await page.leave();
    assert.deepEqual(page.errors, []);
  });

  it("leaves an address that was taken away alone until a press, and takes the one whose missing command it showed", async (test) => {
    const port = await freePort();
    const own = await pi({ mobile: { port } });
    const named = certificate(NAME);
    named.trust();
    const tailnet = await httpsFront(named, () => port);
    names.set(NAME, tailnet.port);
    const opened: Browser[] = [];
    test.after(async () => {
      for (const page of opened) await page.close();
      await tailnet.close();
      await own.roam.close();
    });
    const url = `https://${NAME}:8443`;
    const inUse = async () => (await own.settings())?.address?.url;
    /** Longer than two looks of an open page. */
    const looks = () => wait(9_000);
    own.tailscale.there(true);
    own.tailscale.serve(serving({ 8443: `http://127.0.0.1:${port}` }));
    await own.page(({ address, ctx }) => address.check({ url, take: true }, ctx));
    assert.equal(await inUse(), url);
    const talk = await chat(own, "Long ago", [calls(OPEN_TOOL), "The card is here."]);
    await talk.say("Set up Oppi.");
    await talk.came();
    // Phone access is closed; Tailscale still leads here.
    await own.page(({ address, ctx }) => address.useFile(ctx));
    await until("the address gone", async () => (await inUse()) === undefined);
    // Later, when nobody here knows of an earlier try: an open page tries what it finds.
    await own.roam.restart();
    const card = await openPage(own, { path: talk.path });
    const page = await openPage(own);
    opened.push(card, page);
    for (const each of opened) await each.wait("document.querySelector('[data-oppi-use]') !== null");
    await looks();
    assert.equal(await inUse(), undefined);
    await closed(port);
    // The command is missing now, and both show it: who runs it is setting up.
    own.tailscale.serve({});
    for (const each of opened) await each.wait("document.querySelector('[data-oppi-command]') !== null");
    own.tailscale.serve(serving({ 8443: `http://127.0.0.1:${port}` }));
    await until("taken by itself", async () => (await inUse()) === url);
    // Taken away again under the open card, it stays away until the press.
    await wait(1_000);
    await own.page(({ address, ctx }) => address.useFile(ctx));
    for (const each of opened) await each.wait("document.querySelector('[data-oppi-use]') !== null");
    await looks();
    assert.equal(await inUse(), undefined);
    await card.evaluate("document.querySelector('[data-oppi-use]').click()");
    await until("taken by the press", async () => (await inUse()) === url);
    await card.wait("document.querySelector('[data-oppi-new-code]') !== null");
  });

  it("forgets that it was setting up once that was done in another tab, and goes on trying an address it offers beside the one in use", async (test) => {
    const port = await freePort();
    const own = await pi({ mobile: { port } });
    const named = certificate(NAME);
    named.trust();
    let tries = 0;
    const tailnet = await httpsFront(named, () => ((tries += 1), port));
    names.set(NAME, tailnet.port);
    const other = await namedFront(() => port);
    let page: Browser | undefined;
    test.after(async () => {
      await page?.close();
      await tailnet.close();
      await other.close();
      await own.roam.close();
    });
    const inUse = async () => (await own.settings())?.address?.url;
    const take = (url: string) => own.page(({ address, ctx }) => address.check({ url, take: true }, ctx));
    const seen = (as: "hidden" | "visible") => page!.evaluate(`void Object.defineProperty(document, "visibilityState", { configurable: true, get: () => "${as}" })`);
    own.tailscale.there(true);
    page = await openPage(own);
    await page.wait("document.querySelector('[data-oppi-command]') !== null");
    await seen("hidden");
    // Done in another tab, and phone access closed again there; Tailscale still leads here.
    own.tailscale.serve(serving({ 8443: `http://127.0.0.1:${port}` }));
    await take(`https://${NAME}:8443`);
    await page.wait("document.querySelector('[data-oppi-change]') !== null");
    await own.page(({ address, ctx }) => address.useFile(ctx));
    await page.wait("document.querySelector('[data-oppi-change]') === null");
    await seen("visible");
    await page.wait("document.querySelector('[data-oppi-use]') !== null");
    await wait(9_000);
    assert.equal(await inUse(), undefined);
    // An offer that was tried once only can't be saved any more after some minutes.
    await take(other.url);
    await page.wait("document.querySelector('[data-oppi-change]') !== null");
    await page.evaluate("document.querySelector('[data-oppi-change]').click()");
    await page.wait("document.querySelector('[data-oppi-save]') !== null");
    const before = tries;
    await until("another try", () => tries > before + 1);
    assert.equal(await inUse(), other.url);
  });

  it("has no button that can't work on a page opened inside the app", async () => {
    await reached();
    const talk = await opens("On the phone");
    await talk.say("Set up Oppi.");
    await talk.came();
    const page = await open(talk.path, { provider: "oppi.mobile" });
    await page.wait(has("Pi Roam's page inside the Oppi app can't."));
    assert.equal(await page.evaluate("document.querySelectorAll('[data-oppi-card] button').length"), 0);
  });

  it("draws the code at least 400 pixels wide where there is room and never under 280, sharp, and all of it in sight after the press", async () => {
    await reached();
    const talk = await chat(its, "Large", [calls(OPEN_TOOL), "The card is here.\n\n1. Install the app.\n2. Press Show code.\n3. Scan it.\n\nThen say yes on the other phone when it asks.\n\nYou are done when your projects show."]);
    await talk.say("Pair a phone.");
    await talk.came();
    for (const [size, least] of [[{ width: 1440, height: 900, phone: false }, 400], [{ width: 1280, height: 620, phone: false }, 280], [{ width: 390, height: 844, phone: true }, 280]] as const) {
      const page = await open(talk.path, { size });
      await press(page, "[data-oppi-card] [data-oppi-new-code]");
      await page.wait("document.querySelector('[data-oppi-scan] svg') !== null");
      await wait(500);
      // All of it is in sight at once, without scrolling.
      assert.deepEqual(await page.evaluate("(() => { const { x, top, bottom, width, height } = document.querySelector('[data-oppi-scan] svg').getBoundingClientRect(); return [[x + 2, top + 2], [x + width - 2, bottom - 2]].map(([x, y]) => document.elementFromPoint(x, y)?.closest('[data-oppi-scan]') != null && height > 0); })()"), [true, true], `${size.width} by ${size.height}`);
      const { width } = await page.box("[data-oppi-scan] svg");
      const [squares, dots, card] = await page.evaluate<number[]>("[document.querySelector('[data-oppi-scan] svg').viewBox.baseVal.width, devicePixelRatio, document.querySelector('[data-oppi-card]').getBoundingClientRect().width]");
      assert.ok(width >= least && width <= card!, `${width} of ${card}`);
      const each = (width * dots!) / squares!;
      assert.ok(Math.abs(each - Math.round(each)) < 0.02, `${each} dots`);
    }
  });
});
