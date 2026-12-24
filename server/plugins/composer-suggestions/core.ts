// What `server.ts` does after a turn, as plain functions: which turns get suggestions, the side
// call's prompt (trimmed), and reading its reply. The model choice and its config file follow
// `auto-name`: a small model of the session's own provider unless the owner names one.

import {
  COMPOSER_SUGGESTION_MAX_CHARS,
  COMPOSER_SUGGESTIONS_MAX,
  CompactionEntry,
  stripPromptContext,
  uiRequestAcceptsTypedAnswer,
  type AssistantMessage,
  type ComposerSuggestion,
  type Context,
  type EntryRecord,
  type HookApi,
  type Message,
  type RunSummary,
  type UIRequest,
} from "oppi/v1";
import { chooseModel, readConfig, userText, type TitleModels } from "../auto-name/core.js";
import { ASK_SUGGESTION_INSTRUCTIONS, CONFIG_FILE, SUGGESTION_INSTRUCTIONS } from "./contract.js";

/** The end of the user's last message the side call sees, in characters. */
export const MAX_USER_CHARS = 1_500;
/** The end of the assistant's reply the side call sees, in characters. */
export const MAX_REPLY_CHARS = 3_000;
/** The rendered `<shown_options>` block the side call sees, in characters. */
export const MAX_OPTIONS_CHARS = 1_000;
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
  /** The entry of the person's message, which says what they allowed (`allowedModels`). */
  sent?: EntryRecord;
}

