/**
 * MCP elicitation in form mode (protocol 2025-11-25) as the app's Ask card asks it. Pure: an
 * `elicitation/create` request becomes the questions of one `ask` UI request, and the card's
 * answer becomes the server's result. `durable-mcp-elicitation.ts` shows the card and waits.
 *
 * The spec allows a flat object of primitive properties. Each property is one question:
 *
 * - a string `enum`, `oneOf` of `const` + `title`, or legacy `enumNames`: options;
 * - an array of those (`items.enum`, `items.anyOf`): options, several of them;
 * - `boolean`: Yes and No;
 * - `string`, `number`, `integer`: typed text, checked here (lengths, `format`, `pattern`, range).
 *
 * A `default` is marked "Default" among the options (the only option of a text or number
 * question): one tap takes it, and an ignored question stays out of the answer.
 *
 * Outcomes: Send is `accept` with typed content. Ignore on a one-question card answers
 * `cancelled`, and ignoring every question of a form sends nothing: both are `decline`. An answer
 * that leaves a required property out or does not fit its schema is asked again, only for those
 * properties and with the reason under each; ignoring that second card entirely is `decline`.
 * The deadline and Stop are `cancel` (the caller's).
 *
 * The server's words reach the card as written: its message and descriptions go into a
 * question's Markdown `context` escaped, so a server cannot add links, images, or HTML. The
 * first question's context names the server, which the spec requires the client to show.
 *
 * URL mode (`parseUrlElicitation`, `linkRequest`) is one `confirm` request carrying the server's
 * `url`: the person reads the host and the whole address and opens it in a browser the app cannot
 * read, which is the only way a server may collect a secret or a third-party sign-in. Its message
 * is escaped the same way, because the spec forbids links in server text; the `url` field is the
 * one address the card offers. `accept` means the person opened it, not that the sign-in worked.
 */
import { JSON_RPC_ERROR_CODES, McpError } from "@earendil-works/pi-mcp";
import { isRecord } from "./shared/json-shape.js";
import type { UIRequest, UIResponse } from "./durable-ui.js";

type AskQuestion = NonNullable<UIRequest["questions"]>[number];
type AskOption = AskQuestion["options"][number];

/** A value the server receives for one property. */
export type ElicitValue = string | number | boolean | string[];
export type ElicitContent = Record<string, ElicitValue>;
/** A form-mode accept carries the content asked for; a URL-mode one only says the person opened it. */
export type ElicitResult =
  { action: "accept"; content?: ElicitContent } | { action: "decline" } | { action: "cancel" };

type Format = "email" | "uri" | "date" | "date-time";
interface Option {
  value: string;
  label: string;
}
interface FieldBase {
  name: string;
  /** The property's `title`, else its `description`, else its name: one line. */
  label: string;
  /** The property's `description` when its `title` is the label. */
  description?: string;
  required: boolean;
}
type Field = FieldBase &
  (
    | { kind: "choice"; options: Option[]; default?: string }
    | {
        kind: "choices";
        options: Option[];
        minItems?: number;
        maxItems?: number;
        default?: string[];
      }
    | { kind: "boolean"; default?: boolean }
    | {
        kind: "text";
        minLength?: number;
        maxLength?: number;
        format?: Format;
        pattern?: string;
        default?: string;
      }
    | { kind: "number"; integer: boolean; minimum?: number; maximum?: number; default?: number }
  );

export interface ElicitationForm {
  readonly message: string;
  /** In the schema's property order. */
  readonly fields: readonly Field[];
}

/** A URL-mode question: the person opens `url` in a browser the app cannot read. */
export interface ElicitationLink {
  readonly message: string;
  /** The server's opaque id for this interaction, which its completion notification repeats. */
  readonly elicitationId: string;
  readonly url: string;
}

/** What one card asks: every property first, then the ones an answer left missing or wrong. */
export interface ElicitationAsk {
  readonly fields: readonly Field[];
  /** Why a property is asked again, by property name. */
  readonly reasons: ReadonlyMap<string, string>;
  /** The first card, whose answer can decline by sending nothing. */
  readonly first: boolean;
}

