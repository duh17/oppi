// Who may read an archived chat. Pi Roam lets nobody, and tells only to whom its archive would show the chat
// (`ArchivedPlace`): anyone a restore would give some role at that place. That isn't who could read it, for the chat
// itself may be closed to them ("None" on it), which nobody can ask about while it is archived. So it is for owners of the
// Pi alone: they are its Admins, whom neither Private nor None keeps from any chat.

import { ArchivedPlace, type Ctx, isChordError, Me, type WorkspaceId } from "@earendil-works/pi-roam/v1";
import { Gone, isGone, refused } from "../phone/follow.ts";

/** Whether `ctx`'s person is an owner of the Pi now. */
export async function owns(ctx: Ctx): Promise<boolean> {
  const me = (await ctx.get(Me, {})).me.value;
  return me.kind === "person" && me.owner;
}

export type Archived = {
  /** The place a restore brings it back to. */
  readonly parent: string;
  readonly name: string;
  /** Calls `lost` once when it is restored, deleted, or no more the person's; until `ctx` ends or it is stopped. */
  follow(lost: () => void): Promise<() => void>;
};

/** Archived chat `session` for `ctx`'s person, asked of Pi Roam now. Throws `Gone`, the same whatever the reason. */
export async function archivedAt(ctx: Ctx, session: string): Promise<Archived> {
  if (!(await owns(ctx))) throw new Gone();
  const place = await ctx.get(ArchivedPlace, { workspace: session as WorkspaceId }).catch((error: unknown) => {
    throw refused(error) || isChordError(error, "invalid") || isChordError(error, "gone") ? new Gone() : error;
  });
  const { parent, name } = { parent: place.parent.value as string, name: place.name.value };
  // A holder being denied sees no parent.
  if (parent === "") throw new Gone();
  return {
    parent,
    name,
    follow: async (lost) => {
      let told = false;
      const tell = () => {
        if (!told) lost();
        told = true;
      };
      const watches = await Promise.all([place.parent.watch(ctx), (await ctx.get(Me, {})).me.watch(ctx)]);
      const [where, me] = watches;
      const mine = (now: typeof me.value) => now.kind === "person" && now.owner;
      where.start(async (call) => {
        if (call.kind !== "value" || call.value === "") tell();
      });
      me.start(async (call) => {
        if (call.kind !== "value" || !mine(call.value)) tell();
      });
      // It may have changed before it was watched.
      if (where.value === "" || !mine(me.value)) tell();
      for (const { closed } of watches)
        void closed.then(({ kind }) => {
          if (kind !== "stopped" && kind !== "aborted") tell();
        });
      return () => void Promise.all(watches.map((watch) => watch.stop()));
    },
  };
}

/** For a chat Pi Roam refused with `error`: what `read` gives of it as an archived one, or that refusal when it is none. */
export async function orArchived<T>(error: unknown, read: () => Promise<T>): Promise<T> {
  if (!isGone(error)) throw error;
  try {
    return await read();
  } catch (other) {
    throw isGone(other) ? error : other;
  }
}

/** What `read` gives of archived chat `session`, for a person who may read it before and also after: it takes a while. */
export async function guarded<T>(ctx: Ctx, session: string, read: (at: Archived) => Promise<T>): Promise<T> {
  const value = await read(await archivedAt(ctx, session));
  await archivedAt(ctx, session);
  return value;
}
