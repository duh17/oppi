// The question tools in every session's worker, for all its agents, while the owner lets them ask (`pairing/extras.ts`).
// Turned off, a session that asked before keeps the one that reads the answer.

import { contribute, type FacetHost, type PiRoamPrincipal } from "@earendil-works/pi-roam/v1";
import { WorkerRuntime } from "@earendil-works/pi-roam/v1/worker";
import { HarnessPlugins } from "@earendil-works/pi-roam/v1/worker/harness";
import { oppiMobile } from "../plugin.ts";
import { SessionQuestions } from "./contract.ts";
import { questionTools } from "./tools.ts";

export function questionsWorker(host: FacetHost<PiRoamPrincipal>): void {
  contribute(host, oppiMobile.id("questions"), (own) => {
    const { session } = own.registry(WorkerRuntime).value;
    const { ask, read } = questionTools(session);
    const tools = { both: [ask], read: [read], none: [] };
    const given = own.writable<readonly (typeof ask)[]>(tools.none);
    own.contribute(HarnessPlugins, given);
    own.on(own.get(SessionQuestions, { session }).tools, ({ value }) => given.set(tools[value]));
  });
}
