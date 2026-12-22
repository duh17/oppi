// Changes to a session's row: its name, and putting it away.

import { type Ctx, Workspace, type WorkspaceId, withTicks } from "@earendil-works/pi-roam/v1";
import { allowed, listing } from "./sessions.ts";

export async function rename(ctx: Ctx, session: string, name: string): Promise<void> {
  const trimmed = name.trim();
  if (trimmed === "") throw new Error("A session needs a name.");
  const held = allowed(withTicks(await ctx.get(Workspace, { workspace: session as WorkspaceId }), "rename"), "rename it");
  await held.setName({ name: trimmed }, ctx);
}

/** Archives the session: Roam keeps it, and a person can restore it there. */
export async function archive(ctx: Ctx, session: string): Promise<void> {
  const row = (await listing(ctx)).sessions.find((each) => each.row === session);
  if (row === undefined) throw new Error("This session is gone.");
  const parent = allowed(withTicks(await ctx.get(Workspace, { workspace: row.parent }), "move"), "archive it");
  await parent.archiveWorkspace({ workspace: session as WorkspaceId, archived: true }, ctx);
}
