// Asks people about schedules through Roam's own question, which the desktop and the phone can both answer, and does what
// they say as the person who said it. All it knows is in the store: after a stop it goes on from there, and a question
// raised again under its key is the same question.

import { createHash } from "node:crypto";
import {
  type Ctx, contribute, type FacetHost, isChordError, NO_TIME, type PersonId, type PiRoamPrincipal, plugin, Question, reportError, type RequestOutcome, sessionOf, sleep, type ThingId, until,
  withTicks, Workspace, type WorkspaceId,
} from "@earendil-works/pi-roam/v1";
import type { ModelChoice } from "@earendil-works/pi-roam/v1/harness";
import { People, raiseAsServer, RequestOutcomeOf, ServerRuntime, Things } from "@earendil-works/pi-roam/v1/server";
import { SessionControl, SessionWorkspace } from "@earendil-works/pi-roam/v1/sessions";
import { agentsOf } from "./agents.ts";
import { type Alarm, type KeptProposal, type Ours, type Parts, WEEK_MS } from "./asks-store.ts";
import { Book } from "./book.ts";
import { Clock } from "./clock.ts";
import { modelsToCheck } from "./consent.ts";
import { type ProposalId, type RunId, ScheduleKind } from "./contract.ts";
import { decidersOf, mayDecide } from "./deciders.ts";
import { messages, whyOf } from "./messages.ts";
import { schedulePlugin } from "./plugin.ts";
import { failureWords, type Now, oneLine, plainText, proposalParts, QUESTION_MAX, timeOf } from "./proposal-text.ts";
import { Refusal, wordsOf } from "./refusals.ts";
import { FAILURES } from "./runner.ts";
import { NoRight, sessionsOf } from "./session.ts";
import { manualRun, OPEN, type ScheduleId, Store } from "./store.ts";

/** Before what failed is tried again. */
const AGAIN_MS = 15_000;
const BY = { kind: "plugin", plugin: schedulePlugin.name } as const;
/** Three choices, so that the phone opens the whole question before it can be answered: with two it shows the first lines. */
export const YES = { fresh: "Yes, run it", change: "Yes, change it" } as const;
export const NO = "No";
export const NEVER = "No, and nothing more from this session";
export const AGAIN = "Run again";
export const LEAVE = "Leave it";

type Asked = { readonly key: string; readonly workspace: WorkspaceId; readonly to: readonly PersonId[]; readonly text: string; readonly why: string; readonly choices: string[]; readonly lasts?: number; readonly about?: Pick<Ours, "about" | "run">; readonly parts?: Parts | null; readonly chat?: string };
/** How a question ended; "nobody": there was nobody to ask, "gone": its place went. */
type End = RequestOutcome | "nobody" | "gone";

/**
 * Who asks, for the Inbox of the Oppi app, by the Oppi plugin's registry of that name: Roam tells a reader only that a
 * plugin asks. Where that plugin isn't installed, or doesn't have it yet, Roam ignores this.
 */
type AskerOf = {
  readonly title: string;
  readonly symbol: string;
  readonly asked: (request: string) => { readonly state?: "failed"; readonly main?: string; readonly mainSymbol?: string; readonly parts?: Parts; readonly chat?: string } | boolean;
  readonly starts: (request: string, answer: string, ctx: Ctx) => Promise<{ readonly place: string; readonly model: { readonly provider: string; readonly model: string } } | undefined>;
};
const PhoneAskers = plugin("oppi.mobile").registry<AskerOf, unknown>("askers", { version: 1 });
/**
 * How soon after `starts` an answer came by the phone that asked it: the phone's check takes 3 seconds at most. A later
 * one was given elsewhere, after a Not Now, and is nobody's yes to what the phone was told: it goes by the model of then.
 */
const CHECKED_MS = 10_000;

const Asker = schedulePlugin.local("asker", { version: 1, params: {}, members: {} });

