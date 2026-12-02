/** A prompt row as the stats' `contextComposition.promptSections` carry it. */
export interface PromptRow {
  key: string;
  chars?: number;
  source: { kind: string; name: string };
}

/**
 * The Context panel's Whole prompt (`ContextPromptPlacement.wholePrompt` and the reader it opens):
 * every row's text in prompt order, joined with blank lines. A provider that reports the prompt it
 * sends reports the whole prompt, so its rows are the only ones then; a classic `extensions` row's
 * text is the whole prompt with the extensions' edits; a provider row without a size is a prompt
 * rewritten where Oppi cannot see it, and has no text.
 */
export async function panelWholePrompt(
  rows: readonly PromptRow[],
  read: (key: string) => string | Promise<string>,
): Promise<string> {
  const reported = rows.filter((row) => row.source.kind === "provider" && row.chars !== undefined);
  const edited = rows.findLast((row) => row.source.kind === "extensions");
  const keys =
    reported.length > 0
      ? reported.map((row) => row.key)
      : edited
        ? [edited.key]
        : rows.filter((row) => row.source.kind !== "provider").map((row) => row.key);
  const texts: string[] = [];
  for (const key of keys) texts.push(await read(key));
  return texts.filter((text) => text.length > 0).join("\n\n");
}
