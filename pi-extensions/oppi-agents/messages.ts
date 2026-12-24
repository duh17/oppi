import { agentsPlugin } from "./plugin.ts";

export const messages = agentsPlugin.messages({
  en: {
    agents: "Agents",
    tickSee: "See and start agents",
    tickUse: "Start agents by name",
    /** A refusal, written where it is decided. */
    refused: (why: string) => why,

    subtitle: "Choose one to start a session with it",
    loading: "Loading…",
    tryAgain: "Try Again",
    none: "No agents yet",
    noneMore: "Your saved agents show here once Pi Roam offers one you may start.",
    cant: (why: string) => `Can't start. ${why}`,
    gone: "This agent isn't here",
    goneMore: "It was removed, or it isn't offered to you.",
    noProjects: (name: string) => `Can't start. There is no project you may start ${name} in.`,
    worksIn: "Works in",
    canDo: "Can do",
    without: "Starts without",
    canStart: "Can start",
    model: "Model",
    instructions: "Instructions",
    change: "To change this agent, edit this file or ask an agent to. New sessions take the change.",
    newSession: (name: string) => `New session with ${name}`,
    placeholder: (name: string) => `What should ${name} do?`,
    chooseProject: "Choose a project",
    projectIs: (name: string) => `Project: ${name}`,
    chooseFirst: "Choose a project below, then try again. Nothing was sent.",
    elsewhere: (name: string) => `${name} can't start in the project you came from.`,
    starting: (name: string) => `Starting ${name}…`,
    lost: "The connection to Pi Roam was lost before the session was ready. Nothing was sent.",
    startWith: "Start with an agent…",
  },
});
