// The app's own links as this plugin writes them (`oppi://`, `protocol/links.json`). No server code: the page writes them too.

/** `server`: this Pi's fingerprint, so that a phone with several Pis opens the link on this one; left out while it can't be read. */
const at = (path: string, server: string | undefined) => (server === undefined ? path : `${path}${path.includes("?") ? "&" : "?"}server=${server}`);

export const thingLink = (thing: string, server?: string): string => at(`oppi://thing/${encodeURIComponent(thing)}`, server);
/** `chat`: a session's id, or a subagent's `<session>.<conversation>`. */
export const chatLink = (chat: string, server?: string): string => at(`oppi://session/${encodeURIComponent(chat)}`, server);
/** The Inbox, where what no chat shows is answered; without a server, for one who knows which. */
export const INBOX_LINK = "oppi://panel?id=oppi.inbox";
/** A project, or Global. */
export const placeLink = (place: string, server?: string): string => at(`oppi://sessions?workspace=${encodeURIComponent(place)}`, server);
