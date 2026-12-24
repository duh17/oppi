import {
  AgentDoc,
  defineExtension,
  definePlugin,
  DurableUI,
  GenerationTask,
  hook,
  oppiHost,
  uiRequestAcceptsTypedAnswer,
} from "oppi/v1";
import { readAskContext, readTurn, suggest, suggestAsk } from "./core.js";

// After each turn that ends with a reply, or when a pending ask/input dialog accepts a typed
// answer, one side call to a small model writes up to three short messages, and the chat shows
// them above its empty composer. The turn and dialog never wait for them: the hooks start the
// call without awaiting it, as `auto-name` titles a session.

const warn = (problem: string): void => {
  process.stderr.write(`[composer-suggestions] no suggestions: ${problem}\n`);
};

export const DurableComposerSuggestions = defineExtension({
  name: "composer-suggestions",
  runtimes: ["host", "sandbox"],
  hooks: [
    hook(GenerationTask, {
      async afterRun(run, api, context) {
        const turn = await readTurn(api, run, context);
        if (!turn) return;
        // A dialog still waiting on the person is the question to answer, not a turn suggestion.
        const ui = await api.snapshot(DurableUI, api.conversationId, context);
        if (ui && Object.keys(ui.requests).length > 0) return;
        const target = await oppiHost().composerSuggestions(api, context);
        if (!target) return;
        const model = (await api.snapshot(AgentDoc, api.conversationId, context))?.model;
        const models = api.models;
        void suggest({
          turn,
          session: model ? { provider: model.provider, id: model.modelId } : undefined,
          models: {
            allows: oppiHost().allowedModels(turn.sent),
            find: (provider, id) => models.getModel(provider, id),
            available: () => models.getAvailable(),
            complete: (selected, prompt, options) =>
              models.completeSimple(selected, prompt, options),
          },
          set: (items) => target.set(items, { after: run.last }),
          warn,
        });
        return;
      },
    }),
  ],
  async onUIRequest(request, api, context) {
    if (!uiRequestAcceptsTypedAnswer(request)) return;
    const target = await oppiHost().composerSuggestions(api, context);
    if (!target) return;
    const ask = await readAskContext(request, api, context);
    if (!ask) return;
    const model = (await api.snapshot(AgentDoc, api.conversationId, context))?.model;
    const models = api.models;
    void suggestAsk({
      ask,
      session: model ? { provider: model.provider, id: model.modelId } : undefined,
      models: {
        allows: oppiHost().allowedModels(ask.sent),
        find: (provider, id) => models.getModel(provider, id),
        available: () => models.getAvailable(),
        complete: (selected, prompt, options) => models.completeSimple(selected, prompt, options),
      },
      set: (items) => target.set(items, { request: request.id }),
      warn,
    });
  },
});

/** The plugin. A built-in that ships off (`OFF_BY_DEFAULT_PLUGINS`): the owner turns it on. */
export default definePlugin({ extension: DurableComposerSuggestions });
