// "New Device Paired" in the app's sidebar: for each paired phone the devices paired since it, until it says OK. It needs
// no push relay, and one phone's OK counts for that phone alone, so a stranger's device can't hide itself.

import type { Ctx, NativeWatchable, SignInId } from "@earendil-works/pi-roam/v1";
import type { View } from "../contract.ts";
import type { JsonRecord } from "../core/oppi.js";
import type { PairedDevice } from "./devices.ts";
import { keep } from "./follow.ts";
import { ours, paged } from "./views.ts";

/** A device's time as people read it, on this computer's clock. */
export const timeOf = (at: number) => new Date(at).toLocaleString("en-GB", { day: "numeric", month: "short", hour: "2-digit", minute: "2-digit" });

/** What the entry needs of the phone part, while that runs. */
export type News = {
  /** Changes with the paired devices and with an OK. */
  readonly changed: NativeWatchable<unknown>;
  unseen(signIn: SignInId | undefined): readonly PairedDevice[];
  /** The phone that signed in so has seen the devices paired up to `at`. */
  seen(signIn: SignInId | undefined, at: number): void;
};
const signInOf = (ctx: Ctx) => (ctx.principal as { readonly signIn?: SignInId } | undefined)?.signIn;

const draw = (devices: readonly PairedDevice[]): JsonRecord => ({
  title: "New Devices",
  ...(devices.length ? {} : { state: { kind: "empty", title: "No new devices", message: "A device paired with this Pi shows here." } }),
  sections: devices.length
    ? [
        {
          id: "devices",
          footer: "Not yours? In Pi Roam on your computer, open Your settings, Sign-ins and security, and end its sign-in there. Then look through your other sign-ins and invites.",
          rows: devices.map(({ device, name, at }) => ({ kind: "item", id: device, title: name, subtitle: `Paired ${timeOf(at)}`, symbol: "lock.open" })),
        },
        // The row names what it showed: a device paired since stays news.
        { id: "ok", rows: [{ kind: "button", id: String(Math.max(...devices.map(({ at }) => at))), title: "OK", action: "seen" }] },
      ]
    : [],
});

export const newDevicesView = (news: () => News | undefined): View => ours({
  id: "oppi.new-devices",
  title: "New Device Paired",
  icon: "exclamationmark.triangle",
  places: ["sidebar"],
  order: -10,
  page: paged((name) =>
    name === "list"
      ? async (ctx, tell) => {
          const now = news();
          if (now === undefined) throw new Error("Not ready yet.");
          await keep([now.changed], ctx, () => draw(now.unseen(signInOf(ctx))), tell);
        }
      : undefined,
  ),
  isFor: async (ctx) => (news()?.unseen(signInOf(ctx)).length ?? 0) > 0,
}, {
  act: async ({ action, row }, ctx) => {
    if (action !== "seen" || !/^\d+$/.test(row ?? "")) throw new Error("There is no such button.");
    news()?.seen(signInOf(ctx), Number(row));
    return { nav: { kind: "pop" } };
  },
});
