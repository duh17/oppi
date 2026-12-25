// The page "Oppi" in Pi's Settings on Roam's server: who may use it, what it shows and what its buttons do.

import { type Ctx, contribute, type FacetHost, forbidden, type PiRoamPrincipal, Request, RequestInbox, type SignInId, untilAborted, withTicks } from "@earendil-works/pi-roam/v1";
import { ServerRuntime } from "@earendil-works/pi-roam/v1/server";
import { SignIns } from "@earendil-works/pi-roam/v1/server/sign-in";
import { canonicalJson, normalizeDeviceName, parseRelayOrigin } from "../core/oppi.js";
import { lasting } from "../inbox/lasting.ts";
import { messages } from "../phone/messages.ts";
import { codeIn, PairDevice } from "../phone/pair-request.ts";
import { PairedPhones } from "../phone/phones.ts";
import { oppiMobile } from "../plugin.ts";
import { PhoneAddress, PhoneAlerts, PhonePairing } from "./contract.ts";
import { addressFrom, type Core, originOf, PairingCore, pairingCore, refusal } from "./core.ts";
import { phoneExtras } from "./extras.ts";
import { watchNotices } from "./notices.ts";
import { admitMachineOwner, MachineOwner, serveMachineOwner } from "./owner.ts";
import { type Field, filesOf, type PhoneSettings, Settings, SettingsStore } from "./settings.ts";
import { DeviceStore, serveDeviceStore } from "./store.ts";

/** The provider name of a phone's Roam sign-in (`phone/server.ts`). */
const PHONES = "oppi.mobile";
/** How long a request of a device that waits may take to stand in the Inbox. */
const RAISED_MS = 3_000;

/** Where a setting in force comes from. */
const fromOf = (now: PhoneSettings, field: Field, value: unknown) => (now.chosen.includes(field) ? "page" : value === undefined ? "none" : "file");

