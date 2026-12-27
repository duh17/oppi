// Who a plugin's message is from, as the app's card names it (`docs/plugins.md`, "Name who your plugin's messages are from"). Roam
// stores the name a plugin signs with, and the model reads it; a plugin may have the phone show another one, which no model
// gets to read. A chat never waits for it: it is drawn with the stored name, and again once the plugin has said.

import { checkValue, type ComposeContext, type Ctx, type Host, type PiRoamPrincipal, type PluginName, type RegistryTable, reportError, withAbortSignal } from "@earendil-works/pi-roam/v1";
import type { ServerRuntime } from "@earendil-works/pi-roam/v1/server";
import { oneLine } from "../core/oppi.js";
import { PlainIcon } from "../icons/contract.ts";
import { unseenInName } from "../inbox/seen.ts";
import { oppiMobile } from "../plugin.ts";
import type { PluginWords } from "./cards.ts";
import type { McpApps } from "../mcp-apps/server.ts";
import type { ChatThings } from "./things.ts";
import { cut } from "./text.ts";

/** What one message of a plugin's is shown as from. `symbol`: an SF Symbol's name. */
export type PhoneSender = { readonly name: string; readonly symbol?: string | undefined };
export type SendersOf = {
  /**
   * Asked for the plugin's own messages of one session alone, all that a phone shows at once, each with its words as the
   * plugin sent them. `ctx` acts as the person who reads. Answers by a message's id; one left out keeps its stored name.
   */
  readonly names: (asked: { readonly session: string; readonly messages: readonly { readonly id: number; readonly text: string }[] }, ctx: Ctx) => Promise<Readonly<Record<number, PhoneSender>> | undefined>;
};
export const PhoneSenders = oppiMobile.registry<SendersOf, ReadonlyMap<string, SendersOf>>("senders", { version: 1 });

/** Composes `PhoneSenders`: by the plugin that gave it, as Pi Roam knows it (its folder), never by what it says. */
export function composeSenders(table: RegistryTable<SendersOf>, { report }: ComposeContext): ReadonlyMap<string, SendersOf> {
  const senders = new Map<string, SendersOf>();
  for (const { plugin, value } of table) {
    if (senders.has(plugin)) report({ message: "it names the senders of its messages twice", plugins: [plugin] });
    else senders.set(plugin, value);
  }
  return senders;
}

/** The plugins as Pi Roam has them now. */
export type Plugins = {
  /** The one of this name; neither field for one that isn't there. */
  readonly of: (name: string) => { readonly title?: string | undefined; readonly senders?: SendersOf | undefined };
  readonly host: Pick<Host<PiRoamPrincipal>, "root">;
  /** What their things are drawn by in a chat. */
  readonly things?: ChatThings;
  /** The views of the MCP servers' tools in a chat. */
  readonly apps?: McpApps;
};

export function pluginsOf(runtime: { readonly value: ServerRuntime }, senders: { readonly value: ReadonlyMap<string, SendersOf> }, things?: ChatThings, apps?: McpApps): Plugins {
  return {
    of: (name) => {
      const row = runtime.value.plugins.rows().byName(name as PluginName);
      return row ? { title: row.manifest?.title, senders: senders.value.get(row.plugin) } : {};
    },
    host: { root: (work, ctx, options) => runtime.value.host.root(work, ctx, options) },
    ...(things ? { things } : {}),
    ...(apps ? { apps } : {}),
  };
}

const NAME_MAX = 80;
/** Longer than any name; cut first, as `oneLine` makes a mere "…" of one endless character. */
const LINE_MAX = 500;
/** `name` as a card has it: one line, not empty; undefined for one a person wouldn't see, or not all of. */
export const nameOf = (name: unknown): string | undefined => {
  const line = typeof name === "string" ? cut(oneLine(cut(name, LINE_MAX)) ?? "", NAME_MAX).trim() : "";
  return line !== "" && unseenInName(line) === undefined ? line : undefined;
};
/** What a plugin answered for one message: nothing but a name and a symbol is taken. */
function senderOf(given: unknown): PhoneSender | undefined {
  const { name, symbol } = (typeof given === "object" && given !== null ? given : {}) as { name?: unknown; symbol?: unknown };
  const shown = nameOf(name);
  return shown === undefined ? undefined : { name: shown, symbol: checkValue(PlainIcon, { kind: "symbol", name: symbol }) === undefined ? (symbol as string) : undefined };
}

/** How long a plugin may take. Nobody waits for it, but what it holds goes. */
const LONGEST_MS = 5_000;

/** A plugin's message, by its entry's id. */
export type PluginMessage = { readonly id: number } & Pick<PluginWords, "plugin" | "words">;

/** The senders of the plugins' messages in one chat, as one person reads it. */
export class SenderNames {
  readonly #session: string;
  readonly #plugins: Plugins | undefined;
  readonly #ctx: Ctx;
  readonly #longest: number;
  readonly #given = new Map<number, PhoneSender>();
  /** By message: done when its plugin has answered. */
  readonly #asked = new Map<number, Promise<void>>();

  constructor(session: string, plugins: Plugins | undefined, ctx: Ctx, longest = LONGEST_MS) {
    this.#session = session;
    this.#plugins = plugins;
    this.#ctx = ctx;
    this.#longest = longest;
  }

  /** What its plugin says of message `id`, as far as it has. */
  given(id: number): PhoneSender | undefined {
    return this.#given.get(id);
  }

  /** The title of plugin `name`, or its name where Pi Roam has no such plugin now: never what a message says. */
  sourceOf(name: string): string {
    return nameOf(this.#plugins?.of(name).title) ?? name;
  }

  /** Asks each plugin once for all of its messages in `all` that it wasn't asked for yet; done when all have answered, or it is too late. Never throws. */
  async learn(all: readonly PluginMessage[]): Promise<void> {
    for (const [plugin, messages] of Map.groupBy(all.filter(({ id }) => !this.#asked.has(id)), ({ plugin }) => plugin)) {
      const answered = this.#ask(plugin, messages);
      for (const { id } of messages) this.#asked.set(id, answered);
    }
    await Promise.all(all.map(({ id }) => this.#asked.get(id)));
  }

  async #ask(plugin: string, messages: readonly PluginMessage[]): Promise<void> {
    const limit = AbortSignal.timeout(this.#longest);
    const late = new Promise<undefined>((resolve) => limit.addEventListener("abort", () => resolve(undefined), { once: true }));
    try {
      const { senders } = this.#plugins?.of(plugin) ?? {};
      if (this.#plugins === undefined || senders === undefined) return;
      const asked = { session: this.#session, messages: messages.map(({ id, words }) => ({ id, text: words })) };
      // A root of its own, as the same person: what the plugin holds goes when it has answered.
      const answering = this.#plugins.host.root((own) => senders.names(asked, own as Ctx), withAbortSignal(limit, this.#ctx), { principal: this.#ctx.principal as PiRoamPrincipal });
      const answer = await Promise.race([answering, late]);
      for (const { id } of messages) {
        const sender = senderOf(answer?.[id]);
        if (sender) this.#given.set(id, sender);
      }
    } catch (error) {
      if (!limit.aborted && !this.#ctx.abortSignal?.aborted) reportError(`oppi.mobile: who ${plugin}'s messages are from`, error, this.#ctx);
    }
  }
}
