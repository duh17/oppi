// Development only: every state of the page "Oppi" in Pi's Settings and of the card in a chat with made-up data, as pictures. A real Pi Roam in this
// process, a made-up Tailscale, and a browser (CHROMIUM_BIN):
//   PI_ROAM_BROWSER_TESTS=1 CHROMIUM_BIN=… node --import ./test/home.ts --import @earendil-works/pi-roam/v1/testing/register scripts/dev-setup.ts <folder> [pattern of the states wanted]
import { mkdirSync, writeFileSync } from "node:fs";
import { createServer } from "node:net";
import { join } from "node:path";
import { BACKGROUND_CONTEXT as context, Person, type WorkspaceId, withTicks } from "@earendil-works/pi-roam/v1";
import { type Browser, person, type Viewport } from "@earendil-works/pi-roam/v1/testing";
import { ProjectIcons } from "../icons/contract.ts";
import { OPEN_TOOL } from "../pairing/help-contract.ts";
import { certificate, httpsFront, names, serving } from "../test/front.ts";
import { GLOBAL } from "../test/roam.ts";
import { freePort } from "../test/port.ts";
import { calls, chat, openPage, oppiPair, type Pi, pi, scripted, state, until, wait } from "../test/setup.ts";

const [folder = "/tmp/oppi-setup", only = ""] = process.argv.slice(2);
mkdirSync(folder, { recursive: true });
const NAME = "orchard-mac.example.ts.net";
const OTHER = "pi.orchard.example";
const DESK: Viewport = { width: 1280, height: 900, phone: false };
const HAND: Viewport = { width: 390, height: 844, phone: true };

type Look = { readonly pi: Pi; readonly page: Browser; readonly gate: number };
/** `card`: in a chat whose agent opened the card. `guest`: as somebody else who reads that. */
type State = { readonly card?: boolean; readonly guest?: boolean; readonly files?: Parameters<typeof pi>[0]; before?(look: Omit<Look, "page">): Promise<void>; readonly path?: string; readonly provider?: string; see?(look: Look): Promise<void>; readonly shows: string };
const has = (words: string) => `document.body.textContent.replaceAll('\\u202f', ' ').includes(${JSON.stringify(words)})`;
const tailscale = (more?: object) => async ({ pi }: Omit<Look, "page">) => {
  pi.tailscale.there(true);
  if (more) pi.tailscale.status(more);
};
/** An address by Tailscale that leads here, saved. */
const reached = async ({ pi, gate }: Omit<Look, "page">) => {
  pi.tailscale.there(true);
  pi.tailscale.serve(serving({ 8443: `http://127.0.0.1:${gate}` }));
  const tried = await pi.page(({ address, ctx }) => address.check({ url: `https://${NAME}:8443`, take: true }, ctx));
  if (tried.result !== "here") throw new Error(`the made-up address: ${tried.result}`);
  await state(pi, "address", "now", ({ url }) => url);
};
/** Pairs a phone by `link`, with a yes when it needs one. */
const pairs = async ({ pi }: Omit<Look, "page">, name: string, link: string) => {
  const phone = scripted(pi, name);
  if ((await phone.pair(link)).status !== 202) return;
  const [its] = await state(pi, "pairing", "waiting", (all) => all.length && all);
  await pi.page(({ pairing, ctx }) => pairing.answer({ approval: its.approval, yes: true }, ctx));
  while ((await phone.poll()) !== 200) await wait(50);
};
const withPhones = async (look: Omit<Look, "page">) => {
  await reached(look);
  for (const name of ["Ann's iPhone", "iPad mini"]) await pairs(look, name, (await oppiPair(look.pi)).url);
  await state(look.pi, "pairing", "devices", (all) => all.length === 2);
};
const typed = (url: string) => async ({ page }: Look) => {
  await page.click("[data-oppi-own]");
  await page.type("[data-oppi-address]", url);
  await page.enter();
};
const RELAY = "https://push.example.com";
/** A chat as it goes: what is missing, a yes, the card. */
const talks = async ({ pi, gate }: Omit<Look, "page">) => {
  const command = `tailscale serve --bg --https=8443 http://127.0.0.1:${gate}`;
  const talk = await chat(pi, "Set up my phone", [`Oppi is installed. Your phone reaches this Pi through Tailscale, which runs here as orchard-mac. One command is missing. Shall I run it?\n\n\`\`\`sh\n${command}\n\`\`\``, calls(OPEN_TOOL), "The card is above. It checks the address by itself. Then press Show code there and scan it with your iPhone."]);
  await talk.say("Install the plugin npm:oppi-roam and set up Oppi on my phone.");
  await until("the first answer", async () => (await talk.entries()).length > 1);
  await wait(300);
  await talk.say("Yes.");
  await talk.came();
  return talk;
};
/** Shows the code in the card, and answers its link. */
const codeInCard = async (look: Look) => {
  await code(look);
  await look.page.evaluate("void (navigator.clipboard.writeText = async (text) => void (globalThis.copied = text))");
  for (const button of ["stuck", "link", "stuck"]) await look.page.evaluate(`new Promise((done) => { document.querySelector("[data-oppi-${button}]").click(); setTimeout(done, 100); })`);
  return look.page.evaluate<string>("globalThis.copied");
};
const code = async ({ page }: Look) => {
  await page.wait("document.querySelector('[data-oppi-new-code]')?.disabled === false");
  await page.click("[data-oppi-new-code]");
  await page.wait("document.querySelector('[data-oppi-code] svg') !== null");
};
const waits = (name: string, more?: object) => async (look: Omit<Look, "page">) => {
  await withPhones(look);
  await scripted(look.pi, name, more).pair((await oppiPair(look.pi)).url);
};
const extra = ({ pi }: Omit<Look, "page">, name: string, on: boolean) => pi.page(({ extras, ctx }) => extras.choose({ name, on }, ctx));
/** Three projects with icons, which are on or not. */
const gardens = (on: boolean) => async (look: Omit<Look, "page">) => {
  const { roam, ann } = look.pi;
  await extra(look, "icons", true);
  for (const [name, icon] of [["Orchard", { kind: "emoji", value: "🍎" }], ["Greenhouse", { kind: "emoji", value: "🌱" }], ["Reviews", { kind: "symbol", name: "checkmark.seal" }]] as const) {
    const { workspace } = await roam.at(ann, GLOBAL, (held, ctx) => held.makeWorkspace({ kind: "pi.coding.project", name, input: { folder: roam.server.home } }, ctx));
    await roam.as(ann, async (ctx) => (await ctx.get(ProjectIcons, {})).choose({ project: workspace as WorkspaceId, icon }, ctx));
  }
  await extra(look, "icons", on);
};
/** Opens it where the page is narrow and keeps it away. */
const sidebar = async ({ page }: Look) => {
  await page.wait(has("What do you want to do?"));
  await page.evaluate("void (innerWidth < 700 && document.elementFromPoint(28, 26).closest('button, a').click())");
  await page.wait("document.querySelectorAll('[data-coding-row]').length > 2");
};

