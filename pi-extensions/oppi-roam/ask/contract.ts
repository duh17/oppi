// A question an agent asks with more than Roam's own has: a headline, context in Markdown, answers that say why, files to
// choose from, several questions at once, and an answer that can carry a remark. Data only: an agent's tool raises it
// (`tools.ts`), Roam's page and the app draw it. No act may follow from an answer: it is words for the agent.
//
// Everything here is the agent's word, so nothing here vouches for anything: no facts, no consent, no choice of who is
// asked. Roam says who asks. An input never changes after the raise, so a request's id names what was shown.

import { arr, bool, first, int, invalid, method, nul, obj, oneOf, opt, participant, type RequestId, Server, SessionId, type Static, str, union } from "@earendil-works/pi-roam/v1";
import { quoted, unseenIn, unseenInName } from "../inbox/seen.ts";
import { messages } from "../phone/messages.ts";
import { oppiMobile } from "../plugin.ts";

// Limits. They are checked in code and not in the schemas: Roam takes a schema with another limit for another form, which
// needs a new version and a migration of what is stored.
/** The largest file an option may show, and all of one request together: they are read whole, to see that they are still the ones asked about. */
export const FILE_MAX = 20 * 1024 * 1024;
export const FILES_MAX = 50 * 1024 * 1024;
export const QUESTIONS_MAX = 4;
export const OPTIONS_MAX = 10;
export const HEADLINE_MAX = 120;
export const CONTEXT_MAX = 10_000;
export const WHY_MAX = 300;
export const LABEL_MAX = 120;
const PATH_MAX = 1024;
const REMARK_MAX = 4000;

/** A file in the folder the agent works in, by its path from there, as it was when it was asked about. */
const AskFile = obj({ path: str(), size: int(), sha256: str({ pattern: "^[0-9a-f]{64}$" }) });
const AskOption = obj({
  label: str(),
  /** One line: why to take it. */
  why: opt(str()),
  recommended: opt(bool()),
  file: opt(AskFile),
});
const AskQuestion = obj({
  /** Plain text. */
  headline: str(),
  /** Markdown. */
  context: opt(str()),
  /** None: the person answers in their own words, which they always may. */
  options: arr(AskOption),
  /** Several options may be picked. */
  several: opt(bool()),
});
const AskInput = obj({ questions: arr(AskQuestion) });
/** For each question the labels picked and what the person wrote: a remark, or with nothing picked their answer. Neither: they passed over it. */
const Answers = arr(obj({ picked: arr(str()), remark: opt(str()) }));
const AskAnswer = obj({ answers: Answers });

export type AskFile = Static<typeof AskFile>;
export type AskOption = Static<typeof AskOption>;
export type AskQuestion = Static<typeof AskQuestion>;
export type AskInput = Static<typeof AskInput>;
export type AskAnswer = Static<typeof AskAnswer>;
export type OneAnswer = AskAnswer["answers"][number];

export const isAnswered = ({ picked, remark }: OneAnswer): boolean => picked.length > 0 || Boolean(remark?.trim());

/** Whether `path` leads from a folder to a file in it, as it is written. */
const staysBelow = (path: string) => !/^(?:[A-Za-z]:|\/)|\\/.test(path) && path.split("/").every((step) => step !== "" && step !== "." && step !== "..");

