// A real browser on a test's Pi Roam, signed in as Ann.

import { SIGN_IN_STORAGE } from "@earendil-works/pi-roam/v1";
import { Browser, DESKTOP } from "@earendil-works/pi-roam/v1/testing";
import { SignIns } from "@earendil-works/pi-roam/v1/server/sign-in";
import type { Roam } from "./roam.ts";

/** `pi`: the id an address names Global by. */
export async function signedIn(r: Roam): Promise<{ browser: Browser; pi: string }> {
  const { person, name } = r.ann;
  const { token } = await r.as(undefined, async (ctx) => (await ctx.get(SignIns, {})).issue({ person, name, provider: "test", subject: person, label: "page test", kind: "browser" }, ctx));
  const pi = await r.place("", async (place) => place.info.value.workspace);
  const browser = await Browser.start();
  await browser.size(DESKTOP);
  await browser.open(`http://127.0.0.1:${r.server.port}/_pi-roam/signed-in`);
  await browser.evaluate(`localStorage.setItem(${JSON.stringify(SIGN_IN_STORAGE)}, ${JSON.stringify(token)})`);
  return { browser, pi };
}
