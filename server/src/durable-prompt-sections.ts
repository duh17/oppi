import { BACKGROUND_CONTEXT } from "@earendil-works/chord/context";
import { toCodemodeIdentifier } from "@earendil-works/pi-codemode/declarations";
import { AgentDoc, type Conversation, type Extension } from "@earendil-works/pi-durable";
import { CODEMODE_TOOL_NAME } from "@earendil-works/pi-durable/codemode";
import {
  BasePromptDoc,
  PROJECT_CONTEXT_FIELDS,
  ProjectContextDoc,
  type BasePrompt,
  type ProjectContextField,
} from "../plugins/project-context/contract.js";
import { runtimeInstructions } from "./durable-agent.js";
import {
  renderProjectContext,
  renderSkills,
  type DurableProjectResources,
} from "./durable-project-resources.js";
import type { OppiAppend } from "./oppi-docs.js";
import type { DurableBasePrompt } from "./pi-global-config.js";

/**
 * The project resources a durable session presents, with Oppi's appends to its prompt: what
 * `oppiAppendSystemPrompt` returns, in its order.
 */
export type PresentedResources = DurableProjectResources & {
  readonly appends: readonly OppiAppend[];
};

/**
 * Store the rendered sections; a changed section reaches the model on its next request. The
 * appends render as one section, joined as Pi joins a classic session's appends.
 */
export async function syncProjectContext(
  conversation: Conversation,
  resources: PresentedResources,
): Promise<void> {
  const tools = (await conversation.agent(BACKGROUND_CONTEXT)).tools.map((tool) => tool.name);
  const next: Record<ProjectContextField, string | undefined> = {
    oppiAppend:
      resources.appends.length > 0
        ? resources.appends.map((append) => append.text).join("\n\n")
        : undefined,
    projectContext: renderProjectContext(resources.contextFiles),
    skills: renderSkills(resources.skills, tools),
  };
  await conversation.commit(async (tx) => {
    const doc = await tx.doc(ProjectContextDoc, conversation.id);
    for (const field of PROJECT_CONTEXT_FIELDS) {
      const value = next[field];
      if (doc[field] === value) continue;
      if (value === undefined) delete doc[field];
      else doc[field] = value;
    }
  }, BACKGROUND_CONTEXT);
}

/** The `Working directory` line older layouts put after the base prompt in `instructions`. */
const WORKING_DIRECTORY_LINE = /^Working directory: [^\n]*$/m;

/**
 * The start of a base prompt Pi generated (its 0.87 and 1.x preambles), or the stand-in the first
 * durable release used. Older layouts stored it in `instructions` with the server build's paths.
 */
const PI_GENERATED_BASE =
  /^(?:You are [^\n]*? inside pi, a coding agent harness\.|You are an expert coding assistant\. Use the available tools to inspect and change files\. Be concise\.)/;

/**
 * Lay out a conversation an older release created as current ones are (`PROMPT_SECTIONS`, then
 * `runtimeInstructions`), once, so every conversation sends one hierarchy:
 *
 * - Before `BasePromptDoc`, `instructions` held the whole prompt: the base prompt, the `Working
 *   directory` line, then `APPEND_SYSTEM.md` and the Agent's appended text (once also the
 *   workspace prompt, which `oppi_append` now sends: a copy matching the current one is dropped).
 *   Pi's generated base prompt is built again for this session, since the stored copy names the
 *   server build that wrote it. Any other base (`SYSTEM.md`, the sandbox prompt, a `replace`
 *   Agent's text) stays as written, and so does the text after the line, as the `addendum`.
 * - The first `BasePromptDoc` release kept `APPEND_SYSTEM.md` and the Agent's text in
 *   `instructions`; they move to the `addendum`.
 * - A branch from before the conversion forks `pi.agent` as of its entry but `BasePromptDoc` as
 *   it is now: its older `instructions` are already laid out there, so they are only replaced.
 *
 * `instructions` then name the conversation's working directory, retargeted when it moved. A
 * conversation already laid out for its cwd is not written, so its prompt stays byte for byte.
 */
