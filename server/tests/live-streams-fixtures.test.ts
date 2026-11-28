import { readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";
import { readMediaFrameHeader } from "../src/live-streams/media-frame.js";
import {
  buildLiveStreamsFixture,
  LIVE_STREAMS_SNAPSHOT_FILE,
  serializeLiveStreamsFixture,
} from "./live-streams-fixtures.js";

describe("live streams protocol fixture", () => {
  it("matches the committed protocol/live-streams.json", () => {
    // Never writes: a deliberate regeneration runs `npm run protocol:fixtures:update`.
    expect(serializeLiveStreamsFixture()).toBe(readFileSync(LIVE_STREAMS_SNAPSHOT_FILE, "utf8"));
  });

  it("reads back every frame's header, including a sequence and a clock at their wrap", () => {
    for (const frame of buildLiveStreamsFixture().media) {
      const bytes = Buffer.from(frame.frameHex, "hex");
      const { payloadOffset, ...header } = readMediaFrameHeader(bytes);
      expect(header).toEqual(frame.header);
      expect(bytes.subarray(payloadOffset).toString("hex")).toBe(frame.payloadHex);
    }
  });
});
