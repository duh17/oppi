// What a session's agents can do about schedules: read those they see, and propose. Deciding is a person's.

import { agentTool, defineFacet, obj, opt, str, ThingId, Workspace } from "@earendil-works/pi-roam/v1";
import { chord } from "@earendil-works/pi-roam/v1/worker";
import { answered, defineTool, getThingWith, thingTools } from "@earendil-works/pi-roam/v1/worker/harness";
import { Proposal, ProposalAnswer, Proposals, ScheduleKind, Status, Trigger } from "./contract.ts";
import type { ScheduleId } from "./store.ts";

const SCHEDULE_FROM = `\`schedule\` from ${agentTool(Workspace.name, "things")}({ kind: "oppi__schedule__schedule" })`;

export default defineFacet((_host, self) => {
  thingTools(self, ScheduleKind, {
    description: "Schedules: prompts that run by themselves, each time in a new session. You may read and propose; a person decides.",
    tools: () => [
      defineTool({
        name: "read",
        description: `Reads a schedule (${SCHEDULE_FROM}): its name, when it runs, what its runs are told, and the saved agent they start as.`,
        parameters: obj({ schedule: ThingId }),
        structuredOutputSchema: obj({ name: str(), status: Status, trigger: Trigger, prompt: str(), agent: opt(str()), next: opt(str()) }),
        replay: "safe",
        execute: async ({ schedule }, _api, context) =>
          answered(await chord(async (ctx) => {
            const held = await getThingWith(ScheduleKind, schedule as ScheduleId, "read", ctx);
            const { status, trigger, prompt, agent, next } = held.definition.value;
            return { name: held.name.value, status, trigger, prompt, ...(agent ? { agent: agent.name } : {}), ...(next > 0 ? { next: new Date(next).toISOString() } : {}) };
          }, context)),
      }),
      defineTool({
        name: "propose",
        description:
          `Proposes a new schedule (name, trigger and prompt), or another name, trigger, prompt or saved agent for one there is (${SCHEDULE_FROM}). ` +
          "Nothing happens until a person has read all of it and said yes. Answers `waiting` at once, and you are told here what they decided; " +
          "the same proposal again tells how it stands.",
        parameters: Proposal,
        structuredOutputSchema: ProposalAnswer,
        execute: async (proposal, _api, context) =>
          answered(await chord(async (ctx) => {
            const { principal } = ctx;
            if (principal?.kind !== "worker") throw new Error("schedule: a session's worker only");
            return (await ctx.get(Proposals, { session: principal.session })).propose(proposal, ctx);
          }, context)),
      }),
    ],
  });
});
