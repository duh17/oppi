// The paired phones as the plugin's other parts see them, and what those parts add to what the app is told of this Pi.
// Registries, so a part neither holds the phone part nor stops it.

import type { Context, NativeWatchable, PiRoamPrincipal, RegistryTable, RequestId } from "@earendil-works/pi-roam/v1";
import type { HttpRequest, WebSocketHandle } from "@earendil-works/pi-roam/v1/server";
import type { JsonRecord, PairingApproval } from "../core/oppi.js";
import { oppiMobile } from "../plugin.ts";
import type { Address, PairedDevice, Phone } from "./devices.ts";

/** One socket a phone has open: a chat, with its session, or one of the app's own. */
export type OpenSocket = {
  readonly session?: string;
  /** Whether the app still answers on it: a phone that lost its network leaves its sockets open for minutes. */
  answers(): Promise<boolean>;
};
export type PairedPhone = Phone & {
  readonly device: string;
  /** The key it paired with (a JWK), which signs what it registers. */
  readonly key: unknown;
  /** The device's own name; since when it is paired, and when it was last used. */
  readonly called: string;
  readonly at: number;
  readonly used: number;
  /** Paired since Roam's Inbox tells of each (`pairing/notices.ts`). */
  readonly fresh: boolean;
  readonly open: readonly OpenSocket[];
};

/** Undefined while the phone part isn't there to say or can't read its devices; never a sign that no phone is paired. */
export const PairedPhones = oppiMobile.registry<readonly PairedPhone[] | undefined, readonly PairedPhone[] | undefined>("paired-phones", { version: 1 });
export const composePhones = (table: RegistryTable<readonly PairedPhone[] | undefined>) =>
  table.length > 0 && table.every(({ value }) => value !== undefined) ? table.flatMap(({ value }) => value!) : undefined;

/** What the paired phones are to hear about devices: which wait for a yes, which were paired since alerts tell of it, and which can approve. */
export type Pairings = { readonly waiting: readonly PairingApproval[]; readonly paired: readonly PairedDevice[]; readonly approving: readonly PairedDevice[] };
export const PairingNews = oppiMobile.registry<Pairings, Pairings | undefined>("pairing-news", { version: 1 });
export const composePairings = (table: RegistryTable<Pairings>) => table[0]?.value;

/** The gate's port, and whether it is open there: another program may have it. */
export type GateNow = { readonly port: number; readonly open: boolean };
/** What the phone part holds, for the page in Pi's Settings and `oppi-pair` (`pairing/server.ts`). */
export type PhoneSide = {
  /** Undefined while the gate is closed or opening. */
  readonly gate: NativeWatchable<GateNow | undefined>;
  /** The devices that wait for a yes. `showsCode`: the device shows the code in `source` itself. */
  waiting(): readonly (PairingApproval & { readonly showsCode: boolean })[];
  /** The request in Pi Roam's Inbox about the one that waits as `approval`, once it stands there. */
  asked(approval: string): RequestId | undefined;
  /** Whether a device was ever paired, one that ended too; throws while the devices can't be read. */
  everPaired(): boolean;
  /** The fingerprint the app knows this Pi by; undefined while it can't be read. */
  server(): string | undefined;
  /** Whether `request` carries a paired phone's access: a route of the phone's own asks this, for its principal alone may be a browser. */
  asks(request: HttpRequest): boolean;
  /** `Devices.invite`; throws in words while the devices can't be read. */
  invite(at: Address): { readonly url: string; readonly expiresAt: number; open(): boolean };
  /** Tells `listener` what open apps hear of devices, at once, until the answered function is called. */
  hear(listener: (event: JsonRecord) => void): () => void;
};
export const PhoneSide = oppiMobile.registry<PhoneSide, PhoneSide | undefined>("phone-side", { version: 1 });
export const composeSide = (table: RegistryTable<PhoneSide>) => table[0]?.value;

/** An open app's event stream, for a part that talks with the app on it. `alive`: whether its phone's sign-in still exists, asked of Roam now. */
export type AppStream = {
  readonly socket: WebSocketHandle;
  readonly device: string;
  readonly as: Extract<PiRoamPrincipal, { kind: "person" }>;
  alive(ctx: Context): Promise<boolean>;
};
/** Told of each app event stream as it opens, before anything is read from it. */
export const AppStreams = oppiMobile.registry<(stream: AppStream) => void, readonly ((stream: AppStream) => void)[]>("app-streams", { version: 1 });
export const composeStreams = (table: RegistryTable<(stream: AppStream) => void>) => table.map(({ value }) => value);

/** What other parts add to `capabilities` in `/server/info`. */
export const PhoneCapabilities = oppiMobile.registry<JsonRecord, JsonRecord>("phone-capabilities", { version: 1 });
export const composeCapabilities = (table: RegistryTable<JsonRecord>): JsonRecord => Object.assign({}, ...table.map(({ value }) => value));

const ANSWER_MS = 5_000;
type Pinged = {
  ping(): void;
  once(event: "pong", heard: () => void): unknown;
  off(event: "pong", heard: () => void): unknown;
};
/** Whether the app at the other end of `socket` answers a ping. */
export const answers = (socket: Pinged): Promise<boolean> =>
  new Promise((resolve) => {
    const settle = (heard: boolean) => {
      clearTimeout(timer);
      socket.off("pong", pong);
      resolve(heard);
    };
    const pong = () => settle(true);
    const timer = setTimeout(() => settle(false), ANSWER_MS);
    socket.once("pong", pong);
    try {
      socket.ping();
    } catch {
      settle(false);
    }
  });
