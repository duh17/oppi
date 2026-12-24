// The texts people read.
import type { Run } from "./contract.ts";
import { schedulePlugin } from "./plugin.ts";

const count = (n: number, one: string, many: string) => `${n} ${n === 1 ? one : many}`;

export const messages = schedulePlugin.messages({
  en: {
    schedule: "Schedule",
    schedules: "Schedules",
    subtitle: "Prompts that run by themselves, each time in a new session",
    tickRead: "See",
    tickEdit: "Edit",
    gone: "This schedule is gone.",
    past: "That time is past.",
    runArchived: "This schedule is archived. Restore it to run it.",
    movedShort: "Paused: moved here",
    pausedMoved: "Paused: it was moved here from another project. Resume it to let it run here.",
    movedAway: "This schedule was moved to another project. Open it to see which one, and resume it there.",
    movedTo: (project: string) => `This schedule was moved to another project: ${project}. Resume it once more to let it run there.`,
    fromOppiShort: "Paused: from Oppi",
    fromOppi: "It came from Oppi. Turn it off there, then run from-oppi.ts switch.",
    fromOppiTwice: "It was brought over from Oppi before.",
    wrongTimes: (why: string) => why,
    mayNotStart: "You may not start sessions in this project.",
    mayNotRestore: "You may not restore sessions in this project.",
    chatGone: "This session is gone.",
    notWaiting: "This proposal is decided already.",
    changedMeanwhile: "Somebody changed this schedule meanwhile. Open it again to see the new version.",
    noRight: (name: string) => `${name} may no longer start sessions here. Open the schedule and save it to let it act for you.`,

    everyDay: "Every day",
    weekdays: "Weekdays",
    weekends: "Weekends",
    everyDayOn: (days: string) => days,
    atTimes: (days: string, times: string) => `${days} at ${times}`,
    // "Every hour", not "Every 1 hour".
    everySpan: (span: string) => `Every ${span.replace(/^1 /, "")}`,
    onceAt: (moment: string) => `Once: ${moment}`,
    inZone: (words: string, zone: string) => `${words}, ${zone}`,
    zoneOf: (place: string) => `${place} time`,
    otherZone: "another zone's time",
    yourTime: "this Pi's time",

    loading: "Loading…",
    new: "New schedule",
    actionsFor: (name: string) => `Actions for ${name}`,
    open: "Open",
    needName: "Give it a name.",
    needPrompt: "Say what it should do.",
    needProject: "Choose a project.",
    needDays: "Choose at least one day and one time.",
    needDate: "Choose a date and a time.",
    needCron: "Write a cron expression.",
    never: "Nothing planned",
    neverRan: "Not yet",
    none: "No schedules yet",
    noneMore: "A schedule sends a prompt at the times you choose. Each run is a new session in its project.",
    name: "Name",
    project: "Project",
    when: "When",
    nextRun: "Next run",
    lastRun: "Last run",
    prompt: "Prompt",
    promptHint: "What should it do each time?",
    model: "Model",
    modelOfPlace: "With none chosen, runs use the project's default model.",
    timeZone: "Time zone",
    repeats: "Repeats",
    onDays: "On days of the week",
    every: "Every so often",
    once: "Once",
    cron: "Cron expression",
    days: "Days",
    times: "Times",
    addTime: "Add time",
    removeTime: (time: string) => `Remove ${time}`,
    date: "Date",
    late: "If this Pi was off or asleep",
    lateHint: "How late the newest missed run may still start",
    notAtAll: "Not at all",
    lateNever: "Skip missed runs",
    lateUpTo: (hours: number) => (hours < 24 ? `Start up to ${count(hours, "hour", "hours")} late` : `Start up to ${count(hours / 24, "day", "days")} late`),
    limit: "Stop a run after",
    more: "More options",
    save: "Save",
    create: "Create schedule",
    cancel: "Cancel",
    edit: "Edit",
    editTitle: "Edit schedule",
    runNow: "Run now",
    pause: "Pause",
    resume: "Resume",
    archive: "Archive",
    restore: "Restore",
    paused: "Paused",
    archived: "Archived",
    archivedCount: (n: number) => `Archived (${n})`,
    history: "History",
    noRuns: "No runs yet",
    all: "All schedules",
    openSession: "Open session",
    byHand: "Started by hand",
    starting: "Starting",
    working: "Working",
    waiting: "Waiting for you",
    done: "Done",
    quiet: "Nothing to report",
    failed: "Failed",
    skipped: "Skipped",
    reasonLate: "This Pi was off or asleep for too long",
    reasonBusy: "The run before was still working",
    reasonTimes: (why: string, times: number) => `${why} (${times} times)`,
    reasonAsking: "The run before waits for your answer",
    reasonLimit: "It worked longer than its time limit and was stopped",
    reasonStopped: "Somebody stopped it",
    reasonGone: "Its session was archived or removed before it ended",
    reasonMoved: "It was moved to another project. Resume it to let it run there",
    reasonFailed: "It failed",
  },
});

export type Texts = ReturnType<typeof messages.in>;

/** Why a run failed or was skipped, in plain words, the same on every screen; "" when nothing went wrong. */
export function whyOf(t: Texts, { reason, said, count }: Pick<Run, "reason" | "said" | "count">): string {
  const often = (why: string) => (count === 1 ? why : t("reasonTimes", why, count));
  switch (reason) {
    case "none": return "";
    case "late": return t("reasonLate");
    case "busy": return often(t("reasonBusy"));
    case "asking": return often(t("reasonAsking"));
    case "limit": return t("reasonLimit");
    case "stopped": return t("reasonStopped");
    case "gone": return t("reasonGone");
    case "moved": return t("reasonMoved");
    case "rights": return t("noRight", said);
    case "failed": return said || t("reasonFailed");
  }
}
