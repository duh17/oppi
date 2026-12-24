import { oppiMobile } from "../plugin.ts";

/** The plugin's texts on Roam's own page. */
export const messages = oppiMobile.messages({
  en: {
    /** The request when a device wants to pair. */
    pairTitle: "Pair a device",
    /** An agent's question (`ask/`). */
    askTitle: "Question",
    askFrom: "From the agent",
    askOpen: "Open",
    askRead: "Read it",
    askYourAnswer: "Your answer",
    askOwnWords: "Or answer in your own words",
    askRemark: (picks: string) => `Add a remark to ${picks}`,
    askAnd: " and ",
    askClear: "Clear my pick",
    askRecommended: "Recommended",
    askSkip: "Leave a question empty to skip it.",
    askSkipped: "Skipped",
    askDecline: "Decline",
    askSend: "Send answer",
    askFailed: "Your answer wasn't sent. Try again.",
    askLarge: (option: string) => `Show ${option} large`,
    askPicture: (option: string, at: number, of: number) => `${option} · ${at} of ${of}`,
    askChoose: "Choose this one",
    askChanged: (name: string) => `“${name}” was changed after the agent asked.`,
    askNoCheck: "Pictures and files show only over https or on this computer.",
    askNoFile: (name: string) => `“${name}” can't be shown.`,
    askOpenFile: (name: string) => `Open ${name}`,
  },
});
