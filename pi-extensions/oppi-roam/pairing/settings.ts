// Where phones reach this Pi and which relay alerts go through: the one place that says what is in force now, for the
// gate, the invite, the alerts, Roam's pages in the app and the page in Pi's Settings. Two sources, read here only: the
// owner's files, which nothing of ours ever writes, and what the owner chose on that page, kept in Roam's database.
//
// Roam's own rule for settings that a file can hold: the file's value applies; a later choice on the page stands in its
// place until that value changes in the file, or the owner goes back to it.

import { type Context, contribute, eq, type FacetHost, arr, int, map, method, obj, opt, bool, oneOf, type PiRoamPrincipal, query, type RegistryTable, str, untilAborted } from "@earendil-works/pi-roam/v1";
import { ConfigFiles, type ConfigState, configFile, defineConfigFile } from "@earendil-works/pi-roam/v1/server";
import { canonicalJson, parseRelayOrigin } from "../core/oppi.js";
import type { Address } from "../phone/devices.ts";
import { oppiMobile } from "../plugin.ts";

/** The loopback port phones come in by (`phone/gate.ts`) when nothing names one. */
export const GATE_PORT = 8798;

/** The parts whose trouble shows beside their file in `pi-roam config`. */
const APP = oppiMobile.id("app");
const ALERTS = oppiMobile.id("alerts");

/**
 * `oppi.mobile.json`: where phones reach this plugin, the loopback port that address leads to, Roam's own pages, and
 * whether agents have the tools of `ask/` (`extras.ts` reads that).
 */
export const AddressFile = defineConfigFile({
  name: "oppi.mobile.json",
  format: "jsonc",
  schema: obj({
    url: opt(str({ min: 1, max: 1024 })),
    tlsCertFingerprint: opt(str({ min: 1, max: 200 })),
    port: opt(int({ min: 1024, max: 65_535 })),
    pages: opt(bool()),
    questions: opt(bool()),
    mcpViews: opt(bool()),
  }),
  display: { "/url": "value", "/tlsCertFingerprint": "value", "/port": "value", "/pages": "value", "/questions": "value", "/mcpViews": "value" },
  reporters: [APP],
});
/**
 * `oppi.mobile.alerts.json`: the push relay alerts go through, an https origin (http on this computer, to test). Without
 * one, none are sent. `noticesPerHour`: by a project's id, how many notices each chat in it may send, where five are too few.
 */
const AlertsFile = defineConfigFile({
  name: "oppi.mobile.alerts.json",
  format: "jsonc",
  schema: obj({ relay: opt(str({ max: 1024, pattern: "^(https://[^/?#@\\s]+|http://(127\\.0\\.0\\.1|localhost)(:[0-9]+)?)/?$" })), noticesPerHour: opt(map(int({ min: 6, max: 60 }))) }),
  display: { "/relay": "value", "/noticesPerHour/*": "value" },
  reporters: [ALERTS],
});

/** A setting the page can choose. `address` with its certificate's pin, which goes with it. */
export type Field = "address" | "relay" | "port";
/** What was chosen on the page. `off`: no relay, and the one there was before. */
type Choices = { readonly address?: Address; readonly relay?: string | { readonly off: string }; readonly port?: number };

export type PhoneSettings = {
  /** In force. An address is https, or none. */
  readonly address?: Address;
  readonly relay?: string;
  /** While alerts are turned off on the page: the relay they went through before. */
  readonly lastRelay?: string;
  /** By a project's id. */
  readonly noticesPerHour?: Readonly<Record<string, number>>;
  readonly port: number;
  readonly pages: boolean;
  /** What the files say, whether it is in force or not. */
  readonly file: { readonly address?: Address; readonly relay?: string; readonly port?: number };
  /** The settings a choice on the page stands for. */
  readonly chosen: readonly Field[];
};
/** Undefined until both sources were read once. */
export const Settings = oppiMobile.registry<PhoneSettings | undefined, PhoneSettings | undefined>("settings", { version: 1 });
const composeSettings = (table: RegistryTable<PhoneSettings | undefined>) => table[0]?.value;

