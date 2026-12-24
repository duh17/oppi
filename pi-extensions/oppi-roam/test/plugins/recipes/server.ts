import { defineFacet } from "@earendil-works/pi-roam/v1";
import { thingServer } from "@earendil-works/pi-roam/v1/server";
import { OppiDisplays, Recipe, RecipeText } from "./contract.ts";

export default defineFacet((host, self) => {
  self.contribute(OppiDisplays, [{ kind: Recipe.name, symbol: "book", file: { extension: "md", from: "text" } }]);
  thingServer(host, Recipe, {
    values: [RecipeText],
    making: async ({ thing, input }, ctx) => void (await RecipeText.start(thing, input.text, ctx)),
    implement: ({ thing, self: own }) => {
      const text = RecipeText.at(own, thing);
      return { text: () => text.value, setText: ({ text: now }, ctx) => text.update(() => now, ctx) };
    },
  });
});
