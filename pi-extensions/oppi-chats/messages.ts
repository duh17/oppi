import { chatsPlugin } from "./plugin.ts";

/** The plugin's texts on Roam's own page. */
export const messages = chatsPlugin.messages({
  en: {
    title: "Other chats",
    note: "Agents find, list and read your other chats in this Pi. What they read goes into their own chat, and so to that chat's model provider, also to one you switch it to later. That can be another than the chat they read had. Whoever you let in to such a chat later reads there what its agent had read.",
    hidden: "Disabled here: agents here and below can't read other chats, unless it is turned on again further in.",
    read: "Read other chats, with your rights",
    readLine: "Agents here then read every chat that you may read yourself, archived ones too if you own this Pi. Chats in Private or closed places are held back, except from agents in the same place. Only from chats that are yours alone, and for what you asked. Nothing is changed. An agent that you made Admin of a place can turn this on there, or take away an \"off\". Needs the plugin Oppi.",
    /** A call in a chat. */
    searched: "Searched other chats",
    searchedFor: (words: string) => `Searched other chats for ${words}`,
    listed: "Listed other chats",
    readChat: "Read another chat",
    readNamed: (name: string) => `Read the chat ${name}`,
  },
});
