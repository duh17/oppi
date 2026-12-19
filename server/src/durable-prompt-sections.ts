import { BACKGROUND_CONTEXT } from "@earendil-works/chord/context";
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
import { renderSkills, type DurableProjectResources } from "./durable-project-resources.js";
import type { OppiAppend } from "./oppi-docs.js";
import { renderProjectContext } from "./project-context-files.js";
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
 * What the `codemode` section says before upstream's lists: a request that offers codemode offers
 * only the direct tools (`durable-direct-tools.ts`), so every tool and namespace the section lists
 * is a script's, and a model that has not met code mode learns how to look one up.
 */
const SCRIPT_ONLY_LEAD =
  "The tools and namespaces below are not offered as direct calls: call them from a codemode " +
  'script, as `await tools.<name>(args)`. `api("<namespace>")`, `api("<tool>")` or ' +
  "`api({ query })` shows their parameters and what they resolve to: the typed value of a tool " +
  "with an output type, else its text.";

/**
 * pi-durable's `codemode` extension as durable sessions select it: its section renders only in a
 * request that offers codemode, led by `SCRIPT_ONLY_LEAD`. Upstream's section already leaves out
 * the offered tools and says what the ones that do not resolve to their text return.
 */
export function durableCodemode(extension: Extension): Extension {
  const offered = offeredSectionsOnly(extension, CODEMODE_TOOL_NAME);
  return {
    ...offered,
    sections: offered.sections?.map((section) =>
      section.key === CODEMODE_TOOL_NAME
        ? {
            ...section,
            render: async (input, context) => {
              const text = await section.render(input, context);
              return text === undefined ? undefined : `${SCRIPT_ONLY_LEAD}\n${text}`;
            },
          }
        : section,
    ),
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
