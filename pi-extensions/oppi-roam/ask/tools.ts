// The agents' two tools: ask a question, and read what came of it. The prompt has one line of this; the rest an agent
// looks up when it wants to ask.

import { createHash } from "node:crypto";
import { agentTool, arr, bool, type Ctx, described, invalid, obj, opt, pathBelow, type RequestId, type SessionId, SessionRequests, str, Workspace } from "@earendil-works/pi-roam/v1";
import { chord, defineExtension, type ExecutionEnv, raiseAsAgents } from "@earendil-works/pi-roam/v1/worker";
import { answered, defineTool } from "@earendil-works/pi-roam/v1/worker/harness";
import { isCredentialPath, isPrivateKey, KEY_FILE_MAX } from "../phone/credentials.ts";
import { oppiMobile } from "../plugin.ts";
import { Ask, type AskFile, AskReading, CONTEXT_MAX, FILE_MAX, HEADLINE_MAX, LABEL_MAX, OPTIONS_MAX, QUESTIONS_MAX, SessionQuestions, tooLarge, WHY_MAX } from "./contract.ts";

/** How many of a session's questions may wait at once: more would bury what else waits for the person. */
export const OPEN_MAX = 5;
const PIECE = 1024 * 1024;

const Option = obj({
  label: described(str({ min: 1, max: LABEL_MAX }), "The answer, in a few words."),
  why: opt(described(str({ min: 1, max: WHY_MAX }), "One line: what speaks for it.")),
  recommended: opt(described(bool(), "Your pick; at most one per question.")),
  file: opt(described(str({ min: 1, max: 4096 }), "Path of a file to choose, in your folder: pictures show side by side, others open.")),
});
const Question = obj({
  headline: described(str({ min: 1, max: HEADLINE_MAX }), "The question in one short line, plain text."),
  context: opt(described(str({ max: CONTEXT_MAX }), "Markdown: what they need to know to decide.")),
  options: opt(described(arr(Option, { max: OPTIONS_MAX }), "Omit for a written answer. They may always answer in their own words.")),
  several: opt(described(bool(), "More than one option may be picked.")),
});
const Receipt = obj({ request: str<RequestId>(), status: str(), next: str() });
const NEXT = "Go on with other work or end your turn. A notice comes when it is settled; `resolved` is not a yes: read the answer with `oppi__question__read`.";

/** The bytes at `path` of the agent's own computer as they are now; throws, in words for the agent, for what can't be shown. */
async function fileAt(path: string, env: ExecutionEnv | undefined, context: Parameters<typeof raiseAsAgents>[2]): Promise<AskFile> {
  const refuse = (words: string): never => {
    throw invalid("args", `${path}: ${words}`);
  };
  if (env === undefined) return refuse("this session has no folder.");
  const must = <T>(result: { readonly ok: true; readonly value: T } | { readonly ok: false; readonly error: Error }): T => (result.ok ? result.value : refuse(result.error.message));
  const [home, folder, asked] = await Promise.all([env.absolutePath("~", context), env.canonicalPath(env.cwd, context), env.absolutePath(path, context)]);
  const [written, real] = [must(asked), must(await env.canonicalPath(must(asked), context))];
  const steps = pathBelow(must(folder), real);
  if (!steps?.length) return refuse("not in your folder. Copy it there first.");
  const roots = { home: must(home), dataDir: null, agentDir: null };
  const credentials = "this holds credentials; it is never shown.";
  if (isCredentialPath(written, roots) || isCredentialPath(real, roots)) return refuse(credentials);
  const reader = must(await env.openBinaryReader(real, { noFollow: true }, context));
  try {
    const { size } = must(await reader.info(context));
    if (size > FILE_MAX) return refuse(tooLarge(size));
    const hash = createHash("sha256");
    for (let at = 0; at < size; ) {
      const piece = must(await reader.read(at, Math.min(PIECE, size - at), context));
      if (piece.byteLength === 0) return refuse("it changed while it was read. Try again.");
      if (at === 0 && size <= KEY_FILE_MAX && isPrivateKey(piece)) return refuse(credentials);
      hash.update(piece);
      at += piece.byteLength;
    }
    return { path: steps.join("/"), size, sha256: hash.digest("hex") };
  } finally {
    await reader.close(context);
  }
}