const STATES: Record<string, State> = {
  "01-no-tailscale": { shows: "Tailscale isn't on this computer." },
  "02-not-running": { before: async ({ pi }) => { pi.tailscale.there(true); writeFileSync(join(pi.tailscale.dir, "fails"), "failed to connect to local Tailscale service; is Tailscale running?\n"); }, shows: "it isn't running" },
  "03-switched-off": { before: tailscale({ BackendState: "Stopped" }), shows: "switched off" },
  "04-signed-out": { before: tailscale({ BackendState: "NeedsLogin" }), shows: "signed out" },
  "05-needs-approval": { before: tailscale({ BackendState: "NeedsMachineAuth" }), shows: "waits to be let in" },
  "06-no-names": { before: tailscale({ CurrentTailnet: { MagicDNSEnabled: false } }), shows: "has no names" },
  "07-no-certificates": { before: tailscale({ CertDomains: null }), shows: "makes no certificates" },
  "08-too-old": { before: tailscale({ Version: "1.40.0" }), shows: "too old" },
  "09-unknown-answer": { before: tailscale({ BackendState: "Dreaming" }), shows: "doesn't know" },
  "10-one-command": { before: tailscale(), shows: "One command is missing" },
  "11-another-port": { before: async (look) => { await tailscale()(look); look.pi.tailscale.serve(serving({ 8443: "http://127.0.0.1:3000" })); }, shows: "--https=443" },
  "12-served-not-yet-here": { before: async (look) => { await tailscale()(look); look.pi.tailscale.serve(serving({ 8443: `http://127.0.0.1:${look.gate}` })); names.set(NAME, 9); }, shows: "Nothing answers at" },
  "13-own-certificate": { see: async (look) => typed(`https://localhost:${stranger.port}`)(look), shows: "certificate of" },
  "14-own-roams-port": { before: async ({ pi }) => void (roamPort = pi.roam.server.port), see: async (look) => typed(`https://localhost:${toRoam.port}`)(look), shows: "Pi Roam's own port" },
  "15-own-elsewhere": { see: async (look) => typed(`https://localhost:${elsewhere.port}`)(look), shows: "leads somewhere else" },
  "16-own-nothing-behind": { see: async (look) => typed(`https://localhost:${nothing.port}`)(look), shows: "nothing runs where it leads" },
  "17-own-no-https": { see: async ({ page }) => { await page.click("[data-oppi-own]"); await page.type("[data-oppi-address]", "http://pi.example.com"); await page.enter(); }, shows: "must begin with https" },
  "18-own-only-on-this-computer": { see: async (look) => typed(onlyHere.url)(look), shows: "it works only on this computer" },
  "19-leads-here-not-in-use": { before: async (look) => { await tailscale()(look); look.pi.tailscale.serve(serving({ 8443: `http://127.0.0.1:${look.gate}` })); }, shows: "Use this address" },
  "20-reached-nobody-paired": { before: reached, shows: "None yet." },
  "21-code": { before: reached, see: code, shows: "Valid for" },
  "22-code-cant-scan": { before: reached, see: async (look) => { await code(look); await look.page.click("[data-oppi-stuck]"); }, shows: "Copy link" },
  "23-paired": { before: reached, see: async (look) => { await code(look); await look.page.evaluate("void (navigator.clipboard.writeText = async (text) => void (globalThis.copied = text))"); await look.page.click("[data-oppi-stuck]"); await look.page.click("[data-oppi-link]"); await pairs(look, "Ann's iPhone", await look.page.evaluate<string>("globalThis.copied")); }, shows: "Not you? Unpair it in the list" },
  "24-devices": { before: withPhones, shows: "iPad mini" },
  "25-waits-shows-code": { before: waits("Ben's iPhone", { showsApprovalCode: true }), shows: "only if your new device shows" },
  "26-waits-older-app": { before: waits("Ben's iPhone"), shows: "This device shows no code." },
  "27-rename": { before: withPhones, see: async ({ page }) => page.click("[data-oppi-rename]"), shows: "Only this page shows it" },
  "28-unpair": { before: withPhones, see: async ({ page }) => { await page.click("[data-oppi-unpair]"); await page.wait("document.querySelector('[data-oppi-unpair-ask]') !== null"); }, shows: "It is disconnected at once" },
  "30-change": { before: withPhones, see: async ({ page }) => page.click("[data-oppi-change]"), shows: "For a reverse proxy" },
  "31-change-ask": { before: withPhones, see: async ({ page }) => { await page.click("[data-oppi-change]"); await page.type("[data-oppi-address]", `https://${OTHER}:${second.port}`); await page.enter(); await page.wait("document.querySelector('[data-oppi-save]') !== null"); await page.click("[data-oppi-save]"); await page.wait("document.querySelector('[data-oppi-keeps]') !== null"); }, shows: "keep the old address" },
  "32-open-to-the-internet": { before: async (look) => { await withPhones(look); look.pi.tailscale.serve(serving({ 8443: `http://127.0.0.1:${look.gate}` }, [8443])); }, shows: "so can the whole internet" },
  "33-port-taken": { before: async ({ gate }) => void (taken = createServer().listen(gate, "127.0.0.1")), shows: "Another program" },
  "34-address-broken": { before: async (look) => { await withPhones(look); names.set(NAME, 9); }, see: async ({ page }) => page.click("[data-oppi-check]"), shows: "Nothing answers at" },
  "35-older-mapping": { before: async (look) => { await withPhones(look); names.set(NAME, older.port); look.pi.tailscale.serve(serving({ 8443: "http://127.0.0.1:8795" })); }, see: async ({ page }) => page.click("[data-oppi-check]"), shows: "Tailscale sends it to port 8795" },
  "36-tailscale-beside-own": { before: async (look) => { await look.pi.page(({ address, ctx }) => address.check({ url: `https://${OTHER}:${second.port}`, take: true }, ctx)); await state(look.pi, "address", "now", ({ url }) => url); await tailscale()(look); look.pi.tailscale.serve(serving({ 8443: `http://127.0.0.1:${look.gate}` })); }, see: async ({ page }) => { await page.click("[data-oppi-change]"); await page.wait("document.querySelector('[data-oppi-found]') !== null"); }, shows: "leads to this Pi too" },
  "40-by-files": { files: { mobile: { url: `https://${NAME}:8443` }, alerts: { relay: RELAY } }, before: async (look) => { names.set(NAME, front.port); await tailscale()(look); look.pi.tailscale.serve(serving({ 8443: `http://127.0.0.1:${look.gate}` })); }, shows: "From your file oppi.mobile.alerts.json" },
  "41-chosen-over-files": { files: { mobile: { url: "https://pi.example.com" }, alerts: { relay: RELAY } }, before: async (look) => { await reached(look); await look.pi.page(({ address, ctx }) => address.save({ url: `https://${NAME}:8443` }, ctx)); await look.pi.page(({ alerts, ctx }) => alerts.choose({ relay: null }, ctx)); }, shows: "Turned off here" },
  "42-alerts-on": { before: async (look) => { await withPhones(look); await look.pi.page(({ alerts, ctx }) => alerts.choose({ relay: "https://push.oppi.chaosdonkey.dev" }, ctx)); }, shows: "One thing is left" },
  "43-own-relay": { before: withPhones, see: async ({ page }) => page.click("[data-oppi-own-relay]"), shows: "you built and signed yourself" },
  "44-extras-off": { before: withPhones, shows: "They replace the folder" },
  "45-extras-on": { before: async (look) => { await withPhones(look); for (const name of ["questions", "icons", "mcpViews"]) await extra(look, name, true); }, shows: "nothing is lost" },
  "46-extras-by-files": { files: { mobile: { questions: false } }, before: async (look) => { await look.pi.write("oppi.mobile.icons.json", { off: true }); await extra(look, "questions", true); }, shows: "What is chosen here counts until that changes in the file" },
  "47-sidebar-icons-off": { before: gardens(false), path: "/?app=pi.coding.app", see: sidebar, shows: "Greenhouse" },
  "48-sidebar-icons-on": { before: gardens(true), path: "/?app=pi.coding.app", see: sidebar, shows: "Greenhouse" },
  "50-settings-row": { before: withPhones, path: "/-/~settings?app=pi.coding.app", see: async ({ page }) => { await page.wait("document.querySelector('[data-oppi-row]') !== null"); await page.evaluate("document.querySelector('[data-oppi-row]').scrollIntoView({ block: 'center' })"); }, shows: "2 devices" },
  "51-inbox-notice": { before: async (look) => { await reached(look); await scripted(look.pi, "Ann's iPhone").pair((await oppiPair(look.pi)).url); await wait(1500); }, path: "/-/~inbox?app=pi.coding.app", shows: "“Ann's iPhone”." },
  "52-inbox-notice-open": { before: async (look) => { await reached(look); await scripted(look.pi, "Ann's iPhone").pair((await oppiPair(look.pi)).url); await wait(1500); }, path: "/-/~inbox?app=pi.coding.app", see: async ({ page }) => { await page.wait(has("“Ann's iPhone”.")); await page.evaluate("document.querySelector('[data-coding-inbox-row]').click()"); }, shows: "It's mine" },
  "37-first-open-to-the-internet": { before: async (look) => { await tailscale()(look); look.pi.tailscale.serve(serving({ 8443: `http://127.0.0.1:${look.gate}` }, [8443])); }, shows: "So it isn't in use yet." },
  "60-card-no-tailscale": { card: true, shows: "Tailscale isn't on this computer." },
  "61-card-one-command": { card: true, before: tailscale(), shows: "One command is missing. " },
  "73-card-use-this-address": { card: true, before: async (look) => { await tailscale()(look); look.pi.tailscale.serve(serving({ 8443: `http://127.0.0.1:${look.gate}` })); }, shows: "Use this address" },
  "62-card-show-code": { card: true, before: reached, shows: "Show code" },
  "63-card-code": { card: true, before: reached, see: code, shows: "Only you see this code" },
  "64-card-cant-scan": { card: true, before: reached, see: async (look) => { await code(look); await look.page.evaluate("document.querySelector('[data-oppi-stuck]').click()"); }, shows: "Copy link" },
  "65-card-paired": { card: true, before: reached, see: async (look) => { await pairs(look, "Ann's iPhone", await codeInCard(look)); }, shows: "Turn on Alerts in Settings, Oppi." },
  "66-card-waits": { card: true, before: withPhones, see: async (look) => { await scripted(look.pi, "Ben's iPhone", { showsApprovalCode: true }).pair(await codeInCard(look)); }, shows: "only if your new device shows" },
  "67-card-code-in-another-tab": { card: true, before: async (look) => { await reached(look); await oppiPair(look.pi); }, shows: "it can't be shown again" },
  "68-card-address-broken": { card: true, before: async (look) => { await withPhones(look); names.set(NAME, 9); }, shows: "Nothing answers at" },
  "69-card-open-to-the-internet": { card: true, before: async (look) => { await tailscale()(look); look.pi.tailscale.serve(serving({ 8443: `http://127.0.0.1:${look.gate}` }, [8443])); }, shows: "So it isn't in use yet." },
  "72-card-reached-again": { card: true, before: async (look) => { await withPhones(look); }, see: async ({ pi, page }) => { names.set(NAME, 9); await pi.page(({ address, ctx }) => address.check({}, ctx)); await page.wait(has("Nothing answers at")); names.set(NAME, front.port); }, shows: "Your phone can reach this Pi again." },
  "70-card-somebody-else": { card: true, guest: true, before: withPhones, shows: "Only the person this Pi was set up for can do this." },
  "71-card-inside-the-app": { card: true, before: withPhones, provider: "oppi.mobile", shows: "inside the Oppi app can't" },
  "53-inside-the-app": { before: withPhones, provider: "oppi.mobile", shows: "inside the Oppi app can't" },
};

