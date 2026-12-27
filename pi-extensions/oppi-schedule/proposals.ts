// Where an agent's proposal comes in. It is checked, put in the words a person will read, and kept; `asker.ts` asks.

import { createHash, randomUUID } from "node:crypto";
import { allow, callerKeyOf, constant, type Ctx, deny, type FacetHost, forbidden, invalid, type PersonId, type PiRoamPrincipal, type SessionId, Workspace, type WorkspaceId } from "@earendil-works/pi-roam/v1";
import { People, ServerRuntime, Things } from "@earendil-works/pi-roam/v1/server";
import { agentsOf } from "./agents.ts";
import type { KeptProposal, Proposed } from "./asks-store.ts";
import { Book } from "./book.ts";
import { Clock } from "./clock.ts";
import { type Proposal, type ProposalId, Proposals, SHOWN_NAME, type Trigger } from "./contract.ts";
import { tidied } from "./cron.ts";
import { decidersOf } from "./deciders.ts";
import { messages } from "./messages.ts";
import { type Now, plainText, proposalParts, QUESTION_MAX, unseenIn } from "./proposal-text.ts";
import { sessionsOf } from "./session.ts";
import { checked, sameAgent, type ScheduleId, Store } from "./store.ts";
import { namesPlace } from "./words.ts";

/** A new schedule's name as far as it tells one from another: "Frost!" is "frost". */
const plain = (name: string) => name.normalize("NFKC").toLowerCase().replace(/[^\p{L}\p{N}]+/gu, "") || name;
/** A cron expression as a person sees it. */
const plainTimes = (trigger: Trigger): Trigger => (trigger.type === "cron" ? { ...trigger, expression: tidied(trigger.expression) } : trigger);
const refuse = (words: string) => invalid("args", words);
/** As much room as an agent can take in the question: names are cut by letters, and one may be two characters long. */
const WIDE = "🌱".repeat(SHOWN_NAME);
const WIDEST = { agent: { id: "", name: WIDE, provider: { id: "" as never, type: "", name: WIDE } }, agentModel: WIDE };

