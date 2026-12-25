// What the page's objects share, once for the whole Pi: the newest invite and what became of it, the tries of an address,
// and the gate's door while one goes on. Nothing here asks who calls: `server.ts` does.

import { createServer } from "node:net";
import { type Context, type FacetHost, invalid, type JsonValue, type MessageData, type NativeWatchable, type PiRoamPrincipal, reportError, type RegistryTable, type RequestId, type Writable, contribute, untilAborted, uuidv7 } from "@earendil-works/pi-roam/v1";
import { Http, type HttpRequest, ServerCommands, ServerRuntime } from "@earendil-works/pi-roam/v1/server";
import { canonicalJson, type JsonRecord } from "../core/oppi.js";
import { lasting } from "../inbox/lasting.ts";
import type { Address } from "../phone/devices.ts";
import { FROM } from "../phone/gate.ts";
import { messages } from "../phone/messages.ts";
import { codeIn } from "../phone/pair-request.ts";
import { PairedPhones, PhoneSide } from "../phone/phones.ts";
import { BASE, oppiMobile } from "../plugin.ts";
import { isOnlyHere } from "./connection.ts";
import type { AddressNow, Checked, CodeNow, Tailscale, Waiting } from "./contract.ts";
import { Extras } from "./extras.ts";
import { Checking, composeChecking, Questions, reach } from "./reach.ts";
import { type Field, filesOf, isAddress, type PhoneSettings, Settings, SettingsStore } from "./settings.ts";
import { tailscaleNow } from "./tailscale.ts";

/** How long a found address can be saved. */
const FOUND_MS = 5 * 60_000;
/** How long the gate may take to open. */
const GATE_MS = 3_000;
/** How long a code waits for the decision whether Oppi was used here before, once the devices can be read. */
const DECIDED_MS = 5_000;

type Key = Extract<Parameters<(typeof messages)["message"]>[0], string>;
/** A refusal in the reader's words. */
export const refusal = (key: Key) => invalid("args", `oppi.mobile: ${key}`, { message: (messages.message as (key: Key) => MessageData)(key) });

