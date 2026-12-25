// The phone part in a session's worker: `SessionContext`, what the agent's prompt and tools are made of, `AnsweringModel`,
// and the mention that marks comments.

import { allow, constant, deny, type FacetHost, type FacetSelf, type PiRoamPrincipal, sleep, until } from "@earendil-works/pi-roam/v1";
import { conversationId } from "@earendil-works/pi-roam/v1/harness";
import {
  type Agent,
  admitBySessionAccess,
  type ContextView,
  DEFAULT_COMPACTION_POLICY,
  getCurrentSystemMessage,
  getSystemMessageText,
} from "@earendil-works/pi-roam/v1/worker";
import { HarnessSettings, SessionHarness } from "@earendil-works/pi-roam/v1/worker/harness";
import { mentionExpander } from "@earendil-works/pi-roam/v1/worker/mentions";
import { type Comments, CommentsMention } from "./comments.ts";
import { AnsweringModel, type ContextParts, SessionContext } from "./context.ts";

type Section = ContextParts["sections"][number];
/** How often it is looked whether the agent has its parts again. */
const AGAIN_MS = 50;

export function phoneWorker(host: FacetHost<PiRoamPrincipal>): void {
  host.serve(
    SessionContext,
    (_params, _principal, _admitted, self) => {
      const harness = self.registry(SessionHarness);
      const settings = self.registry(HarnessSettings);
      return {
        read: async ({ conversation }, ctx) => {
          for (;;) {
            const open = (await until(harness, (found) => found !== undefined, ctx))!;
            await open.ready(ctx);
            const { objects } = open;
            const found = await open.durable.conversation(conversationId(conversation), ctx);
            if (found === undefined) throw new Error("This session has no such conversation.");
            const [agent, view] = [await found.agent(ctx), await found.context(ctx)];
            // Without them Roam has taken all parts and tools from the agent, as while the session's own state is away for a
            // moment, and `ready` doesn't wait for that.
            if (objects !== undefined && open.objects === objects) return partsOf(agent, view, settings.value.compaction);
            await sleep(AGAIN_MS, ctx);
          }
        },
      };
    },
    { admit: admitBySessionAccess(SessionContext) },
  );
  host.serve(
    AnsweringModel,
    (_params, _principal, _admitted, self) => {
      const harness = self.registry(SessionHarness);
      return {
        read: async ({ conversation }, ctx) => {
          const open = (await until(harness, (found) => found !== undefined, ctx))!;
          // What a message waits for too: the choices this worker has heard of are taken up.
          await open.ready(ctx);
          const found = await open.durable.conversation(conversationId(conversation), ctx);
          const model = (await found?.agent(ctx))?.model;
          return model ? { provider: model.provider, model: model.modelId } : null;
        },
      };
    },
    { admit: (_params, principal) => constant(principal.kind === "server" ? allow({}) : deny("oppi.mobile: only Pi Roam's server asks this")) },
  );
}

/** Has the worker keep a comments mention's data, and give the agent the text the message doesn't have. */
export function commentsWorker(self: FacetSelf): void {
  mentionExpander(self, CommentsMention, {
    ids: () => [],
    available: () => ({ kind: "readable" }),
    expand: async (subject) => {
      const { text, apart } = subject as unknown as Comments;
      return { kind: "expanded", attributes: [], content: apart ? [{ type: "text", text }] : [] };
    },
  });
}

/** Roam's kinds that give prompt parts and tools, by name: importing them would run their plugins' code in every session's worker. */
const [AGENTS_FILES, SKILLS, INSTRUCTIONS, CODING] = ["pi.prompt.agents-files", "pi.prompt.skills", "pi.prompt.instructions", "pi.tools.coding"];

/** The kind of an extension that is a thing's part: a nearer place's part has `@<where>` after it. */
const kindOf = (extension: string) => extension.split("@")[0] ?? "";
/** How the namespace of an MCP server's tools starts; the server's name follows. */
const MCP = "mcp__";

