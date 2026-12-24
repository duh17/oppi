// The mention that marks a person's comments in a message. The session's worker loads this file too, so it imports
// nothing but Roam and the plugin's names.

import { arr, bool, obj, opt, str, unknown } from "@earendil-works/pi-roam/v1";
import { defineMentionType } from "@earendil-works/pi-roam/v1/mentions";
import { oppiMobile } from "../plugin.ts";

/**
 * Comments as data (`items`), beside the text that says them: the phone draws its cards from them. `text` stands right
 * after the mention's words, where the agent and Roam's own page read it; with `apart`, only in the mention.
 */
export type Comments = { readonly items: readonly unknown[]; readonly text: string; readonly apart?: boolean };
export const CommentsMention = defineMentionType(oppiMobile.id("comments"), obj({ items: arr(unknown()), text: str(), apart: opt(bool()) }) as never);
