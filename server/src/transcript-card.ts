// Pure transcript metadata: safe to import without loading the Durable runtime.
import { utf8Bytes } from "./utf8.js";

/** Entry kind for Oppi's own failure cards; the only kind allowed to carry card `actions`. */
export const DURABLE_FAILURE_ENTRY_KIND = "oppi.failure";

/**
 * A button on a card. The app draws it by `kind`, never by the card's or action's name: `pickModel`
 * opens the model picker, and the choice goes to the server's `run_card_action` with `id`.
 */
export type TranscriptCardAction = { id: string; title: string; kind: "pickModel" };

const CARD_ACTION_KINDS: ReadonlySet<string> = new Set(["pickModel"]);

export type TranscriptCard = {
  title: string;
  subtitle?: string;
  status?: string;
  body?: string;
  fields?: Array<{ label: string; value: string }>;
  accent?: "info" | "success" | "warning" | "error";
  /** UTF-16 range in this card's admitted input. Bytes remain Harness-owned. */
  output?: {
    kind: "terminal";
    offset: number;
    length: number;
    command?: string;
    truncated?: boolean;
  };
  /** At most four; kept only on `oppi.failure` entries, unknown kinds dropped. */
  actions?: TranscriptCardAction[];
  at: number;
};

/** Display-only evidence; never add these fields to model messages. */
export function sanitizeTranscriptCard(
  value: unknown,
  options?: { allowActions?: boolean },
): (TranscriptCard & { kind: "custom" }) | undefined {
  if (!value || typeof value !== "object" || Array.isArray(value)) return undefined;
  const data = value as Record<string, unknown>;
  if (
    typeof data.title !== "string" ||
    !data.title.trim() ||
    typeof data.at !== "number" ||
    !Number.isFinite(data.at) ||
    !Number.isFinite(new Date(data.at).getTime())
  )
    return undefined;
  const fieldText = (text: string): string =>
    text.length <= 500 ? text : `${text.slice(0, 497)}…`;
  const card: TranscriptCard & { kind: "custom" } = {
    kind: "custom",
    title: fieldText(data.title.trim()),
    at: data.at,
  };
  for (const key of ["subtitle", "status"] as const)
    if (typeof data[key] === "string") card[key] = fieldText(data[key]);
  if (typeof data.body === "string") {
    // Keep the full reason in entry.data; bound only its display projection.
    const bytes = utf8Bytes(data.body);
    card.body =
      bytes.length <= 4096
        ? data.body
        : `${new TextDecoder().decode(bytes.subarray(0, 4093), { stream: true })}…`;
  }
  if (Array.isArray(data.fields)) {
    card.fields = data.fields.slice(0, 8).flatMap((field) => {
      if (!field || typeof field !== "object" || Array.isArray(field)) return [];
      const item = field as Record<string, unknown>;
      return typeof item.label === "string" && typeof item.value === "string"
        ? [{ label: fieldText(item.label), value: fieldText(item.value) }]
        : [];
    });
  }
  if (
    typeof data.accent === "string" &&
    ["info", "success", "warning", "error"].includes(data.accent)
  )
    card.accent = data.accent as TranscriptCard["accent"];
  if (options?.allowActions && Array.isArray(data.actions)) {
    const actions = data.actions.flatMap((action: unknown): TranscriptCardAction[] => {
      if (!action || typeof action !== "object" || Array.isArray(action)) return [];
      const { id, title, kind } = action as Record<string, unknown>;
      return typeof id === "string" &&
        id.trim() &&
        typeof title === "string" &&
        title.trim() &&
        typeof kind === "string" &&
        CARD_ACTION_KINDS.has(kind)
        ? [
            {
              id: fieldText(id),
              title: fieldText(title),
              kind: kind as TranscriptCardAction["kind"],
            },
          ]
        : [];
    });
    if (actions.length) card.actions = actions.slice(0, 4);
  }
  if (data.output && typeof data.output === "object" && !Array.isArray(data.output)) {
    const output = data.output as Record<string, unknown>;
    if (
      output.kind === "terminal" &&
      Number.isSafeInteger(output.offset) &&
      (output.offset as number) >= 0 &&
      Number.isSafeInteger(output.length) &&
      (output.length as number) >= 0 &&
      (output.length as number) <= 64_000
    ) {
      card.output = {
        kind: "terminal",
        offset: output.offset as number,
        length: output.length as number,
        ...(typeof output.command === "string" ? { command: output.command.slice(0, 8192) } : {}),
        ...(output.truncated === true ? { truncated: true } : {}),
      };
    }
  }
  return card;
}
