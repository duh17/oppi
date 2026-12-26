// The extras of this plugin, agents' questions (`ask/`), project icons (`icons/`) and views of MCP servers (`mcp-apps/`): the
// one place that says whether each is on. All are off until the owner ticks them on the page "Oppi". The first two are on
// where this plugin ran before it had these ticks, so that nobody loses what they have; the views are younger than the ticks. As with the other settings (`settings.ts`), a file that says on or off
// applies until the owner chooses on the page, and again once it says something else.

import { bool, type Ctx, contribute, eq, type FacetHost, method, obj, opt, type PiRoamPrincipal, query, type RequestId, RequestInbox, type StoreSelf, str, until, untilAborted } from "@earendil-works/pi-roam/v1";
import { ConfigFiles, configFile, defineConfigFile, People, ServerRuntime } from "@earendil-works/pi-roam/v1/server";
import { askedOurs } from "../ask/asked.ts";
import { IconStore } from "../icons/store.ts";
import { lasting } from "../inbox/lasting.ts";
import { PairedPhones, PhoneSide } from "../phone/phones.ts";
import { oppiMobile } from "../plugin.ts";
import { Extra, ExtraName, PhoneExtras } from "./contract.ts";
import { admitMachineOwner } from "./owner.ts";
import { AddressFile, stands, valueOf } from "./settings.ts";
import { DeviceStore } from "./store.ts";

const ICONS = oppiMobile.id("icons");
/** `oppi.mobile.icons.json`: `{ "off": true }` shows Roam's folders, and keeps what was chosen; `false` shows the icons. */
const IconsFile = defineConfigFile({
  name: "oppi.mobile.icons.json",
  format: "jsonc",
  schema: obj({ off: opt(bool()) }),
  display: { "/off": "value" },
  reporters: [ICONS],
});

/** How long the paired phones may stay unknown before the log says what waits for them. */
const UNKNOWN_MS = 10_000;

/**
 * One row for each choice on the page. `file`: whether the file said on when it was made, `""` for nothing. And the row
 * `BEFORE`: whether this plugin ran here before it had these ticks, decided once. A table apart from the other settings',
 * whose rows a version from before the ticks reads, and refuses for a name it doesn't know.
 */
const Rows = oppiMobile.table("extras-chosen", { version: 1, columns: { name: str(), on: bool(), file: str() }, key: ["name"] });
const BEFORE = "before";
type Row = { readonly name: string; readonly on: boolean; readonly file: string };
/** What the files say, by extra. */
type Filed = { readonly [name in ExtraName]: boolean | undefined };
const NAMES = ["questions", "icons", "mcpViews"] as const;
const asText = (on: boolean | undefined) => (on === undefined ? "" : String(on));

/** Whether `name` is on. While it isn't known whether the plugin ran before, what was there before the ticks is: nothing goes missing. */
function inForce(name: ExtraName, filed: Filed, rows: readonly Row[]): Extra {
  const row = rows.find((each) => each.name === name);
  const file = filed[name];
  if (row !== undefined && stands(row.file, asText(file))) return { on: row.on, from: "page", file: file ?? null };
  if (file !== undefined) return { on: file, from: "file", file };
  return { on: name !== "mcpViews" && (rows.find((each) => each.name === BEFORE)?.on ?? true), from: "none", file: null };
}

/** Whoever reads it waits until the files and the choices were read. Checks no caller. */
export const Extras = oppiMobile.local("extras-store", {
  version: 1,
  params: {},
  members: {
    questions: Extra,
    icons: Extra,
    mcpViews: Extra,
    /** Whether it is decided if this plugin ran here before. Until then no phone is let in. */
    decided: bool(),
    choose: method(obj({ name: ExtraName, on: bool() })),
    decide: method(obj({ before: bool() })),
    /** The files can be read now: a choice that what they say takes the place of goes. */
    follow: method(obj({})),
  },
});

