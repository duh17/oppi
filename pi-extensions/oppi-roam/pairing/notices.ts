// Every device paired with this Pi stands in Roam's Inbox until the owner has seen it there: the first too, which no other
// phone could tell of, and one paired by `oppi-pair`. It says what to do when it isn't theirs, and does it at one press.
// What is left to tell is read from the devices themselves, so a restart in between loses none.

import { type Ctx, type Host, type NativeWatchable, type PiRoamPrincipal, Request, type RequestId, withAbortSignal, withTicks } from "@earendil-works/pi-roam/v1";
import { People, raiseAsServer, RequestOutcomeOf, Things } from "@earendil-works/pi-roam/v1/server";
import { lasting } from "../inbox/lasting.ts";
import { readRequest } from "../inbox/requests.ts";
import { keep } from "../phone/follow.ts";
import { timeOf } from "../phone/new-devices.ts";
import type { PairedPhone } from "../phone/phones.ts";
import { DevicePaired } from "./paired-request.ts";

type Notice = { readonly device: string; readonly request: string; readonly over: boolean };
type Needs = {
  readonly host: Pick<Host<PiRoamPrincipal>, "root">;
  readonly phones: NativeWatchable<readonly PairedPhone[] | undefined>;
  readonly notices: NativeWatchable<readonly Notice[]>;
  readonly store: { note(notice: Notice, ctx: Ctx): Promise<unknown> };
  unpair(device: string, ctx: Ctx): Promise<void>;
};

/** Raises what is missing and sees each through, until `ctx` ends. */
export async function watchNotices(needs: Needs, ctx: Ctx): Promise<void> {
  const { host, phones, notices, store } = needs;
  const running = new Set<string>();
  await keep([phones, notices], ctx, async () => {
    const paired = phones.value;
    // Not known now is no sign that there are none.
    if (paired === undefined) return {};
    const told = notices.value;
    for (const phone of paired)
      if (phone.fresh && !told.some(({ device }) => device === phone.device)) {
        const request = await host.root((root) => raise(phone, root as Ctx), ctx);
        await store.note({ device: phone.device, request, over: false }, ctx);
      }
    for (const notice of told) {
      if (notice.over || running.has(notice.device)) continue;
      running.add(notice.device);
      const stop = new AbortController();
      const its = withAbortSignal(stop.signal, ctx) as Ctx;
      void lasting("the notice of a new device", its, async () => {
        await host.root((root) => attend(needs, notice, root as Ctx), its);
        stop.abort();
      }).finally(() => running.delete(notice.device));
    }
    return {};
  }, () => {});
}

/** One notice for one device, however often it is raised. */
async function raise({ device, called, at }: PairedPhone, root: Ctx): Promise<string> {
  const things = await root.get(Things, {});
  const [workspace, owner] = await Promise.all([things.pi({}, root), things.owner({}, root)]);
  const { request } = await raiseAsServer(
    things,
    DevicePaired,
    {
      workspace,
      input: { device: called, at: timeOf(at) },
      why: "It can do what you can do in Pi Roam until it is unpaired. Only “Unpair” disconnects it. “It's mine” and “Decline” only close this entry: the device stays paired. Ending the sign-in of a browser doesn't unpair it. All devices: Settings, Oppi.",
      by: { kind: "plugin", plugin: "oppi.mobile" as never, name: "Oppi" },
      to: [owner],
      key: `paired:${device}`,
    },
    root,
  );
  return request;
}

async function attend({ host, phones, store, unpair }: Needs, notice: Notice, root: Ctx): Promise<void> {
  const { device, request } = notice;
  const { outcome } = await root.get(RequestOutcomeOf, { request: request as RequestId });
  const here = () => phones.value === undefined || phones.value.some((phone) => phone.device === device);
  await keep([outcome, phones], root, () => (outcome.value.kind === "open" && here() ? {} : undefined), () => {});
  const now = outcome.value;
  // Roam gives every request a Decline as well. It only closes the entry: whoever wants that alone must not lose the phone.
  if (now.kind === "resolved" && (now.result as { done?: string } | null)?.done === "Unpair") {
    // Not known now: not done, so `lasting` comes back to it.
    if (phones.value === undefined) throw new Error("the paired devices aren't known yet");
    await unpair(device, root);
  } else if (now.kind === "open") {
    // Unpaired another way: nothing is left to ask. Roam lets nobody but the owner close it, so this is done as them.
    const { person, name } = await (await root.get(People, {})).owner({}, root);
    await host.root(async (own) => {
      const as = own as Ctx;
      if ((await readRequest(request, as))?.canAnswer) await withTicks(await as.get(Request, { request: request as RequestId }), "respond")?.decline({}, as);
    }, root, { principal: { kind: "person", person, name } as PiRoamPrincipal });
  }
  await store.note({ ...notice, over: true }, root);
}