export function pairing(host: FacetHost<PiRoamPrincipal>): void {
  pairingCore(host);
  serveDeviceStore(host);
  serveMachineOwner(host);

  contribute(host, oppiMobile.id("notices"), (own) => {
    const runtime = own.registry(ServerRuntime);
    const phones = own.registry(PairedPhones);
    const store = own.get(DeviceStore, {});
    const signIns = own.get(SignIns, {});
    own.onLive((ctx) =>
      lasting("the notices of new devices", ctx as Ctx, () =>
        watchNotices(
          {
            host: { root: (work, its, options) => runtime.value.host.root(work, its, options) },
            phones,
            notices: store.notices,
            store,
            unpair: async (device, its) => {
              const phone = phones.value?.find((each) => each.device === device);
              if (phone) await signIns.revoke({ person: phone.person, signIn: phone.signIn }, its);
            },
          },
          ctx as Ctx,
        ),
      ),
    );
  });

  // Roam holds one object for one person, whichever sign-in of theirs asks: only the call itself says that it comes from a
  // page a phone opened, or from server code that acts for the person. So `admitMachineOwner` decides who sees these, and
  // each method asks again who calls.
  type Self = Parameters<Parameters<typeof host.serve<typeof PhonePairing>>[1]>[3];
  const ownBrowser = (self: Pick<Self, "get" | "liveQuery">) => {
    const phones = self.liveQuery(self.get(SignIns, {}).rows.ofProvider, { provider: PHONES }, { first: 1000 });
    const owner = self.get(MachineOwner, {});
    return ({ principal }: { readonly principal: unknown }) => {
      const { kind, person, signIn } = (principal ?? {}) as { readonly kind?: string; readonly person?: string; readonly signIn?: SignInId };
      const { rows, more } = phones.value;
      if (kind !== "person" || person !== owner.person.value || signIn === undefined || more || rows.some((row) => row.signIn === signIn))
        throw forbidden("oppi.mobile: the owner in a browser of their own only", { message: messages.message("ownBrowserOnly") });
    };
  };
  const coreOf = (value: Core | undefined): Core => {
    if (value === undefined) throw refusal("notReady");
    return value;
  };

  host.serve(PhoneAddress, (_params, _principal, _admitted, self) => {
    const mine = ownBrowser(self);
    const core = self.registry(PairingCore);
    const settings = self.registry(Settings);
    const runtime = self.registry(ServerRuntime);
    const store = self.get(SettingsStore, {});
    /** This page, for as long as somebody has it open. */
    const visitor = {};
    self.onLive(async (ctx) => {
      try {
        await untilAborted(ctx);
      } finally {
        core.value?.leave(visitor);
      }
    });
    return {
      now: self.derive([settings, core], ([now, core]) => ({
        url: now?.address ? originOf(now.address) : null,
        from: now ? fromOf(now, "address", now.address) : ("none" as const),
        file: now?.file.address ? originOf(now.file.address) : null,
        port: now?.port ?? 0,
        roam: runtime.value.listening()?.port ?? 0,
        portTaken: core?.portTaken ?? false,
        pages: now?.pages ?? false,
      })),
      checked: self.derive([core], ([now]) => now?.checked ?? null),
      look: async (ctx) => {
        mine(ctx);
        return coreOf(core.value).look();
      },
      check: async ({ url }, ctx) => {
        mine(ctx);
        return coreOf(core.value).check(visitor, url, ctx);
      },
      save: async ({ url }, ctx) => {
        mine(ctx);
        await coreOf(core.value).save(addressFrom(url), ctx);
        return null;
      },
      useFile: async (ctx) => {
        mine(ctx);
        await store.drop({ field: "address" }, ctx);
        return null;
      },
      otherPort: async (ctx) => {
        mine(ctx);
        await coreOf(core.value).otherPort(ctx);
        return null;
      },
    };
  }, { admit: admitMachineOwner });

  host.serve(PhonePairing, (_params, principal, _admitted, self) => {
    const mine = ownBrowser(self);
    const core = self.registry(PairingCore);
    const phones = self.registry(PairedPhones);
    const runtime = self.registry(ServerRuntime);
    const store = self.get(DeviceStore, {});
    const signIns = self.get(SignIns, {});
    const paired = (device: string) => {
      const phone = phones.value?.find((each) => each.device === device);
      if (phone === undefined) throw refusal("deviceGone");
      return phone;
    };
    return {
      devices: self.derive([phones, store.names], ([paired, names]) =>
        paired === undefined
          ? null
          : paired.map(({ device, called, at, used, open }) => ({ device, name: names.find((each) => each.device === device)?.name ?? called, at, used: open.length > 0 ? null : used })),
      ),
      waiting: self.derive([core], ([now]) => [...(now?.waiting ?? [])]),
      code: self.derive([core], ([now]) => now?.code ?? null),
      newCode: async (ctx) => {
        mine(ctx);
        return coreOf(core.value).newInvite();
      },
      answer: async ({ approval, yes }, ctx) => {
        mine(ctx);
        const its = coreOf(core.value).waiting.find((each) => each.approval === approval);
        if (its === undefined) throw refusal("deviceGone");
        // By the same request as in Roam's Inbox, as the person, whom Roam lets answer it or not.
        await runtime.value.host.root(async (own) => {
          const as = own as Ctx;
          const inbox = await as.get(RequestInbox, {});
          for (const end = Date.now() + RAISED_MS; ; await new Promise((resolve) => setTimeout(resolve, 100))) {
            const { rows } = await inbox.actionablePage({ limit: 100 }, as);
            const asked = rows.find(({ type, input }) => {
              const { device, from } = (input ?? {}) as { device?: string; from?: string };
              return type === PairDevice.name && device === its.name && codeIn(from) === its.code;
            });
            const respond = asked && withTicks(await as.get(Request, { request: asked.request }), "respond");
            if (respond) return void (await (yes ? respond.answer({ answer: {} }, as) : respond.decline({}, as)));
            if (Date.now() > end) throw refusal("deviceGone");
          }
        }, ctx, { principal });
        return null;
      },
      unpair: async ({ device }, ctx) => {
        mine(ctx);
        const { person, signIn } = paired(device);
        await signIns.revoke({ person, signIn }, ctx);
        return null;
      },
      rename: async ({ device, name }, ctx) => {
        mine(ctx);
        paired(device);
        await store.rename({ device, name: name.trim() === "" ? "" : normalizeDeviceName(name) }, ctx);
        return null;
      },
    };
  }, { admit: admitMachineOwner });

  phoneExtras(host, ownBrowser);

  host.serve(PhoneAlerts, (_params, _principal, _admitted, self) => {
    const mine = ownBrowser(self);
    const settings = self.registry(Settings);
    const store = self.get(SettingsStore, {});
    return {
      relay: self.derive([settings], ([now]) => now?.relay ?? null),
      from: self.derive([settings], ([now]) => (now ? fromOf(now, "relay", now.relay) : ("none" as const))),
      file: self.derive([settings], ([now]) => now?.file.relay ?? null),
      last: self.derive([settings], ([now]) => now?.lastRelay ?? null),
      choose: async ({ relay }, ctx) => {
        mine(ctx);
        const now = settings.value;
        if (now === undefined) throw refusal("notReady");
        const wanted = relay === null ? undefined : parseRelayOrigin(/:\/\//.test(relay) ? relay.trim() : `https://${relay.trim()}`);
        if (wanted !== undefined && !wanted.ok) throw refusal("relayNone");
        // Off keeps in mind what was on: a relay of one's own isn't typed twice.
        const off = wanted === undefined ? (now.relay ?? now.lastRelay) : undefined;
        const chosen = wanted?.value ?? (off === undefined ? undefined : { off });
        if (chosen === undefined || chosen === now.file.relay) await store.drop({ field: "relay" }, ctx);
        else await store.put({ field: "relay", chosen: canonicalJson(chosen), file: filesOf(now.file).relay }, ctx);
        return null;
      },
      useFile: async (ctx) => {
        mine(ctx);
        await store.drop({ field: "relay" }, ctx);
        return null;
      },
    };
  }, { admit: admitMachineOwner });
}