export async function convergePromptLayout(
  conversation: Conversation,
  input: {
    /** The conversation's `BasePromptDoc`, as stored. */
    stored: BasePrompt | undefined;
    /** Where it runs when its `pi.agent` names no cwd. */
    cwd: string;
    /** This session's base prompt as a new conversation gets it; read only when needed. */
    base: () => DurableBasePrompt;
    workspacePrompt: string | undefined;
  },
): Promise<void> {
  const agent = await conversation.agent(BACKGROUND_CONTEXT);
  const runtime = runtimeInstructions(agent.cwd ?? input.cwd);
  if (input.stored?.preamble !== undefined && agent.instructions === runtime) return;
  await conversation.commit(async (tx) => {
    const state = await tx.doc(AgentDoc, conversation.id);
    const basePrompt = await tx.doc(BasePromptDoc, conversation.id);
    const instructions = state.instructions;
    if (basePrompt.preamble === undefined) {
      const legacy = splitLegacyInstructions(instructions, input.workspacePrompt);
      Object.assign(
        basePrompt,
        legacy.base !== undefined && !PI_GENERATED_BASE.test(legacy.base)
          ? { preamble: legacy.base }
          : input.base().sections,
      );
      if (legacy.rest !== undefined) basePrompt.addendum = legacy.rest;
    } else if (
      instructions !== undefined &&
      basePrompt.addendum === undefined &&
      !WORKING_DIRECTORY_LINE.test(instructions)
    ) {
      basePrompt.addendum = instructions;
    }
    state.instructions = runtime;
  }, BACKGROUND_CONTEXT);
}

/**
 * Instructions laid out before `BasePromptDoc`, split around their `Working directory` line: the
 * base prompt before it, and the text after it without a leading copy of `workspacePrompt`.
 * Without the line, all of it is kept as `rest`.
 */
function splitLegacyInstructions(
  text: string | undefined,
  workspacePrompt: string | undefined,
): { base?: string; rest?: string } {
  if (!text) return {};
  const line = WORKING_DIRECTORY_LINE.exec(text);
  if (!line) return { rest: text };
  const base = text.slice(0, line.index).replace(/\n\n$/, "");
  let rest = text.slice(line.index + line[0].length).replace(/^\n\n/, "");
  if (workspacePrompt && (rest === workspacePrompt || rest.startsWith(`${workspacePrompt}\n\n`)))
    rest = rest.slice(workspacePrompt.length).replace(/^\n\n/, "");
  return { ...(base ? { base } : {}), ...(rest ? { rest } : {}) };
}

/**
 * pi-durable's `codemode` extension as durable sessions select it: its section renders only in a
 * request that offers codemode, and lists only the tools the request does not already declare.
 */
export function durableCodemode(extension: Extension): Extension {
  return offeredSectionsOnly(withoutDirectTextTools(extension), CODEMODE_TOOL_NAME);
}

/**
 * The `codemode` section without the tools the request already declares to the model whose
 * script result is their text: the section would repeat their declaration word for word. A
 * declared tool with a structured result stays, since only the section says what a script gets
 * back. One line still names the left-out tools, so a script knows it can call them.
 */
function withoutDirectTextTools(extension: Extension): Extension {
  return {
    ...extension,
    sections: extension.sections?.map((section) => ({
      ...section,
      render: async (input, context) => {
        const offered = new Set(input.agent.tools.map((tool) => tool.name));
        const repeated = input.agent.callable.filter(
          (tool) => offered.has(tool.name) && tool.structuredOutputSchema === undefined,
        );
        if (repeated.length === 0) return section.render(input, context);
        const callable = input.agent.callable.filter((tool) => !repeated.includes(tool));
        const text = await section.render(
          { ...input, agent: { ...input.agent, callable } },
          context,
        );
        const names = repeated.map((tool) => `\`${toCodemodeIdentifier(tool.name)}\``).join(", ");
        const note = `Also callable, declared to you directly; each resolves to its text output: ${names}.`;
        return text === undefined ? note : `${text}\n\n${note}`;
      },
    })),
  };
}

/** `extension` whose prompt sections render only in a request that offers the tool `tool`. */
function offeredSectionsOnly(extension: Extension, tool: string): Extension {
  return {
    ...extension,
    sections: extension.sections?.map((section) => ({
      ...section,
      render: (input, context) =>
        input.agent.tools.some((offered) => offered.name === tool)
          ? section.render(input, context)
          : undefined,
    })),
  };
}