/** What a schema can't say: every word can be seen, no two answers read the same, at most one is recommended. */
function checkInput({ questions }: AskInput): void {
  const refuse = (words: string): never => {
    throw invalid("args", words);
  };
  const within = (what: string, count: number, most: number, unit: string) => count <= most || refuse(`${what}: ${count} ${unit}, at most ${most}.`);
  if (questions.length === 0) refuse("Ask at least one question.");
  within("One card", questions.length, QUESTIONS_MAX, "questions");
  for (const { headline, context = "", options } of questions) {
    const of = JSON.stringify(headline.slice(0, HEADLINE_MAX));
    within(`The headline ${of}`, headline.length, HEADLINE_MAX, "characters");
    within(`The context of ${of}`, context.length, CONTEXT_MAX, "characters");
    within(of, options.length, OPTIONS_MAX, "options");
    for (const { label, why = "", file } of options) {
      within(`The label ${JSON.stringify(label.slice(0, LABEL_MAX))}`, label.length, LABEL_MAX, "characters");
      within(`The reason for ${JSON.stringify(label)}`, why.length, WHY_MAX, "characters");
      if (file) within(`The path of ${JSON.stringify(label)}`, file.path.length, PATH_MAX, "characters");
      if (file && (file.size < 0 || file.size > FILE_MAX)) refuse(`${JSON.stringify(file.path)}: ${tooLarge(file.size)}`);
    }
    const names = [headline, ...options.flatMap(({ label, why, file }) => [label, ...(why === undefined ? [] : [why]), ...(file ? [file.path] : [])])];
    for (const name of names) {
      const hidden = unseenInName(name) ?? (name.trim() === "" ? "It is blank." : undefined);
      if (hidden !== undefined) refuse(`Rewrite ${JSON.stringify(name)}: one line, only visible characters. ${hidden}`);
    }
    // Code and tables have gaps of their own: only its characters are checked.
    if (unseenIn(context.replace(/[ \n\t]+/g, " ")) !== undefined) refuse(`The context of ${JSON.stringify(headline)} has characters that can't be seen, or that cover others. Leave them out.`);
    const labels = options.map(({ label }) => label.normalize("NFKC").trim().replace(/\s+/g, " ").toLowerCase());
    const twice = options.find((_, at) => labels.indexOf(labels[at]!) !== at);
    if (twice) refuse(`Two options of ${JSON.stringify(headline)} read ${JSON.stringify(twice.label)}. Give each its own label.`);
    if (options.filter(({ recommended }) => recommended).length > 1) refuse(`Recommend one option of ${JSON.stringify(headline)}, not several.`);
    for (const { file } of options) if (file && !staysBelow(file.path)) refuse(`${JSON.stringify(file.path)} is no path below the session's folder.`);
  }
  const all = questions.flatMap(({ options }) => options.flatMap(({ file }) => file?.size ?? [])).reduce((sum, size) => sum + size, 0);
  if (all > FILES_MAX) refuse(`The files are ${megabytes(all)} MB together, at most ${megabytes(FILES_MAX)} can be shown in one card. Make them smaller, or ask in two.`);
}
const megabytes = (size: number) => Math.ceil(size / 1024 / 1024);
/** What an agent hears of a file over `FILE_MAX`. */
export const tooLarge = (size: number): string => `${megabytes(size)} MB, at most ${megabytes(FILE_MAX)} can be shown. Make a smaller one.`;

function validateAnswer({ questions }: AskInput, { answers }: AskAnswer): void {
  const fits =
    answers.length === questions.length &&
    answers.some(isAnswered) &&
    answers.every(({ remark = "" }) => remark.length <= REMARK_MAX) &&
    questions.every(({ options, several }, at) => {
      const { picked } = answers[at]!;
      return (several || picked.length <= 1) && picked.every((label, index) => picked.indexOf(label) === index && options.some((option) => option.label === label));
    });
  if (!fits) throw invalid("args", "Answer with what the question offers, or in your own words.");
}

export const Ask = oppiMobile.request("ask", {
  version: 1,
  input: AskInput,
  answer: AskAnswer,
  raisedBy: "agents",
  workerRaise: true,
  answeredBy: { atLeast: participant },
  lasts: 7 * 24 * 60 * 60_000,
  title: messages.message("askTitle"),
  describe: ({ questions: [one, ...more] }) => (more.length ? `${one!.headline} (and ${more.length} more)` : one!.headline),
  // Roam calls this at the raise, with the input, on the server: the one place that refuses for whatever tool raises.
  resolve: (input) => {
    checkInput(input);
    return first();
  },
  validateAnswer,
});

