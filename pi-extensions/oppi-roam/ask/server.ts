// Agents' questions on Roam's server: the setting that lets them ask, what came of a question for the session that asked
// it, and its files for the people who read it.

import { allow, constant, type Context, type Ctx, deny, type FacetHost, invalid, type PiRoamPrincipal, type SessionId, SessionRequests, until, untilAborted } from "@earendil-works/pi-roam/v1";
import { RequestOutcomeOf, ServerRuntime } from "@earendil-works/pi-roam/v1/server";
import type { FileReadLimiter } from "../phone/browse.ts";
import { lasting } from "../inbox/lasting.ts";
import { Extras } from "../pairing/extras.ts";
import { askedOurs } from "./asked.ts";
import { Ask, type AskAnswer, AskedFiles, type AskReading, SessionQuestions } from "./contract.ts";
import { addressOf, askedAt, filesTrouble, type Here } from "./files.ts";
import { wordsTrouble } from "./phone.ts";

type Outcome = { readonly kind: string; readonly result?: unknown; readonly why?: string };
function reading({ kind, result, why }: Outcome): AskReading {
  switch (kind) {
    case "open":
      return { status: "open" };
    case "resolved":
      // Roam checked it by our own schema when it took it.
      return { status: "answered", answers: (result as AskAnswer).answers };
    case "declined":
      return { status: "declined", ...(why ? { why } : {}) };
    case "expired":
      return { status: "expired" };
    default:
      return { status: why === "withdrawn" ? "withdrawn" : "closed" };
  }
}

const heldBy = (session: SessionId, ctx: Ctx) => ctx.get(SessionRequests, { session });

/** `fileReads`: how many files one phone may read at a time, whatever for. */
export function questions(host: FacetHost<PiRoamPrincipal>, fileReads: FileReadLimiter): void {
  host.serve(
    SessionQuestions,
    ({ session }, principal, _admitted, self) => {
      const runtime = self.registry(ServerRuntime);
      const { questions } = self.get(Extras, {});
      // Roam says whose request it is: it names one to the session that raised it, and to no other.
      const requests = <T>(work: (held: Awaited<ReturnType<typeof heldBy>>, own: Ctx) => Promise<T>, ctx: Context) => runtime.value.host.root(async (own) => work(await heldBy(session, own as Ctx), own as Ctx), ctx, { principal });
      /** Whether this session asked a question of ours, as far as is known. Looked up only while questions are off: on, nothing waits for it. */
      const asked = self.writable(false);
      self.onLive((ctx) =>
        lasting("a session's earlier questions", ctx as Ctx, async () => {
          await until(questions, ({ on }) => !on, ctx);
          if (await requests((held, own) => askedOurs((args) => held.page(args, own)), ctx)) asked.set(true);
          await untilAborted(ctx);
        }),
      );
      return {
        tools: self.derive([questions, asked], ([{ on }, before]) => (on ? ("both" as const) : before ? ("read" as const) : ("none" as const))),
        trouble: async (input) => {
          const trouble = wordsTrouble(input) ?? null;
          if (trouble === null) asked.set(true);
          return trouble;
        },
        read: async ({ request }, ctx) => {
          const { type } = await requests((held, own) => held.read({ request }, own), ctx);
          if (type !== Ask.name) throw invalid("args", "This request is no question of `oppi__question__ask`.");
          return runtime.value.host.root(async (root) => {
            const { outcome } = await root.get(RequestOutcomeOf, { request });
            return reading((await until(outcome, () => true, root)) as Outcome);
          }, ctx);
        },
      };
    },
    { admit: ({ session }, principal) => constant(principal.kind === "worker" && principal.session === session ? allow({}) : deny("oppi.mobile: a session's own agents only")) },
  );

  host.serve(
    AskedFiles,
    ({ request }, principal, _admitted, self) => {
      const runtime = self.registry(ServerRuntime);
      const here = (): Here => {
        const { home, dataDir, stateDir } = runtime.value;
        const at = runtime.value.listening();
        if (at === undefined) throw new Error("Pi Roam isn't listening yet.");
        return { local: { home, dataDir, stateDir }, port: at.port };
      };
      const as = <T>(work: (own: Ctx) => Promise<T>, ctx: Ctx) => runtime.value.host.root((own) => work(own as Ctx), ctx, { principal });
      return {
        address: ({ question, option }, ctx) => as((own) => addressOf(request, question, option, here(), own), ctx as Ctx),
        trouble: (answer, ctx) =>
          as(async (own) => {
            const { view, ask } = await askedAt(request, own);
            return (await filesTrouble(view, ask, answer, here(), fileReads, own)) ?? null;
          }, ctx as Ctx),
      };
    },
    { admit: (_params, principal) => constant(principal.kind === "person" ? allow({}) : deny("oppi.mobile: people only")) },
  );
}
