// The plugin on Roam's server: the kinds, the store, and the runner.

import { createHash, randomUUID } from "node:crypto";
import { type Caller, type Ctx, defineFacet, forbidden, invalid, type PersonId } from "@earendil-works/pi-roam/v1";
import { callerOf, People, ServerRuntime, thingInterface, Things, thingServer } from "@earendil-works/pi-roam/v1/server";
import { SessionWorkspace } from "@earendil-works/pi-roam/v1/sessions";
import { Agents, agentsOf, serveAgents } from "./agents.ts";
import { serveAsker } from "./asker.ts";
import { Book, serveBook } from "./book.ts";
import { pageCalendar } from "./calendar.ts";
import { Clock, composeClock } from "./clock.ts";
import { Part, ScheduleKind, SchedulesKind } from "./contract.ts";
import { entriesFor, seenBy } from "./entries.ts";
import { messages } from "./messages.ts";
import { servePhone } from "./phone.ts";
import { serveProposals } from "./proposals.ts";
import { queue } from "./queue.ts";
import { Runner, serveRunner } from "./runner.ts";
import { NoRight, sessionsOf } from "./session.ts";
import { KEPT, manualRun, type ScheduleId, serveStore, Store } from "./store.ts";

/** How many of a schedule's runs its page lists. */
const SHOWN = 100;
/** Everybody's requests for a calendar: one has some 50 ms of work, and one that never comes to an end is given up after so long. */
const calendars = queue(10_000);
/** Another at each start, so that nobody can try out what a revision is made of. */
const SALT = randomUUID();