/** What the agent hears of its question. */
export const AskReading = obj({
  status: oneOf("open", "answered", "declined", "expired", "withdrawn", "closed"),
  /** One for each question, in the order they were asked. */
  answers: opt(Answers),
  /** Why it was declined, if they said. */
  why: opt(str()),
});
export type AskReading = Static<typeof AskReading>;

/** For a session's own worker: which of the two tools its agents have, and what came of a question it asked. */
export const SessionQuestions = oppiMobile.remote("session-questions", {
  version: 1,
  params: { session: SessionId },
  hostAddress: () => Server(),
  admission: obj({}),
  /** `read`: questions are turned off, but this session asked one before, whose answer its agents may still read. */
  state: { tools: oneOf("both", "read", "none") },
  methods: {
    read: method(obj({ request: str<RequestId>() }), AskReading),
    /** Why a question can't be asked so: words of it that nobody would see. */
    trouble: method(AskInput, union([str(), nul()])),
  },
});

/** For who may read a question: its files, as they themselves may read them. Troubles are in words to show. */
export const AskedFiles = oppiMobile.remote("asked-files", {
  version: 1,
  params: { request: str<RequestId>() },
  hostAddress: () => Server(),
  admission: obj({}),
  methods: {
    /** Where a page reads the file of an option once, by Roam's own `Files`; it checks the bytes itself. */
    address: method(obj({ question: int({ min: 0 }), option: int({ min: 0 }) }), union([obj({ url: str() }), obj({ trouble: str() })])),
    /** Why this answer can't be taken: the file of an option it picks is no longer the one asked about. */
    trouble: method(AskAnswer, union([str(), nul()])),
  },
});

const KINDS: readonly (readonly [kind: FileKind, extensions: string])[] = [
  ["Picture", "png jpg jpeg gif webp avif"],
  // It can hold scripts: never drawn on Roam's page.
  ["Drawing", "svg"],
  ["Clip", "mp4 mov m4v webm"],
  ["Sound", "mp3 m4a wav aac flac ogg"],
  ["Page", "html htm"],
  ["Document", "md txt pdf org csv docx rtf"],
  ["Diff", "diff patch"],
];
export type FileKind = "Picture" | "Drawing" | "Clip" | "Sound" | "Page" | "Document" | "Diff" | "File";
export const nameOf = ({ path }: AskFile): string => path.slice(path.lastIndexOf("/") + 1);
export function kindOf(file: AskFile): FileKind {
  const extension = /\.([^.]+)$/.exec(nameOf(file))?.[1]?.toLowerCase();
  return KINDS.find(([, extensions]) => extension !== undefined && extensions.split(" ").includes(extension))?.[0] ?? "File";
}
/** "Document · 14 KB" */
export function aboutFile(file: AskFile): string {
  const { size } = file;
  const [amount, unit] = size < 1000 ? [size, "bytes"] : size < 1_000_000 ? [Math.round(size / 1000), "KB"] : [Math.round(size / 100_000) / 10, "MB"];
  return `${kindOf(file)} · ${amount} ${unit}`;
}

/** The files of the options that were picked. */
export const pickedFiles = ({ questions }: AskInput, { answers }: AskAnswer): AskFile[] =>
  questions.flatMap(({ options }, at) => options.flatMap(({ label, file }) => (file && answers[at]?.picked.includes(label) ? [file] : [])));

/** What was answered: the picks, then the remark in quotes, or the person's own words. Of several questions, a line for each after its headline. */
export function answerWords({ questions }: AskInput, { answers }: AskAnswer): string {
  const words = answers.map(({ picked, remark }) => (picked.length ? `${picked.join(", ")}${remark ? ` (“${remark}”)` : ""}` : (remark ?? "Skipped")));
  return questions.length === 1 ? words.join() : questions.map(({ headline }, at) => `${quoted(headline)} ${words[at]}`).join("\n");
}
