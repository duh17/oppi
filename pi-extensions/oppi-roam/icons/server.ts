// The icons part on Roam's server: what each project's icon is, for the page and the phone, and who may change it. It
// works without a paired phone, and `oppi.mobile.icons.json` turns it off without touching the phone part.
//
// An icon is kept in the plugin's own table under the project's id, so a rename, a move, an archive and a restore leave it
// alone. Roam has no place for it on the project itself: a workspace kind's facts are its own plugin's to set, and a thing
// in the project would come down to everything inside it and stand in every list of things there.

import { allow, bool, constant, contribute, type Ctx, deny, type FacetHost, forbidden, obj, opt, type PersonId, PI_WORKSPACE, type PiRoamPrincipal, RolePlaces, until, untilAborted, withTicks, Workspace, type WorkspaceId } from "@earendil-works/pi-roam/v1";
import { Project } from "@earendil-works/pi-roam/v1/coding";
import { ConfigFiles, configFile, defineConfigFile, ServerRuntime, Things, thingServer } from "@earendil-works/pi-roam/v1/server";
import { isOneEmoji, type JsonRecord } from "../core/oppi.js";
import { lasting } from "../inbox/lasting.ts";
import { messages } from "../phone/messages.ts";
import { refused } from "../phone/follow.ts";
import { PhoneCapabilities } from "../phone/phones.ts";
import { oppiMobile } from "../plugin.ts";
import { Chosen, type ChosenIcons, composeChosen, NO_ICONS } from "./chosen.ts";
import { type Icon, type IconRow, type PlainIcon, ProjectIcons } from "./contract.ts";
import { redrawn, refusal } from "./pictures.ts";
import { IconStore, serveIconStore } from "./store.ts";

const REPORTER = oppiMobile.id("icons");
/** `oppi.mobile.icons.json`: `{ "off": true }` shows Roam's folders again, and keeps what was chosen. */
const IconsFile = defineConfigFile({
  name: "oppi.mobile.icons.json",
  format: "jsonc",
  schema: obj({ off: opt(bool()) }),
  display: { "/off": "value" },
  reporters: [REPORTER],
});

/**
 * Never made: Roam tells the plugins of a removed workspace only through a kind's hooks. It has an interface, though an
 * empty one, for Roam 1.11.0 lists a kind without with a field left undefined, and then fails to tell the change to those
 * who follow its kinds when the plugin comes while it runs (`test/ask.test.ts` notices).
 */
const IconKeeper = oppiMobile.thing("icon-keeper", { implements: oppiMobile.interface("keeper", { version: 1, ticks: {} }), version: 1, state: {}, ticks: {} });

/** What the app is told it can use. */
const OFFERED: JsonRecord = { placeIcons: { version: 1 } };
const NONE: JsonRecord = {};

type Mine = readonly { readonly project: WorkspaceId; readonly edit: boolean }[];

