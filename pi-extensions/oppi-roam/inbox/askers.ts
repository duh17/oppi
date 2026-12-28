// What a plugin says of the requests it raises, for the Inbox and the alerts on the phone: Roam tells a reader only that "a
// plugin" asks. Given by name, as `PhoneRoutes` is: `plugin("oppi.mobile").registry("askers", { version: 1 })`. Where this
// plugin isn't installed nobody reads it, and one that says nothing stays "Plugin".

import type { ComposeContext, Ctx, RegistryTable } from "@earendil-works/pi-roam/v1";
import { oppiMobile } from "../plugin.ts";
import type { ModelChoice } from "../phone/session.ts";

/** How what a request tells of stands; `waiting` when its plugin doesn't say. */
export type AskedState = "failed" | "waiting" | "done";
export type AskedAs = {
  readonly state?: AskedState;
  /** The choice that goes on, word for word, drawn as the main button; none for what asks for consent. */
  readonly main?: string;
  /** Its symbol, of the names in Oppi's `extension-surface-icons.ts`. */
  readonly mainSymbol?: string;
  /** The question in its parts (`parts.ts`), for a page that draws them; unchecked. */
  readonly parts?: unknown;
  /** The session it is asked for, by its id: the question then stands in that chat too, for who may open it. */
  readonly chat?: string;
};
/** A new session an answer would start, and the model it would send to. */
export type Start = { readonly place: string; readonly model: Pick<ModelChoice, "provider" | "model"> };
export type Asker = {
  /** What the person knows the plugin by: "Schedules". */
  readonly title: string;
  /** Of the names in Oppi's `extension-surface-icons.ts`. */
  readonly symbol: string;
  /** What it says of request `id`; undefined or false for one that isn't its own. Asked often: it answers from memory. */
  readonly asked: (request: string) => AskedAs | boolean | undefined;
  /**
   * What answer `answer`, word for word, to request `id` would start; undefined for nothing, and for a request that isn't its
   * own. Asked right before the answer is given, which it only is where the person allows what `model` would send to. What it
   * throws refuses the answer, in its words. `ctx` acts as the person.
   */
  readonly starts?: (request: string, answer: string, ctx: Ctx) => Start | undefined | Promise<Start | undefined>;
};
export type AskedBy = Pick<Asker, "title" | "symbol"> & AskedAs;
/** Who raised request `id`, by the plugins' own word. */
type Who = (request: string) => AskedBy | undefined;
type Starts = (request: string, answer: string, ctx: Ctx) => Promise<readonly Start[]>;
export type Askers = Who & { readonly starts: Starts };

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
  // Roam doesn't say which plugin asked, and one may not know its request yet: each is asked, and any that fails refuses.
  const starts: Starts = async (request, answer, ctx) => {
    const said: unknown[] = await Promise.all(askers.map(async (each) => (each.starts === undefined ? undefined : each.starts(request, answer, ctx))));
    return said.flatMap((start) => {
      if (start === undefined) return [];
      const { place, model } = (isPlain(start) ? start : {}) as Partial<Record<keyof Start, unknown>>;
      const { provider, model: name } = (isPlain(model) ? model : {}) as Partial<Record<keyof Start["model"], unknown>>;
      if (!isText(place) || !isText(provider) || !isText(name)) throw new Error("The plugin that asks doesn't say which model this would use. Nothing was sent.");
      return [{ place, model: { provider, model: name } }];
    });
  };
  const who: Who = (request) => {
    for (const { title, symbol, asked } of askers) {
      let said: unknown;
      try {
        said = asked(request);
      } catch {
        // Its own fault, and no reason to keep the request from the person.
      }
      // No promise either: what is told later says nothing now.
      if (said !== true && !isPlain(said)) continue;
      const { state, main, mainSymbol, parts, chat } = said as Partial<Record<keyof AskedAs, unknown>>;
      return {
        title,
        symbol,
        ...(STATES.includes(state) ? { state: state as AskedState } : {}),
        ...(isText(main) ? { main, ...(isSymbol(mainSymbol) ? { mainSymbol } : {}) } : {}),
        ...(parts === undefined ? {} : { parts }),
        ...(isText(chat) ? { chat } : {}),
      };
    }
    return undefined;
  };
  return Object.assign(who, { starts });
}

/** The plugins' word as it is now, for whoever reads requests (`sourceOf`); set while the Inbox part runs. */
export const askers: { now: Who; starts: Starts } = { now: () => undefined, starts: async () => [] };
