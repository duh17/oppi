/**
 * MCP elicitation in durable sessions: a server whose `mcp.json` entry sets
 * `"oppi": { "elicitation": "form" }` may ask the person for input while one of its tool calls
 * runs. The question is an `ask` UI request, drawn as the Ask card, synced to every device, and
 * replayed on reconnect; `mcp-elicitation.ts` maps the form and its answer.
 *
 * The seam. Pi's `McpServerConnection` builds its `McpClient` with no capabilities and offers no
 * hook, but Oppi supplies its transport factory. `transport()` wraps each transport it builds: the
 * `initialize` it carries declares `elicitation: { form: {} }`, and `serve()` puts the
 * `elicitation/create` handler on the client once the connection reports it connected. A server
 * whose switch is off gets the plain transport, so the protocol forbids it to ask.
 * `durable-mcp-elicitation.test.ts` pins both on every connect, a reconnect included. It does not
 * pin that Pi reports a connect before a call can use the client; Pi does so today, and a question
 * cannot come before its `tools/call` reaches the server.
 *
 * Waiting. On protocol 2025-11-25 the server asks inside the open tool call, so the call cannot
 * park: it holds its process while the card is up, and a server restart loses the call like any
 * running MCP call. A server has one question open at a time; another asked meanwhile is answered
 * `cancel`. The card goes up under the oldest running call of its server, because the protocol
 * does not say which call asked. When that call ends first, the same card moves to the server's
 * next running call and keeps its deadline. It goes down when no call of the server is left
 * running (Stop leaves none), at the deadline, or when the server cancels. A new process takes
 * down cards an earlier one left (`withdrawStaleQuestions`).
 *
 * Time. A question waits as long as the server's tool timeout (Pi's `timeout`, 60 s unless the
 * entry sets one), counted from when the card shows. Meanwhile the transport renews that timeout
 * for the server's open calls the way pi-mcp renews it on a server's progress report, so the time
 * the person takes never times the call out, and the server gets its full timeout again after
 * the answer. The server can still stop waiting sooner (its own request timeout); the card then
 * goes down.
 */
import { randomUUID } from "node:crypto";
import {
  BACKGROUND_CONTEXT,
  withoutAbortSignal,
  type Context,
} from "@earendil-works/chord/context";
import type { Conversation, ConversationId, ToolExecutionApi } from "@earendil-works/pi-durable";
import {
  isJsonRpcNotification,
  isJsonRpcRequest,
  isJsonRpcResponse,
  type JsonRpcId,
  type JsonRpcMessage,
  type JsonRpcRequest,
  type McpClient,
  type McpTransport,
} from "@earendil-works/pi-mcp";
import { DurableUI, requestUI, UIAnswer, type UIRequest, type UIResponse } from "./durable-ui.js";
import { isRecord } from "./json-shape.js";
import { createLogger } from "./logger.js";
import {
  askQuestions,
  firstAsk,
  parseElicitation,
  readAnswer,
  type ElicitContent,
  type ElicitResult,
  type ElicitationForm,
} from "./mcp-elicitation.js";

const log = createLogger({ base: { component: "durable_mcp" } });

/**
 * Question ids: `mcp-elicitation:<process>:<task>:<n>`. One with another process's token was left
 * by a process that has ended, and its call with it.
 */
const QUESTION_PREFIX = "mcp-elicitation:";
const PROCESS_PREFIX = `${QUESTION_PREFIX}${randomUUID().slice(0, 8)}:`;
let questionSequence = 0;

/** Ends a tool call: a card up under it moves to the server's next running call, or goes down. */
export type EndCall = () => Promise<void>;

interface OpenCall {
  readonly api: ToolExecutionApi;
  readonly context: Context;
  /** Aborted when the call ends. */
  readonly ended: AbortController;
  /** The card up under this call; the call ends once it is read or down. */
  card?: Promise<Card>;
}

type Questions = Pick<UIRequest, "questions" | "allowCustom">;

/** What one card came to: an answer, none (deadline, Stop, the server's cancel), or a move. */
type Card = { response?: UIResponse; moved?: undefined } | { moved: true; response?: undefined };

function declaringElicitation(message: JsonRpcRequest): JsonRpcRequest {
  const params = isRecord(message.params) ? message.params : {};
  const capabilities = isRecord(params.capabilities) ? params.capabilities : {};
  return {
    ...message,
    params: { ...params, capabilities: { ...capabilities, elicitation: { form: {} } } },
  };
}

/** A request's progress token: Pi's MCP tool calls carry one so their server can report progress. */
function progressTokenOf(message: JsonRpcRequest): string | number | undefined {
  const meta = isRecord(message.params) ? message.params._meta : undefined;
  const token = isRecord(meta) ? meta.progressToken : undefined;
  return typeof token === "string" || typeof token === "number" ? token : undefined;
}

