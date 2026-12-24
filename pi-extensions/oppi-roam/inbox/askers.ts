// What a plugin says of the requests it raises, for the Inbox and the alerts on the phone: Roam tells a reader only that "a
// plugin" asks. Given by name, as `PhoneRoutes` is: `plugin("oppi.mobile").registry("askers", { version: 1 })`. Where this
// plugin isn't installed nobody reads it, and one that says nothing stays "Plugin".

import type { ComposeContext, RegistryTable } from "@earendil-works/pi-roam/v1";
import { oppiMobile } from "../plugin.ts";

/** How what a request tells of stands; `waiting` when its plugin doesn't say. */
export type AskedState = "failed" | "waiting" | "done";
export type AskedAs = {
  readonly state?: AskedState;
  /** The choice that goes on, word for word, drawn as the main button; none for what asks for consent. */
  readonly main?: string;
  /** Its symbol, of the names in Oppi's `extension-surface-icons.ts`. */
  readonly mainSymbol?: string;
};
export type Asker = {
  /** What the person knows the plugin by: "Schedules". */
  readonly title: string;
  /** Of the names in Oppi's `extension-surface-icons.ts`. */
  readonly symbol: string;
  /** What it says of request `id`; undefined or false for one that isn't its own. Asked often: it answers from memory. */
  readonly asked: (request: string) => AskedAs | boolean | undefined;
};
export type AskedBy = Pick<Asker, "title" | "symbol"> & AskedAs;
/** Who raised request `id`, by the plugins' own word. */
export type Askers = (request: string) => AskedBy | undefined;

export const AskersOf = oppiMobile.registry<Asker, Askers>("askers", { version: 1 });

const STATES: readonly unknown[] = ["failed", "waiting", "done"];
const isSymbol = (value: unknown): value is string => typeof value === "string" && /^[a-z0-9]+(?:\.[a-z0-9]+)*$/.test(value);
const isPlain = (value: unknown): value is object => typeof value === "object" && value !== null && [Object.prototype, null].includes(Object.getPrototypeOf(value) as object | null);
const isText = (value: unknown): value is string => typeof value === "string" && value.trim() !== "";

/** Composes `AskersOf`: values come unchecked from other plugins, and a wrong one takes only itself away. */
export function composeAskers(table: RegistryTable<Asker>, { report }: ComposeContext): Askers {
  const askers = table.flatMap(({ plugin, value }) => {
    if (isText(value?.title) && isSymbol(value.symbol) && typeof value.asked === "function") return [value];
    report({ message: "An asker needs a title, a symbol and asked().", plugins: [plugin] });
    return [];
  });
  return (request) => {
    for (const { title, symbol, asked } of askers) {
      let said: unknown;
      try {
        said = asked(request);
      } catch {
        // Its own fault, and no reason to keep the request from the person.
      }
      // No promise either: what is told later says nothing now.
      if (said !== true && !isPlain(said)) continue;
      const { state, main, mainSymbol } = said as Partial<Record<keyof AskedAs, unknown>>;
      return {
        title,
        symbol,
        ...(STATES.includes(state) ? { state: state as AskedState } : {}),
        ...(isText(main) ? { main, ...(isSymbol(mainSymbol) ? { mainSymbol } : {}) } : {}),
      };
    }
    return undefined;
  };
}

/** The plugins' word as it is now, for whoever reads requests (`sourceOf`); set while the Inbox part runs. */
export const askers: { now: Askers } = { now: () => undefined };
