// What the server shares with this plugin: the side call's instructions, which the E2E faux model
// (`src/e2e-faux-provider.ts`) answers with scripted suggestions, and the model setting's file,
// which the Models page writes (`src/model-jobs.ts`). Imports nothing from `oppi/v1`, which only
// the plugin host resolves.

/** `~/.pi/agent/composer-suggestions.json`: `{ "model": "provider/model-id" }`. */
export const CONFIG_FILE = "composer-suggestions.json";

/** The side call's instructions. Its reply is one suggestion per line, or `NONE`. */
export const SUGGESTION_INSTRUCTIONS = `You predict what the user of a coding assistant will type next.
You get the user's last message and the assistant's reply. Write 1 to 3 short messages the user would plausibly send next.

Rules:
- Write as the user, to the assistant: "Run the tests", not "I will run the tests".
- 2 to 12 words each.
- Use the language of the user's last message.
- One message per line. No numbering, bullets, quotes, or Markdown.
- No thanks, praise, or small talk.
- If no next message is obvious, reply with exactly NONE.`;

/** The side call's instructions for a pending ask/input dialog. One answer per line, or `NONE`. */
export const ASK_SUGGESTION_INSTRUCTIONS = `You draft short custom answers the user might type to answer a coding assistant's question.
You get the question, any predefined option buttons already shown on the card, and recent context. Write 1 to 3 concrete custom answers the user would plausibly type instead of picking a button.

Rules:
- Write as the user's own concrete answer, not a question back (never "What should I do?" or "Which is better?").
- Do NOT repeat any of the shown option labels.
- 2 to 12 words each.
- Use the language of the question or the user's last message.
- One answer per line. No numbering, bullets, quotes, or Markdown.
- No thanks, praise, or small talk.
- If no custom answer makes sense, reply with exactly NONE.`;
