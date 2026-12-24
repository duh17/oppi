import { oppiMobile } from "../plugin.ts";

/** The plugin's texts on Roam's own page. */
export const messages = oppiMobile.messages({
  en: {
    /** The request when a device wants to pair. */
    pairTitle: "Pair a device",
    /** The tool that asks the person's phone. */
    phoneTitle: "Oppi Phone",
    phoneNote: "Agents ask your own iPhone or iPad, through the Oppi app. What it answers goes to the session's model.",
    phoneHidden: "Disabled here: agents here and below can't ask your phone.",
    phoneAsk: "Ask my phone",
    phoneAskLine: "Your calendars: list them, read events, add an event. Oppi asks you each time, unless you chose Always Allow there. Only in sessions that are yours alone: made Private themselves, when others use this Pi too.",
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
