import { defineExtension, definePlugin, section } from "oppi/v1";
import {
  BASE_PROMPT_SECTIONS,
  BasePromptDoc,
  PROJECT_CONTEXT_SECTIONS,
  ProjectContextDoc,
} from "./contract.js";

/**
 * Durable port of what Pi's resource loader puts in the system prompt, in classic Pi's order:
 * the base prompt (`preamble`, `tools`, `rules`, `docs`), Oppi's appends (`oppi_append`),
 * `project_context`, `skills`, and `cwd`. The server stores the base prompt at conversation
 * creation (`BasePromptDoc`) and syncs the project-context fields on attach/reload
 * (`ProjectContextDoc`), so a run that resumes while no session is attached still sends the same
 * prompt.
 */
export const DurableProjectContext = defineExtension({
  name: "project-context",
  runtimes: ["host", "sandbox"],
  sections: [
    ...BASE_PROMPT_SECTIONS.map(({ key, field, tag }) =>
      section(
        key,
        async (input, context) =>
          (await input.read.snapshot(BasePromptDoc, input.conversationId, context))?.[field],
        { tag },
      ),
    ),
    ...PROJECT_CONTEXT_SECTIONS.map(({ key, field, tag }) =>
      section(
        key,
        async (input, context) =>
          (await input.read.snapshot(ProjectContextDoc, input.conversationId, context))?.[field],
        { tag },
      ),
    ),
    section(
      "cwd",
      async (input, context) => {
        const doc = await input.read.snapshot(BasePromptDoc, input.conversationId, context);
        // Only conversations whose base prompt moved to `preamble` emit `<cwd>`; older ones still
        // carry `Working directory:` inside `agent.instructions`.
        return doc?.preamble !== undefined ? input.env?.cwd : undefined;
      },
      { tag: true },
    ),
  ],
});

/** The plugin. */
export default definePlugin({ extension: DurableProjectContext });
