// "Oppi Notices": the tool with which a session's agents send their person a notice on the phone. Its kind, a switch at each
// place among Roam's other agent tools, off until a person turns it on; and what the tool's two halves say to each other.
// Data only: Roam's server, a session's worker and Roam's page load it.

import { described, int, method, obj, oneOf, opt, Server, SessionId, type Static, str } from "@earendil-works/pi-roam/v1";
import { oppiMobile } from "../plugin.ts";
import { offAtFirst, Senders } from "../phone/tool-kind.ts";

export const NOTICE_SWITCHES = ["send"] as const;
export const NOTICES_NAME = "Oppi Notices";
export const NoticesKind = oppiMobile.thing("notice", offAtFirst(NOTICE_SWITCHES, NOTICES_NAME));

/** The tool of an Oppi server takes as much (`server/plugins/notify/contract.ts`). */
export const TITLE_MAX = 80;
export const BODY_MAX = 200;
export const Notice = obj({
  title: described(str({ min: 1, max: TITLE_MAX }), "What happened, in a few words: the notice's headline."),
  body: described(str({ min: 1, max: BODY_MAX }), "One or two short sentences: what to know, and what to do."),
});
export type Notice = Static<typeof Notice>;

/** `text` says it all in words. `devices`: how many got it; `retryAfterSeconds`: when the session may send again. */
export const NoticeAnswer = obj({
  status: oneOf("sent", "chat_open", "no_phone", "off", "too_many", "unclear", "failed"),
  devices: opt(int()),
  retryAfterSeconds: opt(int()),
  text: str(),
});
export type NoticeAnswer = Static<typeof NoticeAnswer>;

/** On Roam's server, for sessions' workers alone, which say who wrote what led to the call, as Roam's harness knows it. */
export const NoticeSend = oppiMobile.remote("notice-send", {
  version: 1,
  params: {},
  hostAddress: () => Server(),
  admission: obj({ session: SessionId }),
  methods: { send: method(obj({ notice: Notice, senders: Senders }), NoticeAnswer) },
});
