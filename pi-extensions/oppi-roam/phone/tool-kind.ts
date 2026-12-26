// "Oppi Phone": the tool with which a session's agents ask the person's own phone. Its kind, a switch at each place among
// Roam's other agent tools, off until a person turns it on; and what the tool's two halves say to each other. Data only:
// Roam's server, a session's worker and Roam's page load it.

import { admin, arr, bool, described, int, lit, method, obj, opt, PersonId, Server, SessionId, type Static, str, union, unknown } from "@earendil-works/pi-roam/v1";
import { MANAGE, toolSwitches } from "@earendil-works/pi-roam/v1/harness";
import { oppiMobile } from "../plugin.ts";

export const PHONE_SWITCHES = ["ask"] as const;
/** The switches of `tools` that are off before anybody chose: all of them. */
export const allOff = <const N extends string>(tools: readonly [N, ...N[]]): (N | typeof MANAGE)[] => [...tools, MANAGE];
export const PHONE_NAME = "Oppi Phone";

/**
 * A kind of Roam's tool switches, off at first. Turned only by who is Admin at the place: it decides for everybody's
 * sessions there. So does taking a nearer one away.
 */
export function offAtFirst<const N extends string>(tools: readonly [N, ...N[]], name: string) {
  const switches = toolSwitches(tools, name);
  return {
    ...switches,
    make: { atLeast: admin },
    placeAtLeast: admin,
    ticks: { ...switches.ticks, edit: { ...switches.ticks.edit, atLeast: admin } },
    seed: { name, input: { disabled: allOff(tools) } },
  } as const;
}
export const PhoneKind = oppiMobile.thing("phone", offAtFirst(PHONE_SWITCHES, PHONE_NAME));

const When = str({ min: 1, max: 100 });
/** What the tool takes, by `action`. The phone checks it all: an id, a date or a range that is wrong is its to refuse. */
export const PhoneRequest = union([
  obj({ action: lit("calendars") }),
  obj({
    action: lit("events"),
    start: described(When, "Start of the range, ISO 8601: with an offset, or the phone's local time, or a date."),
    end: described(When, "End of the range, at most 366 days later."),
    calendarIds: opt(described(arr(str()), "Only these calendars. Default: every calendar.")),
    limit: opt(described(int({ min: 1, max: 500 }), "Events per page. Default 100.")),
    cursor: opt(described(str(), "nextCursor of the page before, with the same start, end and calendarIds.")),
  }),
  obj({
    action: lit("add_event"),
    title: str({ min: 1 }),
    start: described(When, "ISO 8601; a date for an all-day event."),
    end: described(When, "ISO 8601; for an all-day event its last day."),
    allDay: opt(bool()),
    location: opt(str()),
    notes: opt(str()),
    calendarId: opt(described(str(), "From `calendars`. Default: the phone's default calendar.")),
    idempotencyKey: opt(described(str(), "Unique for this event. Asked again with the same key, the phone returns the first event instead of adding another.")),
  }),
]);
export type PhoneRequest = Static<typeof PhoneRequest>;

/** The phone's answer: a line of words, its value, and whether it is a refusal (`{ error: { code, message } }`). */
export const PhoneAnswer = obj({ text: str(), value: unknown(), refused: bool() });
export type PhoneAnswer = Static<typeof PhoneAnswer>;

/** Who wrote what led to a call, as Roam keeps it with each message: people, and other sessions' agents. */
export const Senders = obj({ people: arr(PersonId), sessions: arr(SessionId) });
export type Senders = Static<typeof Senders>;

/**
 * On Roam's server, for sessions' workers alone, which say what Roam's harness knows and no agent does: `call`, the tool
 * call's own id; `senders`; `model`, the one that called the tool.
 */
export const PhoneAsk = oppiMobile.remote("phone-ask", {
  version: 1,
  params: {},
  hostAddress: () => Server(),
  admission: obj({ session: SessionId }),
  methods: { ask: method(obj({ request: PhoneRequest, call: str(), senders: Senders, model: opt(obj({ provider: str(), model: str() })) }), PhoneAnswer) },
});