function sourceOf(extension: string | undefined): Section["source"] {
  switch (extension && kindOf(extension)) {
    case undefined:
      return { kind: "pi", name: "" };
    case AGENTS_FILES:
      return { kind: "agents", name: "" };
    case SKILLS:
      return { kind: "skills", name: "" };
    case INSTRUCTIONS:
      return { kind: "workspace", name: "" };
  }
  const name = extension as string;
  // Roam's own plugins are `pi.<plugin>`, and Durable's extensions have no dot.
  return { kind: name.startsWith("pi.") || !name.includes(".") ? "pi" : "plugin", name };
}

/** The kind that gave a section of Roam's which the agent has no more: its thing or file is gone since it was sent. */
function kindBefore(key: string, text: string): string | undefined {
  if (key === "project_context" || PROJECT_FILE.test(text)) return AGENTS_FILES;
  return key === "skills" ? SKILLS : key === "workspace_instructions" ? INSTRUCTIONS : undefined;
}
/** How the section of an AGENTS.md file starts. */
const PROJECT_FILE = /^\s*<project_instructions\b/;

/** What compaction keeps free, in the order of Durable's `compactionPolicy`, which it doesn't export; undefined when it is off. */
function reserveOf({ compaction: own, model }: Agent, general: Agent["compaction"]): number | undefined {
  const key = model && `${model.provider}/${model.modelId}`;
  const [ownModel, generalModel] = [own, general].map((settings) => (key === undefined ? undefined : settings?.modelOverrides?.[key]));
  const layers = [ownModel, generalModel, own, general, DEFAULT_COMPACTION_POLICY];
  // Off for a conversation is off, unless the conversation says otherwise for this very model.
  const enabled = ownModel?.enabled ?? (own?.enabled === false ? false : layers.find((layer) => layer?.enabled !== undefined)?.enabled);
  return enabled ? layers.find((layer) => layer?.reserveTokens !== undefined)?.reserveTokens : undefined;
}

/** The prompt the model was sent, replayed from the context (never a fresh render), and the tools it has now. */
export function partsOf(agent: Agent, view: Pick<ContextView, "messages">, general: Agent["compaction"]): ContextParts {
  const system = getCurrentSystemMessage(view.messages);
  const owner = new Map(agent.extensions.flatMap(({ name, sections }) => (sections ?? []).map(({ key }) => [key, name] as const)));
  const sent = Object.entries(system?.sections ?? {}).flatMap(([key, text]) => (text === null ? [] : [{ key, text, source: sourceOf(owner.get(key) ?? kindBefore(key, text)) }]));
  // The heading and each file are sections of Roam's; the app reads them as one, and lists the files under it.
  const files = sent.filter(({ source }) => source.kind === "agents");
  const [heading] = files;
  const sections = sent.flatMap((section) =>
    section === heading ? [{ ...section, text: files.map(({ text }) => text).join("\n\n") }] : files.includes(section) ? [] : [section],
  );
  const offered = new Set(agent.tools.map(({ name }) => name));
  const toolsOf = new Map(agent.extensions.flatMap(({ name, tools }) => (tools ?? []).map((tool) => [tool.name, name] as const)));
  return {
    sections,
    promptChars: system ? getSystemMessageText(system).length : 0,
    agentsFiles: files.filter(({ text }) => PROJECT_FILE.test(text)).map(({ key, text }) => ({ path: key, chars: text.length })),
    tools: [...agent.tools, ...agent.callable.filter(({ name }) => !offered.has(name))].map(({ name, description, parameters, namespace }) => {
      const from = toolsOf.get(name) ?? "";
      return {
        name,
        chars: JSON.stringify({ name, description, parameters }).length,
        inContext: offered.has(name),
        source: namespace?.name.startsWith(MCP)
          ? { kind: "mcp", name: namespace.name.slice(MCP.length) }
          : kindOf(from) === CODING
            ? { kind: "builtin", name: "" }
            : { kind: "extension", name: from },
      };
    }),
    extensions: agent.extensions.map(({ name }) => name),
    reserveTokens: reserveOf(agent, general),
  };
}