/** Resolves once the card is down (its request left the document) or `until` aborts. */
async function untilDown(
  api: ToolExecutionApi,
  id: string,
  until: AbortSignal,
  context: Context,
): Promise<void> {
  const watch = await api.watchDoc(DurableUI, api.conversationId, context);
  if (!watch) return;
  try {
    await new Promise<void>((resolve) => {
      if (until.aborted || !watch.value.requests[id]) return resolve();
      until.addEventListener("abort", () => resolve(), { once: true });
      void watch.closed.then(() => resolve());
      watch.start(async (frame) => {
        if (frame.kind === "value" && (frame.retired || !frame.value.requests[id])) resolve();
      });
    });
  } finally {
    await watch.stop();
  }
}

/**
 * Takes down questions an earlier server process left on cards: their calls ended with it, and a
 * card nobody can answer would keep the session waiting for the person.
 */
export async function withdrawStaleQuestions(conversation: Conversation): Promise<void> {
  await conversation.commit(async (tx) => {
    const ui = await tx.doc(DurableUI, conversation.id);
    for (const id of Object.keys(ui.requests))
      if (id.startsWith(QUESTION_PREFIX) && !id.startsWith(PROCESS_PREFIX)) delete ui.requests[id];
  }, BACKGROUND_CONTEXT);
}

/** One MCP server's questions in one durable session. */
export class McpServerElicitation {
  /** The server's running tool calls, oldest first. */
  private readonly calls: OpenCall[] = [];
  /** A renewal per live connection (normally one). */
  private readonly renewals = new Set<() => void>();
  /** The server's one open question. */
  private asking = false;
  private renewal: ReturnType<typeof setInterval> | undefined;
  private closed = false;

  constructor(
    private readonly options: {
      sessionId: string;
      server: string;
      /** Pi's tool timeout for this server, in ms. */
      timeoutMs: () => number;
      /** Where a card goes down even after its call was stopped. */
      conversation: Conversation;
    },
  ) {}

  /**
   * Pi's transport for one connection, declaring elicitation in its `initialize`. A proxy, so
   * the connection still sees the transport it built (Pi reads a stdio transport's stderr).
   */
  transport(inner: McpTransport): McpTransport {
    /** Requests with a progress token still waiting for their answer: the calls renewal keeps. */
    const waiting = new Map<JsonRpcId, string | number>();
    const listeners = new Set<(message: JsonRpcMessage) => void>();
    let progress = 0;
    // pi-mcp re-arms a request's timeout on each progress report for its token. The message is
    // empty, so Pi's MCP tool adds no progress line for it.
    const renew = (): void => {
      for (const progressToken of waiting.values()) {
        progress += 1;
        const report: JsonRpcMessage = {
          jsonrpc: "2.0",
          method: "notifications/progress",
          params: { progressToken, progress, message: "" },
        };
        for (const listener of listeners) listener(report);
      }
    };
    const ended = (): void => {
      waiting.clear();
      this.renewals.delete(renew);
    };
    const send: McpTransport["send"] = (message, options) => {
      if (isJsonRpcRequest(message)) {
        const token = progressTokenOf(message);
        if (token !== undefined) waiting.set(message.id, token);
        if (message.method === "initialize")
          return inner.send(declaringElicitation(message), options);
      } else if (isJsonRpcNotification(message) && message.method === "notifications/cancelled") {
        const id = isRecord(message.params) ? message.params.requestId : undefined;
        if (typeof id === "string" || typeof id === "number") waiting.delete(id);
      }
      return inner.send(message, options);
    };
    const onMessage: McpTransport["onMessage"] = (listener) => {
      if (listeners.size === 0) inner.onClose(ended);
      listeners.add(listener);
      this.renewals.add(renew);
      const off = inner.onMessage((message) => {
        if (isJsonRpcResponse(message)) waiting.delete(message.id);
        listener(message);
      });
      return () => {
        off();
        listeners.delete(listener);
        if (listeners.size === 0) ended();
      };
    };
    return new Proxy(inner, {
      get(target, key) {
        if (key === "send") return send;
        if (key === "onMessage") return onMessage;
        const value: unknown = Reflect.get(target, key, target);
        return typeof value === "function" ? value.bind(target) : value;
      },
    });
  }

  /** Serve the server's questions on a client that just connected through `transport()`. */
  serve(client: Pick<McpClient, "setRequestHandler">): void {
    client.setRequestHandler("elicitation/create", (params, { signal }) =>
      this.elicit(params, signal),
    );
  }

  /** A tool call of this server begins; a card can go up under it until the returned end. */
  open(api: ToolExecutionApi, context: Context): EndCall {
    const call: OpenCall = { api, context, ended: new AbortController() };
    this.calls.push(call);
    return async () => {
      this.calls.splice(this.calls.indexOf(call), 1);
      call.ended.abort();
      // Its card reads an answer that came first, or goes down, while the call's api still works.
      await call.card;
    };
  }

  close(): void {
    this.closed = true;
    clearInterval(this.renewal);
    this.renewal = undefined;
  }

  /** Where a card goes: the oldest of the server's calls still running (Stop aborts them all). */
  private next(): OpenCall | undefined {
    return this.calls.find((call) => !call.context.abortSignal?.aborted);
  }

