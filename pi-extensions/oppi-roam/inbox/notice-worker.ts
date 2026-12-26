// "Oppi Notices" in a session's worker: the tool, while the switch in effect there is on. The server decides again at each
// call (`notice-server.ts`).

import { agentTool, contribute, type FacetHost, type PiRoamPrincipal } from "@earendil-works/pi-roam/v1";
import { chord } from "@earendil-works/pi-roam/v1/worker";
import { defineTool, type OpenHarness, SessionHarness } from "@earendil-works/pi-roam/v1/worker/harness";
import { oppiMobile } from "../plugin.ts";
import { giveWhereOn, sendersOf } from "../phone/tool-worker.ts";
import { Notice, NOTICE_SWITCHES, NoticeAnswer, NOTICES_NAME, NoticesKind, NoticeSend } from "./notice-kind.ts";

const DESCRIPTION = "A notice on the person's own iPhone or iPad, through the Oppi app. A tap on it opens this chat.";
const INSTRUCTIONS =
  "Send one when something happens that the person asked to be told of, as when a check finds trouble, or when work nobody " +
  "watches has a result they must read. Never for progress, for a check that found nothing, or for the end of what they just " +
  "asked for in this chat. Questions, requests and failed runs reach them without it. Send one at most for each piece of " +
  "news, and write the whole of it in your answer too: the notice is short and goes.";

const sendNotice = (harness: { readonly value: OpenHarness | undefined }) => defineTool({
  name: agentTool(NoticesKind.name, "send"),
  description:
    "Sends the person this chat works for a notice on their phone. Answers `{ status, text }`: `sent` with `devices`; or not sent: " +
    "`chat_open`, `no_phone`, `off`, `too_many` with `retryAfterSeconds`, `unclear` or `failed`. `text` says why.",
  parameters: Notice,
  structuredOutputSchema: NoticeAnswer,
  // Never run again after a restart: it could send twice.
  execute: async (notice, api, context) => {
    if (harness.value === undefined) throw new Error("This session isn't open yet.");
    const senders = await sendersOf(harness.value.durable, api.conversationId, context);
    const answer = await chord(async (ctx) => (await ctx.get(NoticeSend, {})).send({ notice, senders }, ctx), context);
    return { output: [{ type: "text" as const, text: answer.text }], structuredOutput: answer };
  },
});

export function noticesWorker(host: FacetHost<PiRoamPrincipal>): void {
  contribute(host, oppiMobile.id("notice-tool"), (self) => {
    giveWhereOn(self, NoticesKind, NOTICE_SWITCHES, sendNotice(self.registry(SessionHarness)), { description: DESCRIPTION, instructions: INSTRUCTIONS, seed: NOTICES_NAME });
  });
}
