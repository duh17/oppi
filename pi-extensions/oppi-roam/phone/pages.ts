// Roam's own pages on a paired phone (on by default; `"pages": false` in `oppi.mobile.json` turns them off). The app signs a challenge for one page with
// the key the phone is paired by, which an access token can't stand for, and gets a one-use link. The link's page trades
// the code for two secrets: a cookie, which opens the gate (`gate.ts`) and nothing in Roam, and a token, which signs the
// page in to Roam as the phone and opens nothing at the gate. All of it is in memory only.

import { randomBytes } from "node:crypto";
import { SIGN_IN_STORAGE, type SignInId } from "@earendil-works/pi-roam/v1";

/** How long a challenge waits for its signature: nobody is asked in between. */
export const CHALLENGE_MS = 60_000;
/** What a phone signs to open the page at `path`, line by line: this, or it opens nothing. */
export const pageLines = (person: string, device: string, server: string, path: string, nonce: unknown) => ["oppi-web-page-v1", person, device, server, path, nonce];
/** How long a link can be used. */
export const CODE_MS = 60_000;
/** How long what a phone has open outlives its access token, as Oppi's server lets it. */
export const GRACE_MS = 30_000;
/** How often a phone's time is looked at: a timer stands still while the computer sleeps, and what is open must not outlive it. */
const LOOK_MS = 1000;
/** `__Host-`: browsers take it only as `Secure`, for the whole of this very host. */
const COOKIE = "__Host-oppi-page";
const LINKS_MAX = 500;
const SESSIONS_MAX = 500;

type Link = { readonly device: string; readonly signIn: SignInId; readonly path: string; readonly until: number };
/** A page's secrets and, in `open`, the answers and sockets it has open through the gate. */
export type PageSession = {
  readonly device: string;
  readonly cookie: string;
  readonly token: string;
  readonly open: Set<{ destroy(): unknown }>;
};

const secret = () => randomBytes(32).toString("base64url");

/** The page sessions of the paired phones. One lasts while its phone keeps showing valid access tokens (`seen`). */
export class Pages {
  readonly #links = new Map<string, Link>();
  readonly #byCookie = new Map<string, PageSession>();
  readonly #byToken = new Map<string, PageSession>();
  readonly #clocks = new Map<string, { readonly until: number; readonly timer: NodeJS.Timeout }>();

  /** Phone `device` showed an access token that lasts until `expiresAt`. */
  seen(device: string, expiresAt: number): void {
    const until = expiresAt + GRACE_MS;
    const clock = this.#clocks.get(device);
    // Its time ran out before the timer looked: new access is for new pages.
    if (clock !== undefined && clock.until <= Date.now()) this.end(device);
    if (clock !== undefined && clock.until >= until) return;
    clearTimeout(clock?.timer);
    this.#run(device, until);
  }

  #run(device: string, until: number): void {
    const left = until - Date.now();
    if (left <= 0) return this.end(device);
    this.#clocks.set(device, { until, timer: setTimeout(() => this.#run(device, until), Math.min(left, LOOK_MS)) });
  }

  /** A one-use code by which phone `device` opens `path`, signed in to Roam as `signIn`. */
  link(device: string, signIn: SignInId, path: string): string {
    const now = Date.now();
    for (const [code, { until }] of this.#links) if (until <= now) this.#links.delete(code);
    while (this.#links.size >= LINKS_MAX) {
      const oldest = this.#links.keys().next().value;
      if (oldest === undefined) break;
      this.#links.delete(oldest);
    }
    const code = secret();
    this.#links.set(code, { device, signIn, path, until: now + CODE_MS });
    return code;
  }

  /** The page session `code` starts, and where it goes; undefined for a code unknown, used or expired. */
  redeem(code: string): { session: PageSession; path: string } | undefined {
    const link = this.#links.get(code);
    this.#links.delete(code);
    if (link === undefined || link.until <= Date.now()) return undefined;
    for (const existing of [...this.#byCookie.values()]) {
      if (this.#lasting(existing) === undefined) this.#dropSession(existing);
    }
    while (this.#byCookie.size >= SESSIONS_MAX) {
      const oldest = this.#byCookie.values().next().value;
      if (oldest === undefined) break;
      this.#dropSession(oldest);
    }
    // Roam's pages, and its check of an open link, read the sign-in's id before the dot.
    const token = `${link.signIn}.${secret()}`;
    const session: PageSession = { device: link.device, cookie: secret(), token, open: new Set() };
    this.#byCookie.set(session.cookie, session);
    this.#byToken.set(session.token, session);
    return { session, path: link.path };
  }

  #dropSession(session: PageSession): void {
    this.#byCookie.delete(session.cookie);
    this.#byToken.delete(session.token);
    for (const each of session.open) each.destroy();
  }

  /** The page session a request's `Cookie` header names. */
  byCookie(header: string | undefined): PageSession | undefined {
    const cookie = header?.split("; ").find((each) => each.startsWith(`${COOKIE}=`));
    return this.#lasting(this.#byCookie.get(cookie?.slice(COOKIE.length + 1) ?? ""));
  }

  byToken(token: string): PageSession | undefined {
    return this.#lasting(this.#byToken.get(token));
  }

  /** `session` while its phone's clock runs: just after the computer slept, the timer hasn't looked yet. */
  #lasting(session: PageSession | undefined): PageSession | undefined {
    return session && Date.now() < (this.#clocks.get(session.device)?.until ?? 0) ? session : undefined;
  }

  /** Ends the page sessions and unused links of phone `device`, of every phone without one, and closes what is open. */
  end(device?: string): void {
    const its = (each: { readonly device: string }) => device === undefined || each.device === device;
    for (const [code, link] of this.#links) if (its(link)) this.#links.delete(code);
    for (const session of [...this.#byCookie.values()].filter(its)) {
      this.#byCookie.delete(session.cookie);
      this.#byToken.delete(session.token);
      for (const each of session.open) each.destroy();
    }
    for (const [phone, { timer }] of this.#clocks)
      if (its({ device: phone })) {
        clearTimeout(timer);
        this.#clocks.delete(phone);
      }
  }
}

export const cookieOf = (session: PageSession) => `${COOKIE}=${session.cookie}; Path=/; Secure; HttpOnly; SameSite=Strict`;

/**
 * The one-use link's page: posts the fragment's code back to its own address, keeps the token as Roam's pages do, and
 * goes on. A refused code goes to an address nobody gets: the app sees one signal, a page that did not load.
 */
export const linkPage = (nonce: string) => `<!doctype html>
<meta charset="utf-8">
<meta name="color-scheme" content="light dark">
<title>Pi Roam</title>
<script nonce="${nonce}">
const code = location.hash.slice(1);
history.replaceState(null, "", location.pathname);
fetch(location.pathname, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ code }) })
  .then((answer) => (answer.ok ? answer.json() : undefined))
  .catch(() => undefined)
  .then((page) => {
    if (page) localStorage.setItem(${JSON.stringify(SIGN_IN_STORAGE)}, page.token);
    location.replace(page ? page.path : "/web-pages/refused");
  });
</script>`;
