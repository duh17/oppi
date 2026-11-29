import { mkdirSync, writeFileSync } from "node:fs";
import { dirname, resolve } from "node:path";
import { MCP_HTTP_SNAPSHOT_FILE, serializeMcpHttpFixture } from "../tests/mcp-protocol-fixtures.js";
import {
  CONVERSATION_STREAM_SNAPSHOT_FILE,
  serializeConversationStreamFixture,
} from "../tests/conversation-stream-fixtures.js";
import {
  buildConversationStreamGolden,
  CONVERSATION_STREAM_GOLDEN_FILE,
} from "../tests/conversation-stream-golden.js";
import {
  buildSessionLifecycleWire,
  serializeSessionLifecycleWire,
  SESSION_LIFECYCLE_WIRE_FILE,
} from "../tests/session-lifecycle-wire.js";
import { ROUTES_SNAPSHOT_PATH, serializeRouteFixture } from "../tests/route-fixtures.js";
import {
  MEDIA_INFO_SNAPSHOT_FILE,
  serializeMediaInfoFixture,
} from "../tests/media-info-fixtures.js";
import {
  SCHEDULE_CALENDAR_SNAPSHOT_FILE,
  serializeScheduleCalendarFixture,
} from "../tests/schedule-calendar-fixtures.js";
import { SCREENS_SNAPSHOT_FILE, serializeScreensFixture } from "../tests/screens-fixtures.js";
import { PINS_HTTP_SNAPSHOT_FILE, serializePinsHttpFixture } from "../tests/pins-fixtures.js";
import {
  LIVE_STREAMS_SNAPSHOT_FILE,
  serializeLiveStreamsFixture,
} from "../tests/live-streams-fixtures.js";
import {
  LIVE_DOCUMENTS_SNAPSHOT_FILE,
  serializeLiveDocumentsFixture,
} from "../tests/live-documents-fixtures.js";
import {
  RENDER_PREVIEW_SNAPSHOT_FILE,
  serializeRenderPreviewFixture,
} from "../tests/render-preview-fixtures.js";
import {
  buildSurfaceFixtures,
  serializeSurfaceFixture,
  SURFACE_FIXTURES_DIR,
} from "../tests/surface-fixtures.js";
import {
  APP_EVENT_MESSAGES_FIXTURE_DESCRIPTION,
  APP_EVENT_MESSAGES_SNAPSHOT_FILE,
  buildCanonicalAppEventMessages,
  buildCanonicalServerMessages,
  SERVER_MESSAGES_FIXTURE_DESCRIPTION,
  SERVER_MESSAGES_SNAPSHOT_FILE,
  serializeProtocolFixture,
} from "../tests/protocol-fixtures.js";

const fixtures = [
  { path: MCP_HTTP_SNAPSHOT_FILE, content: serializeMcpHttpFixture() },
  { path: CONVERSATION_STREAM_SNAPSHOT_FILE, content: serializeConversationStreamFixture() },
  // Runs a real Harness conversation; only this script writes it, never ordinary tests.
  { path: CONVERSATION_STREAM_GOLDEN_FILE, content: await buildConversationStreamGolden() },
  // Runs the real session lifecycle against each engine; ordinary tests rebuild it in memory and
  // compare bytes, and only this script writes it.
  {
    path: SESSION_LIFECYCLE_WIRE_FILE,
    content: serializeSessionLifecycleWire(await buildSessionLifecycleWire()),
  },
  {
    path: SERVER_MESSAGES_SNAPSHOT_FILE,
    content: serializeProtocolFixture(
      SERVER_MESSAGES_FIXTURE_DESCRIPTION,
      buildCanonicalServerMessages(),
    ),
  },
  {
    path: APP_EVENT_MESSAGES_SNAPSHOT_FILE,
    content: serializeProtocolFixture(
      APP_EVENT_MESSAGES_FIXTURE_DESCRIPTION,
      buildCanonicalAppEventMessages(),
    ),
  },
  // Every route the server answers, for the client's route contract test.
  { path: ROUTES_SNAPSHOT_PATH, content: serializeRouteFixture() },
  // The media-info body shape the client decodes.
  { path: MEDIA_INFO_SNAPSHOT_FILE, content: serializeMediaInfoFixture() },
  // One schedule calendar answer, every entry shape.
  { path: SCHEDULE_CALENDAR_SNAPSHOT_FILE, content: serializeScheduleCalendarFixture() },
  // The plugin screen vocabulary and its stream, from the MCP Servers plugin's real pages.
  { path: SCREENS_SNAPSHOT_FILE, content: serializeScreensFixture() },
  // Every /pins body.
  { path: PINS_HTTP_SNAPSHOT_FILE, content: serializePinsHttpFixture() },
  // The live stream bodies, control frames, and real media frames the app decodes.
  { path: LIVE_STREAMS_SNAPSHOT_FILE, content: serializeLiveStreamsFixture() },
  // The source: path grammar, limits, error reasons, and sample source answers.
  { path: LIVE_DOCUMENTS_SNAPSHOT_FILE, content: await serializeLiveDocumentsFixture() },
  // What `oppi render --json` prints, from the real checker, and what a device uploads.
  { path: RENDER_PREVIEW_SNAPSHOT_FILE, content: await serializeRenderPreviewFixture() },
  // One surface per composite, plus the action, patch, and unknown-composite messages, decoded
  // by the server's tests and the Apple Codable tests from these same bytes.
  ...Object.entries(buildSurfaceFixtures()).map(([name, value]) => ({
    path: resolve(SURFACE_FIXTURES_DIR, name),
    content: serializeSurfaceFixture(value),
  })),
];

for (const fixture of fixtures) {
  mkdirSync(dirname(fixture.path), { recursive: true });
  writeFileSync(fixture.path, fixture.content);
  console.log(`Updated ${fixture.path}`);
}
