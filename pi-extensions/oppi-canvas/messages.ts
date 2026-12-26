// The plugin's words on the page.
import { canvas } from "./plugin.ts";

export const messages = canvas.messages({
  en: {
    /** Another board of the chat, in the app's menu. */
    open: (name: string) => `Open “${name}”`,
    clear: "Clear the board…",
  },
});
