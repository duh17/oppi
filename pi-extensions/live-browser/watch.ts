/**
 * One browser the live view watches, reached over CDP at an endpoint another program already
 * opened (the signed-in Chrome on port 9333, agent-browser's own Chromium). It never launches,
 * closes, focuses, or navigates anything (`cdp.ts` refuses it); it only notices what the agent
 * does there and streams a tab's frames.
 *
 * What counts as the agent's activity, from target events (`Target.setDiscoverTargets`):
 * - a page target is created (a new tab or window);
 * - a page target's URL changes (`Target.targetInfoChanged`: a load, a link, a form, a
 *   history change), not a title change alone;
 * - a page comes to the front. CDP sends no event for that, so `/json/list`, which lists tabs
 *   most recently activated first, is read every second while the browser is watched; a new
 *   first page is an activation.
 * Pages the browser had when the watch began are not activity. DevTools and extension pages are
 * never followed.
 */
import { browserSocketUrl, CdpSocket, httpBase } from "./cdp.ts";

export type ActivityReason = "created" | "navigated" | "activated";

export interface Activity {
  readonly targetId: string;
  readonly reason: ActivityReason;
}

interface PageInfo {
  url: string;
  title: string;
}

const FRONT_POLL_MS = 1_000;
/** The size frames are asked at; ffmpeg scales them into the stream's fixed frame. */
export const FRAME_SIZE = { width: 1280, height: 800 } as const;

function watchable(type: unknown, url: unknown): boolean {
  return type === "page" && typeof url === "string" && !/^(devtools|chrome-extension):/.test(url);
}

export class BrowserWatch {
  /** `http://host:port`, the key the controller dedupes endpoints by. */
  readonly key: string;
  readonly pages = new Map<string, PageInfo>();
  /** The page `/json/list` named first when last read: the tab in front. */
  private front: string | undefined;
  private poll: NodeJS.Timeout | undefined;

  private constructor(
    private readonly cdp: CdpSocket,
    endpoint: string,
    private readonly onActivity: (activity: Activity) => void,
  ) {
    this.key = httpBase(endpoint);
  }

  /** Connects to `endpoint` (`http://host:port` or a browser `ws://` URL) and starts watching. */
  static async open(
    endpoint: string,
    onActivity: (watch: BrowserWatch, activity: Activity) => void,
  ): Promise<BrowserWatch> {
    const cdp = await CdpSocket.connect(await browserSocketUrl(endpoint));
    let watch: BrowserWatch | undefined;
    try {
      watch = new BrowserWatch(cdp, endpoint, (activity) => onActivity(watch!, activity));
      await watch.start();
      return watch;
    } catch (error) {
      cdp.close();
      throw error;
    }
  }

  get closed(): Promise<void> {
    return this.cdp.closed;
  }

  get isClosed(): boolean {
    return this.cdp.isClosed;
  }

  /** The tab in front when last read, else any page. */
  frontPage(): string | undefined {
    if (this.front && this.pages.has(this.front)) return this.front;
    return this.pages.keys().next().value;
  }

  /** Reads which tab is in front now; a change is an activation. */
  async checkFront(): Promise<void> {
    let list: { id?: string; type?: string; url?: string }[];
    try {
      const response = await fetch(`${this.key}/json/list`, { signal: AbortSignal.timeout(2_000) });
      list = (await response.json()) as typeof list;
    } catch {
      return;
    }
    const first = list.find((target) => watchable(target.type, target.url))?.id;
    if (!first || first === this.front) return;
    const previous = this.front;
    this.front = first;
    if (previous !== undefined && this.pages.has(first))
      this.onActivity({ targetId: first, reason: "activated" });
  }

  /**
   * Streams `targetId`'s frames, as JPEG, to `onFrame` while the page paints. Chrome paints a
   * tab only while it can be seen: a tab behind another one in its window sends nothing until
   * it comes to the front. Resolves with the call that stops it.
   */
  async screencast(
    targetId: string,
    onFrame: (jpeg: Buffer) => void,
  ): Promise<() => Promise<void>> {
    const { sessionId } = await this.cdp.send<{ sessionId: string }>("Target.attachToTarget", {
      targetId,
      flatten: true,
    });
    const stopListening = this.cdp.on("Page.screencastFrame", (params, from) => {
      if (from !== sessionId) return;
      onFrame(Buffer.from(String(params.data), "base64"));
      void this.cdp
        .send("Page.screencastFrameAck", { sessionId: params.sessionId }, sessionId)
        .catch(() => {});
    });
    try {
      await this.cdp.send(
        "Page.startScreencast",
        {
          format: "jpeg",
          quality: 70,
          maxWidth: FRAME_SIZE.width,
          maxHeight: FRAME_SIZE.height,
          everyNthFrame: 1,
        },
        sessionId,
      );
    } catch (error) {
      stopListening();
      await this.cdp.send("Target.detachFromTarget", { sessionId }).catch(() => {});
      throw error;
    }
    return async () => {
      stopListening();
      await this.cdp.send("Page.stopScreencast", {}, sessionId).catch(() => {});
      await this.cdp.send("Target.detachFromTarget", { sessionId }).catch(() => {});
    };
  }

  /** Stops watching: the connection closes, and the browser and its tabs stay as they are. */
  close(): void {
    clearInterval(this.poll);
    this.cdp.close();
  }

  private async start(): Promise<void> {
    const { targetInfos } = await this.cdp.send<{
      targetInfos: { targetId: string; type: string; url: string; title: string }[];
    }>("Target.getTargets");
    for (const info of targetInfos)
      if (watchable(info.type, info.url))
        this.pages.set(info.targetId, { url: info.url, title: info.title });

    this.cdp.on("Target.targetCreated", (params) => this.changed(params.targetInfo, true));
    this.cdp.on("Target.targetInfoChanged", (params) => this.changed(params.targetInfo, false));
    this.cdp.on("Target.targetDestroyed", (params) => {
      this.pages.delete(String(params.targetId));
    });
    await this.cdp.send("Target.setDiscoverTargets", { discover: true });
    await this.checkFront();
    this.poll = setInterval(() => void this.checkFront(), FRONT_POLL_MS);
    void this.cdp.closed.then(() => clearInterval(this.poll));
  }

  private changed(raw: unknown, created: boolean): void {
    const info = raw as { targetId?: string; type?: string; url?: string; title?: string };
    if (!info?.targetId || !watchable(info.type, info.url)) return;
    const known = this.pages.get(info.targetId);
    this.pages.set(info.targetId, { url: info.url!, title: info.title ?? "" });
    // `setDiscoverTargets` announces the pages that were already there: not activity.
    if (created) {
      if (!known) this.onActivity({ targetId: info.targetId, reason: "created" });
    } else if (known && known.url !== info.url) {
      this.onActivity({ targetId: info.targetId, reason: "navigated" });
    } else if (!known) {
      this.onActivity({ targetId: info.targetId, reason: "created" });
    }
  }
}
