import { readFileSync } from "node:fs";
import { join } from "node:path";
import { FlvStreamReader } from "../src/live-streams/flv-stream.js";
import { encodeMediaFrame, type MediaFrameHeader } from "../src/live-streams/media-frame.js";
import type {
  LiveStreamClientMessage,
  LiveStreamCreateResponse,
  LiveStreamListResponse,
  LiveStreamOrigin,
  LiveStreamPauseResponse,
  LiveStreamServerMessage,
} from "../src/types.js";
import { PROTOCOL_DIR } from "./protocol-fixtures.js";

/**
 * `protocol/live-streams.json`: the `GET`/`POST /media/v1/streams` bodies, a device's answer to
 * `POST /media/v1/streams/{name}/pause`, the lane's control frames both ways, and media frames as
 * hex with the header each one carries. The media are the first
 * frames of two real 64x64 streams, as the relay sent them from an ffmpeg publish: x264 (its IDR
 * carries x264's SEI before the slice) and x265 over Enhanced RTMP, each a configuration record,
 * a keyframe and the P-frame after it, so the app decodes them; then the AAC of ffmpeg's native
 * encoder (AAC-LC, 22.05 kHz mono), its AudioSpecificConfig and first two raw frames, 46 ms apart.
 *
 * Only this serializer defines the bytes. `live-streams-fixtures.test.ts` rebuilds it in memory
 * and compares against the committed file; `npm run protocol:fixtures:update` writes it. Apple
 * `LiveStreamProtocolTests` decodes every body and frame.
 */
export const LIVE_STREAMS_SNAPSHOT_FILE = join(PROTOCOL_DIR, "live-streams.json");

const KEY = "sim-q2V8yJ0aV5mH3cN7tB1wXg";
const URL = `rtmp://127.0.0.1:1935/live/${KEY}`;
const CREATED_AT = 1_764_300_000_000;

const H264_RECORD = "0142c00affe100166742c00ada109b011000000300100000030148f1226a01000468ce0fc8";
const H264_IDR = [
  "000002520605ffff4edc45e9bde6d948b7962cd820d923eeef78323634202d20636f7265203136352072333232322062",
  "333536303561202d20482e3236342f4d5045472d342041564320636f646563202d20436f70796c65667420323030332d",
  "32303235202d20687474703a2f2f7777772e766964656f6c616e2e6f72672f783236342e68746d6c202d206f7074696f",
  "6e733a2063616261633d30207265663d31206465626c6f636b3d303a303a3020616e616c7973653d303a30206d653d64",
  "6961207375626d653d30207073793d31207073795f72643d312e30303a302e3030206d697865645f7265663d30206d65",
  "5f72616e67653d3136206368726f6d615f6d653d31207472656c6c69733d30203878386463743d302063716d3d302064",
  "6561647a6f6e653d32312c313120666173745f70736b69703d31206368726f6d615f71705f6f66667365743d30207468",
  "72656164733d31206c6f6f6b61686561645f746872656164733d3120736c696365645f746872656164733d30206e723d",
  "3020646563696d6174653d3120696e7465726c616365643d3020626c757261795f636f6d7061743d3020636f6e737472",
  "61696e65645f696e7472613d3020626672616d65733d3020776569676874703d30206b6579696e743d3330206b657969",
  "6e745f6d696e3d33207363656e656375743d3020696e7472615f726566726573683d302072633d637266206d62747265",
  "653d30206372663d32332e302071636f6d703d302e36302071706d696e3d302071706d61783d3639207170737465703d",
  "342069705f726174696f3d312e34302061713d300080000000736588843a1180e00020fc00020c6000204e6382000100",
  "300c1406020002c0e78069f01c00041fc0004180000409801de08000400803859208000b831c7bcb84e6c07000107f00",
  "010620001024007782000100200e164820002e0c71eb01c00041f800041880004094009f2ebacbdf5d75d75d78",
].join("");
const H264_P =
  "00000031419a2011af04914c5314c5300e023e09228c518a3146034015f04914628c518a3016013e08e28c518a31460040759f8880";
const HEVC_RECORD = [
  "0101600000009000000000001ef000fcfdf8f800000f03200001001840010c01ffff0160000003009000000300000300",
  "1eba0240210001002842010101600000030090000003000003001ea020810596e92930bc05a020000003002000000301",
  "4122000100064401c073c089",
].join("");
const HEVC_IDR = [
  "000000b12801ac461af2698dcf7cb0655bfaf24daf41fdc5a199cbb4be02998d2c4ac0cae3c80af837c20104c8c80b5c",
  "cb839a60bbde69feb3d983618311353bdf8acb122a2aee27c683182c5d15ca7fc43c4c211fd9dab49d6ae22cb0222b2a",
  "e996b8a3dd1f3d771dd738486dc15dff72530ae1fffdd95957e922e143d98a477e59b74851085c64f14b8e3848555e5b",
  "a106b52202ff6ce65df5b50b9e52599f4619177509435856a974a2d40ca3b676d02e8bb8f8",
].join("");
const HEVC_P = "000000090201d009788230a0c4";

/**
 * The AudioSpecificConfig and the first two raw AAC frames of the ffmpeg FLV the extension
 * publish tests replay, read as the relay reads them.
 */
