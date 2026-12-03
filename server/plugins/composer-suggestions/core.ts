// What `server.ts` does after a turn, as plain functions: which turns get suggestions, the side
// call's prompt (trimmed), and reading its reply. The model choice and its config file follow
// `auto-name`: a small model of the session's own provider unless the owner names one.

import {
  COMPOSER_SUGGESTION_MAX_CHARS,
  COMPOSER_SUGGESTIONS_MAX,
  CompactionEntry,
  stripPromptContext,
  type AssistantMessage,
  type ComposerSuggestion,
  type Context,
  type EntryRecord,
  type HookApi,
  type Message,
  type RunSummary,
} from "oppi/v1";
import { chooseModel, readConfig, userText, type TitleModels } from "../auto-name/core.js";
import { SUGGESTION_INSTRUCTIONS } from "./contract.js";

/** `~/.pi/agent/composer-suggestions.json`: `{ "model": "provider/model-id" }`. */
export const CONFIG_FILE = "composer-suggestions.json";

/** The end of the user's last message the side call sees, in characters. */
export const MAX_USER_CHARS = 1_500;
/** The end of the assistant's reply the side call sees, in characters. */
export const MAX_REPLY_CHARS = 3_000;
const MIN_WORDS = 2;
const MAX_WORDS = 12;
/** Three lines of up to 12 words, in any script, with room to spare. */
const MAX_OUTPUT_TOKENS = 160;
const GENERATION_TIMEOUT_MS = 15_000;
/** Entries a turn's end is read from: its answer, the tool round before it, its input. */
const TURN_ENTRIES = 64;

/** What one finished turn gives the side call. */
export interface Turn {
  /** The person's last message, without the comments block the server put before it. */
  user: string;
  /** The assistant's final reply text. */
  reply: string;
}

function textOf(message: AssistantMessage): string {
  return message.content
    .filter((part): part is { type: "text"; text: string } => part.type === "text")
    .map((part) => part.text)
    .join("")
    .trim();
}

function messageOf(entry: EntryRecord | undefined, role: Message["role"]): Message | undefined {
  return entry?.model?.find((message) => message.role === role);
}

/**
 * The turn that ended as `run` did, or undefined when it gets no suggestions: it ended on a tool
 * round rather than a reply, its reply failed, was aborted or has no text, or the tool round right
 * before the reply asked the person something through `ask`.
 */
export async function readTurn(
  api: Pick<HookApi, "entries" | "entry">,
  run: RunSummary,
  context: Context,
): Promise<Turn | undefined> {
  if (run.reason !== "answer") return undefined;
  const page = await api.entries(
    { minEntryId: run.first, maxEntryId: run.answer, order: "descending" },
    TURN_ENTRIES,
    undefined,
    context,
  );
  const answer = messageOf(
    page.items.find((entry) => entry.id === run.answer),
    "assistant",
  ) as AssistantMessage | undefined;
  if (!answer || answer.stopReason === "error" || answer.stopReason === "aborted") return undefined;
  const reply = textOf(answer);
  if (!reply) return undefined;
  let user: Message | undefined;
  let lastRound: AssistantMessage | undefined;
  for (const entry of page.items) {
    if (entry.id === run.answer || CompactionEntry.is(entry)) continue;
    user ??= messageOf(entry, "user");
    if (user) break;
    lastRound ??= messageOf(entry, "assistant") as AssistantMessage | undefined;
  }
  // A run longer than the page: its input is its first entry.
  user ??= messageOf(await api.entry(run.first, context), "user");
  if (lastRound?.content.some((part) => part.type === "toolCall" && part.name === "ask"))
    return undefined;
  return { user: stripPromptContext(userText(user?.content)).trim(), reply };
}

/** The last `max` characters of `text`, marked when cut. */
function tail(text: string, max: number): string {
  const characters = Array.from(text);
  return characters.length <= max ? text : `…${characters.slice(-max).join("")}`;
}

