/**
 * When the live view runs, which tab it shows, and which tool row shows it.
 *
 * - **Watching.** While any tool call runs in a session (code mode, bash, an MCP tool, anything),
 *   the configured browsers are watched (`watch.ts`); 20 s after the last call ends with nothing
 *   live, the connections close. Nothing is watched while no session runs a tool.
 * - **Activity.** The live view starts at the start and end of a call that is browser work by the
 *   configuration (`config.ts`), nested calls of a code mode script included, and at activity in
 *   a watched browser (a tab created, navigated, or brought to the front) while such a call runs.
 *   A watched browser is shared with other sessions, other programs, and the user, so its events
 *   count only for a session running browser work, else for the one that started the view by
 *   hand or whose running call shows the view already: another session's plain call never shows
 *   it.
 * - **Which tab.** The tab of the newest activity: the page created, navigated, or brought to the
 *   front last, and for an agent-browser call, that agent-browser session's tab. When that tab
 *   closes, the tab in front.
 * - **Which row.** Each activity names the stream on the row of the call running then
 *   (`showOnRunningCall`), the code mode row for a script's work, in the sessions it counts for.
 *   Screencast frames are not activity: a blinking caret or an animated page would hold the view
 *   open with no agent at work.
 * - **Stop.** 20 s after the last activity, or when a turn ends while no session runs a tool.
 *   `browser_live_view` starts it by hand (it then stays until stopped or that session's turn
 *   ends) and stops it (no automatic start again in that session until its turn ends).
 */
import type { OppiLiveStreams, OppiSessionLiveStreams, OppiToolLiveStream } from "oppi/v1";
import type { AgentBrowserSession } from "./agent-browser.ts";
import { httpBase } from "./cdp.ts";
import { browserCall, type LiveBrowserConfig } from "./config.ts";
import { LiveView, type LiveViewStart } from "./live-view.ts";
import { BrowserWatch, type Activity } from "./watch.ts";

export const IDLE_STOP_MS = 20_000;
export const LABEL = "Browser";

/** A tool call as the hooks see it. */
export interface Call {
  readonly id: string;
  readonly name: string;
  readonly arguments?: unknown;
  /** The calling call, for a call a running tool made (a code mode script's). */
  readonly parentCallId?: string;
}

interface Conversation {
  /** Model-issued calls running now, by call id. */
  readonly running: Set<string>;
  /** Calls that are browser work running now, by call id. */
  readonly browserWork: Set<string>;
  /**
   * Rows the view named, for the stored result (`callEnded`), with the view's `generation` then: a
   * view stopped and started again (by another session, say) is not this row's any more.
   */
  readonly shown: Map<string, { stream: OppiToolLiveStream; generation: number | undefined }>;
  streams?: OppiSessionLiveStreams;
  /** `browser_live_view stop`: no automatic start until the turn ends. */
  off: boolean;
}

export interface ControllerOptions {
  readonly config: () => LiveBrowserConfig;
  readonly ffmpeg: string | undefined;
  /** agent-browser's sessions, when the configuration asks to follow them. */
  readonly agentBrowser: () => AgentBrowserSession | undefined;
  readonly idleStopMs?: number;
}

export class LiveBrowserController {
  readonly view: LiveView;
  /**
   * By Oppi Session id. Never by conversation id: that is unique only within a store, and every
   * Session has a store of its own.
   */
  private readonly conversations = new Map<string, Conversation>();
  /** Watched browsers by `http://host:port`, connecting or connected. */
  private readonly watches = new Map<string, Promise<BrowserWatch | undefined>>();
  private idle: NodeJS.Timeout | undefined;
  private closeWatches: NodeJS.Timeout | undefined;
  /** The Session that started the view by hand; it then has no idle stop. */
  private pinnedBy: string | undefined;
  private readonly idleStopMs: number;

  constructor(private readonly options: ControllerOptions) {
    this.idleStopMs = options.idleStopMs ?? IDLE_STOP_MS;
    this.view = new LiveView(options.ffmpeg, () => {
      clearTimeout(this.idle);
      this.pinnedBy = undefined;
      this.scheduleClose();
    });
  }

  /** A tool call starts (`beforeTool`), with the session's streams when the hook found them. */
  callStarted(sessionId: string, call: Call, streams?: OppiSessionLiveStreams): void {
    const conversation = this.conversation(sessionId);
    if (streams) conversation.streams = streams;
    if (call.parentCallId === undefined) conversation.running.add(call.id);
    clearTimeout(this.closeWatches);
    const work = browserCall(this.options.config(), call);
    const watching = this.watchAll();
    if (!work) return;
    conversation.browserWork.add(call.id);
    void watching.then(() => this.browserWork(conversation, work.agentBrowserSessions));
  }

