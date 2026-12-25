// A made-up `oppi` command: it answers `schedule list`, `schedule get`, `workspace list` and `agent get` with --json as
// Oppi's own does, from made-up schedules, and nothing else. Never the real one, which would read somebody's schedules.
//   node test/made-up-oppi.ts <folder>      writes it to a folder, to put first in PATH and try the tool by hand

import { chmodSync, existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";

const timeZone = "America/Los_Angeles";
const DAY = 86_400_000;
const cron = (expression: string) => ({ type: "cron", expression, timeZone });
const session = (workspaceId: string, prompt: string, more: object = {}) => ({ type: "new_session", workspaceId, prompt, ...more });

export const PROJECTS = [
  { id: "wsORCHRD", name: "Orchard", hostMount: "/made-up/orchard" },
  { id: "wsGREENH", name: "Greenhouse", hostMount: "/made-up/greenhouse" },
  { id: "wsSEEDSH", name: "Seed shop", hostMount: "/made-up/seed-shop" },
];

/** Whole, as `schedule get` answers them; `now`: when they are looked at. */
export const schedulesAt = (now: number) => {
  const made = { version: 0, createdAt: now - 30 * DAY - 3 * 3_600_000, updatedAt: now - 30 * DAY };
  return [
    { id: "dailyAAA", name: "Watering", status: "active", trigger: cron("0 6 * * *"), action: session("wsGREENH", "[watering] Say which beds need water today.\nLeave out the ferns."), ...made },
    { id: "twiceAAA", name: "Vents", status: "active", trigger: cron("45 7,19 * * *"), action: session("wsGREENH", "[vents] Do the vents need another time?", { model: "orchard/apple", thinkingLevel: "high" }), ...made },
    { id: "wkdayAAA", name: "Broken links", status: "paused", trigger: cron("30 6 * * 1-5"), action: session("wsSEEDSH", "[links] Check every link.", { model: "nursery/oak-3" }), ...made },
    { id: "weeklyAA", name: "Harvest plan", status: "active", trigger: cron("0 8 * * 1"), action: session("wsORCHRD", "[harvest] Plan this week's picking.", { worktreeId: "wt_harvest", name: "Harvest" }), ...made },
    { id: "onceAAAA", name: "Order seeds", status: "archived", trigger: { type: "at", at: now - 2 * DAY, timeZone }, action: session("wsSEEDSH", "[seeds] Order the seeds."), ...made, archivedAt: now - 2 * DAY },
    { id: "sixhrsAA", name: "Frost warning", status: "active", trigger: { type: "every", intervalMs: 6 * 3_600_000, timeZone }, action: session("wsORCHRD", "[frost] Will it freeze tonight?"), ...made },
    { id: "agentAAA", name: "Pest report", status: "active", trigger: cron("0 17 * * 5"), action: session("wsORCHRD", "[pests] What did the traps catch?", { agentId: "pest-watcher" }), ...made },
    { id: "talkAAAA", name: "Diary", status: "active", trigger: cron("0 21 * * *"), action: { type: "existing_session", workspaceId: "wsORCHRD", sessionId: "11111111-2222-7333-8444-555555555555", prompt: "[diary] Add today." }, ...made },
  ];
};
type OppiSchedule = ReturnType<typeof schedulesAt>[number];

/** Writes the command `oppi` to `folder`. */
export function madeUpOppi(folder: string, now = Date.now()) {
  mkdirSync(folder, { recursive: true });
  const answer = (name: string, data: object) => writeFileSync(join(folder, `${name}.json`), JSON.stringify({ ok: true, data }));
  const schedules = new Map<string, OppiSchedule>();
  const put = (schedule: OppiSchedule) => {
    schedules.set(schedule.id, schedule);
    answer(`schedule get ${schedule.id}`, { schedule });
    const listed = [...schedules.values()].map(({ action, ...rest }) => ({ ...rest, action: { type: action.type, workspaceId: action.workspaceId, promptChars: action.prompt.length } }));
    answer("schedule list", { schedules: listed });
  };
  for (const schedule of schedulesAt(now)) put(schedule);
  answer("workspace list", { workspaces: PROJECTS });
  const command = join(folder, "oppi");
  writeFileSync(
    command,
    `#!/bin/sh
here=$(dirname "$0")
said="$*"
echo "$said" >> "$here/asked"
found="$here/\${said% --json}.json"
if [ -f "$found" ]; then cat "$found"; else echo '{"ok":false,"error":{"message":"Schedule not found","status":404}}'; exit 1; fi
`,
  );
  chmodSync(command, 0o755);
  return {
    folder,
    /** Everything it was asked, in order. */
    asked: () => (existsSync(join(folder, "asked")) ? readFileSync(join(folder, "asked"), "utf8").trim().split("\n") : []),
    /** Has Oppi know a saved agent. */
    agent: (id: string, name: string, model?: string) => answer(`agent get ${id}`, { agent: { id, name, status: "active", version: 1, definition: { name, sessionDefaults: model === undefined ? {} : { model, thinkingLevel: "high" } } } }),
    set: (id: string, change: Partial<OppiSchedule>) => put({ ...schedules.get(id)!, ...change } as OppiSchedule),
  };
}

if (import.meta.main) madeUpOppi(process.argv[2]!);