/** The side call's user message: the turn, trimmed, as data to read. */
export function suggestionPrompt(turn: Turn): string {
  return `<last_user_message>
${tail(turn.user, MAX_USER_CHARS)}
</last_user_message>

<assistant_reply>
${tail(turn.reply, MAX_REPLY_CHARS)}
</assistant_reply>`;
}

const WORDS = new Intl.Segmenter(undefined, { granularity: "word" });

/** Words in any script: a Chinese line has no spaces. */
function wordCount(text: string): number {
  let count = 0;
  for (const segment of WORDS.segment(text)) if (segment.isWordLike) count++;
  return count;
}

/**
 * The side call's reply as suggestions: one per line, with list marks and wrapping quotes taken
 * off; `NONE`, repeats, and lines outside 2 to 12 words or over the core's length dropped; at
 * most the core's count.
 */
export function parseSuggestions(raw: string): ComposerSuggestion[] {
  const suggestions: ComposerSuggestion[] = [];
  for (const line of raw.split(/\r?\n/)) {
    const text = line
      .trim()
      .replace(/^(?:[-*•]|\d+[.)])\s+/, "")
      .replace(/^["'`\u201c\u2018]+|["'`\u201d\u2019]+$/g, "")
      .replace(/\s+/g, " ")
      .trim();
    if (!text || /^none\.?$/i.test(text)) continue;
    const words = wordCount(text);
    if (words < MIN_WORDS || words > MAX_WORDS) continue;
    if (Array.from(text).length > COMPOSER_SUGGESTION_MAX_CHARS) continue;
    const key = text.toLocaleLowerCase();
    if (suggestions.some((kept) => kept.text.toLocaleLowerCase() === key)) continue;
    suggestions.push({ text });
    if (suggestions.length === COMPOSER_SUGGESTIONS_MAX) break;
  }
  return suggestions;
}

export interface SuggestJob {
  models: TitleModels;
  turn: Turn;
  /** The session's own model, for the default choice. */
  session: { provider: string; id: string } | undefined;
  /** Shows the suggestions for this turn; false when a newer entry landed first. */
  set(items: ComposerSuggestion[]): Promise<boolean>;
  /** Called once with why no suggestions were made. */
  warn(problem: string): void;
  config?: { model?: string };
}

/**
 * One side call for one turn's suggestions, shown through `set`. A reply of `NONE` or with no
 * usable line shows none. Never throws: a failure is the `problem` to log.
 */
export async function suggest(job: SuggestJob): Promise<void> {
  const abort = new AbortController();
  const timer = setTimeout(() => abort.abort(), GENERATION_TIMEOUT_MS);
  try {
    const config = job.config ?? readConfig(undefined, CONFIG_FILE);
    const model = await chooseModel(job.models, config.model, job.session, CONFIG_FILE);
    if ("problem" in model) return job.warn(model.problem);
    const response = await job.models.complete(
      model,
      {
        systemPrompt: SUGGESTION_INSTRUCTIONS,
        messages: [{ role: "user", content: suggestionPrompt(job.turn), timestamp: Date.now() }],
      },
      { maxTokens: MAX_OUTPUT_TOKENS, temperature: 0.3, signal: abort.signal },
    );
    if (response.stopReason === "error" || response.stopReason === "aborted")
      return job.warn(
        abort.signal.aborted
          ? `timed out after ${GENERATION_TIMEOUT_MS} ms`
          : (response.errorMessage ?? "the model request failed"),
      );
    const suggestions = parseSuggestions(textOf(response));
    if (suggestions.length) await job.set(suggestions);
  } catch (error) {
    job.warn(
      abort.signal.aborted
        ? `timed out after ${GENERATION_TIMEOUT_MS} ms`
        : error instanceof Error
          ? error.message
          : String(error),
    );
  } finally {
    clearTimeout(timer);
  }
}
