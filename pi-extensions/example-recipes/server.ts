// The recipes on the server.
import { defineFacet, forbidden, sessionOf, str, Workspace } from "@earendil-works/pi-roam/v1";
import { ServerRuntime, thingServer } from "@earendil-works/pi-roam/v1/server";
import { SessionControl, SessionWorkspace } from "@earendil-works/pi-roam/v1/sessions";
import { messages, Recipe } from "./contract.ts";
import { DISPLAYS, OppiDisplays, OppiSenders, SENDERS } from "./oppi.ts";
import { recipesPlugin } from "./plugin.ts";

const Text = recipesPlugin.thingValue(Recipe, "text", { version: 1, schema: str(), empty: "# New recipe\n" });

export default defineFacet((host, self) => {
  self.contribute(OppiDisplays, DISPLAYS);
  self.contribute(OppiSenders, SENDERS);

  thingServer(host, Recipe, {
    values: [Text],
    implement: ({ thing, workspace, self: own }) => {
      const text = Text.at(own, thing);
      const runtime = own.registry(ServerRuntime);
      return {
        text: () => text.value,
        setText: ({ text: now }, ctx) => text.update(() => now, ctx),
        cook: async (_args, ctx) => {
          const { host: roam } = runtime.value;
          // The chat is made as whoever pressed the button, with that person's rights.
          const { workspace: chat } = await roam.root(async (person) => {
            const place = await person.get(Workspace, { workspace });
            if (!place.makes?.value.includes(SessionWorkspace.name)) throw forbidden("recipes: no chat may be started here", { message: messages.message("mayNotCook") });
            return place.makeWorkspace!({ kind: SessionWorkspace.name, name: "Cooking", input: {} }, person);
          }, ctx, { principal: ctx.principal! });
          // The message is sent as the plugin. Pi Roam takes each `requestId` once.
          await roam.root(async (server) =>
            (await server.get(SessionControl, { session: sessionOf(chat) })).send({
              text: `Cook this with me, step by step.\n\n${text.value.value}`,
              author: { kind: "plugin", plugin: recipesPlugin.name, name: "Recipes" },
              requestId: chat,
            }, server), ctx);
          return chat;
        },
      };
    },
  });
});