export function serveAsker(host: FacetHost<PiRoamPrincipal>): void {
  host.serve(Asker, (_params, self) => {
    const runtime = self.registry(ServerRuntime);
    const clock = self.registry(Clock);
    const book = self.registry(Book);
    const store = self.get(Store, {});
    const things = self.get(Things, {});
    const people = self.get(People, {});
    const sessions = sessionsOf({ host: () => runtime.value.host, things, people });
    const roam = { sessions, things };
    const agents = agentsOf({ host: () => runtime.value.host, sessions });
    const nameOf = async (person: PersonId, ctx: Ctx) => (await people.named({ person }, ctx))?.name ?? "Somebody";

    /** The requests we raised, as the store has them: `asked` answers from here. */
    const ours = new Map<string, Ours & { readonly parts?: Parts; readonly chat?: string }>();
    const raise = async ({ key, workspace, to, text, why, choices, lasts, about = { about: "other", run: "" }, parts, chat }: Asked, ctx: Ctx) => {
      const raised = await raiseAsServer(things, Question, { workspace, input: { question: text, choices }, why, by: BY, key, to: [...to], ...(lasts ? { lasts } : {}) }, ctx);
      const one = { request: raised.request, ...about };
      // At once: a phone that has its Inbox open reads the new request now.
      ours.set(one.request, { ...one, ...(parts ? { parts } : {}), ...(chat ? { chat } : {}) });
      await store.raised(one, ctx);
      return raised;
    };
    /** Asks, once for each key, and waits for the end of it. */
    const ask = async (asked: Asked, ctx: Ctx): Promise<End> => {
      const raised = await raise(asked, ctx).catch(async (error: unknown) => {
        if (!isChordError(error, "invalid")) throw error;
        if ((await sessions.facts(asked.workspace, ctx)) === undefined) return "gone" as const;
        if (asked.to.length === 0) return "nobody" as const;
        throw error;
      });
      if (typeof raised === "string") return raised;
      if (raised.status !== "open") return raised.status;
      return sessions.root(async (own) => {
        const end = await until((await own.get(RequestOutcomeOf, { request: raised.request })).outcome, ({ kind }) => kind !== "open", own);
        return end.kind === "gone" || end.kind === "open" ? "gone" : end;
      }, ctx);
    };
    /** Tells a person in their Inbox that what they said yes to was not done. */
    const notice = async (key: string, person: PersonId, workspace: WorkspaceId, text: string, ctx: Ctx) => {
      await raise({ key, workspace, to: [person], text, why: "From Schedules", choices: ["OK", "Close"] }, ctx).catch((error: unknown) => {
        // They may have no role there any more.
        if (!isChordError(error, "invalid")) throw error;
      });
    };

    /** Asks anew about the schedule as it is now. */
    const askAnew = async ({ proposal, session, place, schedule, proposed }: KeptProposal, again: string, ctx: Ctx) => {
      const no = (words: string) => store.settle({ proposal, answer: "undone", words }, ctx);
      let was: Now | undefined;
      if (schedule !== "") {
        const kept = await store.one({ schedule: schedule as ScheduleId }, ctx);
        const at = book.value?.[schedule];
        if (kept === null || at === undefined) return no("Not done: the schedule is gone.");
        if (kept.definition.status === "archived") return no("Not done: the schedule was archived meanwhile.");
        if (at.workspace !== place) return no("Not done: the schedule was moved to another project meanwhile.");
        was = { name: (await things.nameOf({ thing: schedule as ThingId }, ctx)) ?? at.name, definition: kept.definition };
      }
      const parts = proposalParts({
        session: (await sessions.facts(session, ctx)) ? await sessions.nameOf(session, ctx) : undefined, project: await sessions.nameOf(place, ctx), proposed, was, again, now: clock.value(),
      });
      const text = plainText(parts);
      if (text.length > QUESTION_MAX) return no(`Not done. ${again} It no longer fits one question.`);
      await store.askAnew({ proposal, text, parts, version: was?.definition.version ?? 0, named: was?.name ?? "", status: was?.definition.status ?? "" }, ctx);
    };

    /** Does what `person` said yes to, as them; each step may be repeated after a stop. */
    const accept = async (asked: KeptProposal, person: PersonId, ctx: Ctx) => {
      const { proposal, place, schedule, fresh, proposed, named } = asked;
      const label = oneLine(proposed.name ?? named);
      const { trigger, agent } = proposed;
      const undone = async (words: string) => {
        await notice(`${proposal}:late`, person, place, `A schedule was not ${fresh ? "set up" : "changed"}: ${words}\nSchedule: ${label}`, ctx);
        return store.settle({ proposal, answer: "undone", words: `Not done: ${words}` }, ctx);
      };
      if (trigger?.type === "at" && trigger.at <= clock.value()) return undone(`its time, ${timeOf(trigger.at, trigger, clock.value())}, had passed when the yes came.`);
      // One who may start nothing there any more is told so below.
      if (agent && (await sessions.mayMake(person, place, SessionWorkspace.name, ctx))) {
        await agents.there(ctx);
        const { now, cant } = await agents.stands(agent, person, place, ctx);
        if (cant !== "") return undone(now === undefined ? cant : messages.in(undefined)("agentSince", now.name, now.provider.name, agent.provider.name));
      }
      try {
        if (fresh) {
          await sessions.as(person, async (own) => {
            const at = await own.get(Workspace, { workspace: place });
            if (!at.makes?.value.includes(ScheduleKind.name)) throw new NoRight();
            await at.makeThing!({ kind: ScheduleKind.name, name: proposed.name!, input: { proposal } }, own);
          }, ctx);
          return;
        }
        const thing = schedule as ScheduleId;
        const changed = "The schedule was changed after you were asked, so your yes was not used. This is the proposal beside what it is now.";
        if (book.value?.[thing]?.workspace !== place) return askAnew(asked, changed, ctx);
        const done = await sessions.as(person, async (own) => {
          const edit = withTicks(await own.get(ScheduleKind.contract, { workspace: place, thing }), "edit");
          if (edit === undefined) throw new NoRight();
          return edit.accept({ proposal }, own);
        }, ctx);
        if (done === "changed") await askAnew(asked, changed, ctx);
      } catch (error) {
        if (!(error instanceof NoRight || isChordError(error, "forbidden"))) throw error;
        await askAnew(asked, "The yes was not used: whoever gave it may not decide about schedules here any more.", ctx);
      }
    };

    /** What is left once a yes is written into the schedule. */
    const finish = async ({ proposal, schedule, fresh, proposed, named }: KeptProposal, ctx: Ctx) => {
      const thing = schedule as ScheduleId;
      const kept = await store.one({ schedule: thing }, ctx);
      const now = await things.nameOf({ thing }, ctx);
      if (now === null || kept === null) {
        // Its make was cut off, and Roam clears up after it: then the yes is open again. Or somebody removed a changed one.
        if (fresh) await sleep(500, ctx);
        else await store.settle({ proposal, answer: "yes", words: "Done, and the schedule was removed since." }, ctx);
        return;
      }
      let words = `${await nameOf(kept.person, ctx)} said yes. ${fresh ? "It is set up" : "It is changed"} (schedule ${thing}).`;
      if (!fresh && proposed.name !== undefined && now === named)
        await sessions.as(kept.person, async (own) => {
          const rename = withTicks(await own.get(Workspace, { workspace: kept.place }), "rename");
          if (rename === undefined) throw new NoRight();
          await rename.renameThing({ thing, name: proposed.name! }, own);
        }, ctx).catch((error: unknown) => {
          if (!(error instanceof NoRight || isChordError(error, "forbidden"))) throw error;
          words += " Its name stays: they may not rename things there.";
        });
      await store.settle({ proposal, answer: "yes", words }, ctx);
    };

    const tell = async ({ proposal, session, proposed, named, answer, words }: KeptProposal, ctx: Ctx) => {
      if ((await sessions.facts(session, ctx)) === undefined) return;
      const text = `Your proposal for the schedule “${oneLine(proposed.name ?? named)}”: ${answer === "yes" ? "yes" : "no"}. ${words}`;
      await sessions.root(async (own) => {
        const control = await own.get(SessionControl, { session: sessionOf(session) });
        await control.send({ text, author: { kind: "plugin", plugin: schedulePlugin.name, name: "Schedules" }, requestId: `proposal:${proposal}`, whenBusy: "followUp" }, own);
      }, ctx);
    };

    /** Takes a proposal from wherever it stands to its agent's knowing the answer. */
    const decide = async (proposal: ProposalId, ctx: Ctx) => {
      for (;;) {
        const asked = await store.proposal({ proposal }, ctx);
        if (asked === null || asked.state === "told") return;
        if (asked.state === "settled") {
          await tell(asked, ctx);
          await store.told({ proposal }, ctx);
        } else if (asked.state === "taken") await finish(asked, ctx);
        else await askPerson(asked, ctx);
      }
    };
    const askPerson = async (asked: KeptProposal, ctx: Ctx) => {
      const { proposal, session, place, schedule, fresh, proposed, text, round } = asked;
      const yes = YES[fresh ? "fresh" : "change"];
      const once = proposed.trigger?.type === "at" ? proposed.trigger.at - clock.value() : WEEK_MS;
      const end = await ask({
        key: `${proposal}:${round}`, workspace: place, to: await decidersOf(roam, place, fresh ? undefined : (schedule as ThingId), ctx), text, parts: await store.partsOf({ proposal }, ctx), why: "From Schedules",
        choices: [yes, NO, NEVER], chat: session, lasts: Math.max(1, Math.min(WEEK_MS, once)),
      }, ctx);
      const no = (words: string, answer: "no" | "never" | "undone" = "no") => store.settle({ proposal, answer, words }, ctx);
      if (end === "nobody") return no("Nobody there may decide about schedules.", "undone");
      if (end === "gone" || end.kind === "closed") return no("Its project was archived or removed before anybody answered.", "undone");
      if (end.kind === "expired") return no(once < WEEK_MS ? "Nobody answered before its time." : "Nobody answered in a week.", "undone");
      if (end.kind === "declined") return no(`${end.name ?? "Somebody"} said no${end.why ? `: ${end.why}` : "."}`);
      const by = end.answers[0];
      const said = (end.result as { text: string }).text;
      if (said === NEVER) return no(`${by?.name ?? "Somebody"} said no, and wants no more proposals from this session.`, "never");
      if (said !== yes) return no(`${by?.name ?? "Somebody"} said no.`);
      if (by === undefined) return askAnew(asked, "Whoever said yes is no longer on this Pi.", ctx);
      await accept(asked, by.person, ctx);
    };

    /**
     * The question about a run that went wrong, the same each time for the same run. Roam has no way for a plugin to take
     * a question back: only the one asked could, and then its history says that they declined. So it lasts until the
     * schedule's next time, whose run says how things are then, and Roam's history says that it expired.
     */
    const alarmed = async ({ run, schedule, place }: Alarm, person: PersonId, ctx: Ctx): Promise<Asked> => {
      const found = await store.run({ run }, ctx);
      const kept = await store.one({ schedule: schedule as ScheduleId }, ctx);
      const name = (await things.nameOf({ thing: schedule }, ctx)) ?? "A schedule";
      // What a start was refused with may hold others' words; "It failed" says no more than the question does.
      const theirs = found?.run.reason === "failed" && !Object.values(FAILURES).includes(found.run.said);
      const { question: text, why } = failureWords({
        skipped: found?.run.state === "skipped",
        reason: found && !theirs ? whyOf(messages.in(undefined), found.run) : "",
        theirs: theirs ? found.run.said : "",
        name,
        due: found && kept ? `${found.run.kind === "due" ? "Was due" : "Started by hand"} ${timeOf(found.run.at, kept.definition.trigger, clock.value())}` : "",
      });
      return {
        key: `failed:${run}`, workspace: place, to: [person], text, why, choices: [AGAIN, LEAVE], about: { about: found?.run.state === "skipped" ? "skipped" : "failed", run },
        lasts: kept && kept.definition.next !== NO_TIME ? Math.max(1, Math.min(WEEK_MS, kept.definition.next - clock.value())) : WEEK_MS,
      };
    };
    /** Asks about a run that went wrong, and starts another when they say so. */
    const alarm = async (row: Alarm, ctx: Ctx) => {
      const { run, schedule, place } = row;
      let person = row.person as PersonId;
      if (row.person === "") {
        const kept = await store.one({ schedule: schedule as ScheduleId }, ctx);
        const decided = kept && (await mayDecide(roam, kept.person, place, schedule, ctx)) ? kept.person : undefined;
        const asked = decided ?? (kept ? (await decidersOf(roam, place, schedule, ctx))[0] : undefined);
        if (asked === undefined) return void (await store.alarmOver({ run }, ctx));
        person = asked;
        await store.alarmAsks({ run, person }, ctx);
      }
      const end = await ask(await alarmed(row, person, ctx), ctx);
      if (typeof end === "object" && end.kind === "resolved" && (end.result as { text: string }).text === AGAIN && end.answers[0]) await runAgain(row, end.answers[0].person, await allowedBy(end, ctx), ctx);
      await store.alarmOver({ run }, ctx);
    };
    /** The model that was checked for the answer `end` before the phone gave it; undefined for one given elsewhere. */
    const allowedBy = async ({ request, at }: RequestOutcome, ctx: Ctx): Promise<ModelChoice | undefined> => {
      const checked = await store.checked({ request }, ctx);
      return checked !== null && at - checked.at < CHECKED_MS ? checked.model : undefined;
    };
    /** The same for the same question, and for no other: however often this is tried, it is one run. */
    const againOf = (run: RunId) => `again:${createHash("sha256").update(run).digest("base64url")}`;
    /** Whether another run has ended since `run`, which stands for how things are now. */
    const overtaken = async ({ run, schedule }: Alarm, ctx: Ctx) => {
      const newest = (await store.newest({ schedule: schedule as ScheduleId, limit: 200 }, ctx)).find(({ state, reason }) => state !== "skipped" || reason === "late");
      return newest !== undefined && !OPEN.includes(newest.state) && newest.run !== run && newest.run !== manualRun(schedule as ScheduleId, againOf(run));
    };
    /** `model`: what the person allowed for it; undefined: whatever it uses by then. */
    const runAgain = async (row: Alarm, person: PersonId, model: ModelChoice | undefined, ctx: Ctx) => {
      const { run, schedule, place } = row;
      // It may have been renamed since, for others to see than the one who answered.
      const mayKnow = await mayDecide(roam, person, place, schedule, ctx);
      const not = async (words: string) => {
        const name = mayKnow ? await things.nameOf({ thing: schedule }, ctx) : null;
        return notice(`failed:${run}:not`, person, place, `A schedule was not run again: ${words}${name === null ? "" : `\nSchedule: ${oneLine(name)}`}`, ctx);
      };
      const home = book.value?.[schedule]?.workspace;
      if (home === undefined) return not("it is gone.");
      if (await overtaken(row, ctx)) return not("another run has ended since.");
      const request = againOf(run);
      if (model) await store.keepTo({ run: manualRun(schedule as ScheduleId, request), model }, ctx);
      try {
        await sessions.as(person, async (own) => {
          const edit = withTicks(await own.get(ScheduleKind.contract, { workspace: home, thing: schedule as ScheduleId }), "edit");
          if (edit === undefined) throw new NoRight();
          await edit.runNow({ request }, own);
        }, ctx);
      } catch (error) {
        if (error instanceof NoRight || isChordError(error, "forbidden")) return not("you may not run it any more.");
        if (!isChordError(error, "invalid")) throw error;
        await not(wordsOf(error) ?? "it can't run now.");
      }
    };

    const modelToCheck = modelsToCheck({ host: () => runtime.value.host, sessions, people });
    self.contribute(PhoneAskers, {
      title: "Schedules",
      symbol: "calendar",
      asked: (request) => {
        const { about, parts, chat } = ours.get(request) ?? {};
        // One that was skipped didn't fail. A yes to a proposal is consent: no choice of it leads.
        return about === "failed" || about === "skipped" ? { ...(about === "failed" ? { state: about } : {}), main: AGAIN, mainSymbol: "arrow.clockwise" } : parts || chat ? { ...(parts ? { parts } : {}), ...(chat ? { chat } : {}) } : about !== undefined;
      },
      starts: async (request, answer, ctx) => {
        const about = ours.get(request);
        if (about === undefined || about.run === "" || answer !== AGAIN) return undefined;
        try {
          const row = (await store.alarms({}, ctx)).find(({ run }) => run === about.run);
          const kept = row && (await store.one({ schedule: row.schedule as ScheduleId }, ctx));
          // Then nothing starts, and `runAgain` says why.
          if (!kept || (await overtaken(row, ctx))) return undefined;
          // It runs there or, moved since, nowhere.
          const model = await modelToCheck(kept, kept.place, ctx);
          await store.checks({ request: about.request, model }, ctx);
          return { place: kept.place, model: { provider: model.provider, model: model.model } };
        } catch (error) {
          const words = wordsOf(error);
          if (words === undefined && !ctx.abortSignal?.aborted) reportError("schedule: what Run again would use", error, ctx);
          throw new Refusal(words ?? "Something went wrong in Pi Roam. Nothing was started. Try again.");
        }
      },
    });
    // Read before the plugin counts as started, so before a phone can ask.
    self.open(async (ctx) => {
      for (const each of await store.ours({}, ctx as Ctx)) ours.set(each.request, each);
      const noted = new Set([...ours.values()].map(({ run }) => run));
      // Asked by a version that noted none: raised again it is the same question. What fails is tried again, and told, below.
      for (const row of await store.alarms({}, ctx as Ctx))
        if (row.person !== "" && !noted.has(row.run)) await alarmed(row, row.person as PersonId, ctx as Ctx).then((asked) => raise(asked, ctx as Ctx)).catch(() => {});
      return ours;
    }, () => {});

    let wake: (() => void) | undefined;
    let looked = false;
    const look = () => {
      looked = true;
      wake?.();
    };
    self.on(book, look);
    self.onLive(async (ctx) => {
      const busy = new Set<string>();
      const handle = (key: string, work: () => Promise<unknown>) => {
        if (busy.has(key)) return;
        busy.add(key);
        void work()
          .catch(async (error: unknown) => {
            if (ctx.abortSignal?.aborted) return;
            reportError("schedule: asking a person", error, ctx);
            await sleep(AGAIN_MS, ctx).catch(() => {});
          })
          .finally(() => {
            busy.delete(key);
            look();
          });
      };
      const watch = await store.asks.watch(ctx);
      watch.start(async () => look());
      try {
        while (!ctx.abortSignal?.aborted) {
          looked = false;
          if (book.value !== undefined) {
            for (const proposal of await store.untold({}, ctx)) handle(proposal, () => decide(proposal, ctx));
            for (const row of await store.alarms({}, ctx)) handle(row.run, () => alarm(row, ctx));
          }
          if (looked) continue;
          const woken = new Promise<void>((resolve) => (wake = resolve));
          await Promise.race([woken, sleep(AGAIN_MS, ctx)]);
          wake = undefined;
        }
      } finally {
        await watch.stop();
      }
    });
    return {};
  });
  contribute(host, schedulePlugin.id("asks"), (own) => void own.get(Asker, {}));
}