  /**
   * A tool call ends (`afterTool`). Returns the stream this view named on its row, which the
   * stored result keeps.
   */
  callEnded(sessionId: string, call: Call): OppiToolLiveStream | undefined {
    const conversation = this.conversations.get(sessionId);
    if (!conversation) return undefined;
    const work = conversation.browserWork.has(call.id)
      ? browserCall(this.options.config(), call)
      : undefined;
    // An agent-browser call may have launched its browser or opened its tab just now.
    if (work)
      void this.watchAll(work.agentBrowserSessions).then(() =>
        this.browserWork(conversation, work.agentBrowserSessions),
      );
    conversation.browserWork.delete(call.id);
    if (call.parentCallId !== undefined) return undefined;
    conversation.running.delete(call.id);
    const shown = conversation.shown.get(call.id);
    conversation.shown.delete(call.id);
    // Nothing left to keep, unless `browser_live_view stop` holds until the turn ends. An aborted
    // turn may not reach `turnEnded`.
    if (
      conversation.running.size === 0 &&
      conversation.browserWork.size === 0 &&
      conversation.shown.size === 0 &&
      !conversation.off
    )
      this.conversations.delete(sessionId);
    if (!this.anyRunning()) this.scheduleClose();
    return shown?.stream;
  }

  /** The session's turn ended: its calls are over, and its `browser_live_view stop` with it. */
  turnEnded(sessionId: string): void {
    // Its entry is gone already when its last call ended (`callEnded`).
    this.conversations.delete(sessionId);
    if (this.pinnedBy === sessionId) this.pinnedBy = undefined;
    if (!this.anyRunning() && this.pinnedBy === undefined) void this.view.stop();
  }

  /**
   * `browser_live_view start`: streams `tab` (a target id, or text of its address or title), else
   * the tab of the newest activity, else the tab in front, until stopped or the turn ends.
   */
  async startByHand(
    sessionId: string,
    streams: OppiLiveStreams | undefined,
    tab?: string,
  ): Promise<LiveViewStart & { tab?: string }> {
    const conversation = this.conversation(sessionId);
    conversation.off = false;
    const watches = (await this.watchAllSettled()).filter(
      (watch): watch is BrowserWatch => watch !== undefined,
    );
    if (watches.length === 0)
      return {
        unavailable: `no browser to watch at ${this.options.config().endpoints.join(", ")}`,
      };
    const target = this.pick(watches, tab);
    if (!target) return { unavailable: `no tab matches ${JSON.stringify(tab)}` };
    const live = await this.view.start(streams ?? conversation.streams);
    if ("unavailable" in live) return live;
    this.pinnedBy = sessionId;
    clearTimeout(this.idle);
    await this.view.follow(target.watch, target.targetId);
    const page = target.watch.pages.get(target.targetId);
    return { ...live, tab: page ? `${page.title || "(untitled)"} — ${page.url}` : target.targetId };
  }

  /** `browser_live_view stop`: stops now, and no automatic start in this session this turn. */
  async stopByHand(sessionId: string): Promise<boolean> {
    this.conversation(sessionId).off = true;
    const live = this.view.name !== undefined;
    await this.view.stop();
    return live;
  }

  /** Stops the view and closes every connection; the browsers stay as they are. */
  async dispose(): Promise<void> {
    clearTimeout(this.idle);
    clearTimeout(this.closeWatches);
    await this.view.stop();
    await this.closeAll();
  }

  private conversation(id: string): Conversation {
    let conversation = this.conversations.get(id);
    if (!conversation)
      this.conversations.set(
        id,
        (conversation = {
          running: new Set(),
          browserWork: new Set(),
          shown: new Map(),
          off: false,
        }),
      );
    return conversation;
  }

  private anyRunning(): boolean {
    for (const conversation of this.conversations.values())
      if (conversation.running.size > 0) return true;
    return false;
  }

  /** Connects to every configured browser not yet watched, plus agent-browser sessions' own. */
  private async watchAll(agentBrowserSessions: readonly string[] = []): Promise<void> {
    const endpoints = [...this.options.config().endpoints];
    const agentBrowser = this.options.agentBrowser();
    if (agentBrowser)
      for (const session of agentBrowserSessions) {
        const endpoint = await agentBrowser.endpoint(session);
        if (endpoint) endpoints.push(endpoint);
      }
    await Promise.all(endpoints.map((endpoint) => this.watchOne(endpoint)));
  }

  private async watchAllSettled(): Promise<(BrowserWatch | undefined)[]> {
    await this.watchAll();
    return Promise.all(this.watches.values());
  }

  private watchOne(endpoint: string): Promise<BrowserWatch | undefined> {
    let key: string;
    try {
      key = httpBase(endpoint);
    } catch {
      return Promise.resolve(undefined);
    }
    const existing = this.watches.get(key);
    if (existing) return existing;
    const opening = BrowserWatch.open(endpoint, (watch, activity) =>
      this.activity(watch, activity),
    ).then(
      (watch) => {
        void watch.closed.then(() => {
          if (this.watches.get(key) === opening) this.watches.delete(key);
          if (this.view.following?.watch === watch) void this.view.stop();
        });
        return watch;
      },
      () => {
        // Not running now: try again at the next call.
        if (this.watches.get(key) === opening) this.watches.delete(key);
        return undefined;
      },
    );
    this.watches.set(key, opening);
    return opening;
  }

