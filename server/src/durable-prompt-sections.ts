import { BACKGROUND_CONTEXT } from "@earendil-works/chord/context";
import { toCodemodeIdentifier } from "@earendil-works/pi-codemode/declarations";
import { AgentDoc, type Conversation, type Extension } from "@earendil-works/pi-durable";
import { CODEMODE_TOOL_NAME } from "@earendil-works/pi-durable/codemode";
import {
  PROJECT_CONTEXT_SECTIONS,
  ProjectContextDoc,
  type ProjectContextField,
} from "../plugins/project-context/contract.js";
import {
  renderProjectContext,
  renderSkills,
  type DurableProjectResources,
} from "./durable-project-resources.js";
import type { OppiAppend } from "./oppi-docs.js";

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
    for (const { field } of PROJECT_CONTEXT_SECTIONS) {
      const value = next[field];
      if (doc[field] === value) continue;
      if (value === undefined) delete doc[field];
      else doc[field] = value;
    }
  }, BACKGROUND_CONTEXT);
}

/**
 * A conversation created while the workspace prompt was part of its instructions still carries
 * it there; the `oppi_append` section renders it now, so drop it from the instructions to send it
 * once. Only where the old layout put it: a whole paragraph right after the `Working directory`
 * line, so a saved Agent's appended text that merely starts with the same words stays. Matches
 * the current workspace prompt exactly: a prompt edited since the conversation was created stays
 * in its instructions.
 */
export async function dropInstructionsWorkspacePrompt(
  conversation: Conversation,
  workspacePrompt: string | undefined,
): Promise<void> {
  if (!workspacePrompt) return;
  const escaped = workspacePrompt.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
  const embedded = new RegExp(`(Working directory: [^\\n]*)\\n\\n${escaped}(?=\\n\\n|$)`);
  const stored = (await conversation.agent(BACKGROUND_CONTEXT)).instructions;
  if (stored === undefined || !embedded.test(stored)) return;
  await conversation.commit(async (tx) => {
    const agent = await tx.doc(AgentDoc, conversation.id);
    if (typeof agent.instructions === "string")
      agent.instructions = agent.instructions.replace(embedded, "$1");
  }, BACKGROUND_CONTEXT);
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
