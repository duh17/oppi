// The next version, which takes `server.ts`'s place in a running Pi: `text` becomes an object.
import { defineFacet, int, obj, str } from "@earendil-works/pi-roam/v1";
import { thingServer } from "@earendil-works/pi-roam/v1/server";
import { OppiDisplays, Recipe, RecipeText } from "./contract.ts";

const RecipeV2 = Recipe.evolve((e) => e.state("text", obj({ body: str(), servings: int() })));

export default defineFacet((host, self) => {
  self.contribute(OppiDisplays, [{ kind: Recipe.name, symbol: "book", file: { extension: "md", from: "text.body" } }]);
  thingServer(host, RecipeV2, {
    values: [RecipeText],
    accepts: { 1: { state: { text: (now) => now.body } } },
    implement: ({ thing, self: own }) => {
      const text = RecipeText.at(own, thing);
      return {
        text: () => own.derive([text.value], ([body]) => ({ body: `${body}\nServes 4.\n`, servings: 4 })),
        setText: ({ text: now }, ctx) => text.update(() => now, ctx),
      };
    },
  });
});