function aacFromFfmpeg(): { config: string; frames: string[] } {
  const audio = { config: "", frames: [] as string[] };
  const reader = new FlvStreamReader({
    name: "fixture",
    config: () => {},
    frame: () => {},
    audioConfig: (_codec, record) => (audio.config = record.toString("hex")),
    audioFrame: (_codec, _dts, data) => audio.frames.push(data.toString("hex")),
    audioRefused: (detail) => {
      throw new Error(detail);
    },
    end: () => {},
  });
  reader.write(
    readFileSync(join(import.meta.dirname, "fixtures", "live-streams", "ffmpeg-h264-aac.flv")),
  );
  return { config: audio.config, frames: audio.frames.slice(0, 2) };
}

function stream(
  codec: MediaFrameHeader["codec"],
  start: number,
  record: string,
  idr: string,
  p: string,
) {
  const header = (fields: Partial<MediaFrameHeader>): MediaFrameHeader => ({
    codec,
    keyframe: false,
    config: false,
    sequence: 0,
    serverTimeMs: start,
    dts: 0,
    cts: 0,
    ...fields,
  });
  return [
    { header: header({ config: true }), payload: record },
    { header: header({ keyframe: true, serverTimeMs: start + 17 }), payload: idr },
    { header: header({ sequence: 1, serverTimeMs: start + 117, dts: 100 }), payload: p },
  ];
}

export function buildLiveStreamsFixture() {
  const bySession: LiveStreamOrigin = {
    kind: "session",
    sessionId: "2f8c1b7e-5d4a-4e3b-9c2d-1a0b9c8d7e6f",
    sessionName: "Simulator QA",
    agentName: "Tester",
  };
  const deviceList: LiveStreamListResponse = {
    streams: [
      {
        name: "sim",
        live: true,
        paused: false,
        codec: "h264",
        viewers: 1,
        origin: { kind: "owner" },
        publisher: bySession,
      },
      { name: "desk", live: false, paused: false, viewers: 0 },
      {
        name: "browser",
        live: false,
        paused: true,
        viewers: 2,
        origin: { kind: "plugin", sessionId: "7a6b5c4d-3e2f-4a1b-8c9d-0e1f2a3b4c5d" },
      },
    ],
  };
  const ownerList: LiveStreamListResponse = {
    streams: [
      {
        name: "sim",
        live: true,
        paused: false,
        codec: "h264",
        viewers: 1,
        url: URL,
        createdAt: CREATED_AT,
        readers: 1,
        origin: { kind: "owner" },
        publisher: bySession,
      },
    ],
    ingest: { enabled: true, listening: true, port: 1935 },
  };
  const created: LiveStreamCreateResponse = {
    stream: {
      name: "sim",
      live: false,
      paused: false,
      viewers: 0,
      url: URL,
      createdAt: CREATED_AT,
      readers: 0,
      origin: bySession,
    },
    ingest: { enabled: false, listening: false, port: 1935 },
  };
  const paused: LiveStreamPauseResponse = {
    stream: { name: "sim", live: false, paused: true, viewers: 1 },
  };
  const control: LiveStreamServerMessage[] = [
    { type: "hello", v: 1, name: "sim", live: true, paused: false, audio: true },
    { type: "hello", v: 1, name: "desk", live: false, paused: false, audio: false },
    { type: "hello", v: 1, name: "browser", live: false, paused: true, audio: false },
    { type: "tracks", audio: true },
    { type: "state", live: false, paused: false },
    { type: "state", live: true, paused: false },
    { type: "state", live: false, paused: true },
    { type: "ended", reason: "removed" },
    { type: "ended", reason: "off" },
  ];
  const client: LiveStreamClientMessage[] = [
    // Unmuted in the foreground, the app in the background (listening), muted.
    { type: "subscribe", video: true, audio: true },
    { type: "subscribe", video: false, audio: true },
    { type: "subscribe", audio: false },
  ];
  const aac = aacFromFfmpeg();
  const audioStart = 1_764_300_002_100;
  const audioHeader = (fields: Partial<MediaFrameHeader>): MediaFrameHeader => ({
    codec: "aac",
    keyframe: true,
    config: false,
    sequence: 0,
    serverTimeMs: audioStart,
    dts: 0,
    cts: 0,
    ...fields,
  });
  const frames = [
    ...stream("h264", 1_764_300_000_100, H264_RECORD, H264_IDR, H264_P),
    ...stream("hevc", 1_764_300_001_100, HEVC_RECORD, HEVC_IDR, HEVC_P),
    { header: audioHeader({ keyframe: false, config: true }), payload: aac.config },
    { header: audioHeader({ serverTimeMs: audioStart + 3 }), payload: aac.frames[0]! },
    {
      header: audioHeader({ sequence: 1, serverTimeMs: audioStart + 49, dts: 46 }),
      payload: aac.frames[1]!,
    },
    // The header's limits: a sequence and a publisher clock at their wrap, a negative offset.
    {
      header: {
        codec: "hevc" as const,
        keyframe: false,
        config: false,
        sequence: 4_294_967_295,
        serverTimeMs: 1_764_300_009_999,
        dts: 4_294_967_295,
        cts: -33,
      },
      payload: HEVC_P,
    },
  ];
  return {
    http: { deviceList, ownerList, created, paused },
    control,
    client,
    media: frames.map(({ header, payload }) => ({
      header,
      payloadHex: payload,
      frameHex: encodeMediaFrame(header, Buffer.from(payload, "hex")).toString("hex"),
    })),
  };
}

export function serializeLiveStreamsFixture(): string {
  return JSON.stringify(buildLiveStreamsFixture(), null, 2) + "\n";
}