export function icons(host: FacetHost<PiRoamPrincipal>): void {
  /** Who has a picture being drawn or waiting for its turn: one each, so that nobody takes everybody's turns. */
  const drawing = new Set<PersonId>();
  serveIconStore(host);
  host.serve(Chosen, { compose: composeChosen });
  thingServer(host, IconKeeper, {
    implement: () => ({}),
    workspaceGone: async (project, ctx) => {
      await (await ctx.get(IconStore, {})).drop({ project }, ctx);
    },
  });

  contribute(host, oppiMobile.id("icons-file"), (own) => own.contribute(ConfigFiles, [IconsFile]));
  contribute(host, REPORTER, (own) => {
    const file = configFile(own, IconsFile);
    const settings = own.follow(file.attach);
    const store = own.get(IconStore, {});
    const things = own.get(Things, {});
    const chosen = own.writable<ChosenIcons>(NO_ICONS);
    const capabilities = own.writable<JsonRecord>(NONE);
    own.contribute(Chosen, chosen);
    own.contribute(PhoneCapabilities, capabilities);
    const tell = () => {
      const layer = settings.value.layers.pi;
      const off = (layer.kind === "read" ? layer.value : layer.kind === "unreadable" ? layer.held?.value : undefined)?.off === true;
      chosen.set(off ? NO_ICONS : { on: true, of: new Map(store.chosen.value.map(({ project, icon }) => [project, icon])) });
      capabilities.set(off ? NONE : OFFERED);
    };
    own.on(settings, ({ value }) => {
      file.report({ generation: value.generation, reporter: REPORTER, entries: [] });
      tell();
    });
    own.on(store.chosen, tell);
    // Projects removed while the plugin was off: nobody told it.
    own.onLive(async (ctx) => {
      const projects = store.chosen.value.map(({ project }) => project);
      const there = new Set((await things.archivedOf({ workspaces: projects }, ctx)).map(({ workspace }) => workspace));
      for (const project of projects) if (!there.has(project)) await store.drop({ project }, ctx);
    });
  });

  host.serve(ProjectIcons, (_params, principal, _admitted, self) => {
    const runtime = self.registry(ServerRuntime);
    const chosen = self.registry(Chosen);
    const store = self.get(IconStore, {});
    const things = self.get(Things, {});
    const mine = self.writable<Mine | undefined>(undefined);
    const as = <T>(work: (own: Ctx) => Promise<T>, ctx: Ctx): Promise<T> => runtime.value.host.root((own) => work(own as Ctx), ctx, { principal });

    // Roam's own list of the projects this person is let in to: a Private one is in nobody else's.
    self.onLive((ctx) =>
      lasting("a person's projects", ctx as Ctx, () =>
        as(async (own) => {
          const { list } = await own.get(RolePlaces, { under: PI_WORKSPACE, kind: Project.name, containers: false, makes: "", activity: false });
          const watch = await list.watch(own);
          const tell = () => mine.set(list.value.rows.map(({ workspace, role }) => ({ project: workspace, edit: role === "editor" || role === "admin" })));
          watch.start(async () => tell());
          tell();
          await Promise.race([untilAborted(own), watch.closed]);
        }, ctx as Ctx).catch((error: unknown) => {
          // Let in nowhere, for now.
          if (!refused(error)) throw error;
          mine.set([]);
        }),
      ),
    );

    /** Refuses unless Roam gives this person Rename on `project` now. */
    const mayChange = (project: WorkspaceId, ctx: Ctx) =>
      as(async (own) => {
        if (!chosen.value.on) throw refusal("iconOff");
        const place = await own.get(Workspace, { workspace: project });
        if (place.info.value.kind !== Project.name || withTicks(place, "rename") === undefined) throw forbidden("icons: not theirs to change", { message: messages.message("iconGone") });
      }, ctx);
    const write = async (project: WorkspaceId, icon: PlainIcon | Icon, png: string, ctx: Ctx) => {
      await mayChange(project, ctx);
      if (icon === null) return void (await store.drop({ project }, ctx));
      await store.put({ project, icon, png }, ctx);
      // Removed meanwhile: its clean-up may have come before the write.
      if ((await things.archivedOf({ workspaces: [project] }, ctx)).length === 0) await store.drop({ project }, ctx);
    };

    return {
      on: self.derive([chosen], ([{ on }]) => on),
      projects: self.derive([mine, chosen], ([projects, { on, of }]): IconRow[] | null =>
        projects === undefined || !on ? null : projects.map(({ project, edit }) => ({ project, icon: of.get(project) ?? null, edit })),
      ),
      choose: async ({ project, icon }, ctx) => {
        if (icon?.kind === "emoji" && !isOneEmoji(icon.value)) throw refusal("iconOneEmoji");
        await write(project, icon, "", ctx as Ctx);
        return null;
      },
      choosePicture: async ({ project, picture: bytes }, ctx) => {
        await mayChange(project, ctx as Ctx);
        const { person } = principal as Extract<PiRoamPrincipal, { kind: "person" }>;
        if (drawing.has(person)) throw refusal("iconBusy");
        drawing.add(person);
        const { picture, png } = await redrawn(bytes, ctx.abortSignal).finally(() => drawing.delete(person));
        await write(project, { kind: "image", assetId: picture }, png, ctx as Ctx);
        return picture;
      },
      picture: async ({ picture }, ctx) => {
        const has = (icon: Icon | undefined) => icon?.kind === "image" && icon.assetId === picture;
        const projects = await until(mine, (now) => now !== undefined, ctx);
        const project = projects?.find((each) => has(chosen.value.of.get(each.project)))?.project;
        const png = project && (await store.png({ project, picture }, ctx));
        if (!png) throw forbidden("icons: no such picture", { message: messages.message("iconGone") });
        return Buffer.from(png, "base64");
      },
    };
  }, {
    admit: (_params, principal) => constant(principal.kind === "person" ? allow({}) : deny("icons: people choose them")),
  });
}
