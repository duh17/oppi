import {
  chat,
  defineExtension,
  definePlugin,
  defineView,
  oppiHost,
  type ScreenSummary,
  type SessionStream,
  type ViewPage,
} from "oppi/v1";

// The Live view of a durable chat: a pill by the composer while a stream this chat's Session
// publishes is live (`● blender live`), whose drawer plays it. A stream is the Session's while its
// publish names it: the Session's `oppi stream add` or `oppi stream show`, or a plugin in it
// (`oppiHost().sessionStreams()`, which keeps a stream for a minute after its publish ends so a
// producer's restart keeps the pill). Each stream is a Markdown embed (`![name](stream:name)`):
// the app's live view connects only while it is on screen, so a closed drawer decodes nothing.

const VIEW_ID = "live-streams";

/** What the page is drawn from: the Session's streams, by name. Never empty. */
type LiveState = readonly SessionStream[];

/** The pill: the stream's name, or how many, with a red dot while one is live. Nothing moves. */
function liveSummary(streams: LiveState): ScreenSummary {
  const live = streams.some((stream) => stream.live);
  const [only] = streams;
  return {
    title: streams.length === 1 && only ? only.name : `${streams.length} streams`,
    symbol: "circle.fill",
    status: live ? { text: "live", tone: "danger" } : { text: "paused", tone: "secondary" },
  };
}

/** One section per stream, its name as the header and the stream playing below it. */
function livePage(streams: LiveState): ViewPage {
  return {
    title: "Live",
    summary: liveSummary(streams),
    sections: streams.map(({ name }) => ({
      id: name,
      header: name,
      rows: [
        { kind: "markdown" as const, id: `${name}.stream`, markdown: `![${name}](stream:${name})` },
      ],
    })),
  };
}

export const liveView = defineView<LiveState>({
  id: VIEW_ID,
  title: "Live",
  icon: "video",
  placement: chat({ size: "wide" }),
  load: ({ target }) => {
    if (target.scope !== "session") return undefined;
    const streams = oppiHost().sessionStreams()?.of(target.sessionId) ?? [];
    return streams.length > 0 ? streams : undefined;
  },
  page: (streams) => livePage(streams),
  watch: (_at, changed) => oppiHost().sessionStreams()?.follow(changed) ?? (() => undefined),
});

export default definePlugin({
  // It offers a session nothing (no tool, no prompt text), so it is safe in either runtime: a
  // plugin may publish for a sandbox session.
  extension: defineExtension({ name: "live-streams", runtimes: ["host", "sandbox"] }),
  views: [liveView],
});
