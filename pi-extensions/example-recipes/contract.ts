// What a recipe is, for every part of the plugin: its text, who may read and change it, and the words people see.
import { editor, method, obj, participant, str, viewer, WorkspaceId } from "@earendil-works/pi-roam/v1";
import { recipesPlugin } from "./plugin.ts";

export const messages = recipesPlugin.messages({
  en: { recipe: "Recipe", read: "Read", write: "Write", save: "Save", cook: "Cook with an agent", mayNotCook: "You may not start a chat here." },
});

export const Recipe = recipesPlugin.thing("recipe", {
  // Empty, and needed: Pi Roam 1.11.0 doesn't tell open pages and chats of a newly installed kind without an interface.
  implements: recipesPlugin.interface("part", { version: 1, ticks: {} }),
  version: 1,
  make: { atLeast: editor },
  /** Markdown. */
  state: { text: str() },
  methods: {
    setText: method(obj({ text: str({ max: 100_000 }) })),
    /** Starts a chat about the recipe; answers which. */
    cook: method(obj({}), WorkspaceId),
  },
  ticks: {
    read: { label: messages.message("read"), gives: ["text"], atLeast: viewer },
    write: { label: messages.message("write"), gives: ["read", "setText", "cook"], atLeast: participant },
  },
});

export const RecipeView = recipesPlugin.view("recipe");
