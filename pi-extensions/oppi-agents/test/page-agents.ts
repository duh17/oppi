// The made-up agents of the page's tests, and what the stand-in server does with them. Pi Roam bundles the plugin, so a test
// and the stand-in have this module twice and share one world.

import type { Agent, Picture, Start, Work } from "../contract.ts";

type World = {
  agents: Agent[];
  problem: string | null;
  mayMake: boolean;
  work: Work[];
  pictures: Record<string, Picture>;
  /** Asking for the list fails with these words. */
  listFails: string | undefined;
  /** What an answer waits for. */
  listWaits: Promise<void> | undefined;
  startWaits: Promise<void> | undefined;
  /** A start is refused with these words. */
  refuses: string | undefined;
  /** Each start that was asked for, in order. */
  asked: Start[];
  /** The sessions made, by their request. */
  sessions: Record<string, string>;
  /** What new sessions run on. */
  model: unknown;
};

export const world: World = ((globalThis as { oppiAgentsWorld?: World }).oppiAgentsWorld ??= { agents: [], problem: null, mayMake: true, work: [], pictures: {}, listFails: undefined, listWaits: undefined, startWaits: undefined, refuses: undefined, asked: [], sessions: {}, model: undefined });

type Project = Agent["projects"][number];
export type Projects = { readonly orchard: Project; readonly greenhouse: Project; readonly website: Project };

export function agentsOf({ orchard, greenhouse, website }: Projects): Agent[] {
  const everywhere = { worksIn: "Every project outside a closed one", projects: [greenhouse, orchard, website] };
  const agent = (id: string, name: string, purpose: string, more: Partial<Agent>): Agent => ({
    id, name, purpose, whenAgentStarts: "subagent", ...everywhere, mayStart: [], model: "Claude Sonnet 5.6", thinking: "Medium thinking", tools: ["Read files", "Run commands"], limits: "It can run commands, so these limits are rules, not walls.",
    instructions: `You are ${name}.\n\nSay what you did and what is left.`, changed: { by: "Ann", at: Date.UTC(2026, 10, 3, 9, 30) as Agent["version"] as never }, mayEdit: true, mayPutAway: true, version: 1, picture: "1", chatStyle: null, cant: null, ...more,
  });
  return [
    agent("gardener", "Gardener", "Takes one job in the orchard from the first look to the last check, and sends helpers where they are needed.", {
      whenAgentStarts: "session", model: "Claude Opus 5.6", tools: ["Read files", "Write files", "Run commands", "Ask you", "Start subagents"],
      mayStart: [{ id: "grafter", name: "Grafter" }, { id: "taster", name: "Taster" }, { id: "beekeeper", name: "Beekeeper" }],
      instructions: "You are Gardener. One job in the orchard is yours, from the first look to the last check.\n\n1. Walk the rows before you plan.\n2. Send a helper where one is enough.\n3. Say what you did, what you saw, and what is left.",
    }),
    agent("grafter", "Grafter", "Makes one change to a tree and shows that it holds.", { tools: ["Read files", "Write files", "Run commands"] }),
    agent("taster", "Taster", "Tries what others grew and says whether it is ripe.", {}),
    agent("beekeeper", "Beekeeper", "Answers one question about the orchard by going to look.", { picture: null, tools: ["Read files"], limits: null }),
    agent("seed-keeper", "Seed Keeper", "Keeps the list of seeds in order, and the shop page with it.", { worksIn: "Greenhouse, Website", projects: [greenhouse, website] }),
    agent("weather-watcher", "Weather Watcher", "Says each morning what the day will do to the blossoms.", { worksIn: "Orchard", projects: [], model: "cloud-nine", cant: "Its model, Cloud Nine, isn't signed in on this Pi." }),
  ];
}