const cert = certificate();
cert.trust();
let gateNow = 0;
let roamPort = 0;
let taken: ReturnType<typeof createServer> | undefined;
const says = (head: string) => `HTTP/1.1 ${head}\r\nConnection: close\r\n\r\n`;
const named = certificate(NAME);
named.trust();
const other = certificate(OTHER);
other.trust();
const [front, second, stranger, toRoam, elsewhere, nothing, older] = await Promise.all([
  httpsFront(named, () => gateNow),
  httpsFront(other, () => gateNow),
  httpsFront(certificate(), () => gateNow),
  httpsFront(cert, () => roamPort),
  httpsFront(cert, () => `${says("200 OK")}hello`),
  httpsFront(cert, () => says("502 Bad Gateway")),
  httpsFront(named, () => says("502 Bad Gateway")),
]);

names.set(OTHER, second.port);
const onlyHere = await httpsFront(cert, () => gateNow);

let failed = 0;
for (const [name, its] of Object.entries(STATES)) {
  if (!new RegExp(only).test(name)) continue;
  names.set(NAME, front.port);
  gateNow = await freePort();
  const mobile = { ...(its.files?.mobile ?? {}), port: gateNow };
  const made = await pi({ ...its.files, mobile });
  const look = { pi: made, gate: gateNow };
  try {
    await made.roam.as(made.ann, async (ctx) => withTicks(await ctx.get(Person, { person: made.ann.person }), "rename")?.renamePerson({ name: "Ann" }, ctx));
    await its.before?.(look);
    const talk = its.card ? await talks(look) : undefined;
    const path = talk?.path ?? its.path;
    const who = its.guest && talk ? await person(made.roam.server, { name: "Ben", in: [talk.project as never], role: "admin" }, context) : undefined;
    for (const [where, size] of [["1280", DESK], ["390", HAND]] as const) {
      const page = await openPage(made, { size, ...(who ? { who } : {}), ...(path ? { path } : {}), ...(its.provider ? { provider: its.provider } : {}) });
      await page.wait(talk ? "document.querySelector('[data-oppi-card]') !== null" : its.path ? "document.body.textContent.length > 100" : "document.querySelector('[data-oppi-page]') !== null");
      // What was found out moves what is below it: a click before that may miss.
      if (!its.path) {
        await page.wait("!document.querySelector('[data-oppi-status=wait]')");
        await wait(700);
      }
      if (!(await Promise.race([(its.see?.({ ...look, page }) ?? Promise.resolve()).then(() => true), wait(20_000).then(() => false)]))) console.log(`     ${name} ${where}: stopped at ${JSON.stringify(await page.evaluate("document.body.innerText.slice(0, 600)"))}`);
      const seen = await Promise.race([page.wait(has(its.shows)).then(() => true), wait(15_000).then(() => false)]);
      if (!seen) failed += 1;
      await wait(400);
      const tall = Math.min(2400, Math.max(size.height, await page.evaluate<number>("Math.max(document.documentElement.scrollHeight, (document.querySelector('[data-oppi-page]')?.getBoundingClientRect().bottom ?? 0) + scrollY + 40)")));
      if (!talk) await page.size({ ...size, height: Math.ceil(tall) });
      for (const scheme of ["light", "dark"] as const) {
        await page.colorScheme(scheme);
        await wait(350);
        const { data } = (await page.call("Page.captureScreenshot", { format: "png" })) as { data: string };
        writeFileSync(join(folder, `${name}-${where}-${scheme}.png`), Buffer.from(data, "base64"));
      }
      console.log(`${seen ? "ok  " : "FAIL"} ${name} ${where}${page.errors.length ? ` ${JSON.stringify(page.errors)}` : ""}`);
      if (page.errors.length) failed += 1;
      await page.close();
    }
  } catch (error) {
    failed += 1;
    console.log(`FAIL ${name}: ${error instanceof Error ? error.message : String(error)}`);
  }
  taken?.close();
  taken = undefined;
  await made.roam.close();
}
process.exit(failed ? 1 : 0);