export function serveProposals(host: FacetHost<PiRoamPrincipal>): void {
  host.serve(Proposals, ({ session }, _principal, _admitted, self) => {
    const runtime = self.registry(ServerRuntime);
    const store = self.get(Store, {});
    const things = self.get(Things, {});
    const book = self.registry(Book);
    const clock = self.registry(Clock);
    const sessions = sessionsOf({ host: () => runtime.value.host, things, people: self.get(People, {}) });
    const saved = agentsOf({ host: () => runtime.value.host, sessions });
    /** The agent of that name, if somebody who decides there may start it there. */
    const agentNamed = async (name: string, deciders: readonly PersonId[], place: WorkspaceId, ctx: Ctx) => {
      for (const person of deciders) {
        const found = (await saved.startable(person, [place], ctx)).find((each) => each.name === name);
        if (found) return found;
      }
      return undefined;
    };
    /** What its agent is told of a proposal as it stands. */
    const answerOf = ({ proposal, answer, words }: KeptProposal) => {
      const holds = answer === "no" || answer === "never" ? " For a week that holds for this schedule, or one of this name here, whatever you propose for it." : "";
      return { proposal, state: answer === "" ? ("waiting" as const) : answer === "yes" ? ("yes" as const) : ("no" as const), words: `${words}${holds}` || "A person is asked. You are told here once they have decided; go on, or end your turn." };
    };
    const infoOf = (workspace: WorkspaceId, ctx: Ctx) => sessions.root(async (own) => (await own.get(Workspace, { workspace })).info.value, ctx);
    const agents = callerKeyOf({ kind: "agent", session });

    /** The schedule as it is; one its agents can't see is refused as one that isn't there. */
    const seen = async (schedule: ScheduleId, ctx: Ctx): Promise<Now & { place: WorkspaceId }> => {
      const [at, kept] = [book.value?.[schedule], await store.one({ schedule }, ctx)];
      const may = async (workspace: WorkspaceId) => (await things.answerOf({ workspace, thing: schedule, callerKey: agents }, ctx))?.ticks.includes("read") === true;
      if (at === undefined || kept === null || !((await may(session)) || (await may(at.workspace)))) throw forbidden(`There is no schedule ${schedule} you can see.`);
      if (kept.definition.status === "archived") throw refuse("That schedule is archived.");
      if (kept.definition.waitsForOppi) throw refuse(messages.in(undefined)("fromOppi"));
      return { place: at.workspace, name: (await things.nameOf({ thing: schedule }, ctx)) ?? at.name, definition: kept.definition };
    };
    return {
      propose: async ({ schedule, workspace, name, trigger: given, prompt, agent: named }: Proposal, ctx) => {
        const trigger = given && plainTimes(given);
        const own = await infoOf(session, ctx);
        const was = schedule === undefined ? undefined : await seen(schedule as ScheduleId, ctx);
        const place = was?.place ?? workspace ?? own.parent!;
        if (was === undefined && place !== own.parent && !(await things.answerOf({ workspace: place, thing: place, callerKey: agents }, ctx))?.ticks.includes("present")) throw forbidden(`There is no project ${place} you have a role in.`);
        const words = { name: name?.trim(), prompt: prompt?.replaceAll("\r\n", "\n").trim() };
        const plainly: Proposed = {
          ...(words.name === undefined || words.name === was?.name ? {} : { name: words.name }),
          ...(trigger === undefined || JSON.stringify(trigger) === JSON.stringify(was && plainTimes(was.definition.trigger)) ? {} : { trigger }),
          ...(words.prompt === undefined || words.prompt === was?.definition.prompt ? {} : { prompt: words.prompt }),
        };
        if (was === undefined && !(plainly.name && plainly.trigger && plainly.prompt)) throw refuse("A new schedule needs a name, a trigger and a prompt.");
        const NOTHING = "That changes nothing.";
        if (named === undefined && Object.keys(plainly).length === 0) throw refuse(NOTHING);
        for (const [what, text] of [["name", plainly.name], ["prompt", plainly.prompt ?? was?.definition.prompt]] as const) {
          if (text === undefined) continue;
          const unseen = text === "" ? "nothing" : what === "name" && /[\n\t]/.test(text) ? "a line break" : unseenIn(text);
          if (unseen !== undefined) throw refuse(`The ${what} has ${unseen}. A person has to see all of it.`);
        }
        const now = clock.value();
        if (plainly.trigger !== undefined) {
          checked(plainly.trigger, now);
          if (!namesPlace(plainly.trigger.timeZone)) throw refuse(`A person can't tell what time it is in ${plainly.trigger.timeZone}. Use a place's zone, such as Europe/Berlin, or UTC.`);
        }
        const project = await sessions.nameOf(place, ctx);
        const partsOf = (proposed: Proposed) => proposalParts({ session: own.name, project, proposed, was, now });
        const { length } = plainText(partsOf(named === undefined ? plainly : { ...plainly, ...WIDEST }));
        if (length > QUESTION_MAX) throw refuse(`A person has to see all of it in one question, and it is ${length - QUESTION_MAX} characters too long${was && plainly.prompt ? ", with the words it has now beside it" : ""}. Make the prompt shorter.`);
        const deciders = await decidersOf({ sessions, things }, place, schedule, ctx);
        if (deciders.length === 0) throw refuse("Nobody there may decide about schedules and start sessions: a run needs both.");
        const subject = JSON.stringify([place, schedule ?? plain(name!)]);
        // Last, and refused as any other would be: who tries out names learns of one that is there only where a person is asked.
        const agent = named === undefined ? undefined : await agentNamed(named.trim(), deciders, place, ctx);
        if (named !== undefined && agent === undefined) {
          const stands = await store.standing({ subject, session: session as SessionId, place }, ctx);
          if (stands !== null) return answerOf(stands);
          throw refuse(`There is no saved agent “${named.trim()}” that whoever decides there may start in that project.`);
        }
        const proposed: Proposed = agent === undefined || sameAgent(agent, was?.definition.agent ?? undefined) ? plainly : { ...plainly, agent: { id: agent.id, name: agent.name, provider: agent.provider }, agentModel: agent.model };
        if (Object.keys(proposed).length === 0) throw refuse(NOTHING);
        const parts = partsOf(proposed);
        const shown = { text: plainText(parts), version: was?.definition.version ?? 0, named: was?.name ?? "", status: was?.definition.status ?? "" };
        const same = createHash("sha256").update(JSON.stringify([place, schedule ?? "", proposed.name, proposed.trigger, proposed.prompt, shown.version, shown.named, ...(proposed.agent ? [proposed.agent.id, proposed.agent.provider.id, proposed.agentModel] : [])])).digest("base64url");
        const kept = await store.propose({ proposal: randomUUID() as ProposalId, same, subject, session: session as SessionId, place, schedule: schedule ?? "", proposed, ...shown, parts }, ctx);
        return answerOf(kept);
      },
    };
  }, {
    // Roam says which session a worker is of; what the worker says of itself counts for nothing.
    admit: ({ session }, principal) => constant(principal.kind === "worker" && principal.session === session ? allow({}) : deny("schedule: only a session's own agents propose")),
  });
}