export default defineFacet((host) => {
  host.serve(Clock, { compose: composeClock });
  serveStore(host);
  serveAgents(host);
  serveBook(host);
  serveRunner(host);
  serveAsker(host);
  serveProposals(host);
  servePhone(host);

  thingInterface(host, Part);
  thingServer(host, ScheduleKind, {
    making: async ({ thing, workspace, input, by }, ctx) => {
      const store = await ctx.get(Store, {});
      const agents = await ctx.get(Agents, {});
      const person = personOf(callerOf(by));
      if (!("proposal" in input)) {
        const { asked = "", oppi = "", ...draft } = input;
        return void (await store.make({ schedule: thing, draft: { ...draft, agent: draft.agent && (await agents.chosen({ agent: draft.agent, person, workspace }, ctx)) }, asked, oppi, person, place: workspace }, ctx));
      }
      const asked = await store.proposal({ proposal: input.proposal }, ctx);
      if (asked?.place !== workspace) throw invalid("args", "schedule: that proposal is for another project", { message: messages.message("notWaiting") });
      const { agent } = asked.proposed;
      if (agent) await agents.chosen({ agent: { id: agent.id, provider: agent.provider }, person, workspace }, ctx);
      if ((await store.take({ proposal: input.proposal, schedule: thing, person, now: null }, ctx)) !== "done") throw invalid("args", "schedule: that time is past", { message: messages.message("past") });
    },
    deleted: async (thing, ctx) => {
      await (await ctx.get(Store, {})).forget({ schedule: thing as ScheduleId }, ctx);
    },
    implement: ({ thing, workspace, caller, self }) => {
      const store = self.get(Store, {});
      const runner = self.get(Runner, {});
      const book = self.registry(Book);
      const runtime = self.registry(ServerRuntime);
      const things = self.get(Things, {});
      const sessions = sessionsOf({ host: () => runtime.value.host, things, people: self.get(People, {}) });
      /** Where it lives: it may be held from a place below. */
      const home = () => book.value?.[thing]?.workspace ?? workspace;
      const agents = agentsOf({ host: () => runtime.value.host, sessions });
      return {
        definition: () => self.derive([self.liveQuery(store.definitions.of, { schedule: thing }, { first: 1 })], ([{ rows }]) => rows[0]!),
        runs: () => self.derive([self.liveQuery(store.runs.of, { schedule: thing }, { first: SHOWN })], ([{ rows }]) => rows),
        change: async ({ version, draft }, ctx) => {
          const person = personOf(caller);
          return store.change({ schedule: thing, version, draft: { ...draft, agent: draft.agent && (await agents.chosen(draft.agent, person, home(), ctx as Ctx)) }, person }, ctx);
        },
        accept: async ({ proposal }, ctx) => {
          const person = personOf(caller);
          const agent = (await store.proposal({ proposal }, ctx))?.proposed.agent;
          if (agent) await agents.chosen(agent, person, home(), ctx as Ctx);
          return store.take({ proposal, schedule: thing, person, now: { name: (await things.nameOf({ thing }, ctx)) ?? "", place: home() } }, ctx);
        },
        agentNow: async (_args, ctx) => {
          const kept = await store.one({ schedule: thing }, ctx);
          const agent = kept?.definition.agent;
          if (!kept || !agent) return null;
          const { now, cant } = await agents.stands(agent, kept.person, home(), ctx as Ctx);
          return { name: now?.name ?? agent.name, model: now?.model ?? "", provider: (now ?? agent).provider.name, cant };
        },
        agents: async (_args, ctx) => agents.offered(personOf(caller), home(), ctx as Ctx),
        setStatus: ({ status, movedTo }, ctx) => {
          const place = home();
          return store.setStatus({ schedule: thing, status, person: personOf(caller), place, toldOfMove: movedTo === place }, ctx);
        },
        offInOppi: (_args, ctx) => {
          personOf(caller);
          return store.offInOppi({ schedule: thing }, ctx);
        },
        runNow: async ({ request }, ctx) => {
          // Its maker is Admin of it for good, also as a Participant of the project, who starts no sessions there.
          if (!(await sessions.mayMake(personOf(caller), home(), SessionWorkspace.name, ctx))) throw forbidden("You may not start sessions in this project.", { message: messages.message("mayNotStart") });
          const run = await store.claimByHand({ schedule: thing, run: manualRun(thing, request) }, ctx);
          await runner.look({}, ctx);
          return run;
        },
        restoreChat: async ({ run }, ctx) => {
          const person = personOf(caller);
          const found = await store.run({ run }, ctx);
          const session = found?.schedule === thing ? found.run.session : null;
          const back = session !== null && (await sessions.restore(person, session, ctx).catch((error: unknown) => {
            throw error instanceof NoRight ? forbidden("You may not restore sessions in this project.", { message: messages.message("mayNotRestore") }) : error;
          }));
          if (!back) throw invalid("args", "schedule: its session is gone", { message: messages.message("chatGone") });
          await store.left({ run, chat: "kept" }, ctx);
          return session;
        },
        chats: async ({ runs }, ctx) => {
          const found = (await store.newest({ schedule: thing, limit: KEPT }, ctx)).flatMap(({ run, session }) => (session !== null && runs.includes(run) ? [{ run, session }] : []));
          const { open, away } = await sessions.chats(personOf(caller), found.map(({ session }) => session), ctx);
          const those = (there: ReadonlySet<string>) => found.filter(({ session }) => there.has(session)).map(({ run }) => run);
          return { open: those(open), away: those(away) };
        },
      };
    },
  });

  thingServer(host, SchedulesKind, {
    implement: ({ caller, self }) => {
      const store = self.get(Store, {});
      const book = self.registry(Book);
      const clock = self.registry(Clock);
      const things = self.get(Things, {});
      const runtime = self.registry(ServerRuntime);
      const agents = agentsOf({ host: () => runtime.value.host, sessions: sessionsOf({ host: () => runtime.value.host, things, people: self.get(People, {}) }) });
      return {
        // It goes to everyone who sees the book, also those who may see none of its schedules: it tells only that something changed.
        revision: () => self.derive([store.revision, book], (now) => createHash("sha256").update(JSON.stringify([SALT, now])).digest("base64url")),
        entries: (_args, ctx) => entriesFor(caller, { store, things, places: book.value }, ctx),
        calendar: (asked, ctx) => calendars(async () => pageCalendar(await seenBy(caller, { store, things, places: book.value }, ctx), asked, clock.value(), store, ctx), ctx),
        agents: async ({ workspace }, ctx) => agents.offered(personOf(caller), workspace, ctx as Ctx),
      };
    },
  });
});

/** The kinds let only people decide; a schedule's runs rest on it, so it is checked here too. */
function personOf(caller: Caller): PersonId {
  if (caller.kind !== "person") throw forbidden("schedule: only a person decides what runs");
  return caller.person;
}
