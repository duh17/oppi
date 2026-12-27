// What fills a session's context, for the app's Context panel. Its parts are known only where the agents run, so a
// session's worker reads them (`worker.ts`); the totals are in the conversation's own documents. The worker loads this
// file too, so it imports nothing but Roam and the plugin's names.

import { type Ctx, method, nul, obj, Session, SessionId, str, union, unknown } from "@earendil-works/pi-roam/v1";
import { ConversationKey } from "@earendil-works/pi-roam/v1/harness";
import type { View } from "./chat.ts";
import type { JsonRecord } from "../core/oppi.js";
import { oppiMobile } from "../plugin.ts";

/** On a session's worker. Configure, as Roam's own Session Info asks: the prompt holds instructions a reader doesn't see. */
export const SessionContext = oppiMobile.remote("session-context", {
  version: 1,
  params: { session: SessionId },
  hostAddress: ({ session }) => Session({ session }),
  admission: obj({}),
  methods: { read: method(obj({ conversation: ConversationKey }), unknown()) },
  ticks: { configure: { gives: ["read"] } },
});

/**
 * On a session's worker, for Roam's server alone: the model a conversation answers its next message with, as Roam names it;
 * null while it has none. The worker reads it from the conversation before each request, so this decides. What the server
 * knows of it is a choice still on its way there, or a word of an earlier one.
 */
export const AnsweringModel = oppiMobile.remote("answering-model", {
  version: 1,
  params: { session: SessionId },
  hostAddress: ({ session }) => Session({ session }),
  admission: obj({}),
  methods: { read: method(obj({ conversation: ConversationKey }), union([obj({ provider: str(), model: str() }), nul()])) },
});

/** Where a part comes from, in the app's words; `name` is empty when the kind says it all. */
type Source = { readonly kind: "pi" | "plugin" | "skills" | "agents" | "workspace"; readonly name: string };
/** What `SessionContext.read` answers: the prompt the model was sent, and the tools it can reach. */
export type ContextParts = {
  readonly sections: readonly { readonly key: string; readonly text: string; readonly source: Source }[];
  readonly promptChars: number;
  readonly agentsFiles: readonly { readonly path: string; readonly chars: number }[];
  readonly tools: readonly {
    readonly name: string;
    readonly chars: number;
    readonly inContext: boolean;
    readonly source: { readonly kind: "builtin" | "extension" | "mcp"; readonly name: string };
  }[];
  readonly extensions: readonly string[];
  /** Space compaction keeps free; undefined when it is off. */
  readonly reserveTokens?: number | undefined;
};

type Usage = { input: number; output: number; cacheRead: number; cacheWrite: number; totalTokens: number; cost: { total: number } };
type Ledger = { readonly models?: Record<string, Usage>; readonly tools?: Record<string, Usage> };

/** What a ledger's models and tools used together. */
function totals(ledger: Ledger | undefined) {
  const tokens = { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 };
  let cost = 0;
  for (const usage of [...Object.values(ledger?.models ?? {}), ...Object.values(ledger?.tools ?? {})]) {
    tokens.input += usage.input;
    tokens.output += usage.output;
    tokens.cacheRead += usage.cacheRead;
    tokens.cacheWrite += usage.cacheWrite;
    tokens.total += usage.totalTokens;
    cost += usage.cost.total;
  }
  return { tokens, cost };
}

/**
 * What the conversation used so far, from its ledger (`pi.usage`), its models named by `nameOf`. Each name once, with
 * all of its use: Roam files an answer under the kind of its provider ("anthropic") and one that failed before it began
 * under the account's id, which `nameOf` may give that same name. App 1.3.0 crashes on a model listed twice.
 */
