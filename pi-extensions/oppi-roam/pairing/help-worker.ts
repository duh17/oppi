// The two tools of an agent that helps to set up Oppi, in the sessions of the machine's owner. The prompt has one line of
// them; how to help is in the plugin's instructions (`docs/set-up.md`).

import { contribute, type FacetHost, obj, type PiRoamPrincipal, str } from "@earendil-works/pi-roam/v1";
import { chord, defineExtension, WorkerRuntime } from "@earendil-works/pi-roam/v1/worker";
import { answered, defineTool, HarnessPlugins, SessionHarness } from "@earendil-works/pi-roam/v1/worker/harness";
import { sendersOf } from "../phone/tool-worker.ts";
import { oppiMobile } from "../plugin.ts";
import { OPEN_TOOL, SETUP_TOOLS, SetupHelp, SetupStatus, STATUS_TOOL } from "./help-contract.ts";

export function setupHelpWorker(host: FacetHost<PiRoamPrincipal>): void {
  contribute(host, oppiMobile.id("setup-help"), (own) => {
    const { session } = own.registry(WorkerRuntime).value;
    const harness = own.registry(SessionHarness);
    type Api = Parameters<Parameters<typeof defineTool>[0]["execute"]>[1];
    type Context = Parameters<Parameters<typeof defineTool>[0]["execute"]>[2];
    const senders = async ({ conversationId }: Api, context: Context) => {
      if (harness.value === undefined) throw new Error("This session isn't open yet.");
      return sendersOf(harness.value.durable, conversationId, context);
    };
    const tools = [
      defineExtension({
        name: oppiMobile.id("setup"),
        namespace: {
          name: SETUP_TOOLS,
          description: "Set up Oppi on the person's iPhone or iPad, pair a device, find out why one doesn't connect.",
          instructions: "First read how to help: `pi__docs__tools__read({ doc: \"oppi.mobile:set-up\" })`. One step at a time; ask before you run a command.",
        },
        tools: [
          defineTool({
            name: STATUS_TOOL,
            description: "How far it is: for each step `done`, `next` or `later` in words, with the command to run if one is missing, and `next`, what you do now. Never a code or a device's name.",
            parameters: obj({}),
            structuredOutputSchema: SetupStatus,
            replay: "safe",
            execute: async (_none, api, context) => {
              const who = await senders(api, context);
              return answered(await chord(async (ctx) => (await ctx.get(SetupHelp, { session })).status({ senders: who }, ctx), context));
            },
          }),
          defineTool({
            name: OPEN_TOOL,
            description: "Opens a card in this chat where the person finishes the connection, shows the code to scan and says yes to a device. You don't see the code.",
            parameters: obj({}),
            structuredOutputSchema: obj({ said: str() }),
            replay: "safe",
            execute: async (_none, api, context) => {
              const who = await senders(api, context);
              const { sees } = await chord(async (ctx) => (await ctx.get(SetupHelp, { session })).open({ senders: who }, ctx), context);
              return answered({ said: `The card is open. The person sees ${sees}. Say so in a sentence and end your turn: don't wait or look again before they write.` });
            },
          }),
        ],
      }),
    ];
    const given = own.writable<typeof tools>([]);
    own.contribute(HarnessPlugins, given);
    own.on(own.get(SetupHelp, { session }).on, ({ value }) => given.set(value ? tools : []));
  });
}
