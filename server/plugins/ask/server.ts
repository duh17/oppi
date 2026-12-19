import { arr, bool, obj, opt, str } from "oppi/v1/schema";
import {
  defineDoc,
  defineExtension,
  definePlugin,
  defineTool,
  requestUI,
  section,
  withdrawUI,
} from "oppi/v1";
import { ASK_GUIDELINES, buildAskToolResult } from "./extensions/ask-shared.js";

const AskTurn = defineDoc<{ assistant?: number; task?: number }>({
  kind: "oppi.ask-turn",
  version: 1,
  scope: "conversation",
  history: "latest",
  fork: "initial",
  initial: () => ({}),
  // Written by every ask call for the conversation's lifetime; a base bounds its replay.
  checkpointWhen: (_value, _ops, { deltasSinceBase }) => deltasSinceBase >= 64,
});
/**
 * The questions as the card and the answer map carry them: a question without an `id` gets the
 * first `q<n>` (from its place) no other question uses, an option without a `value` its label.
 * Answers are keyed by id and value, so a duplicate of either would lose an answer: refused.
 */
export function keyedQuestions<
  Q extends { id?: string; question: string; options: { value?: string; label: string }[] },
>(
  questions: readonly Q[],
): (Q & { id: string; options: (Q["options"][number] & { value: string })[] })[] {
  const taken = new Set(questions.flatMap((question) => question.id ?? []));
  const ids = new Set<string>();
  return questions.map((question, index) => {
    let id = question.id;
    for (let n = index + 1; id === undefined; n++) if (!taken.has(`q${n}`)) id = `q${n}`;
    taken.add(id);
    if (ids.has(id)) throw new Error(`Two questions share the id "${id}"; give each its own id.`);
    ids.add(id);
    const values = new Set<string>();
    const options = question.options.map((option) => {
      const value = option.value ?? option.label;
      if (values.has(value))
        throw new Error(
          `Question "${id}" has two options with the value "${value}"; give each its own value.`,
        );
      values.add(value);
      return { ...option, value };
    });
    return { ...question, id, options };
  });
}

const ask = defineTool({
  name: "ask",
  description:
    "Ask the user one or more clarifying questions with predefined options. " +
    "Call it once per turn, with every question in that call. " +
    "The user can pick several options, type their own answer, or ignore a question. " +
    "Prefer asking over guessing when intent is ambiguous.",
  parameters: obj({
    questions: arr(
      obj(
        {
          id: opt(
            str({ description: "Key of this question's answer. Default: q1, q2, ... in order" }),
          ),
          question: str({ description: "Full question text" }),
          context: opt(str({ description: "Optional Markdown: what this question is about" })),
          options: arr(
            obj({
              value: opt(str({ description: "Return value when selected. Default: its label" })),
              label: str({ description: "Display label" }),
              description: opt(str({ description: "Short description below label" })),
              detail: opt(str({ description: "Optional Markdown page explaining this option" })),
            }),
          ),
          multiSelect: opt(
            bool({
              description: "Allow selecting multiple options. Default: false",
            }),
          ),
        },
        // Open: models sometimes put the call's `allowCustom` on a question, and such a call
        // must still reach the user.
        { open: true },
      ),
      { minItems: 1 },
    ),
    allowCustom: opt(
      bool({
        description: "Allow typing a custom answer per question. Default: true",
      }),
    ),
  }),
  executionMode: "sequential",
  replay: "safe",
  // Parks until the app answers (see `requestUI`); runs again with the answer.
  async execute(args, api, context) {
    const questions = keyedQuestions(args.questions);
    // The woken run already holds this turn's ask.
    if (api.wake === undefined) {
      const own = await api.getTask(api.taskId, context);
      // A model-issued call names its turn's assistant entry; a nested call (a code-mode
      // script's `tools.ask()`) does not, and asks as often as its script needs: the rule is
      // about one model turn offering one ask card, not about a script's calls.
      const assistant = (own?.input as { assistant?: number } | undefined)?.assistant;
      if (typeof assistant === "number")
        await api.commit(async (tx) => {
          const turn = await tx.doc(AskTurn, api.conversationId);
          if (turn.assistant === assistant && turn.task !== api.taskId)
            throw new Error("Only one ask call per turn. Bundle all questions into a single call.");
          turn.assistant = assistant;
          turn.task = api.taskId;
        }, context);
    }
    const asked = await requestUI(
      api,
      {
        id: `durable-ui:${api.taskId}`,
        method: "ask",
        questions,
        allowCustom: args.allowCustom ?? true,
        extensionScopeId: "repo:ask",
        extensionDisplayName: "Ask",
      },
      context,
    );
    if (asked.park) return asked.park;
    const response = asked.response;
    const answers: Record<string, string | string[]> = {};
    if (!response.cancelled && response.value) {
      let parsed: unknown;
      try {
        parsed = JSON.parse(response.value);
      } catch (error) {
        throw new Error(
          `Malformed ask response: ${error instanceof Error ? error.message : String(error)}`,
          { cause: error },
        );
      }
      if (!parsed || typeof parsed !== "object" || Array.isArray(parsed))
        throw new Error("Malformed ask response: expected a JSON object");
      for (const [key, value] of Object.entries(parsed)) {
        if (
          typeof value === "string" ||
          (Array.isArray(value) && value.every((v) => typeof v === "string"))
        )
          answers[key] = value;
        else throw new Error(`Malformed ask response: expected string or string[] for "${key}"`);
      }
    }
    // ask-shared builds the classic Pi result shape; Durable names its model content `output`.
    const { content, details } = buildAskToolResult(questions, answers);
    return { output: content, details };
  },
  cancel: withdrawUI,
});
export const DurableAsk = defineExtension({
  name: "ask",
  runtimes: ["host", "sandbox"],
  tools: [ask],
  sections: [
    section(
      "ask-guidelines",
      // Only when this request reaches the tool, offered or from scripts: an Agent without `ask`
      // still loads the extension.
      ({ agent }) => {
        const guidelines = ASK_GUIDELINES.map((line) => `- ${line}`).join("\n");
        if (agent.tools.some((tool) => tool.name === ask.name)) return guidelines;
        if (!agent.callable.some((tool) => tool.name === ask.name)) return undefined;
        return (
          `${guidelines}\n- Ask from a codemode script: \`await tools.ask({ questions })\` ` +
          "waits for the answers and resolves to their text; end the script after it unless the " +
          "rest needs them."
        );
      },
    ),
  ],
});

/**
 * The plugin. A built-in: the plugin host skips the owner's copy of this package (a link
 * in `~/.pi/agent/extensions`) and lets its classic ID stand for this one.
 */
export default definePlugin({ extension: DurableAsk });