/** `typed` as an address phones can have: https, a host and a port and no more, as an invite names it. */
export function addressFrom(typed: string): string {
  const text = typed.trim();
  const url = URL.parse(/^[a-z][a-z0-9+.-]*:\/\//i.test(text) ? text : `https://${text}`);
  // "pi.example.com." is the same name, spelled out.
  const host = url?.hostname.replace(/\.+$/, "");
  if (url === null || !host) throw refusal("addressNone");
  if (url.protocol !== "https:") throw refusal("addressHttps");
  if (url.username || url.password || url.search || url.hash || url.pathname !== "/") throw refusal("addressPlain");
  return `https://${host}${url.port ? `:${url.port}` : ""}`;
}
export const originOf = ({ url }: Address): string => new URL(url).origin;

/** Where a setting in force comes from. */
export const fromOf = (now: PhoneSettings, field: Field, value: unknown) => (now.chosen.includes(field) ? "page" : value === undefined ? "none" : "file");

/** The address in force. `roam`: Pi Roam's own port. */
export const addressNow = (now: PhoneSettings | undefined, core: Core | undefined, roam: number | undefined): AddressNow => ({
  url: now?.address ? originOf(now.address) : null,
  from: now ? fromOf(now, "address", now.address) : "none",
  file: now?.file.address ? originOf(now.file.address) : null,
  port: now?.port ?? 0,
  roam: roam ?? 0,
  portTaken: core?.portTaken ?? false,
  pages: now?.pages ?? false,
});

export type Core = {
  readonly checked: Checked | null;
  readonly code: CodeNow | null;
  readonly waiting: readonly Waiting[];
  /** Another program has our port, as far as was seen. */
  readonly portTaken: boolean;
  /** A new invite for one phone; the one before stops working. The only way there is one, for the page and `oppi-pair`. */
  newInvite(): Promise<{ readonly code: string; readonly link: string; readonly until: number }>;
  look(): Promise<Tailscale>;
  /** The request in Pi Roam's Inbox about the device that waits as `approval`, once it stands there. */
  asked(approval: string): RequestId | undefined;
  /** `visitor`: the page that asks. Without a saved address the gate is open during the try, and closes at once when it leaves. */
  check(visitor: object, asked: { readonly url?: string | undefined; readonly take?: boolean | undefined }, ctx: Context): Promise<Checked>;
  leave(visitor: object): void;
  save(url: string, ctx: Context): Promise<void>;
  otherPort(ctx: Context): Promise<void>;
};
export const PairingCore = oppiMobile.registry<Core, Core | undefined>("pairing-core", { version: 1 });
export const coreOf = (value: Core | undefined): Core => {
  if (value === undefined) throw refusal("notReady");
  return value;
};
const composeCore = (table: RegistryTable<Core>) => table[0]?.value;

const isFree = (port: number) =>
  new Promise<boolean>((resolve) => {
    const server = createServer().once("error", () => resolve(false));
    server.listen(port, "127.0.0.1", () => server.close(() => resolve(true)));
  });

export function pairingCore(host: FacetHost<PiRoamPrincipal>): void {
  host.serve(PairingCore, { compose: composeCore });
  host.serve(Checking, { compose: composeChecking });
  contribute(host, oppiMobile.id("pairing"), (own) => {
    const runtime = own.registry(ServerRuntime);
    const settings = own.registry(Settings);
    const phones = own.registry(PairedPhones);
    const side = own.registry(PhoneSide);
    const store = own.get(SettingsStore, {});
    const extras = own.get(Extras, {});
    const checking = own.writable(0);
    own.contribute(Checking, checking);
    const questions = new Questions();

    // The newest invite.
    type Invite = { readonly code: string; readonly until: number; open(): boolean; readonly known: ReadonlySet<string> };
    let invite: Invite | undefined;
    /** The approval of the device that used it, while it waits. */
    let waits: string | undefined;
    /** Until the newest runs out. */
    let running: NodeJS.Timeout | undefined;

    /** The tries under way, each with the page that asked: the gate is open for them alone while no address is saved. */
    const asking = new Map<AbortController, object>();
    const found = new Map<string, number>();
    const trying = new Map<string, Promise<Checked>>();
    let tries = 0;
    let looking: Promise<Tailscale> | undefined;

    const sideNow = () => {
      if (side.value === undefined) throw refusal("notReady");
      return side.value;
    };
    const settingsNow = () => {
      if (settings.value === undefined) throw refusal("notReady");
      return settings.value;
    };
    const end = (over: (visitor: object, mark: AbortController) => boolean) => {
      for (const [mark, visitor] of asking)
        if (over(visitor, mark)) {
          asking.delete(mark);
          mark.abort();
        }
      if (asking.size === 0) checking.set(0);
    };

    /** Whether the whole internet reaches `url`, which leads here. Only names of a tailnet can be opened so. */
    const openTo = async (url: string): Promise<Checked["open"]> => {
      const now = await tailscaleNow(settingsNow().port, url);
      const served = now.kind === "ready" ? now.served : undefined;
      if (served?.url === url) return served.open ? "yes" : undefined;
      return new URL(url).hostname.endsWith(".ts.net") ? "unknown" : undefined;
    };

    /** Tries `address` with the gate open. `take`: the caller's owner is at it, so a first one is saved. */
    const tryIt = async (visitor: object, address: Address, take: boolean, ctx: Context): Promise<Checked> => {
      const mark = new AbortController();
      // One that goes during the try was taken away on purpose.
      const first = take && settingsNow().address === undefined;
      try {
        const { port } = settingsNow();
        const { gate } = sideNow();
        const before = gate.value;
        asking.set(mark, visitor);
        checking.set((tries += 1));
        // One that couldn't open before is tried again now.
        const ready = () => gate.value?.port === port && (gate.value.open || gate.value !== before);
        for (const end = Date.now() + GATE_MS; !ready() && Date.now() < end; ) await new Promise((resolve) => setTimeout(resolve, 20));
        const url = originOf(address);
        const inUse = settingsNow().address;
        const result = gate.value?.port === port && gate.value.open ? await reach(address, questions, runtime.value.listening()?.port, mark.signal) : ("port" as const);
        // Only the first address is saved without a press, so only there it matters who else reaches it.
        const open = result === "here" && inUse === undefined ? await openTo(url) : undefined;
        const checked: Checked = { url, result, at: Date.now(), ...(open ? { open } : {}) };
        // Left meanwhile: nothing is saved behind anybody's back.
        if (result === "here" && asking.has(mark)) {
          found.set(url, checked.at);
          if (first && settingsNow().address === undefined && !open && !isOnlyHere(url)) await core.value.save(url, ctx);
        }
        // What another address came to says nothing about the one in use: only who asked is told.
        core.set({ ...core.value, ...(inUse === undefined || originOf(inUse) === url ? { checked } : {}), portTaken: result === "port" });
        return checked;
      } finally {
        end((_visitor, its) => its === mark);
      }
    };

    const core: Writable<Core> & { readonly value: Core } = own.writable<Core>({
      checked: null,
      code: null,
      waiting: [],
      portTaken: false,
      newInvite: async () => {
        const { address } = settingsNow();
        if (address === undefined) throw refusal("addressFirst");
        // A phone let in before that would pass for one from before the ticks of `extras.ts`.
        for (const end = Date.now() + DECIDED_MS; !extras.decided.value; await new Promise((resolve) => setTimeout(resolve, 20))) {
          sideNow().everPaired();
          if (Date.now() > end) throw refusal("notReady");
        }
        const made = sideNow().invite(address);
        const known = new Set([...(phones.value ?? []).map(({ device }) => device), ...core.value.waiting.map(({ approval }) => approval)]);
        invite = { code: uuidv7(), until: made.expiresAt, open: made.open, known };
        waits = undefined;
        clearTimeout(running);
        running = setTimeout(() => {
          const { code } = core.value;
          if (code?.state === "open") core.set({ ...core.value, code: { ...code, state: "gone" } });
        }, made.expiresAt - Date.now());
        core.set({ ...core.value, code: { code: invite.code, state: "open", name: "" } });
        return { code: invite.code, link: made.url, until: made.expiresAt };
      },
      asked: (approval) => side.value?.asked(approval),
      look: () =>
        (looking ??= (async () => {
          const { port, address } = settingsNow();
          const now = await tailscaleNow(port, address && originOf(address));
          const gate = sideNow().gate.value;
          const portTaken = gate?.port === port ? !gate.open : !(await isFree(port));
          if (portTaken !== core.value.portTaken) core.set({ ...core.value, portTaken });
          return now;
        })().finally(() => {
          looking = undefined;
        })),
      check: async (visitor, { url: typed, take = false }, ctx) => {
        const { address, file } = settingsNow();
        const url = typed === undefined ? undefined : addressFrom(typed);
        // One the file names keeps its certificate's pin.
        const target = [address, file.address].find((each) => each !== undefined && (url === undefined || originOf(each) === url)) ?? (url === undefined ? undefined : { url });
        if (target === undefined) throw refusal("addressNone");
        // A press never joins a try that saves nothing.
        const key = `${take} ${originOf(target)}`;
        const running = trying.get(key) ?? tryIt(visitor, target, take, ctx).finally(() => trying.delete(key));
        trying.set(key, running);
        return running;
      },
      leave: (visitor) => end((its) => its === visitor),
      save: async (url, ctx) => {
        if (Date.now() - (found.get(url) ?? 0) > FOUND_MS) throw refusal("addressTryFirst");
        const { file } = settingsNow();
        if (file.address !== undefined && originOf(file.address) === url) await store.drop({ field: "address" }, ctx);
        else await store.put({ field: "address", chosen: canonicalJson({ url }), file: filesOf(file).address }, ctx);
      },
      otherPort: async (ctx) => {
        const { file, port } = settingsNow();
        if (!core.value.portTaken) return;
        const roam = runtime.value.listening()?.port;
        for (let next = port + 1; next < port + 100 && next <= 65_535; next += 1)
          if (next !== roam && (await isFree(next))) {
            await store.put({ field: "port", chosen: canonicalJson(next), file: filesOf(file).port }, ctx);
            return core.set({ ...core.value, portTaken: false });
          }
        throw refusal("portNone");
      },
    });
    own.contribute(PairingCore, core);

    /** Reads again what became of the newest invite, and who waits. `event`: what open apps were just told. */
    const settle = (event: JsonRecord = {}) => {
      const waiting = (side.value?.waiting() ?? []).map(({ id, deviceName, source = "", showsCode, expiresAt }) => ({ approval: id, name: deviceName, from: source.replace(/(^| · )Code \d{6}$/, ""), code: codeIn(source), showsCode, until: expiresAt }));
      let { code } = core.value;
      if (invite !== undefined && code !== null && (code.state === "open" || code.state === "waiting") && !invite.open()) {
        const { known } = invite;
        if (waits === undefined) {
          const its = waiting.find(({ approval }) => !known.has(approval));
          if (its) {
            waits = its.approval;
            code = { ...code, state: "waiting", name: its.name };
          }
        }
        if (waits !== undefined && event.type === "pairing_approval_settled" && event.approvalId === waits && event.outcome !== "approved") code = { ...code, state: "declined" };
        else {
          const its = (phones.value ?? []).find(({ device, called }) => !known.has(device) && (waits === undefined || called === code?.name));
          if (its) code = { ...code, state: "paired", name: its.called };
        }
      }
      core.set({ ...core.value, waiting, code });
    };
    own.on(phones, () => settle());
    own.onLive(async (ctx: Context) => {
      const watch = await side.watch(ctx);
      let deaf = side.value?.hear(settle);
      watch.start(async () => {
        deaf?.();
        deaf = side.value?.hear(settle);
        settle();
      });
      settle();
      try {
        await untilAborted(ctx);
      } finally {
        deaf?.();
        clearTimeout(running);
        await watch.stop();
      }
    });

    // Asked over the data directory's private socket, as Roam's own owner link is: the owner's processes only.
    own.contribute(ServerCommands, {
      name: "oppi-pair",
      run: async () => {
        if (settings.value?.address === undefined) throw new Error('Say where a phone reaches this Pi first: in Pi Roam, Settings, Oppi, or as "url" (https) in oppi.mobile.json.');
        const { link, until } = await core.value.newInvite();
        return { url: link, expiresAt: until };
      },
    });
    own.contribute(Http, {
      routes: {
        // The answer to `reach`, by the gate alone, which says where a request came from; no other word in any case.
        [`GET ${BASE}/reach/:value`]: {
          public: true,
          handler: async (request: HttpRequest) => {
            const proof = questions.answer(request.params.value ?? "", Boolean(request.headers.get(FROM)));
            return proof === undefined ? { kind: "json" as const, status: 404, value: { error: "Not found" } as JsonValue } : { kind: "json" as const, value: { proof } as JsonValue };
          },
        },
      },
    });
  });
}
