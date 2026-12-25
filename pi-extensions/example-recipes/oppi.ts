// What the Oppi app is told, by the names of two registries of its plugin `oppi.mobile`. Nothing of Oppi's is imported.
// On a Pi without it, Pi Roam notes in its log that nobody declares them, and all else works.
import { plugin } from "@earendil-works/pi-roam/v1";
import { Recipe } from "./contract.ts";

const oppi = plugin("oppi.mobile");

export const OppiDisplays = oppi.registry<readonly object[], unknown>("displays", { version: 1 });
/** A recipe opens in the app's own Markdown reader: a file whose content is the recipe's `text`, live. */
export const DISPLAYS = [{ kind: Recipe.name, symbol: "fork.knife", file: { extension: "md", from: "text" } }];

type Asked = { readonly session: string; readonly messages: readonly { readonly id: number; readonly text: string }[] };
export const OppiSenders = oppi.registry<object, unknown>("senders", { version: 1 });
/** A message of this plugin's stands in the chat under its recipe's title. One without a title keeps the name it was sent under. */
export const SENDERS = {
  names: async ({ messages }: Asked) =>
    Object.fromEntries(messages.flatMap(({ id, text }) => {
      const title = /^# (.+)$/m.exec(text)?.[1];
      return title ? [[id, { name: title, symbol: "fork.knife" }]] : [];
    })),
};
