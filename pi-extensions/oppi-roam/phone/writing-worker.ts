// "Write for the phone" in a session's worker: the guide as a section of the prompt, in the one conversation the server
// names. In any other, and while the switch is off, there is no section, and the prompt is what it was without this.

import { allow, awaitWithContext, collect, type Context, constant, contribute, deny, type FacetHost, type FacetSelf, type PiRoamPrincipal } from "@earendil-works/pi-roam/v1";
import { type ConversationKey, conversationKey } from "@earendil-works/pi-roam/v1/harness";
import { defineExtension, section, WorkerRuntime } from "@earendil-works/pi-roam/v1/worker";
import { HarnessPlugins, shownText } from "@earendil-works/pi-roam/v1/worker/harness";
import { oppiMobile } from "../plugin.ts";
import { ChatWriting, WritingHeard } from "./writing-contract.ts";
import { WRITING_GUIDE } from "./writing-guide.ts";

const KEY = "oppi-phone";

export function writingWorker(host: FacetHost<PiRoamPrincipal>, self: FacetSelf): void {
  /** Undefined until the server said it, as in a worker that just started. */
  let guided: ConversationKey | null | undefined;
  let changed = Promise.withResolvers<void>();

  // There from the start: one that came later would take the section away and bring it back, and with it the whole prompt.
  collect(self, HarnessPlugins, [
    defineExtension({
      name: oppiMobile.id("phone-writing"),
      sections: [
        section(KEY, ({ conversationId, shown }) => {
          const before = shownText(shown, KEY);
          if (guided === undefined) return before;
          // A chat keeps the text it has, also when an update of this plugin brings another.
          return guided === conversationKey(conversationId) ? (before ?? WRITING_GUIDE) : undefined;
        }),
      ],
    }),
  ]);
  contribute(host, oppiMobile.id("phone-writing"), (own) => {
    own.on(own.get(ChatWriting, { session: own.registry(WorkerRuntime).value.session }).guided, ({ value }) => {
      guided = value;
      changed.resolve();
      changed = Promise.withResolvers();
    });
  });
  host.serve(
    WritingHeard,
    () => ({
      heard: async ({ conversation }, ctx: Context) => {
        while (guided !== conversation) await awaitWithContext(changed.promise, ctx);
        return null;
      },
    }),
    { admit: (_params, principal) => constant(principal.kind === "server" ? allow({}) : deny("oppi.mobile: only Pi Roam's server says this")) },
  );
}