export function spent({ docs }: Pick<View, "docs">, nameOf: (provider: string) => string) {
  const ledger = docs["pi.usage"] as Ledger | undefined;
  const models = new Map<string, { provider: string; model: string; tokens: number; cost: number }>();
  for (const [key, usage] of Object.entries(ledger?.models ?? {})) {
    const at = key.indexOf("/");
    const [provider, model] = [nameOf(key.slice(0, at)), key.slice(at + 1)];
    const { tokens, cost } = models.get(`${provider}/${model}`) ?? { tokens: 0, cost: 0 };
    models.set(`${provider}/${model}`, { provider, model, tokens: tokens + usage.totalTokens, cost: cost + usage.cost.total });
  }
  return { ...totals(ledger), modelBreakdown: [...models.values()].sort((one, other) => other.tokens - one.tokens) };
}

/**
 * The newest ledger of each session a person had open since Roam started, bounded as an LRU. Each person has
 * their own: seeing a session's row doesn't mean being let in to its conversation.
 */
const LEDGERS_MAX = 500;
const ledgers = new Map<string, Ledger>();
type As = Pick<Ctx, "principal">;
const ledgerOf = ({ principal }: As, session: string) => `${(principal as { person?: string }).person} ${session}`;

export function keepLedger(ctx: As, session: string, { docs }: Pick<View, "docs">): void {
  const ledger = docs["pi.usage"] as Ledger | undefined;
  if (!ledger) return;
  const key = ledgerOf(ctx, session);
  ledgers.delete(key);
  ledgers.set(key, ledger);
  while (ledgers.size > LEDGERS_MAX) {
    const oldest = ledgers.keys().next().value;
    if (oldest === undefined) break;
    ledgers.delete(oldest);
  }
}

export const dropLedger = (ctx: As, session: string): boolean => ledgers.delete(ledgerOf(ctx, session));

/**
 * What `session` used as far as this person's own chats told. Roam's lists don't say, and the app needs both fields in
 * every row and takes them as they come, so a row with zeros would wipe what the chat showed.
 */
export const lastTotals = (ctx: As, session: string) => totals(ledgers.get(ledgerOf(ctx, session)));

/** About four characters a token, as Roam and Oppi estimate a prompt's parts. */
const tokensOf = (chars: number) => Math.ceil(chars / 4);

/** The skills a prompt lists, as Pi writes them there. */
function skillsIn(text: string): JsonRecord[] {
  const plain = (words = "") => words.replaceAll("&lt;", "<").replaceAll("&gt;", ">").replaceAll("&quot;", '"').replaceAll("&apos;", "'").replaceAll("&amp;", "&");
  const listed = /<name>(.*?)<\/name>\s*<description>([\s\S]*?)<\/description>\s*<location>(.*?)<\/location>/g;
  return [...text.matchAll(listed)].map(([, name, description, path]) => ({ name: plain(name), description: plain(description), path: plain(path) }));
}

/** `parts` as the app's `get_session_stats` has them. */
export function composition(parts: ContextParts): JsonRecord {
  const skills = parts.sections.filter(({ source }) => source.kind === "skills").map(({ text }) => text).join("\n");
  const agentsFiles = parts.agentsFiles.map(({ path, chars }) => ({ path, chars, tokens: tokensOf(chars) }));
  const agentsChars = parts.agentsFiles.reduce((sum, { chars }) => sum + chars, 0);
  return {
    contextComposition: {
      piSystemPromptChars: parts.promptChars,
      piSystemPromptTokens: tokensOf(parts.promptChars),
      agentsChars,
      agentsTokens: tokensOf(agentsChars),
      agentsFiles,
      skillsListingChars: skills.length,
      skillsListingTokens: tokensOf(skills.length),
      tools: parts.tools.map(({ chars, ...tool }) => ({ ...tool, tokens: tokensOf(chars) })),
      ...(parts.reserveTokens === undefined ? {} : { compactionReserveTokens: parts.reserveTokens }),
      promptSections: parts.sections.map(({ key, text, source }) => ({ key, chars: text.length, source })),
    },
    loadedResources: { skills: skillsIn(skills), extensions: parts.extensions.map((name) => ({ name, path: "" })) },
  };
}
