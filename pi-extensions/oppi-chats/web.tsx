// The plugin on Roam's own page: the switch, and in a chat what its agent looked for and which chat it read.

import { agentTool, defineFacet, Translations } from "@earendil-works/pi-roam/v1";
import { CheckRow, SearchIcon } from "@earendil-works/pi-roam/v1/web";
import { switchesPage } from "@earendil-works/pi-roam/v1/web/harness";
import { type CardCall, toolCard } from "@earendil-works/pi-roam/v1/web/transcript";
import { CHATS_SWITCHES, ChatsKind } from "./kind.ts";
import { messages } from "./messages.ts";

const wordOf = (value: unknown) => (typeof value === "string" && value.trim() !== "" ? value : undefined);
const askedFor = ({ args }: CardCall) => (args.kind === "object" ? wordOf(args.value.words) : undefined);
const chatIn = (kept: unknown) => wordOf((kept as { chat?: unknown } | null | undefined)?.chat);

export default defineFacet((_host, self) => {
  self.contribute(Translations, messages.translations);
  switchesPage(self, ChatsKind, {
    makeRow: CheckRow,
    title: messages.message("title"),
    icon: SearchIcon,
    switches: CHATS_SWITCHES,
    note: messages.message("note"),
    hiddenLine: messages.message("hidden"),
    labels: { read: { label: messages.message("read"), line: messages.message("readLine") } },
  });
  toolCard(self, agentTool(ChatsKind.name, "find"), {
    describe: (call) => {
      const words = askedFor(call);
      return words === undefined ? { kind: "search", verb: messages.message("searched") } : { kind: "search", verb: messages.message("searchedFor", words), object: words };
    },
  });
  toolCard(self, agentTool(ChatsKind.name, "list"), { describe: () => ({ kind: "search", verb: messages.message("listed") }) });
  toolCard(self, agentTool(ChatsKind.name, "read"), {
    // The arguments have only the chat's id, which says nothing to a person: its name comes with the answer.
    describe: (call) => {
      const name = chatIn(call.subject) ?? chatIn((call as { details?: unknown }).details);
      return name === undefined ? { kind: "read", verb: messages.message("readChat") } : { kind: "read", verb: messages.message("readNamed", name), object: name };
    },
  });
});
