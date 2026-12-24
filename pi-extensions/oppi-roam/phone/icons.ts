// The phone's side of project icons: the person's own object for them (`icons/`), in Oppi's words for an icon
// (`IconChoice`), so the app's picker and icon view serve here too.

import { type Ctx, checkValue, type WorkspaceId } from "@earendil-works/pi-roam/v1";
import type { HttpRequest, HttpResponse } from "@earendil-works/pi-roam/v1/server";
import { PICTURE_MAX, PictureId, PlainIcon, ProjectIcons } from "../icons/contract.ts";
import type { JsonRecord } from "../core/oppi.js";
import { bytesAnswer } from "./files.ts";
import { refused } from "./follow.ts";
import { placesNow } from "./places.ts";

/**
 * `PUT` an `IconChoice`, or a picture's bytes (`Content-Type: image/…`); `DELETE` goes back to the folder. Answers the
 * icon. A refusal says why to somebody who has the place in their list; to anybody else there is no such place.
 */
export async function chooseIcon(request: HttpRequest, ctx: Ctx): Promise<JsonRecord> {
  const project = (request.params.workspace ?? "") as WorkspaceId;
  try {
    return await choose(request, project, ctx);
  } catch (error) {
    if (!refused(error) || !(await placesNow(ctx)).has(project)) throw error;
    throw new Error("You can't change this icon: that takes the role Editor in the project.");
  }
}

async function choose(request: HttpRequest, project: WorkspaceId, ctx: Ctx): Promise<JsonRecord> {
  const icons = await ctx.get(ProjectIcons, {});
  if (request.method === "PUT" && request.headers.get("content-type")?.startsWith("image/")) {
    const parts: Uint8Array[] = [];
    for await (const part of request.body(PICTURE_MAX)) parts.push(part);
    return { icon: { kind: "image", assetId: await icons.choosePicture({ project, picture: Buffer.concat(parts) }, ctx) } };
  }
  const { kind, value, name } = request.method === "DELETE" ? { kind: "default" } : (((await request.json()) ?? {}) as JsonRecord);
  // A symbol's idle motion (`effect`) is not kept: the page has none.
  const icon = kind === "emoji" ? { kind, value } : kind === "symbol" ? { kind, name } : null;
  if ((icon === null && kind !== "default") || checkValue(PlainIcon, icon) !== undefined) throw new Error("An icon is an emoji, a symbol or a picture. Send a Genmoji as a picture.");
  await icons.choose({ project, icon: icon as PlainIcon }, ctx);
  return { icon: icon ?? { kind: "default" } };
}

/** A picture some project of this person has; the name is its content's, so it never changes. */
export async function pictureOf(picture: string, ctx: Ctx): Promise<HttpResponse | undefined> {
  if (checkValue(PictureId, picture) !== undefined) return undefined;
  return bytesAnswer("image/png", await (await ctx.get(ProjectIcons, {})).picture({ picture }, ctx));
}
