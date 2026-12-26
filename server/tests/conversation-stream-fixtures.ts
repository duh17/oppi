import { fileURLToPath } from "node:url";
import type {
  ClientMessage,
  ConversationEntryView,
  ConversationStreamAttach,
  ConversationStreamDetach,
  ConversationStreamOlder,
  ConversationStreamServerMessage,
  ThingBlock,
} from "../src/types.js";
import { previewToolOutput } from "../src/shared/durable-conversation-view.js";
import { mapRef } from "./mcp-apps-fixtures.js";
import { serializeProtocolFixture } from "./protocol-fixtures.js";

// Experimental durable conversation stream (capabilities.conversationStream v3).
// Kept apart from server-messages.json: those examples must all decode as known
// focused-stream events in the Apple client, which reads this stream with its own models.
// The server examples of conversation 3 are one ordered sequence: the Apple replica test
// applies them in this order and checks the result of every op kind. The `live_` examples are
// a second sequence on the same socket: the live tail of conversation 5, a subagent of 3.

export const CONVERSATION_STREAM_SNAPSHOT_FILE = fileURLToPath(
  new URL("../../protocol/conversation-stream.json", import.meta.url),
);
export const CONVERSATION_STREAM_FIXTURE_DESCRIPTION =
  "Experimental durable conversation stream frames — updated by npm run protocol:fixtures:update";

const usage = {
  input: 668,
  output: 68,
  cacheRead: 0,
  cacheWrite: 668,
  totalTokens: 1404,
  cost: { input: 0.002, output: 0.001, cacheRead: 0, cacheWrite: 0, total: 0.003 },
};

const userEntry: ConversationEntryView = {
  id: 8,
  kind: "pi.user",
  model: [
    {
      role: "user",
      // A user message with a photo: the server stores the image and the stream carries the
      // reference, never the bytes (see `storeMessageImages`).
      content: [
        { type: "text", text: "List the files" },
        {
          type: "image",
          mimeType: "image/png",
          attachment: {
            kind: "image",
            id: "att_user_AbCdEfGhIjKl",
            mimeType: "image/png",
            sessionId: "test-session-1",
            fileName: "user-image.png",
            sizeBytes: 68,
            storageKey: "test-session-1/att_user_AbCdEfGhIjKl.png",
            sha256: "6f7a3fbcdb3d8b4a2bcd6cb9f9b0c2b1a9f9bb0a2c55d3f7d3c53e6f0c1b9a7d",
            width: 1,
            height: 1,
          },
        },
      ],
      timestamp: 1_791_650_000_000,
    },
  ],
};

const toolCallEntry: ConversationEntryView = {
  id: 9,
  kind: "pi.assistant",
  model: [
    {
      role: "assistant",
      content: [{ type: "toolCall", id: "call-1", name: "bash", arguments: { command: "ls" } }],
      stopReason: "toolUse",
      timestamp: 1_791_650_001_000,
    },
  ],
  toolCalls: {
    "call-1": {
      callSegments: [
        { text: "$ ", style: "bold" },
        { text: "ls", style: "accent" },
      ],
      inputPresentation: { fields: { command: { role: "command", language: "bash" } } },
      outputPresentation: { kind: "terminal" },
    },
  },
};

const toolResultEntry: ConversationEntryView = {
  id: 10,
  kind: "pi.tool-result",
  model: [
    {
      role: "toolResult",
      toolCallId: "call-1",
      toolName: "bash",
      content: [{ type: "text", text: "README.md\nsrc\n" }],
      isError: false,
      timestamp: 1_791_650_002_000,
    },
  ],
  toolResult: {
    resultSegments: [{ text: "2 lines", style: "muted" }],
    outputPresentation: { kind: "terminal" },
    outputAvailability: { complete: true },
  },
};

// What `previewToolOutput` sends for a result whose text is longer than `previewBytes` (16).
const previewResultEntry = previewToolOutput(
  {
    id: 2,
    kind: "pi.tool-result",
    model: [
      {
        role: "toolResult",
        toolCallId: "call-0",
        toolName: "bash",
        content: [{ type: "text", text: "line 1\nline 2\nline 3\nline 4" }],
        isError: false,
        timestamp: 1_791_649_990_000,
      },
    ],
    toolResult: {
      resultSegments: [{ text: "4 lines", style: "muted" }],
      outputPresentation: { kind: "terminal" },
      outputAvailability: { complete: true },
    },
  },
  16,
);