export function extras(host: FacetHost<PiRoamPrincipal>): void {
  host.serve(Extras, (_params, self) => {
    const table = self.table(Rows);
    const rows = self.query(table, query(Rows), 10);
    const files = { app: self.follow(configFile(self, AddressFile).attach), icons: self.follow(configFile(self, IconsFile).attach) };
    const filed = (): Filed => {
      const off = valueOf(files.icons.value)?.off;
      const { questions, mcpViews } = valueOf(files.app.value) ?? {};
      return { questions, icons: off === undefined ? undefined : !off, mcpViews };
    };
    const now = (name: ExtraName) => self.derive([rows, files.app, files.icons], ([all]) => inForce(name, filed(), all));
    return {
      questions: now("questions"),
      icons: now("icons"),
      mcpViews: now("mcpViews"),
      decided: self.derive([rows], ([all]) => all.some(({ name }) => name === BEFORE)),
      choose: ({ name, on }, ctx) =>
        self.tx(async (tx) => {
          const file = filed()[name];
          if (on === file) tx.deleteWhere(table, (row) => eq(row.name, name));
          else tx.put(table, { name, on, file: asText(file) });
          return null;
        }, ctx),
      decide: ({ before }, ctx) =>
        self.tx(async (tx) => {
          tx.put(table, { name: BEFORE, on: before, file: "" });
          return null;
        }, ctx),
      follow: (_args, ctx) =>
        self.tx(async (tx) => {
          const says = filed();
          for (const name of NAMES) {
            const [row, file] = [await tx.get(table, { name }), asText(says[name])];
            if (row === undefined || row.file === file) continue;
            // Gone from the file, the choice stays, and what the file says next takes its place.
            if (stands(row.file, file)) tx.put(table, { ...row, file });
            else tx.delete(table, { name });
          }
          return null;
        }, ctx),
    };
  });

  contribute(host, oppiMobile.id("icons-file"), (own) => own.contribute(ConfigFiles, [IconsFile]));
  contribute(host, oppiMobile.id("extras"), (own) => {
    const store = own.get(Extras, {});
    const icons = configFile(own, IconsFile);
    const files = [own.follow(configFile(own, AddressFile).attach), own.follow(icons.attach)] as const;
    own.on(files[1], ({ value }) => void icons.report({ generation: value.generation, reporter: ICONS, entries: [] }));
    own.onLive(async (ctx) => {
      const settle = async () => {
        // One that can't be read now says nothing about a choice.
        if (files.every(({ value }) => value.layers.pi.kind !== "unreadable")) await store.follow({}, ctx);
      };
      const watches = await Promise.all(files.map((file) => file.watch(ctx)));
      for (const watch of watches) watch.start(settle);
      await settle();
      try {
        await untilAborted(ctx);
      } finally {
        for (const watch of watches) await watch.stop();
      }
    });
  });

  // Apart from the files, for it may wait long for the phones.
  contribute(host, oppiMobile.id("ran-before"), (own) => {
    const store = own.get(Extras, {});
    const phones = own.registry(PairedPhones);
    const side = own.registry(PhoneSide);
    const devices = own.get(DeviceStore, {});
    const icons = own.get(IconStore, {});
    const people = own.get(People, {});
    const runtime = own.registry(ServerRuntime);
    /** Whether an agent ever asked a question of ours: the owner is among those asked, whoever's session it is. */
    const wasAsked = async (ctx: Ctx) => {
      const { person, name } = await people.owner({}, ctx);
      return runtime.value.host.root(async (own) => {
        const inbox = await (own as Ctx).get(RequestInbox, {});
        return askedOurs<RequestId>((args) => inbox.page(args, own));
      }, ctx, { principal: { kind: "person", person, name } as PiRoamPrincipal });
    };
    /** Whether a phone was ever paired, once that is known: devices that can't be read are no sign that there are none. */
    const hadPhone = async (ctx: Ctx) => {
      const late = setTimeout(
        () => console.error("oppi.mobile: the paired devices can't be read, so it isn't known whether Oppi was used here before. Agents' questions and project icons stay on until it is, unless they were turned off."),
        UNKNOWN_MS,
      );
      try {
        await until(phones, (now) => now !== undefined, ctx);
        const had = (await until(side, (now) => now !== undefined, ctx))!.everPaired();
        return had || devices.names.value.length > 0 || devices.notices.value.length > 0;
      } finally {
        clearTimeout(late);
      }
    };
    own.onLive((ctx) =>
      lasting("whether Oppi was used here before", ctx as Ctx, async () => {
        if (!store.decided.value) await store.decide({ before: (await hadPhone(ctx as Ctx)) || icons.chosen.value.length > 0 || (await wasAsked(ctx as Ctx)) }, ctx);
        await untilAborted(ctx);
      }),
    );
  });
}

type OwnBrowser = (self: Pick<StoreSelf<PiRoamPrincipal>, "get" | "liveQuery">) => (ctx: { readonly principal: unknown }) => void;

/** The ticks of the page. `ownBrowser`: refuses whoever isn't the machine's owner in a browser of their own. */
export function phoneExtras(host: FacetHost<PiRoamPrincipal>, ownBrowser: OwnBrowser): void {
  host.serve(PhoneExtras, (_params, _principal, _admitted, self) => {
    const mine = ownBrowser(self);
    const store = self.get(Extras, {});
    return {
      questions: self.derive([store.questions], ([now]) => now),
      icons: self.derive([store.icons], ([now]) => now),
      mcpViews: self.derive([store.mcpViews], ([now]) => now),
      choose: async (choice, ctx) => {
        mine(ctx);
        await store.choose(choice, ctx);
        return null;
      },
    };
  }, { admit: admitMachineOwner });
}