/** What keeps a part from doing what its file says, in words. */
export type Trouble = { readonly part: "app" | "alerts"; readonly text: string | undefined };
export const Troubles = oppiMobile.registry<Trouble, readonly Trouble[]>("troubles", { version: 1 });
const composeTroubles = (table: RegistryTable<Trouble>) => table.map(({ value }) => value);

/** One row for each choice. `file`: what the file said when it was made, `""` for nothing. Both values as JSON. */
const Chosen = oppiMobile.table("chosen-settings", {
  version: 1,
  columns: { field: str(), chosen: str(), file: str() },
  key: ["field"],
});
const Row = obj({ field: oneOf("address", "relay", "port"), chosen: str(), file: str() });

export const SettingsStore = oppiMobile.local("settings-store", {
  version: 1,
  params: {},
  members: {
    rows: arr(Row),
    put: method(Row),
    drop: method(obj({ field: str() })),
    /** The files say `now` (JSON, by field): a choice a changed value takes the place of goes. */
    follow: method(obj({ address: str(), relay: str(), port: str() })),
  },
});

type Files = { readonly address: string; readonly relay: string; readonly port: string };
/** Whether a choice made while the file said `then` still stands now that it says `now`. */
export const stands = (then: string, now: string) => now === "" || now === then;

export const valueOf = <T>(state: ConfigState<T, T>): T | undefined => {
  const layer = state.layers.pi;
  return layer.kind === "read" ? layer.value : layer.kind === "unreadable" ? layer.held?.value : undefined;
};
/** Pages are on only while the file is absent, or reads cleanly with a newest value that does not say false. */
const pagesOf = (state: ConfigState<AddressValue, AddressValue>): boolean => {
  const layer = state.layers.pi;
  if (layer.kind === "absent") return true;
  if (layer.kind === "unreadable") return false;
  if (layer.sources.some(({ kept }) => kept)) return false;
  return layer.value.pages !== false;
};
/** `url` when it is an https address. */
export const isAddress = (url: string | undefined): url is string => url !== undefined && URL.canParse(url) && new URL(url).protocol === "https:";

type AddressValue = { url?: string | undefined; tlsCertFingerprint?: string | undefined; port?: number | undefined; pages?: boolean | undefined };
type AlertsValue = { relay?: string | undefined; noticesPerHour?: Readonly<Record<string, number>> | undefined };

/** What the files say. */
function filed(address: AddressValue | undefined, alerts: AlertsValue | undefined): PhoneSettings["file"] {
  const relay = alerts?.relay === undefined ? undefined : parseRelayOrigin(alerts.relay);
  return {
    ...(isAddress(address?.url) ? { address: { url: address.url, ...(address.tlsCertFingerprint ? { tlsCertFingerprint: address.tlsCertFingerprint } : {}) } } : {}),
    ...(relay?.ok ? { relay: relay.value } : {}),
    ...(address?.port === undefined ? {} : { port: address.port }),
  };
}
const asJson = (value: unknown) => (value === undefined ? "" : canonicalJson(value));
export const filesOf = ({ address, relay, port }: PhoneSettings["file"]): Files => ({ address: asJson(address), relay: asJson(relay), port: asJson(port) });

/** What is in force: `file` as the files say, under what `rows` chose in its place. */
export function inForce(file: PhoneSettings["file"], rows: readonly { readonly field: Field; readonly chosen: string; readonly file: string }[]): Pick<PhoneSettings, "address" | "relay" | "lastRelay" | "chosen" | "port"> {
  const now = filesOf(file);
  const chosen: Choices = Object.fromEntries(rows.flatMap((row) => (stands(row.file, now[row.field]) ? [[row.field, JSON.parse(row.chosen)]] : [])));
  const address = chosen.address ?? file.address;
  const off = typeof chosen.relay === "object" ? chosen.relay.off : undefined;
  const relay = off === undefined ? ((chosen.relay as string | undefined) ?? file.relay) : undefined;
  return { ...(address ? { address } : {}), ...(relay ? { relay } : {}), ...(off ? { lastRelay: off } : {}), port: chosen.port ?? file.port ?? GATE_PORT, chosen: Object.keys(chosen) as Field[] };
}