const answerEntry: ConversationEntryView = {
  id: 11,
  kind: "pi.assistant",
  model: [
    {
      role: "assistant",
      content: [{ type: "text", text: "There are two entries." }],
      stopReason: "stop",
      timestamp: 1_791_650_003_000,
    },
  ],
};

const failureCard = {
  title: "Run failed",
  body: "Provider overloaded",
  accent: "error",
  at: 1_791_650_004_000,
} as const;

const cardEntry: ConversationEntryView = {
  id: 12,
  kind: "oppi.failure",
  card: { kind: "custom", ...failureCard },
};

/** An attempt a restart interrupted; hidden once its generation retries. */
const partialEntry: ConversationEntryView = {
  id: 13,
  kind: "pi.assistant",
  model: [
    {
      role: "assistant",
      content: [{ type: "text", text: "There are tw" }],
      stopReason: "aborted",
      timestamp: 1_791_650_003_500,
    },
  ],
};

const inputCardEntry: ConversationEntryView = {
  id: 21,
  kind: "pi.user",
  card: {
    kind: "custom",
    title: "Background job 3",
    status: "completed",
    body: "npm test",
    fields: [{ label: "Result", value: "Exit 0" }],
    accent: "success",
    output: { kind: "terminal", offset: 0, length: 12, command: "npm test" },
    at: 1_791_650_006_000,
  },
  inputCard: true,
};

/** An answered question: what was picked, with its picture, and the remark. */
const answeredEntry: ConversationEntryView = {
  id: 29,
  kind: "pi.user",
  card: {
    kind: "custom",
    title: "Which icon?",
    status: "You answered",
    body: "Glass house (“Darker”)",
    answers: [
      {
        picked: ["Glass house"],
        remark: "Darker",
        file: { kind: "picture", name: "house.png", size: 4_096, path: "art/house.png" },
      },
    ],
    at: 1_791_650_007_000,
  },
  inputCard: true,
};

/** A child's report: who sent it and how its run ended; the text after `textOffset` shows. */
const reportEntry: ConversationEntryView = {
  id: 24,
  kind: "oppi.agent-message",
  model: [
    {
      role: "user",
      content: "[session Review (child-session-1) finished, no reply needed] Verdict: correct.",
      timestamp: 1_791_650_008_000,
    },
  ],
  origin: {
    kind: "session",
    sessionId: "child-session-1",
    name: "Review",
    intent: "report",
    outcome: "done",
  },
  textOffset: 61,
};

/** A fresh start: the reset's hand-off shows as its card, not as the person's message. */
const resetEntry: ConversationEntryView = {
  id: 25,
  kind: "pi.reset",
  card: {
    kind: "custom",
    title: "Fresh start",
    status: "hand-off",
    body: "Notes: the release branch is cut.",
    accent: "info",
    at: 1_791_650_009_000,
  },
};

/** A message from a chat view: the server stamps `kind: "view"` and hides its header by `textOffset`. */
const viewMessageEntry: ConversationEntryView = {
  id: 26,
  kind: "oppi.agent-message",
  model: [
    {
      role: "user",
      content: "From the Work view:\n\nLooks good: w12/a3",
      timestamp: 1_791_650_010_000,
    },
  ],
  origin: {
    kind: "view",
    sessionId: "test-session-1",
    name: "Work",
    intent: "message",
    view: "acme.work",
  },
  textOffset: 21,
};

/**
 * A plugin's message (Pi Roam), then the same entry once more with the name its plugin has it shown from:
 * an entry the app has already is drawn anew.
 */
const pluginMessageEntry: ConversationEntryView = {
  id: 29,
  kind: "oppi.agent-message",
  model: [{ role: "user", content: "Look at the pear rows.", timestamp: 1_791_650_013_000 }],
  origin: {
    kind: "view",
    sessionId: "test-session-1",
    name: "Schedules",
    intent: "message",
    view: "oppi.schedule",
    source: "Schedules",
  },
};
const namedPluginMessageEntry: ConversationEntryView = {
  ...pluginMessageEntry,
  origin: {
    kind: "view",
    sessionId: "test-session-1",
    name: "Morning report",
    intent: "message",
    view: "oppi.schedule",
    source: "Schedules",
    icon: { kind: "symbol", name: "calendar" },
  },
};