/** What a pending typed-answer dialog gives the side call. */
export interface AskContext {
  /** The question text shown to the user. */
  question: string;
  /** Optional context text shown under the question. */
  context?: string;
  /** Predefined option labels already shown as buttons on the card. */
  options: readonly string[];
  /** The person's last message, without the comments block the server put before it. */
  user: string;
  /** The assistant's latest reply text in this turn, if any. */
  reply: string;
  /** As in `Turn`. */
  sent?: EntryRecord;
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

/** Whether a tool result lists an `ask` its script called (code mode's `details.calls`). */
function scriptAsked(message: Message | undefined): boolean {
  const calls = (message as { details?: { calls?: unknown } } | undefined)?.details?.calls;
  return Array.isArray(calls) && calls.some((call) => (call as { name?: unknown })?.name === "ask");
}

/**
 * The turn that ended as `run` did, or undefined when it gets no suggestions: it ended on a tool
 * round rather than a reply, its reply failed, was aborted or has no text, or the tool round right
 * before the reply asked the person something through `ask`, directly or from a codemode script.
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
  let sent: EntryRecord | undefined;
  let lastRound: AssistantMessage | undefined;
  let asked = false;
  for (const entry of page.items) {
    if (entry.id === run.answer || CompactionEntry.is(entry)) continue;
    if (messageOf(entry, "user")) {
      sent = entry;
      break;
    }
    // The last round's results come before its call, newest first.
    if (!lastRound) asked ||= scriptAsked(messageOf(entry, "toolResult"));
    lastRound ??= messageOf(entry, "assistant") as AssistantMessage | undefined;
  }
  // A run longer than the page: its input is its first entry.
  sent ??= await api.entry(run.first, context);
  if (asked || lastRound?.content.some((part) => part.type === "toolCall" && part.name === "ask"))
    return undefined;
  const user = messageOf(sent, "user");
  return { user: stripPromptContext(userText(user?.content)).trim(), reply, sent };
}

/**
 * The pending ask/input context for `request`, or undefined when the request does not accept a
 * typed answer or has no question text. Reads the newest user message and latest assistant text
 * from the running turn so the side call has the same context it uses after a turn.
 */
export async function readAskContext(
  request: UIRequest,
  api: Pick<HookApi, "entries">,
  context: Context,
): Promise<AskContext | undefined> {
  if (!uiRequestAcceptsTypedAnswer(request)) return undefined;
  let question: string;
  let questionContext: string | undefined;
  let options: string[] = [];
  if (request.method === "ask") {
    if (!Array.isArray(request.questions) || request.questions.length !== 1) return undefined;
    const first = request.questions[0];
    if (!first || typeof first !== "object" || typeof first.question !== "string") return undefined;
    question = first.question.trim();
    questionContext =
      typeof first.context === "string" ? first.context.trim() || undefined : undefined;
    options = Array.isArray(first.options)
      ? first.options
          .map((option) =>
            option && typeof option === "object" && typeof option.label === "string"
              ? option.label.trim()
              : "",
          )
          .filter(Boolean)
      : [];
  } else {
    question =
      [request.title, request.message]
        .map((part) => (typeof part === "string" ? part.trim() : ""))
        .filter(Boolean)
        .join("\n\n") ||
      (typeof request.placeholder === "string" ? request.placeholder.trim() : "") ||
      "";
  }
  if (!question) return undefined;

  const page = await api.entries({ order: "descending" }, TURN_ENTRIES, undefined, context);
  let sent: EntryRecord | undefined;
  let reply = "";
  for (const entry of page.items) {
    if (CompactionEntry.is(entry)) continue;
    if (!reply) {
      const assistant = messageOf(entry, "assistant") as AssistantMessage | undefined;
      if (assistant && assistant.stopReason !== "error" && assistant.stopReason !== "aborted") {
        const text = textOf(assistant);
        if (text) reply = text;
      }
    }
    if (messageOf(entry, "user")) {
      sent = entry;
      break;
    }
  }
  const user = messageOf(sent, "user");
  return {
    question,
    ...(questionContext ? { context: questionContext } : {}),
    options,
    user: stripPromptContext(userText(user?.content)).trim(),
    reply,
    sent,
  };
}

/** The last `max` characters of `text`, marked when cut. */
function tail(text: string, max: number): string {
  const characters = Array.from(text);
  return characters.length <= max ? text : `…${characters.slice(-max).join("")}`;
}

/** The first `max` characters of `text`, marked when cut. */
function head(text: string, max: number): string {
  const characters = Array.from(text);
  return characters.length <= max ? text : `${characters.slice(0, max).join("")}…`;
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

/** The side call's user message for a pending ask/input dialog. */
export function askSuggestionPrompt(ask: AskContext): string {
  const parts: string[] = [];
  if (ask.user) {
    parts.push(`<last_user_message>\n${tail(ask.user, MAX_USER_CHARS)}\n</last_user_message>`);
  }
  if (ask.reply) {
    parts.push(`<assistant_reply>\n${tail(ask.reply, MAX_REPLY_CHARS)}\n</assistant_reply>`);
  }
  const questionBody = ask.context ? `${ask.question}\n\n${ask.context}` : ask.question;
  parts.push(`<question>\n${tail(questionBody, MAX_REPLY_CHARS)}\n</question>`);
  if (ask.options.length > 0) {
    const rendered = ask.options.map((label) => `- ${label}`).join("\n");
    parts.push(`<shown_options>\n${head(rendered, MAX_OPTIONS_CHARS)}\n</shown_options>`);
  }
  return parts.join("\n\n");
}

const WORDS = new Intl.Segmenter(undefined, { granularity: "word" });

/** Words in any script: a Chinese line has no spaces. */
function wordCount(text: string): number {
  let count = 0;
  for (const segment of WORDS.segment(text)) if (segment.isWordLike) count++;
  return count;
}

/** Case-insensitive comparison key with surrounding punctuation and whitespace trimmed. */
function normalizeLabelKey(text: string): string {
  return text
    .replace(/^[\p{P}\p{S}\s]+|[\p{P}\p{S}\s]+$/gu, "")
    .replace(/\s+/g, " ")
    .toLocaleLowerCase();
}

/**
 * The side call's reply as suggestions: one per line, with list marks and wrapping quotes taken
 * off; `NONE`, repeats, option-label matches (case-insensitive after trimming punctuation), and
 * lines outside 2 to 12 words or over the core's length dropped; at most the core's count.
 */
export function parseSuggestions(
  raw: string,
  excludeLabels: readonly string[] = [],
): ComposerSuggestion[] {
  const excluded = new Set(excludeLabels.map(normalizeLabelKey).filter(Boolean));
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
    if (excluded.size > 0 && excluded.has(normalizeLabelKey(text))) continue;
    const key = text.toLocaleLowerCase();
    if (suggestions.some((kept) => kept.text.toLocaleLowerCase() === key)) continue;
    suggestions.push({ text });
    if (suggestions.length === COMPOSER_SUGGESTIONS_MAX) break;
  }
  return suggestions;
}

interface BaseSuggestJob {
  models: TitleModels;
  /** The session's own model, for the default choice. */
  session: { provider: string; id: string } | undefined;
  /** Shows the suggestions; false when the target turn or request is no longer current. */
  set(items: ComposerSuggestion[]): Promise<boolean>;
  /** Called with why no suggestions were shown (error, timeout, empty/unparseable reply). */
  warn(problem: string): void;
  config?: { model?: string };
}

export interface SuggestJob extends BaseSuggestJob {
  turn: Turn;
}

export interface SuggestAskJob extends BaseSuggestJob {
  ask: AskContext;
}

async function runSuggestionCall(
  job: BaseSuggestJob,
  systemPrompt: string,
  userPrompt: string,
  excludeLabels: readonly string[],
): Promise<void> {
  const abort = new AbortController();
  const timer = setTimeout(() => abort.abort(), GENERATION_TIMEOUT_MS);
  try {
    const config = job.config ?? readConfig(undefined, CONFIG_FILE);
    const model = await chooseModel(job.models, config.model, job.session, CONFIG_FILE);
    if ("problem" in model) return job.warn(model.problem);
    const response = await job.models.complete(
      model,
      {
        systemPrompt,
        messages: [{ role: "user", content: userPrompt, timestamp: Date.now() }],
      },
      { maxTokens: MAX_OUTPUT_TOKENS, temperature: 0.3, signal: abort.signal },
    );
    if (response.stopReason === "error" || response.stopReason === "aborted")
      return job.warn(
        abort.signal.aborted
          ? `timed out after ${GENERATION_TIMEOUT_MS} ms`
          : (response.errorMessage ?? "the model request failed"),
      );
    const raw = textOf(response);
    const suggestions = parseSuggestions(raw, excludeLabels);
    if (suggestions.length) {
      await job.set(suggestions);
      return;
    }
    const trimmed = raw.trim();
    job.warn(
      !trimmed
        ? "the model returned an empty reply"
        : /^none\.?$/i.test(trimmed)
          ? "the model answered NONE"
          : `the model reply parsed to no suggestions: ${JSON.stringify(trimmed.slice(0, 120))}`,
    );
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

/**
 * One side call for one turn's suggestions, shown through `set`. Every failed or empty result
 * calls `warn`. Never throws.
 */
export async function suggest(job: SuggestJob): Promise<void> {
  return runSuggestionCall(job, SUGGESTION_INSTRUCTIONS, suggestionPrompt(job.turn), []);
}

/**
 * One side call for a pending ask/input dialog's custom-answer drafts, shown through `set`.
 * Drops suggestions matching any shown option label; every failed or empty result calls `warn`.
 */
export async function suggestAsk(job: SuggestAskJob): Promise<void> {
  return runSuggestionCall(
    job,
    ASK_SUGGESTION_INSTRUCTIONS,
    askSuggestionPrompt(job.ask),
    job.ask.options,
  );
}
