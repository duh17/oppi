export type AskOption = {
  value: string;
  label: string;
  description?: string;
  /** Markdown page that explains the option (screenshots, mockup links, diffs). */
  detail?: string;
};

export type AskQuestion = {
  id: string;
  question: string;
  /** Markdown note on what the question is about. */
  context?: string;
  options: AskOption[];
  multiSelect?: boolean;
};

export type AskAnswer = string | string[];

/**
 * How to use `ask`, beyond its description, for both runtimes: classic Pi lists them as the tool's
 * guidelines, the durable plugin as its `ask-guidelines` section.
 */
export const ASK_GUIDELINES = [
  "Look up facts with tools. Ask about approvals and real trade-offs; decide the rest yourself.",
  "Give 2-6 options, recommended first.",
  "For a real choice (a design, a tradeoff), set the question's context and give every option a detail page, or none; embed screenshots, HTML mockups or file links with Markdown.",
  "Set multiSelect when several options can apply.",
  "If the user ignores a question, use your best judgment; do not ask it again.",
] as const;

export type AskDialogResult = {
  answers: Record<string, AskAnswer>;
  allIgnored: boolean;
};

export type AskToolResult = {
  content: Array<{ type: "text"; text: string }>;
  details: {
    questions: AskQuestion[];
    answers: Record<string, AskAnswer>;
    allIgnored: boolean;
  };
};

export function singleLine(text: string): string {
  return text
    .replace(/[\r\n]+/g, " ")
    .replace(/\s+/g, " ")
    .trim();
}

export function buildFallbackAnswers(questions: AskQuestion[]): Record<string, AskAnswer> {
  const fallback: Record<string, AskAnswer> = {};
  for (const question of questions) {
    if (question.options.length === 0) {
      continue;
    }

    fallback[question.id] = question.multiSelect
      ? [question.options[0].value]
      : question.options[0].value;
  }

  return fallback;
}

export function buildAskToolResult(
  questions: AskQuestion[],
  answers: Record<string, AskAnswer>,
): AskToolResult {
  const allIgnored = Object.keys(answers).length === 0;

  if (allIgnored) {
    return {
      content: [
        {
          type: "text",
          text: "The user chose not to answer any questions. Proceed using your best judgment.",
        },
      ],
      details: { questions, answers: {}, allIgnored: true },
    };
  }

  const lines: string[] = [];
  for (const question of questions) {
    const answer = answers[question.id];
    const label = question.question || question.id;
    if (answer === undefined) {
      lines.push(`${label}: (skipped)`);
    } else if (Array.isArray(answer)) {
      lines.push(`${label}: ${answer.join(", ")}`);
    } else {
      lines.push(`${label}: ${answer}`);
    }
  }

  return {
    content: [{ type: "text", text: lines.join("\n") }],
    details: { questions, answers, allIgnored: false },
  };
}