/**
 * A card with actions: a failed run's card offers Switch model, which opens the model picker
 * (`kind: "pickModel"`); the choice goes to `run_card_action` with this entry's id. Then the
 * switch's own card.
 */
const failureCardEntry: ConversationEntryView = {
  id: 27,
  kind: "oppi.failure",
  card: {
    kind: "custom",
    title: "Run failed",
    status: "429 RESOURCE_EXHAUSTED: quota exceeded",
    body: "429 RESOURCE_EXHAUSTED: quota exceeded",
    accent: "error",
    actions: [{ id: "switch-model", title: "Switch model…", kind: "pickModel" }],
    at: 1_791_650_010_000,
  },
};

const switchCardEntry: ConversationEntryView = {
  id: 28,
  kind: "oppi.model-switch",
  card: {
    kind: "custom",
    title: "Switched to claude-haiku-4-5",
    body: "gemini-3-pro: 429\n\nThis session stays on anthropic/claude-haiku-4-5 until you pick another model.",
    accent: "info",
    at: 1_791_650_011_000,
  },
};

/** A code mode script: its calls show in `pi.live.nestedCalls` while it runs, then on its result. */
const scriptCallEntry: ConversationEntryView = {
  id: 22,
  kind: "pi.assistant",
  model: [
    {
      role: "assistant",
      content: [
        {
          type: "toolCall",
          id: "call-2",
          name: "codemode",
          arguments: {
            code: 'await tools.read({ path: "README.md" });\nreturn await tools.subagent__spawn({ name: "scout", task: "Map the repo", wait: true });',
          },
        },
      ],
      stopReason: "toolUse",
      timestamp: 1_791_650_007_000,
    },
  ],
  toolCalls: {
    "call-2": { inputPresentation: { fields: { code: { role: "code", language: "javascript" } } } },
  },
};

const scriptResultEntry: ConversationEntryView = {
  id: 23,
  kind: "pi.tool-result",
  model: [
    {
      role: "toolResult",
      toolCallId: "call-2",
      toolName: "codemode",
      content: [{ type: "text", text: "scout: The repo has src/ and tests/." }],
      details: {
        calls: [
          { id: 1, name: "read", args: '{"path":"README.md"}', status: "ok", durationMs: 4 },
          {
            id: 2,
            name: "subagent__spawn",
            args: '{"name":"scout","task":"Map the repo","wait":true}',
            status: "ok",
            durationMs: 9_200,
            // The call's own result details (`withNestedCallDetails`).
            details: { name: "scout", conversationId: 4, sessionId: "sess-scout" },
          },
        ],
      },
      isError: false,
      timestamp: 1_791_650_008_000,
    },
  ],
  toolResult: {
    outputAvailability: { complete: true },
    // `details.calls` as protocol nested calls, with the IDs their live slots had.
    nestedCalls: {
      calls: [
        {
          id: "call-2/c1",
          name: "read",
          status: "ok",
          arguments: { path: "README.md" },
          durationMs: 4,
        },
        {
          id: "call-2/c2",
          name: "subagent__spawn",
          status: "ok",
          arguments: { name: "scout", task: "Map the repo", wait: true },
          durationMs: 9_200,
          // The child a client tails, also after a reload.
          details: { name: "scout", conversationId: 4, sessionId: "sess-scout" },
        },
      ],
      complete: true,
    },
  },
};

/** Things in a chat (`capabilities.chatOffers`): one a message mentions, and one something was sent from. */
const planCard = {
  title: "Garden plan",
  symbol: "rectangle.3.group",
  type: "Board",
  link: "oppi://thing/board-1?server=sha256:orchard",
};
const thingMessageEntry: ConversationEntryView = {
  id: 30,
  kind: "pi.user",
  model: [
    {
      role: "user",
      content: [
        { type: "text", text: "Does it get enough sun? @Garden plan" },
        { type: "thing", thing: { ...planCard, still: "image-30-0-2" } } satisfies ThingBlock,
      ],
      timestamp: 1_791_650_014_000,
    },
  ],
};
const sentFromThingEntry: ConversationEntryView = {
  id: 31,
  kind: "acme.board.sent",
  card: {
    kind: "custom",
    title: "Garden plan",
    status: "Ann",
    body: "Look at the left bed.",
    thing: { ...planCard, still: "image-31-0-1" },
    at: 1_791_650_015_000,
  },
  inputCard: true,
};

