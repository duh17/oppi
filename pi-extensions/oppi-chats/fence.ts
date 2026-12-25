// Which places the agents of a session may know of. Privacy goes one way: what a closed place holds is for agents inside it
// alone, and those may look out. Pi Roam is asked anew for each call, and once more right before the answer goes out. What it
// doesn't say counts as closed.

import { type Ctx, isChordError, PI_WORKSPACE, type SessionId, ThingsList, until, Workspace, type WorkspaceId } from "@earendil-works/pi-roam/v1";
import { MessagesKind } from "@earendil-works/pi-roam/v1/agent-to-agent";
import { Things } from "@earendil-works/pi-roam/v1/server";

/** `closed`: the places from the root down to one, itself among them, where Private is set; `network`: the Agent to agent in effect. */
type Where = { readonly closed: readonly string[]; readonly network: string | undefined };

/** Tells for one call; Pi Roam is asked once about each place. */
export class Fence {
  readonly #session: SessionId;
  readonly #root: Ctx;
  readonly #places = new Map<string, Promise<Where | undefined>>();
  constructor(session: SessionId, root: Ctx) {
    this.#session = session;
    this.#root = root;
  }

  #where(place: string): Promise<Where | undefined> {
    const where = this.#places.get(place) ?? this.#ask(place as WorkspaceId);
    this.#places.set(place, where);
    return where;
  }

  /** Undefined for a place that is gone. */
  async #ask(workspace: WorkspaceId): Promise<Where | undefined> {
    try {
      const [{ info }, { list }] = await Promise.all([this.#root.get(Workspace, { workspace }), this.#root.get(ThingsList, { workspace, kind: MessagesKind.name, from: "" })]);
      if (!info.value.present) return undefined;
      const { parent, private: closed } = info.value;
      const above = parent ? await this.#where(parent) : { closed: [] };
      if (above === undefined) return undefined;
      return { closed: closed ? [...above.closed, workspace] : above.closed, network: (await until(list, () => true, this.#root)).rows.findLast(({ hidden }) => !hidden)?.thing };
    } catch (error) {
      if (["forbidden", "gone", "invalid"].some((code) => isChordError(error, code as never))) return undefined;
      throw error;
    }
  }

  async #shows(place: string): Promise<boolean> {
    const [to, from, outside] = await Promise.all([this.#where(place), this.#where(this.#session), this.#where(PI_WORKSPACE)]);
    if (to === undefined || from === undefined || outside === undefined) return false;
    // Closed is where Private is set, and where agents have another Agent to agent than Global's, or none.
    return to.network !== undefined && (to.network === outside.network || to.network === from.network) && to.closed.every((door) => from.closed.includes(door));
  }

  /**
   * Whether chat `chat` may be named to the session's agents, by what its list said of it: one that nothing closes itself
   * stands where its place does, so a thousand chats take a question for each place.
   */
  async lets({ id, place, archived, private: closed }: Chat): Promise<boolean> {
    if (closed === "no") return this.#shows(place);
    // Of an archived one nobody says what else is set on it.
    return !archived && this.#shows(sessionOf(id));
  }

  /** The same right before an answer, asked of the chat itself. One that was archived counts only while it is: of one that is back, or deleted since, its answer doesn't say what is so now. */
  async shows(chat: Chat): Promise<boolean> {
    if (!chat.archived) return this.#shows(sessionOf(chat.id));
    const [now] = await (await this.#root.get(Things, {})).archivedOf({ workspaces: [sessionOf(chat.id) as string as WorkspaceId] }, this.#root);
    return now?.archived === true && this.lets(chat);
  }
}
type Chat = { readonly id: string; readonly place: string; readonly archived: boolean; readonly private: string };

/** The session of a chat's id: a subagent's is `<session>.<conversation>`. */
export const sessionOf = (id: string) => id.split(".")[0] as SessionId;
