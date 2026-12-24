/**
 * MCP elicitation in durable sessions: a server whose `mcp.json` entry sets
 * `"oppi": { "elicitation": "form" }` may ask the person for input while one of its tool calls
 * runs, and one set to `"form-and-links"` may also ask them to open a page in a browser Oppi
 * cannot read. The question is an `ask` UI request, drawn as the Ask card, synced to every device, and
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
import {
  clearUIRequest,
  DurableUI,
  requestUI,
  UIAnswer,
  type UIRequest,
  type UIResponse,
} from "./durable-ui.js";
import { isRecord } from "./shared/json-shape.js";
import { createLogger } from "./logger.js";
import {
  askQuestions,
  firstAsk,
  linkRequest,
  parseElicitation,
  parseUrlElicitation,
  readAnswer,
  type ElicitContent,
  type ElicitResult,
  type ElicitationForm,
  type ElicitationLink,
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

/** What one card asks: a form's questions, or one confirm carrying a URL to open. */
type CardContent = Pick<
  UIRequest,
  "method" | "questions" | "allowCustom" | "title" | "message" | "url"
>;

/** What a server asked for: a form to fill in, or one address to open. */
type Question = { mode: "url"; link: ElicitationLink } | { mode: "form"; form: ElicitationForm };

/** What one card came to: an answer, none (deadline, Stop, the server's cancel), or a move. */
type Card = { response?: UIResponse; moved?: undefined } | { moved: true; response?: undefined };

/** `form`, plus `url` when the entry turns links on: a server may only ask for what it hears. */
function declaringElicitation(message: JsonRpcRequest, links: boolean): JsonRpcRequest {
  const params = isRecord(message.params) ? message.params : {};
  const capabilities = isRecord(params.capabilities) ? params.capabilities : {};
  const elicitation = links ? { form: {}, url: {} } : { form: {} };
  return { ...message, params: { ...params, capabilities: { ...capabilities, elicitation } } };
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
      if (id.startsWith(QUESTION_PREFIX) && !id.startsWith(PROCESS_PREFIX)) clearUIRequest(ui, id);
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
  /** Its open URL questions by `elicitationId`, so its completion notification can take one down. */
  private readonly openLinks = new Map<string, () => void>();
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
      /** The entry says `form-and-links`: URL mode is declared and served beside form mode. */
      links: boolean;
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
          return inner.send(declaringElicitation(message, this.options.links), options);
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

  /**
   * Serve the server's questions on a client that just connected through `transport()`: a question
   * to answer on a card, and the server's later word that a link it sent is done.
   */
  serve(client: Pick<McpClient, "setRequestHandler" | "onNotification">): void {
    client.setRequestHandler("elicitation/create", (params, { signal }) =>
      this.elicit(params, signal),
    );
    client.onNotification("notifications/elicitation/complete", (params) => this.completed(params));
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
    this.openLinks.clear();
    clearInterval(this.renewal);
    this.renewal = undefined;
  }

  /** Where a card goes: the oldest of the server's calls still running (Stop aborts them all). */
  private next(): OpenCall | undefined {
    return this.calls.find((call) => !call.context.abortSignal?.aborted);
  }

  private async elicit(params: unknown, signal: AbortSignal): Promise<ElicitResult> {
    // A URL question is served only when the entry turns links on. Otherwise the form parser
    // refuses the mode with invalid params, as it always has: the capability was never declared.
    // Either parse throws `invalidParams` for what its mode cannot ask; the client returns it.
    const question: Question =
      isRecord(params) && params.mode === "url" && this.options.links
        ? { mode: "url", link: parseUrlElicitation(params) }
        : { mode: "form", form: parseElicitation(params) };
    const call = this.next();
    if (!call || this.asking || this.closed) {
      // Asked outside a tool call (a resource read, say), or while the server's one card is up.
      log.info("durable_mcp.elicitation", {
        sessionId: this.options.sessionId,
        server: this.options.server,
        mode: question.mode,
        action: "cancel",
        reason: this.closed ? "closed" : call ? "another_question_open" : "no_tool_call",
      });
      return { action: "cancel" };
    }
    this.asking = true;
    try {
      return question.mode === "url"
        ? await this.askLink(call, question.link, signal)
        : await this.ask(call, question.form, signal);
    } finally {
      this.asking = false;
    }
  }

  /**
   * A URL-mode question: the card offers one address, and `accept` means the person opened it,
   * not that the sign-in behind it worked. Ignoring the card declines; the deadline, Stop, or the
   * server's own cancel is `cancel`. The server's `notifications/elicitation/complete` for this
   * interaction takes a card still up down as `accept`: the person finished it out of band.
   */
  private async askLink(
    first: OpenCall,
    link: ElicitationLink,
    signal: AbortSignal,
  ): Promise<ElicitResult> {
    const completed = new AbortController();
    this.openLinks.set(link.elicitationId, () => completed.abort());
    try {
      return await this.link(first, link, AbortSignal.any([signal, completed.signal]), completed);
    } finally {
      this.openLinks.delete(link.elicitationId);
    }
  }

  private async link(
    first: OpenCall,
    link: ElicitationLink,
    stop: AbortSignal,
    completed: AbortController,
  ): Promise<ElicitResult> {
    const deadline = first.api.now() + this.options.timeoutMs();
    let call: OpenCall | undefined = first;
    let result: ElicitResult = { action: "cancel" };
    this.renewing(true);
    try {
      while (call) {
        const shown = this.card(call, linkRequest(link, this.options.server), deadline, stop);
        call.card = shown;
        const card = await shown;
        if (card.moved) {
          // Its call ended first: the same card goes up under the next running call, if any.
          call = this.next();
          continue;
        }
        if (completed.signal.aborted) result = { action: "accept" };
        // Ignore sends the card's cancelled answer: the person declined to open it.
        else if (card.response)
          result = { action: card.response.confirmed === true ? "accept" : "decline" };
        break;
      }
    } catch (error) {
      log.warn("durable_mcp.elicitation_failed", {
        sessionId: this.options.sessionId,
        server: this.options.server,
        mode: "url",
        error: error instanceof Error ? error.message : String(error),
      });
    } finally {
      this.renewing(false);
    }
    log.info("durable_mcp.elicitation", {
      sessionId: this.options.sessionId,
      server: this.options.server,
      mode: "url",
      action: result.action,
    });
    return result;
  }

  /**
   * The server's word that an out-of-band interaction finished. A card still up for that id goes
   * down and answers `accept`; an id that is not open is ignored, as the spec requires.
   */
  private completed(params: unknown): void {
    const id = isRecord(params) ? params.elicitationId : undefined;
    if (typeof id !== "string") return;
    const finish = this.openLinks.get(id);
    if (!finish) return;
    log.info("durable_mcp.elicitation_complete", {
      sessionId: this.options.sessionId,
      server: this.options.server,
    });
    finish();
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
    content: CardContent,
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
          ...content,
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
    if (state?.kind === "value") return { response: state.value };
    return stopped() && !expired.signal.aborted ? { moved: true } : {};
  }

  /** Through the session's conversation: a stopped call's own commits are refused. */
  private async withdraw(conversationId: ConversationId, id: string): Promise<void> {
    try {
      await this.options.conversation.commit(async (tx) => {
        const ui = await tx.doc(DurableUI, conversationId);
        if (ui.requests[id]) clearUIRequest(ui, id);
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