/** A script's result, one of whose calls has a view of its MCP server's. */
const mcpAppEntry: ConversationEntryView = {
  id: 32,
  kind: "pi.tool-result",
  model: [
    {
      role: "toolResult",
      toolCallId: "call-32",
      toolName: "codemode",
      content: [{ type: "text", text: "Fern Hill" }],
      isError: false,
      timestamp: 1_791_650_016_000,
    },
  ],
  toolResult: { apps: [mapRef] },
};

const compactionEntry: ConversationEntryView = {
  id: 20,
  kind: "pi.compaction",
  model: [
    { role: "user", content: "<summary>Listed files</summary>", timestamp: 1_791_650_005_000 },
  ],
};

const CONVERSATION_STREAM_SERVER_MESSAGES = {
  snapshot: {
    type: "snapshot",
    conversationId: 3,
    head: 0,
    hasOlder: false,
    entries: [userEntry, toolCallEntry, toolResultEntry],
    docs: {
      "pi.live": {
        run: { taskId: 14, inputs: [7] },
        generation: {
          attempt: 1,
          // Projected like an entry's message: provider diagnostics and usage stay private.
          message: {
            role: "assistant",
            content: [{ type: "text", text: "There are" }],
            timestamp: 1_791_650_003_000,
            stopReason: "pending",
          },
        },
      },
      "pi.inbox": { steering: [], followUp: [] },
      "pi.agent": {
        model: { provider: "anthropic", modelId: "claude-sonnet-4-5" },
        thinkingLevel: "medium",
        tools: ["read", "bash", "edit", "write"],
        cwd: "/workspace/project",
      },
      "pi.usage": { models: { "anthropic/claude-sonnet-4-5": usage } },
      "oppi.extension-ui": {
        requests: {
          "ask-1": { id: "ask-1", method: "confirm", title: "Delete build/?" },
        },
        notifications: {
          "status:jobs": {
            id: "status:jobs",
            method: "setStatus",
            statusKey: "jobs",
            statusText: "1 job running",
          },
        },
        suggestions: [{ text: "Run the tests" }, { text: "Show me the diff" }],
      },
    },
  },
  update_append: {
    type: "update",
    conversationId: 3,
    docs: { "pi.live": [["a", ["generation", "message", "content", 0, "text"], " two entries."]] },
  },
  update_landing: {
    type: "update",
    conversationId: 3,
    entries: [answerEntry],
    docs: {
      "pi.live": [
        ["d", ["run"]],
        ["d", ["generation"]],
      ],
      "pi.usage": [["s", ["models", "anthropic/claude-sonnet-4-5", "output"], 82]],
    },
  },
  update_running_tool: {
    type: "update",
    conversationId: 3,
    docs: {
      "pi.live": [
        [
          "s",
          ["tools"],
          [
            {
              callId: "call-1",
              name: "bash",
              taskId: 15,
              status: "running",
              output: "README.md\n",
            },
          ],
        ],
        [
          "s",
          ["toolCalls"],
          {
            "call-1": {
              callSegments: [
                { text: "$ ", style: "bold" },
                { text: "ls", style: "accent" },
              ],
              outputPresentation: { kind: "terminal" },
            },
          },
        ],
      ],
    },
  },
  update_output_window: {
    type: "update",
    conversationId: 3,
    docs: {
      "pi.live": [
        ["t", ["tools", 0, "output"], 10],
        ["a", ["tools", 0, "output"], "src\n"],
      ],
    },
  },
  update_queue: {
    type: "update",
    conversationId: 3,
    docs: {
      // The client view of `pi.inbox`: queue items, not model content.
      "pi.inbox": [
        ["p", ["steering"], 0, 0, [{ id: "32", message: "second", createdAt: 1791650004000 }]],
        [
          "p",
          ["followUp"],
          0,
          0,
          [
            { id: "31", message: "first", createdAt: 1791650003000 },
            {
              id: "33",
              message: "third",
              attachments: [
                {
                  type: "attachment",
                  id: "att-1",
                  source: "upload",
                  name: "notes.txt",
                  mimeType: "text/plain",
                  sizeBytes: 12,
                },
              ],
              createdAt: 1791650005000,
            },
            { id: "34", message: "fourth", createdAt: 0 },
          ],
        ],
        ["m", ["followUp"], [1, 0, 2]],
        ["d", ["followUp", 2]],
        ["s", ["followUp", 1, "message"], "first, edited"],
      ],
    },
  },
  // Pi Roam alone: what the paths in a message name (`capabilities.namedPaths` 2).
  update_paths: {
    type: "update",
    conversationId: 3,
    entries: [
      {
        id: 14,
        kind: "pi.assistant",
        model: [
          {
            role: "assistant",
            content: [
              {
                type: "text",
                text: "`README.md:2` names `docs/` and `~/Documents/plan.md`, and `JSON.stringify` writes `gone.md`.",
              },
            ],
            stopReason: "stop",
            timestamp: 1_791_650_004_000,
          },
        ],
        paths: { "README.md": "file", "docs/": "directory", "~/Documents/plan.md": "unseen" },
      },
    ],
  },
  update_partial: {
    type: "update",
    conversationId: 3,
    entries: [partialEntry],
  },
  update_hidden: {
    type: "update",
    conversationId: 3,
    entries: [{ id: 13, kind: "pi.assistant", hidden: true }],
  },
  update_resume: {
    type: "update",
    conversationId: 3,
    entries: [cardEntry],
    docs: {
      "pi.live": [["r", {}]],
      "pi.inbox": [["r", { steering: [], followUp: [] }]],
      "pi.agent": [["r", { model: { provider: "anthropic", modelId: "claude-sonnet-4-5" } }]],
      "pi.usage": [["r", { models: {} }]],
      "oppi.extension-ui": null,
    },
  },
  snapshot_after_compaction: {
    type: "snapshot",
    conversationId: 3,
    head: 20,
    hasOlder: true,
    entries: [compactionEntry, answerEntry, cardEntry],
    docs: { "pi.live": {} },
  },
  update_input_card: {
    type: "update",
    conversationId: 3,
    entries: [inputCardEntry],
  },
  update_script_running: {
    type: "update",
    conversationId: 3,
    entries: [scriptCallEntry],
    docs: {
      "pi.live": [
        ["s", ["run"], { taskId: 50, inputs: [9] }],
        ["s", ["tools"], [{ callId: "call-2", name: "codemode", taskId: 51, status: "running" }]],
        [
          "s",
          ["nestedCalls"],
          {
            // `pi.live.nestedTools` projected per model-issued call: raw slots stay private.
            "call-2": {
              calls: [
                {
                  id: "call-2/c1",
                  name: "read",
                  status: "ok",
                  arguments: { path: "README.md" },
                  durationMs: 4,
                },
                {
                  id: "call-2/c2",
                  name: "subagent__spawn",
                  status: "running",
                  arguments: { name: "scout", task: "Map the repo", wait: true },
                  // What the call reported so far, and when it started running.
                  details: { name: "scout", conversationId: 4, sessionId: "sess-scout" },
                  startedAt: 1_791_650_007_100,
                },
              ],
              complete: true,
            },
          },
        ],
      ],
    },
  },
  update_script_landing: {
    type: "update",
    conversationId: 3,
    entries: [scriptResultEntry],
    docs: {
      "pi.live": [
        ["d", ["run"]],
        ["d", ["tools"]],
        ["d", ["nestedCalls"]],
      ],
    },
  },
  older: {
    type: "older",
    conversationId: 3,
    entries: [userEntry, toolCallEntry, toolResultEntry],
    hasOlder: false,
  },
  update_fresh_start: {
    type: "update",
    conversationId: 3,
    entries: [reportEntry, resetEntry],
  },
  update_view_message: {
    type: "update",
    conversationId: 3,
    entries: [viewMessageEntry],
  },
  update_card_actions: {
    type: "update",
    conversationId: 3,
    entries: [failureCardEntry, switchCardEntry, answeredEntry],
  },
  update_plugin_message: {
    type: "update",
    conversationId: 3,
    entries: [pluginMessageEntry],
  },
  update_plugin_sender: {
    type: "update",
    conversationId: 3,
    entries: [namedPluginMessageEntry],
  },
  update_ask_suggestions: {
    type: "update",
    conversationId: 3,
    docs: {
      "oppi.extension-ui": [
        [
          "r",
          {
            requests: {
              "ask-2": {
                id: "ask-2",
                method: "ask",
                allowCustom: true,
                questions: [
                  {
                    id: "db",
                    question: "Which database should we use?",
                    options: [{ value: "pg", label: "PostgreSQL" }],
                  },
                ],
              },
            },
            notifications: {},
            suggestions: [{ text: "Use SQLite for local dev" }],
            suggestionsRequest: "ask-2",
          },
        ],
      ],
    },
  },
  // A socket that attached with `previewBytes: 16` (`client.attach_preview`): the result's text
  // is its first 16 bytes, and `GET …/tool-output/call-0` answers the whole of it.
  older_preview: {
    type: "older",
    conversationId: 3,
    entries: [previewResultEntry],
    hasOlder: true,
  },
  // Of a chat whose server has things, outside the sequence too.
  older_things: {
    type: "older",
    conversationId: 3,
    entries: [thingMessageEntry, sentFromThingEntry],
    hasOlder: false,
  },
  older_mcp_apps: {
    type: "older",
    conversationId: 3,
    entries: [mcpAppEntry],
    hasOlder: false,
  },
  live_snapshot: {
    type: "snapshot",
    conversationId: 5,
    head: 0,
    hasOlder: false,
    entries: [],
    docs: {
      "pi.live": {
        run: { taskId: 40, inputs: [12] },
        tools: [
          {
            callId: "call-7",
            name: "bash",
            taskId: 41,
            status: "running",
            output: "tick 1\n",
          },
        ],
        toolCalls: {
          "call-7": {
            callSegments: [
              { text: "$ ", style: "bold" },
              { text: "npm test", style: "accent" },
            ],
            outputPresentation: { kind: "terminal" },
          },
        },
      },
      "pi.inbox": { items: [] },
    },
  },
  live_update: {
    type: "update",
    conversationId: 5,
    docs: { "pi.live": [["a", ["tools", 0, "output"], "tick 2\n"]] },
  },
} satisfies Record<string, ConversationStreamServerMessage>;

