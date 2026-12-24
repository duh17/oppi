import { editor, method, obj, participant, plugin, str, viewer } from "@earendil-works/pi-roam/v1";

export const recipes = plugin("acme.recipes");
export const messages = recipes.messages({ en: { read: "Read", write: "Write" } });

/** Version 1: a recipe is a text. */
export const Recipe = recipes.thing("recipe", {
  version: 1,
  make: { atLeast: editor },
  input: obj({ text: str() }),
  state: { text: str() },
  methods: { setText: method(obj({ text: str() })) },
  ticks: {
    read: { label: messages.message("read"), gives: ["text"], atLeast: viewer },
    write: { label: messages.message("write"), gives: ["read", "setText"], atLeast: participant },
  },
});
export const RecipeText = recipes.thingValue(Recipe, "text", { version: 1, schema: str(), empty: "" });

/** Oppi's registry by its name: nothing of Oppi's is imported, and a Pi without it leaves this alone. */
export const OppiDisplays = plugin("oppi.mobile").registry<readonly object[], unknown>("displays", { version: 1 });
