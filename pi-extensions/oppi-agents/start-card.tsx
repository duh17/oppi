// A start of an agent in a transcript: a row of its own that opens the session, as Roam shows a subagent's start.

import { ButtonLink, FileCard } from "@earendil-works/elanor-react";
import type { WorkspaceId } from "@earendil-works/pi-roam/v1";
import { SmartToyIcon, useLinks, useMessages } from "@earendil-works/pi-roam/v1/web";
import type { CardCall, ItemCall, ToolCard } from "@earendil-works/pi-roam/v1/web/transcript";
import { messages } from "./messages.ts";

/** What the call names, "Lead: stamps"; a long call is kept cut, with its first fields whole. What a model wrote. */
function nameOf({ args }: CardCall): string {
  const field = (name: string) => {
    const value = args.kind === "object" ? args.value[name] : new RegExp(`"${name}":"([^"\\\\]*)"`).exec(args.text)?.[1];
    return typeof value === "string" ? value : "";
  };
  return [field("agent"), field("title")].filter(Boolean).join(": ");
}
const sessionOf = ({ subject, details }: ItemCall): WorkspaceId | undefined => {
  const session = subject?.session ?? (details as { readonly session?: unknown } | null | undefined)?.session;
  return typeof session === "string" ? (session as WorkspaceId) : undefined;
};

export const START_CARD: ToolCard = {
  describe: (call) => ({ kind: "agent", verb: messages.message("cardStarted", nameOf(call)), object: nameOf(call) }),
  running: (call) => ({ kind: "agent", verb: messages.message("cardStarting", nameOf(call)), object: nameOf(call) }),
  summary: (count) => ({ message: messages.message("cardStarts", count), count }),
  standalone: true,
  item: ({ call }) => <Started call={call} />,
};

function Started({ call }: { readonly call: ItemCall }) {
  const { t } = useMessages(messages);
  const links = useLinks();
  const session = sessionOf(call);
  const name = nameOf(call);
  return (
    <FileCard.Root data-agent-started={session ?? ""}>
      <FileCard.Icon><SmartToyIcon /></FileCard.Icon>
      <FileCard.Title>{name}</FileCard.Title>
      <FileCard.Description>{t("startedApart")}</FileCard.Description>
      {session !== undefined && (
        <FileCard.Actions>
          <ButtonLink hierarchy="secondary" density="compact" href={links.href({ kind: "workspace", workspace: session })} aria-label={t("openSession", name)}>{t("open")}</ButtonLink>
        </FileCard.Actions>
      )}
    </FileCard.Root>
  );
}
