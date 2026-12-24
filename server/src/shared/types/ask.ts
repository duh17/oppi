// ─── Questions to the person: what an `ask` shows, its answer, and the card it leaves ───

/** Structured option for the ask extension UI. */
export interface AskOption {
  value: string;
  label: string;
  description?: string;
  /** Markdown page that explains the option; clients open it on tap. */
  detail?: string;
  /** The sender would take this one. */
  recommended?: boolean;
  /** A file the option stands for: a picture or clip on the card, any other as a row; opened large. */
  file?: ArtifactFile;
  /**
   * One plain line on why to take it, without what `recommended` and `file` say (empty: none).
   * With it a client leaves out `description`, which may say all three for one that reads neither.
   */
  why?: string;
}

/** A file of the session, as a card shows it. */
export interface ArtifactFile {
  /** How a client draws it. One it does not know is a row that opens. */
  kind: "picture" | "drawing" | "clip" | "sound" | "page" | "document" | "diff" | "file";
  name: string;
  /** Bytes. */
  size: number;
  /** What a file read of the session's workspace takes, as a relative Markdown link does. */
  path: string;
}

/**
 * The answer to one question of an `ask`: an option's `value`, several, or the person's own words.
 * With `capabilities.askAnswers` also picks with a remark beside them. A question left out was passed over.
 * @public
 */
export type AskAnswerValue = string | string[] | { picked: string[]; remark: string };

/** A single question in an ask request, with its own options and selection mode. */
export interface AskQuestion {
  id: string;
  question: string;
  /** Markdown note on what the question is about. */
  context?: string;
  options: AskOption[];
  multiSelect?: boolean;
  /** When it was asked, epoch milliseconds. */
  at?: number;
}

/**
 * What the host does with the answer to an `ask` (`capabilities.askAnswers` in `GET /server/info`):
 * it takes a remark beside picks (`AskAnswerValue`), and answers an `extension_ui_response` that has
 * a `requestId` with a `command_result`, whose `error` is in words for the person. A client sends
 * a remark, and waits for that result, only where the host says so. Oppi servers leave it out.
 * @public
 */
export interface AskAnswersCapability {
  version: 1;
}

/** One answered question of a card. Neither picks nor a remark: it was passed over. */
export interface ConversationCardAnswer {
  /** The question, where the card's title does not say it (one of several). */
  question?: string;
  /** The labels picked. */
  picked: string[];
  /** The person's words: beside the picks, or alone as their answer. */
  remark?: string;
  /** The file of the pick, when it is one. */
  file?: ArtifactFile;
}
