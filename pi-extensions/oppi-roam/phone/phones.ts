// The paired phones as the plugin's other parts see them, and what those parts add to what the app is told of this Pi.
// Registries, so a part neither holds the phone part nor stops it.

import type { Context, PiRoamPrincipal, RegistryTable } from "@earendil-works/pi-roam/v1";
import type { WebSocketHandle } from "@earendil-works/pi-roam/v1/server";
import type { JsonRecord, PairingApproval } from "../core/oppi.js";
import { oppiMobile } from "../plugin.ts";
import type { PairedDevice, Phone } from "./devices.ts";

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