  private async elicit(params: unknown, signal: AbortSignal): Promise<ElicitResult> {
    // Throws `invalidParams` for URL mode or an unsupported schema; the client returns it.
    const form = parseElicitation(params);
    const call = this.next();
    if (!call || this.asking || this.closed) {
      // Asked outside a tool call (a resource read, say), or while the server's one card is up.
      log.info("durable_mcp.elicitation", {
        sessionId: this.options.sessionId,
        server: this.options.server,
        action: "cancel",
        reason: this.closed ? "closed" : call ? "another_question_open" : "no_tool_call",
      });
      return { action: "cancel" };
    }
    this.asking = true;
    try {
      return await this.ask(call, form, signal);
    } finally {
      this.asking = false;
    }
  }

  /** Ask until the answer fits the form; the deadline, Stop, or the server's cancel is `cancel`. */
  private async ask(
    first: OpenCall,
    form: ElicitationForm,
    stop: AbortSignal,
  ): Promise<ElicitResult> {
    const deadline = first.api.now() + this.options.timeoutMs();
    let call: OpenCall | undefined = first;
    let result: ElicitResult = { action: "cancel" };
    let cards = 0;
    this.renewing(true);
    try {
      let ask = firstAsk(form);
      let content: ElicitContent = {};
      while (call) {
        cards += 1;
        const shown = this.card(call, askQuestions(form, ask, this.options.server), deadline, stop);
        call.card = shown;
        const card = await shown;
        if (card.moved) {
          // Its call ended first: the same card goes up under the next running call, if any.
          call = this.next();
          continue;
        }
        if (!card.response) break;
        const read = readAnswer(form, ask, card.response, content);
        if ("result" in read) {
          result = read.result;
          break;
        }
        ({ next: ask, content } = read);
      }
    } catch (error) {
      log.warn("durable_mcp.elicitation_failed", {
        sessionId: this.options.sessionId,
        server: this.options.server,
        error: error instanceof Error ? error.message : String(error),
      });
    } finally {
      this.renewing(false);
    }
    log.info("durable_mcp.elicitation", {
      sessionId: this.options.sessionId,
      server: this.options.server,
      action: result.action,
      cards,
    });
    return result;
  }

  /** One card under `call`: up until it is answered, its call ends, the deadline, or `stop`. */
  private async card(
    call: OpenCall,
    questions: Questions,
    deadline: number,
    stop: AbortSignal,
  ): Promise<Card> {
    const { api, context } = call;
    const remaining = deadline - api.now();
    if (remaining <= 0 || stop.aborted) return {};
    if (call.ended.signal.aborted) return { moved: true };
    const id = `${PROCESS_PREFIX}${api.taskId}:${++questionSequence}`;
    const expired = new AbortController();
    const timer = setTimeout(() => expired.abort(), remaining);
    const stopped = (): boolean =>
      call.ended.signal.aborted || context.abortSignal?.aborted === true;
    try {
      const { server } = this.options;
      const asked = await requestUI(
        api,
        {
          id,
          method: "ask",
          ...questions,
          // Every card of one question, moved or asked again, has the same deadline.
          timeout: remaining,
          timeoutAt: deadline,
          extensionScopeId: `mcp:${server}`,
          extensionDisplayName: `MCP · ${server}`,
        },
        context,
      );
      if (asked.response) return { response: asked.response };
      await untilDown(api, id, AbortSignal.any([stop, expired.signal, call.ended.signal]), context);
    } catch (error) {
      // A call stopped meanwhile refuses the card: the question moves on as from an ended call.
      if (!stopped()) throw error;
    } finally {
      clearTimeout(timer);
      await this.withdraw(api.conversationId, id);
    }
    if (stop.aborted) return {};
    // An answer delivered before the card went down still counts.
    const state = await api
      .readSignal(UIAnswer, id, withoutAbortSignal(context))
      .catch(() => undefined);
    if (state && "value" in state) return { response: state.value };
    return stopped() && !expired.signal.aborted ? { moved: true } : {};
  }

  /** Through the session's conversation: a stopped call's own commits are refused. */
  private async withdraw(conversationId: ConversationId, id: string): Promise<void> {
    try {
      await this.options.conversation.commit(async (tx) => {
        const ui = await tx.doc(DurableUI, conversationId);
        if (ui.requests[id]) delete ui.requests[id];
      }, BACKGROUND_CONTEXT);
    } catch (error) {
      log.warn("durable_mcp.elicitation_withdraw_failed", {
        sessionId: this.options.sessionId,
        server: this.options.server,
        error: error instanceof Error ? error.message : String(error),
      });
    }
  }

  /** Renew the server's open calls when its question goes up or down, and while it is up. */
  private renewing(on: boolean): void {
    for (const renew of this.renewals) renew();
    clearInterval(this.renewal);
    this.renewal = undefined;
    if (!on || this.closed) return;
    const every = Math.max(250, Math.floor(this.options.timeoutMs() / 2));
    this.renewal = setInterval(() => {
      for (const renew of this.renewals) renew();
    }, every);
    this.renewal.unref();
  }
}
