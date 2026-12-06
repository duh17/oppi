# composer-suggestions

A built-in Oppi plugin, off by default. After each turn of a durable chat that ends with a reply, it asks a small model for 1 to 3 short messages you would plausibly send next, 2 to 12 words each, in the language of your last message. The app shows them as chips right above the empty composer while the chat is idle. A tap puts the text in the composer to edit; it never sends.

It fills Oppi's generic composer suggestions slot (`oppiHost().composerSuggestions`, see [Plugins](../../../docs/extensions/plugins.md#suggest-next-messages)), so it is also a small example of that API.

## Turn it on

**Extensions → composer-suggestions → Enabled** in the app, or `oppi extensions enable composer-suggestions`. New durable sessions pick it up at once; an open one at its next attach or `/reload`.

## When it suggests

One side call after each turn, started when the turn has ended; the turn never waits for it. No call when:

- the session is a subagent: its parent's chat is where you type;
- the turn ended on a tool round rather than a reply, its reply failed or was stopped, or the reply has no text;
- the tool round right before the reply asked you something through `ask`, or a question or dialog still waits on you;
- the model answers `NONE`, or no line of its answer is 2 to 12 words.

Suggestions belong to the turn they follow. Your next message takes them down, and a slow answer that arrives after you wrote again is dropped. Short chats are not skipped: the first reply of a chat is often where a next step is clearest.

## What is sent, and to whom

The side call goes only to a model of your own configured providers, with no tools:

- the instructions in [`contract.ts`](contract.ts);
- the last 1,500 characters of your last message, without the comments block the server adds before it;
- the last 3,000 characters of the reply's text.

Nothing else of the chat (earlier turns, tool calls, files) is sent, and nothing is stored beyond the suggestions themselves.

## Choose the model

`~/.pi/agent/composer-suggestions.json`:

```json
{ "model": "anthropic/claude-haiku-5-5" }
```

`model` is `provider/model-id`, read at each turn. Without the file, the plugin picks a model the way [`auto-name`](../auto-name/README.md#choose-the-model) does: the cheapest small model of the session's provider (non-reasoning first; an id with `haiku`, `flash`, `mini`, `nano`, `lite`, or `small`), else the session's own model. OpenAI Codex models cannot answer a plain completion: set this file for a Codex session. A configured model that is not available makes no call and logs once; there is no fallback to a model you did not name.

## Cost per turn

At most about 1,400 input tokens (instructions, 1,500 + 3,000 characters of English) and 160 output tokens; a typical turn sends a few hundred and gets back about 30. With pi-ai's prices for the default small models (per million tokens, input / output):

| Session provider | Default model           | Price         | Typical turn  | At most       |
| ---------------- | ----------------------- | ------------- | ------------- | ------------- |
| Anthropic        | `claude-haiku-5-5`      | $0.10 / $0.50 | about $0.0001 | about $0.0002 |
| OpenAI           | `gpt-4o-mini`           | $0.15 / $0.60 | about $0.0001 | about $0.0003 |
| Google           | `gemini-2.5-flash-lite` | $0.10 / $0.40 | about $0.0001 | about $0.0002 |

Text in a script without spaces, such as Chinese, takes about one token per character, so its ceiling is about 4,500 input tokens (still under $0.001 on these models). A session whose provider has no small model falls back to its own model at that model's price, with no prompt cache: on a $3 / $15 model a turn costs up to about $0.007. Set a small model in the config file to avoid that.

Subagent sessions never make the call.