const CONVERSATION_STREAM_CLIENT_MESSAGES = {
  attach: { type: "attach", requestId: "req-attach-1" },
  attach_resume: { type: "attach", conversationId: 3, afterEntryId: 11, requestId: "req-attach-2" },
  attach_by_session: { type: "attach", sessionId: "test-session-1" },
  attach_live: { type: "attach", conversationId: 5, mode: "live", requestId: "req-attach-3" },
  attach_preview: { type: "attach", previewBytes: 16, requestId: "req-attach-4" },
} satisfies Record<string, ConversationStreamAttach>;

const CONVERSATION_STREAM_DETACH_REQUESTS = {
  detach: { type: "detach", conversationId: 5, requestId: "req-detach-1" },
} satisfies Record<string, ConversationStreamDetach>;

const CONVERSATION_STREAM_OLDER_REQUESTS = {
  older: { type: "older", beforeEntryId: 11, limit: 100, requestId: "req-older-1" },
} satisfies Record<string, ConversationStreamOlder>;

const THING_PROMPTS = {
  prompt_mentions: {
    type: "prompt",
    message: "Does it get enough sun?",
    mentions: [planCard],
    requestId: "req-prompt-1",
    clientTurnId: "turn-1",
  },
} satisfies Record<string, Extract<ClientMessage, { type: "prompt" }>>;

export function buildConversationStreamMessages(): Record<string, unknown> {
  return {
    ...Object.fromEntries(
      Object.entries(CONVERSATION_STREAM_SERVER_MESSAGES).map(([key, value]) => [
        `server.${key}`,
        value,
      ]),
    ),
    ...Object.fromEntries(
      Object.entries({
        ...CONVERSATION_STREAM_CLIENT_MESSAGES,
        ...CONVERSATION_STREAM_DETACH_REQUESTS,
        ...CONVERSATION_STREAM_OLDER_REQUESTS,
        ...THING_PROMPTS,
      }).map(([key, value]) => [`client.${key}`, value]),
    ),
  };
}

export function serializeConversationStreamFixture(): string {
  return serializeProtocolFixture(
    CONVERSATION_STREAM_FIXTURE_DESCRIPTION,
    buildConversationStreamMessages(),
  );
}
