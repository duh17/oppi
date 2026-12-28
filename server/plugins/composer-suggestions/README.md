# composer-suggestions

A built-in Oppi plugin, off by default. After each turn of a durable chat that ends with a reply, it asks a small model for 1 to 3 short messages you would plausibly send next, 2 to 12 words each, in the language of your last message. When a pending single-question `ask` (with custom answers allowed) or `input` dialog appears mid-turn—including single-field MCP elicitation forms that accept a typed answer—it drafts 1 to 3 concrete custom answers instead, avoiding the card's own option labels. The app shows them as chips right above the empty composer. A tap puts the text in the composer to edit; it never sends.

It fills Oppi's generic composer suggestions slot (`oppiHost().composerSuggestions`, see [Plugins](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/extensions/plugins.md#suggest-next-messages)), so it is also a small example of that API.

## Turn it on

**Extensions → composer-suggestions → Enabled** in the app, or `oppi extensions enable composer-suggestions`. New durable sessions pick it up at once; an open one at its next attach or `/reload`.

## When it suggests

One side call after each turn, plus one side call per live typed-answer dialog (a single-question `ask` with custom answers allowed, an `input` dialog, or a single-field MCP elicitation form that allows custom text), started asynchronously; the turn and dialog never wait for it. Dialog calls run best-effort when the dialog arrives while attached and are not replayed across reconnects or restarts. No call when:

- the session is a subagent: its parent's chat is where you type;
- the turn ended on a tool round rather than a reply, its reply failed or was stopped, or the reply has no text;
- the tool round right before the reply asked you something through `ask`, or a dialog still waits on you at `afterRun`;
- a pending dialog does not accept a single-question typed answer (multi-question `ask`, approvals/`confirm`, fixed-option `select` or `ask` with `allowCustom: false`, `editor`);
- the model answers `NONE`, or no line of its answer is 2 to 12 words (or, for an ask, all lines duplicate a shown option label).

Turn-scoped suggestions belong to the turn they follow: your next message takes them down, and a slow answer that arrives after you wrote again is dropped. Request-scoped suggestions belong to that pending ask/input: answering, cancelling, or letting the request expire takes them down. Short chats are not skipped: the first reply of a chat is often where a next step is clearest.

## What is sent, and to whom

The side call goes only to a model of your own configured providers, with no tools:

- **After a turn:** the instructions in [`contract.ts`](contract.ts), the last 1,500 characters of your last message (without the comments block the server adds before it), and the last 3,000 characters of the reply's text.
- **For a pending typed-answer dialog** (single-question `ask` with custom answers allowed, `input`, or a single-field MCP elicitation form accepting custom text): the ask instructions in [`contract.ts`](contract.ts), the last 1,500 characters of your last message and up to 3,000 characters of the latest assistant text (if any), the question and optional context (together capped at the last 3,000 characters), and the shown option labels (capped at the first 1,000 characters).

Nothing else of the chat (earlier turns, tool calls, files) is sent, and nothing is stored beyond the suggestions themselves.

## Choose the model

`~/.pi/agent/composer-suggestions.json`:

```json
{ "model": "anthropic/claude-haiku-5-5" }
```

Or point it at a local model (such as `omlx/<id>`, or any OpenAI-compatible provider configured in `~/.pi/agent/models.json`):

```json
{ "model": "omlx/qwen4-35b-a3b" }
```

Thinking is off for the side call, so reasoning models spend the output cap on suggestions rather than reasoning tokens. `model` is `provider/model-id`, read before each side call. Without the file, the plugin picks a model the way [`auto-name`](../auto-name/README.md#choose-the-model) does: the cheapest small model of the session's provider (non-reasoning first; an id with `haiku`, `flash`, `mini`, `nano`, `lite`, or `small`), else the session's own model. OpenAI Codex models cannot answer a plain completion: set this file for a Codex session. Every failed or empty result (unavailable model, timeout, error, `NONE`, or a reply that parses to no suggestion) logs to stderr; there is no fallback to a model you did not name.

## Cost per call

One call runs after each eligible turn, and one extra call runs for each pending typed-answer dialog (including single-field MCP elicitation forms that allow custom text).

A turn call sends at most about 1,400 input tokens (instructions, 1,500 + 3,000 characters of English) and 160 output tokens; a dialog call adds the question, context (up to 3,000 characters), and shown option labels (up to 1,000 characters), for a ceiling of about 2,500 input tokens in English and 160 output tokens. A typical call sends a few hundred input tokens and gets back about 30. With pi-ai's prices for the default small models (per million tokens, input / output):

| Session provider | Default model           | Price         | Typical call  | At most (turn / dialog) |
| ---------------- | ----------------------- | ------------- | ------------- | ----------------------- |
| Anthropic        | `claude-haiku-5-5`      | $0.10 / $0.50 | about $0.0001 | about $0.0002 / $0.0003 |
| OpenAI           | `gpt-4o-mini`           | $0.15 / $0.60 | about $0.0001 | about $0.0003 / $0.0005 |
| Google           | `gemini-2.5-flash-lite` | $0.10 / $0.40 | about $0.0001 | about $0.0002 / $0.0003 |

Text in a script without spaces, such as Chinese, takes about one token per character, so its ceiling is about 4,500 input tokens per turn call and 8,500 per dialog call (still around $0.001 on these models). A session whose provider has no small model falls back to its own model at that model's price, with no prompt cache: on a $3 / $15 model a call costs up to about $0.007 (turn) or $0.010 (dialog). Set a small model in the config file to avoid that.

Subagent sessions never make the call.