/** The one question of a form with no properties: the server asks for a yes or no. */
const CONFIRM = "confirm";
const ACCEPT = "accept";
const DECLINE = "decline";
const YES = "true";
const NO = "false";
const FORMATS: readonly string[] = ["email", "uri", "date", "date-time"];

function invalid(message: string): McpError {
  return new McpError(JSON_RPC_ERROR_CODES.invalidParams, message);
}

/** Text to show on one line. */
function oneLine(text: string): string {
  return text.replace(/\s+/g, " ").trim();
}

/**
 * Server text inside Markdown, shown as written. ASCII punctuation is backslash-escaped, except
 * parentheses, which stay as they are, and square brackets, which become character references:
 * the app reads `\(…\)` and `\[…\]` as TeX math, and a parenthesis starts nothing once brackets,
 * `!`, and `<` are inert. An escaped `$` never delimits math there either.
 */
function escaped(text: string): string {
  return text.replace(/[!-'*-/:-@[-`{-~]/g, (mark) =>
    mark === "[" ? "&#91;" : mark === "]" ? "&#93;" : `\\${mark}`,
  );
}

/**
 * A question's text: one line, which the card shows as its title with inline styling only (no
 * links). A line that opens with block syntax (a heading, quote, list, table, or fence) would be
 * drawn as a Markdown body instead, so that opener is escaped.
 */
function titleLine(text: string): string {
  return oneLine(text)
    .replace(/^([#>|~`*+-])/, "\\$1")
    .replace(/^(\d+)([.)])/, "$1\\$2");
}

const nonEmpty = (value: unknown): string | undefined =>
  typeof value === "string" && value.trim() ? value.trim() : undefined;
const finite = (value: unknown): number | undefined =>
  typeof value === "number" && Number.isFinite(value) ? value : undefined;
const count = (value: unknown): number | undefined =>
  typeof value === "number" && Number.isInteger(value) && value >= 0 ? value : undefined;
const strings = (value: unknown): string[] | undefined =>
  Array.isArray(value) && value.every((item) => typeof item === "string") ? value : undefined;

/** `enum` (with legacy `enumNames` as labels), or `oneOf` / `anyOf` of `const` + `title`. */
function optionsOf(schema: Record<string, unknown>, key: "oneOf" | "anyOf"): Option[] | undefined {
  const values = strings(schema.enum);
  if (values) {
    const names = strings(schema.enumNames);
    return values.map((value, index) => ({ value, label: nonEmpty(names?.[index]) ?? value }));
  }
  const consts = schema[key];
  if (!Array.isArray(consts)) return undefined;
  const options: Option[] = [];
  for (const item of consts) {
    if (!isRecord(item) || typeof item.const !== "string") return undefined;
    options.push({ value: item.const, label: nonEmpty(item.title) ?? item.const });
  }
  return options;
}

function fieldOf(name: string, schema: unknown, required: boolean): Field {
  if (!isRecord(schema))
    throw invalid(`Property "${name}" of the requested schema is not a schema`);
  const title = nonEmpty(schema.title);
  const description = nonEmpty(schema.description);
  const base: FieldBase = {
    name,
    label: oneLine(title ?? description ?? name),
    ...(title && description ? { description } : {}),
    required,
  };
  const type = schema.type;
  if (type === "array") {
    const items = isRecord(schema.items) ? optionsOf(schema.items, "anyOf") : undefined;
    if (!items?.length) throw invalid(`Property "${name}" is an array without enum items`);
    const minItems = count(schema.minItems);
    const maxItems = count(schema.maxItems);
    const defaults = strings(schema.default);
    return {
      ...base,
      kind: "choices",
      options: items,
      ...(minItems === undefined ? {} : { minItems }),
      ...(maxItems === undefined ? {} : { maxItems }),
      ...(defaults ? { default: defaults } : {}),
    };
  }
  if (type === undefined || type === "string") {
    const options = optionsOf(schema, "oneOf");
    const fallback = typeof schema.default === "string" ? schema.default : undefined;
    if (options) {
      if (!options.length) throw invalid(`Property "${name}" has no options`);
      return {
        ...base,
        kind: "choice",
        options,
        ...(fallback === undefined ? {} : { default: fallback }),
      };
    }
    if (type === undefined) throw invalid(`Property "${name}" has no type`);
    const minLength = count(schema.minLength);
    const maxLength = count(schema.maxLength);
    const format =
      typeof schema.format === "string" && FORMATS.includes(schema.format)
        ? (schema.format as Format)
        : undefined;
    const pattern = typeof schema.pattern === "string" ? schema.pattern : undefined;
    return {
      ...base,
      kind: "text",
      ...(minLength === undefined ? {} : { minLength }),
      ...(maxLength === undefined ? {} : { maxLength }),
      ...(format ? { format } : {}),
      ...(pattern === undefined ? {} : { pattern }),
      ...(fallback === undefined ? {} : { default: fallback }),
    };
  }
  if (type === "boolean")
    return {
      ...base,
      kind: "boolean",
      ...(typeof schema.default === "boolean" ? { default: schema.default } : {}),
    };
  if (type === "number" || type === "integer") {
    const minimum = finite(schema.minimum);
    const maximum = finite(schema.maximum);
    const fallback = finite(schema.default);
    return {
      ...base,
      kind: "number",
      integer: type === "integer",
      ...(minimum === undefined ? {} : { minimum }),
      ...(maximum === undefined ? {} : { maximum }),
      ...(fallback === undefined ? {} : { default: fallback }),
    };
  }
  throw invalid(`Property "${name}" has type ${JSON.stringify(type)}, which a form cannot ask`);
}

/**
 * The form an `elicitation/create` request asks for. Throws an `invalidParams` `McpError`, which
 * the client returns to the server, for URL mode (Oppi declares form mode only) and for a schema
 * outside the spec's flat subset.
 */
export function parseElicitation(params: unknown): ElicitationForm {
  if (!isRecord(params)) throw invalid("elicitation/create needs params");
  if (params.mode !== undefined && params.mode !== "form")
    throw invalid(`Elicitation mode ${JSON.stringify(params.mode)} is not supported`);
  if (typeof params.message !== "string") throw invalid("elicitation/create needs a message");
  const schema = params.requestedSchema;
  if (!isRecord(schema) || (schema.type !== undefined && schema.type !== "object"))
    throw invalid("requestedSchema must be an object schema");
  const properties = schema.properties ?? {};
  if (!isRecord(properties)) throw invalid("requestedSchema.properties must be an object");
  const required = new Set(strings(schema.required) ?? []);
  return {
    message: params.message,
    fields: Object.entries(properties).map(([name, field]) =>
      fieldOf(name, field, required.has(name)),
    ),
  };
}

export function firstAsk(form: ElicitationForm): ElicitationAsk {
  return { fields: form.fields, reasons: new Map(), first: true };
}

/** A loopback host, where `http` is a development address rather than a leak. */
function loopback(hostname: string): boolean {
  return (
    hostname === "[::1]" ||
    hostname === "localhost" ||
    hostname.endsWith(".localhost") ||
    /^127\.\d{1,3}\.\d{1,3}\.\d{1,3}$/.test(hostname)
  );
}

/** The card shows the whole address, so a longer one is refused rather than shown cut. */
const MAX_URL_CHARS = 2048;

/**
 * The address a URL-mode request asks the person to open, or the reason the request is refused
 * (`invalidParams`, which the client returns to the server). The spec requires a valid URL and an
 * `https` one outside development; only `http` on a loopback host is allowed beside it. A URL
 * carrying credentials is refused: the spec forbids secrets in the address, and the host is the
 * only thing the card can highlight. Every other scheme — `javascript:`, `data:`, `file:` — is
 * never opened.
 */
function validUrl(value: unknown): string {
  if (typeof value !== "string" || !value) throw invalid("A URL-mode request needs a url");
  if (value.length > MAX_URL_CHARS)
    throw invalid(`The requested URL is longer than ${MAX_URL_CHARS} characters`);
  let url: URL;
  try {
    url = new URL(value);
  } catch {
    throw invalid("The requested URL is not a valid address");
  }
  if (url.protocol !== "https:" && !(url.protocol === "http:" && loopback(url.hostname)))
    throw invalid("Only https URLs can be opened");
  if (url.username || url.password) throw invalid("The requested URL carries credentials");
  return url.href;
}

/**
 * The URL-mode question an `elicitation/create` request asks: a message, the server's id, and the
 * address to open. Throws `invalidParams` for a request that is not URL mode, an unusable URL, or
 * a missing message (the title alone would then be drawn as Markdown).
 */
export function parseUrlElicitation(params: unknown): ElicitationLink {
  if (!isRecord(params)) throw invalid("elicitation/create needs params");
  if (params.mode !== "url") throw invalid("This elicitation is not URL mode");
  const message = nonEmpty(params.message);
  if (!message) throw invalid("A URL-mode request needs a message");
  const url = validUrl(params.url);
  const elicitationId = nonEmpty(params.elicitationId);
  if (!elicitationId) throw invalid("A URL-mode request needs an elicitationId");
  return { message, elicitationId, url };
}

/**
 * The card a URL-mode question asks: one `confirm` carrying the address, which the app draws with
 * the host named, the whole URL, and an Open in Browser button. The server's message is escaped
 * like a form's, so the only address on the card is the one the person consents to.
 */
export function linkRequest(
  link: ElicitationLink,
  server: string,
): Pick<UIRequest, "method" | "title" | "message" | "url"> {
  return {
    method: "confirm",
    // A title with a message under it is drawn verbatim, so it carries no Markdown.
    title: titleLine(`Asked by the MCP server "${server}"`),
    message: escaped(link.message),
    url: link.url,
  };
}

function range(low: number | undefined, high: number | undefined, unit = ""): string {
  if (low !== undefined && high !== undefined) return `from ${low} to ${high}${unit}`;
  if (low !== undefined) return `of at least ${low}${unit}`;
  return `of at most ${high}${unit}`;
}

/** What the card says a property takes, when its schema says more than its options do. */
function hint(field: Field): string | undefined {
  switch (field.kind) {
    case "number": {
      const what = field.integer ? "A whole number" : "A number";
      return field.minimum === undefined && field.maximum === undefined
        ? `${what}.`
        : `${what} ${range(field.minimum, field.maximum)}.`;
    }
    case "text": {
      const format = {
        email: "An email address.",
        uri: "A web address (URL).",
        date: "A date, YYYY-MM-DD.",
        "date-time": "A date and time, such as 2026-01-31T09:30:00Z.",
      } satisfies Record<Format, string>;
      const parts = field.format ? [format[field.format]] : [];
      if (field.minLength !== undefined || field.maxLength !== undefined)
        parts.push(
          field.minLength !== undefined && field.maxLength !== undefined
            ? `${field.minLength} to ${field.maxLength} characters.`
            : field.minLength !== undefined
              ? `At least ${field.minLength} characters.`
              : `At most ${field.maxLength} characters.`,
        );
      return parts.join(" ") || undefined;
    }
    case "choices":
      if (field.minItems === undefined && field.maxItems === undefined) return undefined;
      return field.minItems !== undefined && field.maxItems !== undefined
        ? `Choose ${field.minItems} to ${field.maxItems}.`
        : field.minItems !== undefined
          ? `Choose at least ${field.minItems}.`
          : `Choose up to ${field.maxItems}.`;
    default:
      return undefined;
  }
}

function optionsFor(field: Field): AskOption[] {
  const marked = (option: Option, isDefault: boolean): AskOption =>
    isDefault ? { ...option, description: "Default" } : option;
  switch (field.kind) {
    case "choice":
      return field.options.map((option) => marked(option, option.value === field.default));
    case "choices":
      return field.options.map((option) =>
        marked(option, field.default?.includes(option.value) === true),
      );
    case "boolean":
      return [
        marked({ value: YES, label: "Yes" }, field.default === true),
        marked({ value: NO, label: "No" }, field.default === false),
      ];
    case "text":
    case "number":
      return field.default === undefined
        ? []
        : [marked({ value: String(field.default), label: String(field.default) }, true)];
  }
}

/**
 * The card's questions. A one-property form asks the server's message as its question; a longer
 * form asks each property and puts the message under the first. Text and number questions turn
 * typing on for the whole card (one flag per request), so a choice typed into is asked again.
 */
export function askQuestions(
  form: ElicitationForm,
  ask: ElicitationAsk,
  server: string,
): Pick<UIRequest, "method" | "questions" | "allowCustom"> {
  const asking = `Asked by the MCP server \`${server}\``;
  const message = form.message.trim();
  if (form.fields.length === 0)
    return {
      method: "ask",
      questions: [
        {
          id: CONFIRM,
          question: titleLine(message) || `${server} asks to continue.`,
          context: `${asking}.`,
          options: [
            { value: ACCEPT, label: "Accept" },
            { value: DECLINE, label: "Decline" },
          ],
        },
      ],
      allowCustom: false,
    };
  const single = form.fields.length === 1;
  const questions = ask.fields.map((field, index): AskQuestion => {
    const lead =
      index > 0 ? [] : single || !message ? [`${asking}.`] : [`${asking}:`, escaped(message)];
    // One property: the server's message is the question, and the property says what it takes.
    const own = single && message ? [field.label, field.description] : [field.description];
    const reason = ask.reasons.get(field.name);
    const notes = [
      ...(field.required && !single ? ["Required."] : []),
      ...(hint(field) ? [hint(field)] : []),
    ];
    const context = [
      ...lead,
      ...own.flatMap((text) => (text ? [escaped(text)] : [])),
      ...(notes.length ? [notes.join(" ")] : []),
      ...(reason ? [`**Not accepted:** ${reason}`] : []),
    ].join("\n\n");
    return {
      id: field.name,
      question: titleLine(single && message ? message : field.label),
      ...(context ? { context } : {}),
      options: optionsFor(field),
      ...(field.kind === "choices" ? { multiSelect: true } : {}),
    };
  });
  return {
    method: "ask",
    questions,
    allowCustom: ask.fields.some((field) => field.kind === "text" || field.kind === "number"),
  };
}

const DATE = /^(\d{4})-(\d{2})-(\d{2})$/;
const DATE_TIME = /^\d{4}-\d{2}-\d{2}[Tt ]\d{2}:\d{2}(:\d{2}(\.\d+)?)?([Zz]|[+-]\d{2}:\d{2})$/;

function validDate(text: string): boolean {
  const parts = DATE.exec(text);
  if (!parts) return false;
  const [year, month, day] = parts.slice(1).map(Number) as [number, number, number];
  const date = new Date(Date.UTC(year, month - 1, day));
  return date.getUTCFullYear() === year && date.getUTCMonth() === month - 1;
}

function textProblem(field: Extract<Field, { kind: "text" }>, text: string): string | undefined {
  const length = [...text].length;
  if (field.minLength !== undefined && length < field.minLength)
    return `Enter at least ${field.minLength} characters.`;
  if (field.maxLength !== undefined && length > field.maxLength)
    return `Enter at most ${field.maxLength} characters.`;
  switch (field.format) {
    case "email":
      if (!/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(text)) return "Enter an email address.";
      break;
    case "uri":
      if (!URL.canParse(text)) return "Enter a full web address (URL).";
      break;
    case "date":
      if (!validDate(text)) return "Enter a date as YYYY-MM-DD.";
      break;
    case "date-time":
      if (!DATE_TIME.test(text) || Number.isNaN(Date.parse(text)))
        return "Enter a date and time, such as 2026-01-31T09:30:00Z.";
      break;
  }
  if (field.pattern !== undefined) {
    let pattern: RegExp | undefined;
    try {
      pattern = new RegExp(field.pattern, "u");
    } catch {
      // A pattern JavaScript cannot compile checks nothing; the server checks its own.
    }
    if (pattern && !pattern.test(text))
      return "The answer does not have the form the server asks for.";
  }
  return undefined;
}

/** One property's answer as the server's type, or why it does not fit. */
function valueOf(field: Field, answer: string | string[]): ElicitValue | { problem: string } {
  if (field.kind === "choices") {
    const chosen = Array.isArray(answer) ? answer : [answer];
    const known = new Set(field.options.map((option) => option.value));
    if (!chosen.every((value) => known.has(value))) return { problem: "Choose from the options." };
    if (field.minItems !== undefined && chosen.length < field.minItems)
      return { problem: `Choose at least ${field.minItems}.` };
    if (field.maxItems !== undefined && chosen.length > field.maxItems)
      return { problem: `Choose at most ${field.maxItems}.` };
    const picked = new Set(chosen);
    return field.options.flatMap((option) => (picked.has(option.value) ? [option.value] : []));
  }
  if (Array.isArray(answer)) return { problem: "Choose one answer." };
  const text = answer.trim();
  switch (field.kind) {
    case "choice":
      return field.options.some((option) => option.value === answer)
        ? answer
        : { problem: "Choose one of the options." };
    case "boolean": {
      const word = text.toLowerCase();
      if (word === YES || word === "yes") return true;
      if (word === NO || word === "no") return false;
      return { problem: "Answer Yes or No." };
    }
    case "number": {
      const number = text === "" ? Number.NaN : Number(text);
      const what = field.integer ? "a whole number" : "a number";
      if (!Number.isFinite(number) || (field.integer && !Number.isInteger(number)))
        return { problem: `Enter ${what}.` };
      if (
        (field.minimum !== undefined && number < field.minimum) ||
        (field.maximum !== undefined && number > field.maximum)
      )
        return { problem: `Enter ${what} ${range(field.minimum, field.maximum)}.` };
      return number;
    }
    case "text": {
      const problem = textProblem(field, answer);
      return problem ? { problem } : answer;
    }
  }
}

/** The card's answer map: question id to a string, or to strings for a multi-select. */
function answersOf(response: UIResponse): Record<string, string | string[]> | undefined {
  if (response.value === undefined) return undefined;
  let parsed: unknown;
  try {
    parsed = JSON.parse(response.value);
  } catch {
    return undefined;
  }
  if (!isRecord(parsed)) return undefined;
  const answers: Record<string, string | string[]> = {};
  for (const [key, value] of Object.entries(parsed)) {
    if (typeof value === "string" || strings(value)) answers[key] = value as string | string[];
    else return undefined;
  }
  return answers;
}

/**
 * The server's result for one card's answer, or the next card: the properties still missing or
 * wrong, with `content` holding what was accepted so far. A malformed answer is `cancel`: no
 * choice the person made can be read from it.
 */
export function readAnswer(
  form: ElicitationForm,
  ask: ElicitationAsk,
  response: UIResponse,
  content: ElicitContent,
): { result: ElicitResult } | { next: ElicitationAsk; content: ElicitContent } {
  if (response.cancelled) return { result: { action: "decline" } };
  const answers = answersOf(response);
  if (!answers) return { result: { action: "cancel" } };
  if (form.fields.length === 0)
    return {
      result:
        answers[CONFIRM] === ACCEPT ? { action: "accept", content: {} } : { action: "decline" },
    };
  const given = ask.fields.filter((field) => Object.hasOwn(answers, field.name));
  // Nothing answered on the first card: the person ignored the whole form.
  if (ask.first && given.length === 0) return { result: { action: "decline" } };
  const accepted: ElicitContent = { ...content };
  const reasons = new Map<string, string>();
  for (const field of ask.fields) {
    const answer = Object.hasOwn(answers, field.name) ? answers[field.name] : undefined;
    if (
      answer === undefined ||
      (typeof answer === "string" && !answer.trim() && field.kind !== "choice")
    ) {
      if (field.required) reasons.set(field.name, "An answer is required.");
      continue;
    }
    const value = valueOf(field, answer);
    if (typeof value === "object" && !Array.isArray(value)) reasons.set(field.name, value.problem);
    else accepted[field.name] = value;
  }
  if (reasons.size === 0)
    return {
      result: {
        action: "accept",
        // The schema's property order.
        content: Object.fromEntries(
          form.fields.flatMap((field) => {
            const value = Object.hasOwn(accepted, field.name) ? accepted[field.name] : undefined;
            return value === undefined ? [] : [[field.name, value]];
          }),
        ),
      },
    };
  // A second card ignored entirely: the person gave up on the required answers.
  if (!ask.first && given.length === 0) return { result: { action: "decline" } };
  return {
    next: {
      fields: form.fields.filter((field) => reasons.has(field.name)),
      reasons,
      first: false,
    },
    content: accepted,
  };
}
