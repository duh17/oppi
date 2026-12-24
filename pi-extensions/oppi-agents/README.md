# Agents

Saved agents for Pi Roam: each has a role, a model, a thinking level and tools, and is started by its name. You start one in a project and it gets a session of its own there. An agent may start those you allow it to.

In development: the page on the desktop and starting by name work. The phone, who is working now and reports of results are not here yet.

## Your folder

The plugin reads one folder and never writes in it. Name it in `oppi.agents.json`, in Pi Roam's data folder (`pi-roam paths` says where that is):

```json
{ "folder": "/Users/ann/orchard" }
```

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
    "picker": { "offered": true, "whenAgentStarts": "subagent", "worksIn": ["/Users/ann/orchard-site"], "otherModels": ["openrouter/some-model"] }
  },
  "plugins": { "almanac": ["ann__almanac__tools"] }
}
```

| Field | What |
|---|---|
| `offered` | `false`: Pi Roam doesn't show or start it. So does no entry at all |
| `whenAgentStarts` | What it gets when another agent starts it: a `session` of its own, or a `subagent` in the other's session. You always get a session |
| `worksIn` | Full folder paths of projects, or `everywhere`: every project outside a closed one |
| `mayStart` | Whom it may start, by id. Its own file has to have `"subagent": true` |
| `otherModels` | Models an agent that starts it as a subagent may name, though their provider is neither this one's nor its own |
| `picture`, `chatStyle` | The name of a file in `pictures/`; `chat` or `full` |
| `plugins` | Beside `agents`: what a plugin in an agent's file is called in Pi Roam, by the namespaces of its tools. An agent with a tool list can't have `pi__control__plugins` or `pi__control__tools`: with them it could switch off what limits it |

A change counts for the next session; one at work keeps what it began with. When something is wrong with an agent, or two have one name, it can't start and the page says why. When `roam.json` can't be read, no agent is offered.

## Starting

- A session is made with the rights of whoever starts it. So an agent needs the role Editor in a project to start others there. It sees only the names and purposes of those it may start.
- After its role text each agent is told what it runs on, such as “You run on anthropic/claude-opus-5-6, thinking medium.”, for commit trailers. The line stays as it was at the start, also when the model is changed later.
- If the agent's model isn't offered in the project, nothing starts. Another one is never taken instead.
- A subagent is Pi Roam's own, started with its `spawn` tool and `agent`. Only its model, its thinking level and its folder may be others than saved. Another model has to be of its own provider, of the provider the starting agent runs on, or in `otherModels`: what an agent is told goes to nobody else without your word.
- **A closed project** is one with an Agent to agent of its own. An agent starts nothing into it or out of it, whatever role it has there.
- When Pi Roam stops in the middle of a start, the session is put away if nobody had written in it yet. Otherwise the start goes on, and its message arrives once.

## What is a wall, and what is not

- The tool list of an agent that starts nobody is kept by Pi Roam and holds without this plugin. An agent that may start others has no list, because Pi Roam takes the tools for it from every agent with one. It can also start subagents without a name, and change a subagent's tools and model afterwards.
- An agent with a shell can do what you can do on this computer: open any folder, change the files above, use your sign-in.
- A role text is a request. It stays with the session when the plugin is off. A subagent started without a name while the plugin is off gets the role text of the agent that started it.
- A model such as `anthropic/…` goes to the provider of that type that is nearest to the project, so to the sign-in the project has. A provider you added yourself is found by its name; whoever may add providers to a project decides where that name leads there.

## Tests

`npm test`, with the Node that Pi Roam brings (`node/bin/node` in its release): its SQLite can differ from yours. The page's tests run only with `PI_ROAM_BROWSER_TESTS=1 CHROMIUM_BIN=<Chrome>`.