export function settings(host: FacetHost<PiRoamPrincipal>): void {
  host.serve(Settings, { compose: composeSettings });
  host.serve(Troubles, { compose: composeTroubles });
  host.serve(SettingsStore, (_params, self) => {
    const table = self.table(Chosen);
    return {
      rows: self.derive([self.query(table, query(Chosen), 10)], ([rows]) => rows.map(({ field, chosen, file }) => ({ field: field as Field, chosen, file }))),
      put: (row, ctx) =>
        self.tx(async (tx) => {
          tx.put(table, row);
          return null;
        }, ctx),
      drop: ({ field }, ctx) =>
        self.tx(async (tx) => {
          tx.deleteWhere(table, (row) => eq(row.field, field));
          return null;
        }, ctx),
      follow: (now, ctx) =>
        self.tx(async (tx) => {
          const rows = await Promise.all((["address", "relay", "port"] as const).map(async (field) => ({ field, row: await tx.get(table, { field }) })));
          for (const { field, row } of rows) {
            if (row === undefined || row.file === now[field]) continue;
            // Gone from the file, the choice stays, and what the file says next takes its place.
            if (stands(row.file, now[field])) tx.put(table, { ...row, file: now[field] });
            else tx.delete(table, { field });
          }
          return null;
        }, ctx),
    };
  });

  // Declared apart from what reads them: a file must be there before anything does.
  contribute(host, oppiMobile.id("files"), (own) => own.contribute(ConfigFiles, [AddressFile, AlertsFile]));
  contribute(host, oppiMobile.id("settings"), (own) => {
    const files = { app: configFile(own, AddressFile), alerts: configFile(own, AlertsFile) };
    const address = own.follow(files.app.attach);
    const alerts = own.follow(files.alerts.attach);
    const store = own.get(SettingsStore, {});
    const troubles = own.registry(Troubles);
    const now = own.writable<PhoneSettings | undefined>(undefined);
    own.contribute(Settings, now);
    const says = () => filed(valueOf(address.value), valueOf(alerts.value));
    const tell = () => {
      const file = says();
      const perHour = valueOf(alerts.value)?.noticesPerHour;
      now.set({ ...inForce(file, store.rows.value as never), pages: pagesOf(address.value), ...(perHour ? { noticesPerHour: perHour } : {}), file });
    };
    const report = () => {
      const entries = (part: Trouble["part"]) => {
        const text = troubles.value.find((each) => each.part === part && each.text !== undefined)?.text;
        return text === undefined ? [] : [{ at: "", status: "not-applied" as const, text }];
      };
      files.app.report({ generation: address.value.generation, reporter: APP, entries: entries("app") });
      files.alerts.report({ generation: alerts.value.generation, reporter: ALERTS, entries: entries("alerts") });
    };
    own.on(address, tell);
    own.on(alerts, tell);
    own.on(store.rows, tell);
    own.on(address, report);
    own.on(alerts, report);
    own.on(troubles, report);
    // One that can't be read now says nothing about a choice.
    const readable = () => address.value.layers.pi.kind !== "unreadable" && alerts.value.layers.pi.kind !== "unreadable";
    own.onLive(async (ctx: Context) => {
      const settle = async () => {
        if (readable()) await store.follow(filesOf(says()), ctx);
      };
      const watches = await Promise.all([address.watch(ctx), alerts.watch(ctx)]);
      for (const watch of watches) watch.start(settle);
      await settle();
      try {
        await untilAborted(ctx);
      } finally {
        for (const watch of watches) await watch.stop();
      }
    });
  });
}
