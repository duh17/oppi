// The question tools in every session's worker, for all its agents, while the plugin's settings file lets them ask.

import { contribute, type FacetHost, type PiRoamPrincipal } from "@earendil-works/pi-roam/v1";
import { WorkerRuntime } from "@earendil-works/pi-roam/v1/worker";
import { HarnessPlugins } from "@earendil-works/pi-roam/v1/worker/harness";
import { oppiMobile } from "../plugin.ts";
import { SessionQuestions } from "./contract.ts";
import { questionTools } from "./tools.ts";

export function questionsWorker(host: FacetHost<PiRoamPrincipal>): void {
  contribute(host, oppiMobile.id("questions"), (own) => {
    const { session } = own.registry(WorkerRuntime).value;
    const tools = [questionTools(session)];
    const given = own.writable<typeof tools>([]);
    own.contribute(HarnessPlugins, given);
    own.on(own.get(SessionQuestions, { session }).on, ({ value }) => given.set(value ? tools : []));
  });
}
