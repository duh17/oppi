import type { Extension, ToolRegistration } from "@earendil-works/pi-durable";

/**
 * The EXACT extension selection of every durable Oppi Control session (each
 * `POST /control-sessions` session), in order: the built-ins `ask`,
 * `working-words`, `oppi.control`, and `project-context` (found by name in the loaded built-ins),
 * pi-durable's `codemode` extension, whose scripts call the control tools, and pi-durable's
 * CodingTools (`read`, `write`, `edit`, `bash`), and its `fit-images`, which fits the images of
 * tool results to the model. It is stored
 * as an array, never an `{ add }` edit, and is never part of `DurableHarness.defaultExtensions`: a
 * control session gets no sandbox tools, sessions tools, AGENTS files, Skills, MCP, or Pi package
 * extensions. `project-context` renders only Oppi's appends there: the Mobile Output Guide, under
 * its setting. New capabilities of control sessions are added here and only here. Their
 * instructions are the `oppi-control` prompt section of `oppi.control`.
 *
 * The confirm cards guard only `oppi.control`'s tools. `bash` can run any command, `oppi`
 * included, without a card: the prompt asks the model to show a write and wait for the
 * owner's yes, which is an instruction, not an enforced gate.
 *
 * `ask` and `working-words` are features the owner may remove; a Control session then goes
 * without them. Without `oppi.control` there is no Control session.
 */
export function controlConversationExtensions(
  installed: (name: string) => Extension | undefined,
  codemode: Extension,
  codingTools: Extension,
  fitImages: Extension,
): readonly Extension[] {
  const control = installed("oppi.control");
  const context = installed("project-context");
  if (!control || !context)
    throw new Error(
      "Oppi Control is removed: `oppi extensions restore oppi-control` brings it back",
    );
  return [
    ...[installed("ask"), installed("working-words")].filter(
      (extension) => extension !== undefined,
    ),
    control,
    context,
    codemode,
    codingTools,
    fitImages,
  ];
}

/** The tools a selection offers, by registration. */
export function controlConversationTools(extensions: readonly Extension[]): ToolRegistration[] {
  return extensions.flatMap((extension) => extension.tools ?? []);
}
