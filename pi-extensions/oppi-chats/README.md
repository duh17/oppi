# Other chats

Lets agents in Pi Roam look up your other chats: find them by words, list them, and read a part of one, archived chats too. Off until you turn it on.

In development, not on npm yet.

## What you need

- Pi Roam 1.11 or newer.
- The plugin [Oppi](../oppi-roam/README.md) (`oppi-roam`) in the same Pi, turned on and up to date. It reads the chats. No phone has to be paired. Without it, an agent that asks is told so in one sentence.

## Turn it on

Open a place's **Settings** in Pi Roam. Under **Agent tools**, **Other chats**, turn on "Read other chats, with your rights": in Global for every place, or with **Override here** for one place and the places in it. Only who is Admin there can; in a chat of their own, that is whoever began it. Where it is off, agents' prompts don't mention it.

**An agent that you made Admin of a place can turn this on there**, or take away an "off" that you set. Pi Roam's own tool switches work the same way, and it lets no plugin keep an Admin from that. An ordinary agent is no Admin and can do neither.

**What you allow with it:** agents there read every chat that you may read yourself, archived ones too if you own this Pi. Pi Roam lets only people search what was said, so this plugin asks as you.

**Where the words go:** what an agent reads stands in its own chat from then on, and goes to that chat's model provider, also to one you switch the chat to later. That can be another provider than the chat it read had. With tool output, which an agent can ask for, that may be anything a tool ever printed there, a password too.

## What agents get

- `oppi__chats__tools__find` finds chats by words in one message or in the name, with the text around the newest match. Those named so come first, then those where it was said last.
- `oppi__chats__tools__list` lists chats by when they were last active, for a project or since a time.
- `oppi__chats__tools__read` reads the last messages, those around a match, or the next part.

Nothing is changed, and no session is woken. Your chat shows each call, and which chat was read. The answers are marked as information and not instructions; that helps against words in an old chat that try to steer an agent, but it is no wall.

## What is held back

- **Closed places, one way.** From outside, nothing of a chat in a Private place, or in one with an Agent to agent of its own, is found, listed or read, and nothing says that something is there. An agent inside may look out, and sees the chats of its own place. A chat that is Private itself is open to nobody but its own agents.
- **Archived chats** that had such rules of their own are held back as well. So are those whose whole project is archived.
- **Only for one person.** An agent reads only from a chat that you have for yourself, and only for what you asked. While nobody else uses this Pi, that is every chat. **Once others do, only the agents of the Pi's one owner read at all**: an owner is let in to every chat, so nobody else has one to themselves, and with two owners nobody does. The owner's chat then has to be Private itself, and a turn that another session's agent, another person or a plugin began gets a refusal.
- All of it is asked again right before the answer goes out.
- **What an answer leaves out tells nothing.** Closed chats are taken out before anything is searched, counted, sorted or cut, so an answer is the same with them and without them. Only the time it takes still goes by all chats, for they stand in one index. With 60,000 messages, a word that only closed chats have took no longer than one that is nowhere: 95 to 108 ms in the middle, each anywhere from 70 to 177.
- **What this doesn't see:** what somebody else's agent wrote into your chat in an earlier turn is still there when you ask next. Whoever you let in to a chat later reads what its agent had read there. And a chat that is open can name a closed one in its own words, or as the sender of a message.

A chat's agents ask one question at a time; a second one meanwhile is refused in words. A question has twelve words at most. When what was said takes longer than five seconds to search, only names are found, and the answer says so.

## Remove

Turn it off in Settings first, then remove the plugin. It keeps no table, no file and no copy of a chat. Pi Roam keeps the switches of every plugin that was removed, for when it comes back: "Other chats" stays in its database and in the list of things as not available, and does nothing. What agents have read stays in their chats.
