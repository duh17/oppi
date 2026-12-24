// Agents' questions on Roam's server: the setting that lets them ask, what came of a question for the session that asked
// it, and its files for the people who read it.

import { allow, constant, type Ctx, deny, type FacetHost, invalid, type PiRoamPrincipal, SessionRequests, until } from "@earendil-works/pi-roam/v1";
import { configFile, RequestOutcomeOf, ServerRuntime } from "@earendil-works/pi-roam/v1/server";
import type { FileReadLimiter } from "../phone/browse.ts";
import { AddressFile, valueOf } from "../phone/server.ts";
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

/** `fileReads`: how many files one phone may read at a time, whatever for. */
export function questions(host: FacetHost<PiRoamPrincipal>, fileReads: FileReadLimiter): void {
  host.serve(
    SessionQuestions,
    ({ session }, principal, _admitted, self) => {
      const runtime = self.registry(ServerRuntime);
      const settings = self.follow(configFile(self, AddressFile).attach);
      return {
        on: self.derive([settings], ([state]) => state !== undefined && valueOf(state)?.questions !== false),
        trouble: async (input) => wordsTrouble(input) ?? null,
        read: async ({ request }, ctx) => {
          // Roam says whose request it is: it names one to the session that raised it, and to no other.
          const { type } = await runtime.value.host.root(async (own) => (await (own as Ctx).get(SessionRequests, { session })).read({ request }, own), ctx, { principal });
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
