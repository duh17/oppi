import { defineExtension, definePlugin, section } from "oppi/v1";
import { BasePromptDoc, PROMPT_SECTIONS, ProjectContextDoc } from "./contract.js";

/**
 * Durable port of what Pi's resource loader puts in the system prompt, in `PROMPT_SECTIONS`
 * order: the base prompt, the AGENTS files, the addendum, the Skills, and Oppi's appends. The
 * server stores the base prompt and addendum once (`BasePromptDoc`) and syncs the rest on
 * attach/reload (`ProjectContextDoc`), so a run that resumes while no session is attached still
 * sends the same prompt. The working directory is not here: it rides in the conversation's
 * `instructions`, which pi-durable renders after every extension's sections.
 */
export const DurableProjectContext = defineExtension({
  name: "project-context",
  runtimes: ["host", "sandbox"],
  sections: PROMPT_SECTIONS.map((entry) =>
    section(
      entry.key,
      async (input, context) =>
        entry.doc === "base"
          ? (await input.read.snapshot(BasePromptDoc, input.conversationId, context))?.[entry.field]
          : (await input.read.snapshot(ProjectContextDoc, input.conversationId, context))?.[
              entry.field
            ],
      { tag: entry.tag },
    ),
  ),
});

/** The plugin. */
export default definePlugin({ extension: DurableProjectContext });