/** Throws when `session` has as many questions open as it may. */
async function checkOpen(session: SessionId, ctx: Ctx): Promise<void> {
  const requests = await ctx.get(SessionRequests, { session });
  let open = 0;
  let after: string | undefined;
  do {
    const page = await requests.page({ closed: false, limit: 100, ...(after === undefined ? {} : { after }) }, ctx);
    open += page.rows.filter(({ type }) => type === Ask.name).length;
    after = page.next;
  } while (after !== undefined && open < OPEN_MAX);
  if (open >= OPEN_MAX)
    throw invalid("args", `${OPEN_MAX} questions of this session still wait for an answer, which is the most. Wait for one, put several into one call, or take one back with \`${agentTool(Workspace.name, "withdraw")}\`.`);
}

/** `ask`: both tools. `read`: for a session that asked before questions were turned off. */
export function questionTools(session: SessionId) {
  // One after another: each counts the ones before it.
  let line: Promise<unknown> = Promise.resolve();
  const inLine = <T>(work: () => Promise<T>): Promise<T> => {
    const mine = line.then(work);
    line = mine.catch(() => {});
    return mine;
  };
  const readTool = defineTool({
    name: "oppi__question__read",
    description:
      "Reads what came of a question you asked. `answers` has one entry per question, in order: `picked` the exact labels, `remark` their words (a wish on the pick, or with nothing picked the answer itself); neither means they skipped it.",
    parameters: obj({ request: described(str<RequestId>(), "The id from `ask`'s receipt or the notice.") }),
    structuredOutputSchema: AskReading,
    replay: "safe",
    execute: async ({ request }, _api, context) => answered(await chord(async (ctx) => (await ctx.get(SessionQuestions, { session })).read({ request }, ctx), context)),
  });
  const ask = defineExtension({
    name: oppiMobile.id("question"),
    namespace: {
      name: "oppi__question",
      // Every prompt has the first 115 characters of it.
      description: "Ask the person to decide: options with reasons, formatted text, files to compare. Prefer it to a plain `ask`.",
      instructions:
        `For whatever the person has to weigh; \`${agentTool(Workspace.name, "ask")}\` does for one plain sentence. ` +
        "Keep the headline short. Put what they need to know in `context`: Markdown, a table to compare. Say in one line what speaks for each option, and recommend one. Name files by their path; never paste them.",
    },
    tools: [
      defineTool({
        name: "oppi__question__ask",
        description: "Asks the people of this session up to four questions in one card. Returns at once with a receipt, not the answer.",
        parameters: obj({ questions: arr(Question, { min: 1, max: QUESTIONS_MAX }) }),
        structuredOutputSchema: Receipt,
        execute: async ({ questions }, { env }, context) => {
          const input = {
            questions: await Promise.all(
              questions.map(async ({ options = [], ...question }) => ({
                ...question,
                options: await Promise.all(options.map(async ({ file, ...option }) => ({ ...option, ...(file === undefined ? {} : { file: await fileAt(file, env, context) }) }))),
              })),
            ),
          };
          const trouble = await chord(async (ctx) => (await ctx.get(SessionQuestions, { session })).trouble(input, ctx), context);
          if (trouble !== null) throw invalid("args", trouble);
          const receipt = await inLine(async () => {
            await chord((ctx) => checkOpen(session, ctx as Ctx), context);
            return raiseAsAgents(Ask, { input, why: "" }, context);
          });
          return answered({ ...receipt, next: NEXT });
        },
      }),
      readTool,
    ],
  });
  const read = defineExtension({
    name: oppiMobile.id("question"),
    namespace: { name: "oppi__question", description: "Read what the person answered to a question you asked here." },
    tools: [readTool],
  });
  return { ask, read };
}
