import type { Extension } from "@earendil-works/pi-durable";

/**
 * Prompt-expanding slash commands declared by durable plugins (`defineExtension({ commands })`).
 * Typing `/<name>` or `/<name> <args>` in a durable session that selects the extension expands
 * into the text `prompt(args)` returns before the user message is placed.
 */

/** A prompt-expanding slash command declared by a durable plugin extension. */
export interface PluginCommand {
  /** Slash command name, without the leading `/`: lowercase letters, digits and `-` (`"handoff"`). */
  readonly name: string;
  /** One-line description shown in the composer's slash command list. */
  readonly description: string;
  /** Returns the prompt text sent to the model; `args` is the trimmed text after `/<name>`. */
  readonly prompt: (args: string) => string | Promise<string>;
}

const COMMAND_NAME = /^[a-z][a-z0-9-]*$/;
/** Built-in commands the server runs or the app handles itself; `skill:*` cannot match the name pattern. */
const RESERVED = new Set(["reload", "compact", "share", "review-comments"]);

function validateCommand(value: unknown): PluginCommand {
  if (typeof value !== "object" || value === null || Array.isArray(value))
    throw new Error("A plugin command must be an object with name, description, and prompt");
  const candidate = value as Record<string, unknown>;
  const name = candidate.name;
  if (typeof name !== "string" || !COMMAND_NAME.test(name))
    throw new Error(
      `Plugin command ${JSON.stringify(name)}: a name is lowercase letters, digits and "-", starting with a letter`,
    );
  if (RESERVED.has(name))
    throw new Error(`Plugin command "${name}" is reserved for a built-in slash command`);
  const description = candidate.description;
  if (typeof description !== "string" || !description.trim())
    throw new Error(`Plugin command "${name}" must have a non-empty \`description\``);
  if (typeof candidate.prompt !== "function")
    throw new Error(`Plugin command "${name}" must provide a \`prompt(args)\` function`);
  return value as PluginCommand;
}

/**
 * Declare a prompt-expanding slash command for a durable plugin (`defineExtension({ commands })`).
 * Rejects a name outside lowercase letters, digits and `-`, and the built-in names `reload`,
 * `compact`, `share` and `review-comments`.
 * @public
 */
export function defineCommand(command: PluginCommand): PluginCommand {
  return validateCommand(command);
}

/**
 * Validate `commands` on a durable extension (`undefined` when unset). Rejects non-arrays,
 * invalid entries, reserved built-in names, and duplicate names within one extension.
 */
export function pluginCommands(commands: unknown): readonly PluginCommand[] | undefined {
  if (commands === undefined) return undefined;
  if (!Array.isArray(commands)) throw new Error("`commands` must be an array");
  const seen = new Set<string>();
  for (const item of commands) {
    const { name } = validateCommand(item);
    if (seen.has(name)) throw new Error(`Extension has two commands named "${name}"`);
    seen.add(name);
  }
  return commands as PluginCommand[];
}

/**
 * The commands an extension declares. Loading already refused reserved and malformed names and
 * a name two plugins share (`pluginCommands`, the plugin host's collision check).
 */
export function extensionCommands(extension: Extension): readonly PluginCommand[] {
  return (extension as { readonly commands?: readonly PluginCommand[] }).commands ?? [];
}

/** Slash command descriptors for the extensions selected in a durable session. */
export function listPluginCommands(
  extensions: readonly Extension[],
): Array<{ name: string; description: string; source: "extension" }> {
  return extensions.flatMap((extension) =>
    extensionCommands(extension).map((command) => ({
      name: command.name,
      description: command.description,
      source: "extension" as const,
    })),
  );
}

/**
 * Expand a leading `/<name>` or `/<name> <args>` against the extensions selected in a durable
 * session. Text that names no selected command passes through unchanged.
 */
export async function expandPluginCommand(
  text: string,
  extensions: readonly Extension[],
): Promise<string> {
  const match = /^\/(\S+)(?:\s+([\s\S]*))?$/.exec(text);
  if (!match) return text;
  const name = match[1];
  for (const extension of extensions) {
    const command = extensionCommands(extension).find((candidate) => candidate.name === name);
    if (!command) continue;
    const expanded: unknown = await command.prompt((match[2] ?? "").trim());
    if (typeof expanded !== "string")
      throw new Error(`Plugin command "/${name}" must return a string`);
    return expanded;
  }
  return text;
}
