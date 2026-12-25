# Agents

Saved agents for Pi Roam: each has a role, a model, a thinking level and tools, and is started by its name. You start one in a project and it gets a session, a chat of its own, there. An agent may start those you allow it to, and hears by itself how that ended.

Pictures: [the page with Working now](https://github.com/duh17/oppi/blob/main/pi-extensions/oppi-agents/pictures/agents.png), [a result in a chat](https://github.com/duh17/oppi/blob/main/pi-extensions/oppi-agents/pictures/report.png).

## What you need

- Pi Roam 1.10 or newer, running, with a model provider signed in.
- A project to start an agent in. A chat in a folder is none: on the start page, choose **New project…** where it says "without a project".
- A folder with your agents. Three examples to begin with come with this plugin.

## Install

```sh
pi-roam plugin install npm:oppi-agents
```

If it answers "npm isn't available to this Pi", your Pi Roam was installed without npm. Take the download instead: [its commands](https://github.com/duh17/oppi/blob/main/docs/pi-roam.md#when-pi-roam-has-no-npm).

**First step:** bring a folder of agents. These commands copy the three examples to `~/agents` and tell Pi Roam where they are:

```sh
mkdir -p ~/agents ~/.config/pi/server/default
curl -fsSL https://github.com/duh17/oppi/releases/download/v0.61.0/oppi-agents-0.61.0.tgz | tar -xzf - -C ~/agents --strip-components=2 oppi-agents/example
echo '{ "folder": "~/agents" }' > ~/.config/pi/server/default/oppi.agents.json
```

Then open Pi Roam in your browser, choose **Coding** and press **Agents** in the sidebar. You see Foreman, Picker and Taster:

| Example | What it does |
|---|---|
| Foreman | Takes one job from the first look to the last check. It may start the other two |
| Picker | Makes one clear change and shows that it works |
| Taster | Tries what others made and says what is wrong with it |

They run on `anthropic/claude-opus-5-6`. If you have no such model, their pages say so: change the line `"model"` in the files `~/agents/agents/*.json`. The page shows the change at once.

**It works when** you choose Foreman, a project and a task, and a new session called "Foreman: …" answers.

## Settings

There is one file, `oppi.agents.json` in Pi Roam's config folder, with the full path of your folder, or one that begins with `~/`. For the default Pi the config folder is `~/.config/pi/server/default`; `pi-roam paths` names it for any other. `pi-roam config check` says whether the file was read. All else is in your folder.

## Remove

```sh
pi-roam plugin remove npm:oppi-agents
```

Your folder of agents and `oppi.agents.json` are yours and stay; delete them if you want. The sessions stay in their projects, each with the role it began with. In Pi Roam's data stay a list of the starts, which says who started which session, and the entry "Agents", shown as not available. They do nothing. Install the plugin again and the page is back.

## Your folder

The plugin reads this folder and never writes in it.

| In the folder | What it is |
|---|---|
| `agents/*.json`, `agents/standalone/*.json` | One agent each, with its role text beside it. The name of the file without `.json` is the agent's id |
| `roam.json` | Which of them Pi Roam offers, and how |
| `pictures/` | Their pictures, WebP or PNG, at most 1 MB, 1024 by 1024 pixels and 120 frames |

Each file is at most 1 MB and lies in the folder itself: a link isn't followed.

An agent's file:

```json
{
  "name": "Picker",
  "description": "Picks what is ripe in one row, and says what it left.",
  "instructions": { "mode": "append", "files": ["picker.md"] },
  "capabilities": { "tools": ["read", "bash", "edit"], "subagent": false, "plugins": ["almanac"] },
  "sessionDefaults": { "model": "anthropic/claude-opus-5-6", "thinkingLevel": "medium" }
}
```

It is the format of Oppi's saved agents. What Pi Roam has no counterpart for, such as an MCP server narrowed to some tools, the agent starts without, and its page says so. Its skills and `contextFiles` aren't read: skills and AGENTS.md come from the project.

`roam.json`:

```json
{
  "agents": {
    "grower": { "offered": true, "whenAgentStarts": "session", "worksIn": "everywhere", "mayStart": ["picker"], "picture": "grower.webp" },
    "picker": { "offered": true, "whenAgentStarts": "subagent", "worksIn": ["~/orchard-site"], "otherModels": ["openrouter/some-model"] }
  },
  "plugins": { "almanac": ["ann__almanac__tools"] }
}
```

| Field | What |
|---|---|
| `offered` | `false`: Pi Roam doesn't show or start it. So does no entry at all |
| `whenAgentStarts` | What it gets when another agent starts it: a `session` of its own, or a `subagent` in the other's session. You always get a session |
| `worksIn` | Full folder paths of projects, `~/` for your home folder, or `everywhere`: every project outside a closed one |
| `mayStart` | Whom it may start, by id. Its own file has to have `"subagent": true` |
| `otherModels` | Models an agent that starts it as a subagent may name, though their provider is neither this one's nor its own |
| `lasting` | `true`: a session you start with it yourself is named after it alone, for the one you keep |
| `picture`, `chatStyle` | The name of a file in `pictures/`; `chat` or `full` |
| `plugins` | Beside `agents`: what a plugin in an agent's file is called in Pi Roam, by the namespaces of its tools. An agent with a tool list can't have `pi__control__plugins` or `pi__control__tools`: with them it could switch off what limits it |

A change counts for the next session; one at work keeps what it began with. When something is wrong with an agent, or two have one name, it can't start and the page says why. So it does for one that works only in folders no project of yours has: it names the folder, and can start as soon as you make a project with it. When `roam.json` can't be read, no agent is offered.

## Starting

- A session is made with the rights of whoever starts it. So an agent needs the role Editor in a project to start others there. It sees only the names and purposes of those it may start.
- After its role text each agent is told what it runs on, such as “You run on anthropic/claude-opus-5-6, thinking medium.”, for commit trailers. The line stays as it was at the start, also when the model is changed later.
- If the agent's model isn't offered in the project, nothing starts. Another one is never taken instead.
- A subagent is Pi Roam's own, started with its `spawn` tool and `agent`. Only its model, its thinking level and its folder may be others than saved. Another model has to be of its own provider, of the provider the starting agent runs on, or in `otherModels`: what an agent is told goes to nobody else without your word.
- Another plugin, such as Schedules, can start an agent for you ([how](#for-other-plugins)): in your name, by the same rules as this page.
- **A closed project** is one with an Agent to agent of its own. An agent starts nothing into it or out of it, whatever role it has there.
- When Pi Roam stops in the middle of a start, the session is put away if nobody had written in it yet. Otherwise the start goes on, and its message arrives once.

## Results

An agent that started a session is told how that ended, without asking:

- It gets the last answer once the session, its subagents and the sessions it started itself have come to rest, or why it failed or was stopped. While a question there waits for you, nothing is told.
- When a session's own agent archives it, its answer is told first. When somebody else puts it away, the starter hears that alone: the answer can't be read any more.
- After a failure the session is watched on, until an answer has been told. A starter hears of three failures in a row at most, also when it starts a new session after each. So a provider without credit doesn't keep it awake. An answer, a word from you to the starter, or twelve hours begin the count anew. The page then says "Not told: three failures in a row".
- Nothing is told across a closed project, also when one of the two was moved or put away meanwhile, nor to a starter that has no role at the session any more. That is asked before the answer is read, and again right before it is sent, when the starter is awake. What isn't certain is withheld, and the page says "Report withheld" or "Not told". The answer itself is never stored by this plugin.
- Pi Roam makes a session Private when its agent gets a role outside of it, such as Editor in a project to start others there. Its starter is then let in no more, and isn't told of it either, until you give it a role in that session under Share.
- One moment is left: a session moved into a closed project in the few hundredths of a second that the sending itself takes is still told of.
- When whoever started it was put away, nobody is woken. The page says that too.
- In the chat a report is a card with the session's name, which opens it. Only the agent's model gets the session's id, to answer there.

Only sessions started by name are reported. What you do in such a session after its answer was told is yours.

## Who works now

The page begins with **Working now**: each session started with an agent, below whoever started it, with its subagents and whether it works, needs you, failed or is done. One that is done or was stopped leaves the list after an hour. A failed one stays until somebody writes to it or puts it away, and one that needs you until you answer. You see only sessions you may open.

A session of an agent has that agent's picture in Pi Roam's sidebar. The row stays Pi Roam's, with Pin and its menu; when another plugin draws these rows, ours adds nothing. A subagent started by name is called after its agent, "Picker: row 7", since Pi Roam has no place for a picture there.

## On the phone

With the Oppi plugin (`oppi-roam`) beside it, the Oppi app lists the same agents, shows each one's page and starts sessions with them, from the Agent button too. There a person may choose another model or thinking level for a session; whichever it is, the app asks first if they haven't allowed its provider yet. Nothing about an agent can be changed there.

## What is a wall, and what is not

- The tool list of an agent that starts nobody is kept by Pi Roam and holds without this plugin. An agent that may start others has no list, because Pi Roam takes the tools for it from every agent with one. It can also start subagents without a name, and change a subagent's tools and model afterwards.
- An agent with a shell can do what you can do on this computer: open any folder, change the files above, use your sign-in.
- Any plugin you install can start your agents in your name, as it can do everything else you can.
- A role text is a request. It stays with the session when the plugin is off. A subagent started without a name while the plugin is off gets the role text of the agent that started it.
- A model such as `anthropic/…` goes to the provider of that type that is nearest to the project, so to the sign-in the project has. A provider you added yourself is found by its name; whoever may add providers to a project decides where that name leads there.

## For other plugins

Your plugin can start a person's saved agents through the registry `oppi.agents.launch`. It keeps working as described here, in its version 1; every other registry of `oppi.agents` changes without notice. Read it at each use, by its name, and go on without agents where it isn't there: your plugin needs neither this one's code nor this one installed.

```ts
const Launch = plugin("oppi.agents").registry<never, Launching | undefined>("launch", { version: 1 });
const launch = runtime.value.host.usableRegistry(Launch)?.value; // runtime: self.registry(ServerRuntime)

const [picker] = (await launch?.agents({ person, projects: [project] }, ctx)) ?? [];
// Show the person `picker.name`, `picker.model` and `picker.provider.name`. Keep `picker.id` and `picker.provider` with their yes.
const answer = await launch.start({ agent: picker.id, project, person, request: `acme.recipes:${order}`, about: "Pancakes", provider: picker.provider }, ctx);
if ("refused" in answer) return tell(person, answer.refused);
await (await ctx.get(SessionControl, { session: answer.session })).send({ text, author, requestId: order }, ctx);
```

- **`agents({ person, projects })`** answers those `person` may start now in each of `projects`, or in every project of theirs without it: `project`, `id`, `name`, `model` as its file has it (`anthropic/claude-…`), `provider` as `{ id, type, name }`, and `runsOn`, the `ModelChoice` it gets there. `provider.id` is Pi Roam's thing, and `type` what stands before the slash. An agent that can't start, or whose model isn't offered there, isn't in it.
- **`start({ agent, project, person, request, about, provider, model })`** makes the session as `person`, with what Pi Roam lets them do at that moment, and with the agent's role, model, thinking level and tools. It sends nothing: the first message is yours. It answers `{ session }`, or `{ refused }` with whole sentences for a person. Anything else that goes wrong is thrown.
- `provider`: the agent starts only while it runs on this one. If it runs on another now, `refused` comes with that one as `provider`. Ask the person again: never pass on what `agents` says now by yourself. `model`, from a `ModelChoice`, asks for exactly that model too.
- `request`: the same again answers the same session, also after a stop in the middle, and also when the agent's file was changed since. Begin it with your plugin's name: all plugins and people share these. The page's own requests are apart. Asked for another agent, project, person, provider or model, it puts the first session away and starts another; if somebody has written in the first, it is refused.
- **`giveUp({ request })`** puts away the session of a request nobody has written in, and forgets the request, so that it can start another. Call it when you drop something you had asked a start for and don't know its session, such as after a stop: no empty "Picker: Pancakes" stays behind then. End your call of `start` before: a start already under way goes on and is waited for. A session somebody has written in stays.
- `about` names the session after the agent, "Picker: Pancakes".
- An agent the person may not see is refused like one that isn't there. Nobody is told of the session's end.
- The registry appears a moment after Pi Roam's start. Whoever has something due then waits for it a while.

## Tests

In a checkout of [the repository](https://github.com/duh17/oppi/tree/main/pi-extensions/oppi-agents), not in the installed package: `npm test`, with the Node that Pi Roam brings (`node/bin/node` in its release): its SQLite can differ from yours. The page's tests run only with `PI_ROAM_BROWSER_TESTS=1 CHROMIUM_BIN=<Chrome>`.
