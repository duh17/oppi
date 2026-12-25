// The agent's picture in a session's row of Roam's sidebar, in the tree and in Pinned.
//
// The row stays Roam's: its menu with Pin, its drag, marks and times. Ours is drawn in its place and draws Roam's own
// again, with the same row and the same model, but for one answer of it: how the row of an agent's session looks. A row
// without an agent gets Roam's model itself. Until the agents are known, and once anybody else replaces the row, nothing
// of ours is there.

import { contribute, type FacetHost, type PiRoamPrincipal, reportError } from "@earendil-works/pi-roam/v1";
import { Components, componentOf, SmartToyIcon } from "@earendil-works/pi-roam/v1/web";
import { type RailModel, type RailRow, RailRowView } from "@earendil-works/pi-roam/v1/web/coding";
import { type ComponentType, useSyncExternalStore } from "react";
import styles from "./agents.module.css";
import { type FaceRows, Faces } from "./faces.ts";
import { agentsPlugin } from "./plugin.ts";

type RowProps = { readonly row: RailRow; readonly model: RailModel };
type Icon = ComponentType;
/** The pixels of a picture drawn at the size of an icon, also on a screen with three to a point. */
const SIDE = 60;
const ASIDE_MS = 5_000;

/** The first frame alone: an animated picture would move in every row. */
async function stillOf(picture: Blob): Promise<string> {
  const frame = await createImageBitmap(picture);
  try {
    const canvas = document.createElement("canvas");
    canvas.width = canvas.height = SIDE;
    const from = Math.min(frame.width, frame.height);
    const draw = canvas.getContext("2d")!;
    draw.imageSmoothingQuality = "high";
    draw.drawImage(frame, (frame.width - from) / 2, (frame.height - from) / 2, from, from, 0, 0, SIDE, SIDE);
    return canvas.toDataURL("image/png");
  } finally {
    frame.close();
  }
}

/** What the rows go by: each session's icon, one component for all sessions of an agent, so that a row is drawn again only when its own changes. */
function facesOf() {
  let icons: ReadonlyMap<string, Icon> = new Map();
  const listeners = new Set<() => void>();
  return {
    of: (session: string) => icons.get(session),
    set: (next: ReadonlyMap<string, Icon>) => {
      icons = next;
      for (const listener of listeners) listener();
    },
    subscribe: (listener: () => void) => {
      listeners.add(listener);
      return () => void listeners.delete(listener);
    },
  };
}
type FacesNow = ReturnType<typeof facesOf>;

/** Roam's row `Plain`, with an agent's picture where the row is a session of one. */
function rowWith(Plain: ComponentType<RowProps>, faces: FacesNow): ComponentType<RowProps> {
  /** One model for all rows with the same icon, as long as Roam's own stays: its rows are drawn anew by what changes in it. */
  const models = new WeakMap<RailModel, Map<Icon, RailModel>>();
  const modelWith = (model: RailModel, component: Icon): RailModel => {
    const those = models.get(model) ?? new Map<Icon, RailModel>();
    models.set(model, those);
    const made = those.get(component) ?? {
      ...model,
      look: (row: RailRow) => {
        const look = model.look(row);
        // A session that folds, as with things shown, keeps its fold, around the picture.
        return { ...look, lead: look.lead === "none" ? "icon" as const : "fold" as const, icon: { kind: "kind" as const, component } };
      },
    };
    those.set(component, made);
    return made;
  };
  return function AgentRow({ row, model }) {
    const icon = useSyncExternalStore(faces.subscribe, () => (row.kind === "workspace" && row.presence.kind === "present" ? faces.of(row.workspace) : undefined));
    return <Plain row={row} model={icon === undefined ? model : modelWith(model, icon)} />;
  };
}

export function sessionFaces(host: FacetHost<PiRoamPrincipal>): void {
  contribute(host, agentsPlugin.id("session-faces"), (own) => {
    const { rows, picture } = own.get(Faces, {});
    const components = own.registry(Components);
    const faces = facesOf();

    /** By agent and picture, so that each is asked for and drawn once. */
    const icons = new Map<string, Promise<Icon | undefined>>();
    const iconOf = ({ id, picture: version }: FaceRows["agents"][number], ctx: Parameters<typeof picture>[1]): Promise<Icon | undefined> => {
      const key = JSON.stringify([id, version]);
      const making = icons.get(key) ?? (async () => {
        if (version === null) return () => <SmartToyIcon aria-hidden="true" />;
        const { bytes, type } = await picture({ agent: id }, ctx);
        const still = await stillOf(new Blob([bytes as Uint8Array<ArrayBuffer>], { type }));
        return () => <img className={styles.face} src={still} alt="" aria-hidden="true" draggable={false} data-agent-face={id} />;
      })().catch((error: unknown) => {
        icons.delete(key);
        if (!ctx.abortSignal?.aborted) reportError("agents: a picture for the sidebar", error, ctx);
        return undefined;
      });
      icons.set(key, making);
      return making;
    };
    own.on(rows, async ({ value }, ctx) => {
      if (value === null) return;
      const drawn = new Map(await Promise.all(value.agents.map(async (agent) => [agent.id, await iconOf(agent, ctx)] as const)));
      faces.set(new Map(value.sessions.flatMap(({ session, agent }) => {
        const icon = drawn.get(agent);
        return icon === undefined ? [] : [[session, icon] as const];
      })));
      settle();
    });

    // Of a component's implementations Roam gives only the one it uses. So Roam's own is read while ours isn't there, and
    // ours steps aside when anything changes beside it, to see what is there now.
    const given = own.writable<readonly ReturnType<typeof componentOf>[]>([]);
    own.contribute(Components, given);
    let ours: ReturnType<typeof componentOf> | undefined;
    let seen: typeof components.value | undefined;
    /** When ours stepped aside. Another plugin that does the same would do so for ours, and neither would ever rest. */
    const asides: number[] = [];
    const settle = () => {
      const taken = components.value?.get(RailRowView.name)?.value;
      if (ours !== undefined && taken === ours) {
        if (seen === undefined) seen = components.value;
        else if (seen !== components.value) {
          ours = seen = undefined;
          asides.push(performance.now());
          given.set([]);
        }
        return;
      }
      // Another plugin's: the row is that one's alone.
      if (taken === undefined || taken.replaces === true) {
        if (ours !== undefined) {
          ours = seen = undefined;
          given.set([]);
        }
        return;
      }
      if (ours !== undefined || rows.value === null || rows.value.sessions.length === 0) return;
      // Back once; a second time so soon it stays away until the page is loaded again.
      const last = asides.at(-2);
      if (last !== undefined && asides.at(-1)! - last < ASIDE_MS) return;
      ours = componentOf(RailRowView, rowWith(taken.component as unknown as ComponentType<RowProps>, faces), { replaces: true });
      given.set([ours]);
    };
    own.on(components, settle);
  });
}
