// What the page "Oppi" in Pi's Settings and the card in a chat (`card.tsx`) ask of the server, in three objects: the address
// phones come by and its check, a phone's pairing with the devices there are, and the relay of alerts. Each is the owner's
// alone, and what they do is refused to a page a phone opened (`ownBrowser` in `server.ts`). Data only: the page and the
// server load it.

import { arr, bool, int, method, nul, obj, oneOf, opt, Server, type Static, str, union } from "@earendil-works/pi-roam/v1";
import { oppiMobile } from "../plugin.ts";

const Url = str({ max: 1024 });
/** Where a setting's value comes from. */
const From = oneOf("file", "page", "none");

export const Reached = oneOf("here", "name", "unreachable", "slow", "certificate", "noHttps", "nothing", "roam", "elsewhere");
/**
 * One try of an address. `port`: ours is closed, for another program has it. `open`, of one that leads here while none is in
 * use: the whole internet reaches it by Tailscale Funnel, or that can't be found out. It isn't saved before the owner says so.
 */
export const Checked = obj({ url: Url, result: union([Reached, oneOf("port")]), at: int(), open: opt(oneOf("yes", "unknown")) });
export type Checked = Static<typeof Checked>;

/** Tailscale here (`tailscale.ts`). */
export const Tailscale = obj({
  kind: oneOf("ready", "absent", "notRunning", "stopped", "signedOut", "needsApproval", "starting", "noNames", "noCertificates", "old", "odd"),
  name: opt(str()),
  served: opt(obj({ url: Url, open: bool() })),
  offer: opt(obj({ url: Url, command: str() })),
  elsewhere: opt(str()),
});
export type Tailscale = Static<typeof Tailscale>;

/** The address in force, and what the file says when that is another. */
export const AddressNow = obj({
  url: union([Url, nul()]),
  from: From,
  file: union([Url, nul()]),
  /** Our port on this computer, and Roam's own, which the address must never lead to. */
  port: int(),
  roam: int(),
  /** Another program has our port. */
  portTaken: bool(),
  /** Roam's own pages open in the app, at this address alone. */
  pages: bool(),
});
export type AddressNow = Static<typeof AddressNow>;

/** The page itself, an app no list of apps offers. */
export const OppiPage = oppiMobile.app("setup");

export const PhoneAddress = oppiMobile.remote("phone-address", {
  version: 1,
  params: {},
  hostAddress: () => Server(),
  admission: obj({}),
  /** `checked`: the last try of the address in use, or of any while there is none. */
  state: { now: AddressNow, checked: union([Checked, nul()]) },
  methods: {
    /** Asks Tailscale. Nothing runs between two calls. */
    look: method(nul(), Tailscale),
    /**
     * Tries an address, the one in force when none is named. `take`: saves it when it leads here, none was in use when the
     * try began, and it is neither `open` nor good on this computer alone. A page says so only for what its owner is doing:
     * a press, or the missing step it showed and then saw done. Any other waits for `save`.
     */
    check: method(obj({ url: opt(Url), take: opt(bool()) }), Checked),
    /** Saves an address `check` found to lead here just now. */
    save: method(obj({ url: Url })),
    /** Goes back to what the file says. */
    useFile: method(nul()),
    /** Takes another port on this computer that is free. */
    otherPort: method(nul()),
  },
});

/** A paired phone. `name`: what the owner calls it, else its own word for itself. `used` is null while it is connected. */
export const Device = obj({ device: str(), name: str(), at: int(), used: union([int(), nul()]) });
export type Device = Static<typeof Device>;
/** A device that waits for a yes. `code`: it stands in the request too, and on the device itself when it `showsCode`. */
export const Waiting = obj({ approval: str(), name: str(), from: str(), code: str(), showsCode: bool(), until: int() });
export type Waiting = Static<typeof Waiting>;
/**
 * What became of the newest code, never the code itself. `gone`: it ran out. `name`: of the
 * device that used it.
 */
export const CodeNow = obj({ code: str(), state: oneOf("open", "waiting", "paired", "declined", "gone"), name: str() });
export type CodeNow = Static<typeof CodeNow>;

export const PhonePairing = oppiMobile.remote("phone-pairing", {
  version: 1,
  params: {},
  hostAddress: () => Server(),
  admission: obj({}),
  state: {
    /** Null while they can't be read: the Mac may be locked. */
    devices: union([arr(Device), nul()]),
    waiting: arr(Waiting),
    code: union([CodeNow, nul()]),
  },
  methods: {
    /** A new code to scan, for the one who asks: it goes into no state. The one before stops working. */
    newCode: method(nul(), obj({ code: str(), link: str(), until: int() })),
    /** Says yes or no to a device that waits, by its request in Roam's Inbox. */
    answer: method(obj({ approval: str(), yes: bool() })),
    /** Ends the phone's sign-in in Roam, which unpairs it. */
    unpair: method(obj({ device: str() })),
    /** `name` "": its own again. */
    rename: method(obj({ device: str(), name: str({ max: 64 }) })),
  },
});

export const PhoneAlerts = oppiMobile.remote("phone-alerts", {
  version: 1,
  params: {},
  hostAddress: () => Server(),
  admission: obj({}),
  /** `last`: while they are turned off here, the relay they went through before. */
  state: { relay: union([Url, nul()]), from: From, file: union([Url, nul()]), last: union([Url, nul()]) },
  methods: {
    /** Null: no alerts. */
    choose: method(obj({ relay: union([Url, nul()]) })),
    useFile: method(nul()),
  },
});

/** Whether an extra is on, what says so, and what its file says of it. */
export const Extra = obj({ on: bool(), from: From, file: union([bool(), nul()]) });
export type Extra = Static<typeof Extra>;
/** Agents' questions (`ask/`), project icons (`icons/`), and views of MCP servers (`mcp-apps/`). */
export const ExtraName = oneOf("questions", "icons", "mcpViews");
export type ExtraName = Static<typeof ExtraName>;

export const PhoneExtras = oppiMobile.remote("phone-extras", {
  version: 1,
  params: {},
  hostAddress: () => Server(),
  admission: obj({}),
  state: { questions: Extra, icons: Extra, mcpViews: Extra },
  methods: { choose: method(obj({ name: ExtraName, on: bool() })) },
});

/** "Write for the phone" (`phone/writing.ts`), for the whole Pi. */
export const PhoneWriting = oppiMobile.remote("phone-writing", {
  version: 1,
  params: {},
  hostAddress: () => Server(),
  admission: obj({}),
  state: { on: bool() },
  methods: { choose: method(obj({ on: bool() })) },
});

/**
 * What a link into the app needs (`open-in.tsx`). `server`: this Pi's fingerprint. Null for whoever can't use such a link:
 * anybody but the machine's owner, whom every phone paired here acts as, and the owner too while no phone is paired.
 */
export const PhoneLinks = oppiMobile.remote("phone-links", {
  version: 1,
  params: {},
  hostAddress: () => Server(),
  state: { server: union([str(), nul()]) },
  methods: {},
});

/** Oppi's own relay, which App Store and TestFlight builds need. */
export const OPPI_RELAY = "https://push.oppi.chaosdonkey.dev";
/** Where the app is. */
export const APP_STORE = "https://apps.apple.com/app/id6759307154";
