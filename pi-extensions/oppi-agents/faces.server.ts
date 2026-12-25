// The server's half of `faces.ts`: it follows the sessions the person has a role in, and works their agents out anew when
// those, the starts or the files change.

import { allow, constant, type Ctx, deny, type FacetHost, PI_WORKSPACE, type PiRoamPrincipal, reportError, RolePlaces, untilAborted } from "@earendil-works/pi-roam/v1";
import { ServerRuntime } from "@earendil-works/pi-roam/v1/server";
import { SessionWorkspace } from "@earendil-works/pi-roam/v1/sessions";
import { type FaceRows, Faces } from "./faces.ts";
import { agentFor, seenBy } from "./list.ts";
import { inRoam, isForbidden } from "./places.ts";
import { refusal } from "./refusal.ts";
import { Saved } from "./saved.ts";
import { Store } from "./store.ts";

export function serveFaces(host: FacetHost<PiRoamPrincipal>): void {
  host.serve(Faces, (_params, by, _admitted, self) => {
    const runtime = self.registry(ServerRuntime);
    const saved = self.registry(Saved);
    const store = self.get(Store, {});
    const rows = self.writable<FaceRows | null>(null);
    let changed = () => {};
    self.on(saved, () => changed());
    self.on(store.agents, () => changed());
    self.onLive(async (ctx) => {
      const follow = async (own: Ctx) => {
        const { list } = await own.get(RolePlaces, { under: PI_WORKSPACE, kind: SessionWorkspace.name, containers: false, makes: "", activity: false });
        const watch = await list.watch(own);
        watch.start(async () => changed());
        try {
          while (!own.abortSignal?.aborted) {
            const again = Promise.withResolvers<void>();
            changed = again.resolve;
            const read = saved.value?.last;
            if (read !== undefined) {
              const theirs = new Set(list.value.rows.map(({ workspace }) => workspace));
              const started = store.agents.value.filter(({ session }) => theirs.has(session));
              const used = new Set(started.map(({ agent }) => agent));
              const { seen } = await seenBy(runtime.value.host, read.agents.filter(({ id }) => used.has(id)), by, ctx as Ctx);
              const agents = seen.map(({ id, name, picture }) => ({ id, name, picture }));
              const now = { agents, sessions: started.filter(({ agent }) => agents.some(({ id }) => id === agent)).map(({ session, agent }) => ({ session, agent })) };
              if (JSON.stringify(now) !== JSON.stringify(rows.value)) rows.set(now);
            }
            await Promise.race([again.promise, untilAborted(own), watch.closed]);
          }
        } finally {
          await watch.stop();
        }
      };
      await inRoam(runtime.value.host, follow, ctx as Ctx, by).catch((error: unknown) => {
        // Let in nowhere: Roam shows them no session either.
        if (ctx.abortSignal?.aborted || isForbidden(error)) return;
        reportError("agents: the pictures of sessions", error, ctx);
      });
    });
    return {
      rows: self.derive([rows], ([now]) => now),
      picture: async ({ agent }, ctx) => {
        const read = await saved.value?.read();
        const file = read && (await agentFor(runtime.value.host, read, agent, by, ctx as Ctx))?.pictureFile;
        const picture = file === undefined ? undefined : await saved.value?.picture(file);
        if (picture === undefined || typeof picture === "string") throw refusal("There is no such picture.");
        return picture;
      },
    };
  }, { admit: (_params, principal) => constant(principal.kind === "person" ? allow({}) : deny("agents: only people")) });
}