  /**
   * A browser-work call of `conversation` started or ended: activity in the tab its agent-browser
   * session uses, else the tab the view follows, else the tab in front.
   */
  private async browserWork(
    conversation: Conversation,
    agentBrowserSessions: readonly string[],
  ): Promise<void> {
    const watches = (await Promise.all(this.watches.values())).filter(
      (watch): watch is BrowserWatch => watch !== undefined,
    );
    let target: { watch: BrowserWatch; targetId: string } | undefined;
    const agentBrowser = this.options.agentBrowser();
    for (const session of agentBrowserSessions) {
      const tab = agentBrowser?.tab(session);
      const watch = tab ? watches.find((candidate) => candidate.pages.has(tab)) : undefined;
      if (watch && tab) {
        target = { watch, targetId: tab };
        break;
      }
    }
    target ??= this.pick(watches, undefined);
    if (target)
      await this.activity(target.watch, { targetId: target.targetId, reason: "navigated" }, [
        conversation,
      ]);
  }

  /**
   * The agent did something in `watch`: start or keep the view, follow the tab, name the rows of
   * the calls running in `from` (a browser-work call's session), else in the sessions running a
   * browser-work call, else in the one that started the view by hand or whose running call shows
   * it. A watched browser is shared (other sessions, other programs, the user, pages that navigate
   * by themselves), so its own events explain no other session's call; with no such session they
   * are ignored. A browser-work call that just ended keeps a live view going.
   */
  private async activity(
    watch: BrowserWatch,
    activity: Activity,
    from?: Conversation[],
  ): Promise<void> {
    const candidates = (from ?? [...this.conversations.values()]).filter(
      (conversation) => !conversation.off,
    );
    if (from && candidates.length === 0) return;
    const running = candidates.filter((conversation) => conversation.running.size > 0);
    const working = running.filter((conversation) => conversation.browserWork.size > 0);
    const pinned = this.pinnedBy === undefined ? undefined : this.conversations.get(this.pinnedBy);
    const showing = this.view.name !== undefined;
    const generation = this.view.generation;
    const audience = from
      ? running
      : working.length > 0
        ? working
        : running.filter(
            // This view shows on its running call already: a page still loading after the
            // browser-work call returned, or a script between its browser calls.
            (conversation) =>
              conversation === pinned ||
              (generation !== undefined &&
                [...conversation.shown.values()].some((shown) => shown.generation === generation)),
          );
    if (audience.length === 0 && (!from || !showing)) return;
    clearTimeout(this.closeWatches);
    const live = await this.view.start(
      audience.find((conversation) => conversation.streams)?.streams,
    );
    if ("unavailable" in live) {
      process.stderr.write(`[live-browser] no live view: ${live.unavailable}\n`);
      return;
    }
    clearTimeout(this.idle);
    if (!this.pinnedBy) this.idle = setTimeout(() => void this.view.stop(), this.idleStopMs);
    await this.view.follow(watch, activity.targetId);
    const stream = { name: live.name, label: LABEL };
    let named = false;
    for (const conversation of audience) {
      const callId = conversation.streams?.showOnRunningCall(stream);
      if (callId) conversation.shown.set(callId, { stream, generation: this.view.generation });
      named ||= callId !== undefined;
    }
    // The server knows of no running call (a call this plugin missed the end of): no row would
    // show it, so it must not stream.
    if (live.started && !named && !from) await this.view.stop();
  }

  private pick(
    watches: readonly BrowserWatch[],
    tab: string | undefined,
  ): { watch: BrowserWatch; targetId: string } | undefined {
    if (tab) {
      const needle = tab.toLowerCase();
      for (const watch of watches)
        for (const [targetId, page] of watch.pages)
          if (
            targetId === tab ||
            page.url.toLowerCase().includes(needle) ||
            page.title.toLowerCase().includes(needle)
          )
            return { watch, targetId };
      return undefined;
    }
    const following = this.view.following;
    if (following && following.watch.pages.has(following.targetId)) return following;
    for (const watch of watches) {
      const front = watch.frontPage();
      if (front) return { watch, targetId: front };
    }
    return undefined;
  }

  /** Closes the connections `idleStopMs` after the last call ended while nothing is live. */
  private scheduleClose(): void {
    clearTimeout(this.closeWatches);
    if (this.anyRunning() || this.view.name !== undefined) return;
    this.closeWatches = setTimeout(() => {
      if (!this.anyRunning() && this.view.name === undefined) void this.closeAll();
    }, this.idleStopMs);
  }

  private async closeAll(): Promise<void> {
    const watches = await Promise.all(this.watches.values());
    this.watches.clear();
    for (const watch of watches) watch?.close();
  }
}
