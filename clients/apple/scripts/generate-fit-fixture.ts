#!/usr/bin/env bun
/**
 * Generates the synthetic 5-mile run FIT fixture at
 * `protocol/fixtures/formats/fit/river-loop.fit`: records with position,
 * altitude, distance, heart rate, cadence and power, a lap per mile, and a
 * running session.
 *
 * Uses purely synthetic trigonometric geometry (no real activity data).
 * Run: bun clients/apple/scripts/generate-fit-fixture.ts
 */
import { mkdirSync, writeFileSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const REPO = resolve(dirname(fileURLToPath(import.meta.url)), "..", "..", "..");
const OUTPUT_PATH = join(REPO, "protocol/fixtures/formats/fit/river-loop.fit");

const FIT_EPOCH_UNIX = 631_065_600; // 1989-12-31T00:00:00Z
const DEGREES_TO_SEMICIRCLES = 2_147_483_648 / 180;

const CRC_TABLE = [
  0x0000, 0xcc01, 0xd801, 0x1400, 0xf001, 0x3c00, 0x2800, 0xe401,
  0xa001, 0x6c00, 0x7800, 0xb401, 0x5000, 0x9c01, 0x8801, 0x4400,
];

function fitCrc16(bytes: Uint8Array): number {
  let crc = 0;
  for (const byte of bytes) {
    let tmp = CRC_TABLE[crc & 0x0f]!;
    crc = (crc >> 4) & 0x0fff;
    crc = crc ^ tmp ^ CRC_TABLE[byte & 0x0f]!;
    tmp = CRC_TABLE[crc & 0x0f]!;
    crc = (crc >> 4) & 0x0fff;
    crc = crc ^ tmp ^ CRC_TABLE[(byte >> 4) & 0x0f]!;
  }
  return crc & 0xffff;
}

class ByteWriter {
  private readonly chunks: number[] = [];

  u8(v: number): void {
    this.chunks.push(v & 0xff);
  }

  u16LE(v: number): void {
    this.chunks.push(v & 0xff, (v >> 8) & 0xff);
  }

  u32LE(v: number): void {
    this.chunks.push(v & 0xff, (v >> 8) & 0xff, (v >> 16) & 0xff, (v >>> 24) & 0xff);
  }

  i32LE(v: number): void {
    this.u32LE(v >>> 0);
  }

  ascii(text: string): void {
    for (let i = 0; i < text.length; i++) this.u8(text.charCodeAt(i));
  }

  bytes(data: Uint8Array): void {
    for (const b of data) this.chunks.push(b);
  }

  toUint8Array(): Uint8Array {
    return new Uint8Array(this.chunks);
  }
}

function buildSyntheticFiveMileFit(): Uint8Array {
  const data = new ByteWriter();

  // Definition message: local 0 -> global 0 (file_id), little-endian
  // Fields: type (0, enum, 1B), manufacturer (1, uint16, 2B), time_created (4, uint32, 4B)
  data.u8(0x40); // definition, local 0
  data.u8(0x00); // reserved
  data.u8(0x00); // little-endian
  data.u16LE(0); // global 0: file_id
  data.u8(3); // 3 fields
  data.u8(0); data.u8(1); data.u8(0x00); // type: enum
  data.u8(1); data.u8(2); data.u8(0x84); // manufacturer: uint16
  data.u8(4); data.u8(4); data.u8(0x86); // time_created: uint32

  const startUnix = 1_791_815_400; // 2026-10-12T14:30:00Z
  const startFit = startUnix - FIT_EPOCH_UNIX;

  // Data message: local 0 (file_id: activity = 4, development manufacturer = 255)
  data.u8(0x00);
  data.u8(4);
  data.u16LE(255);
  data.u32LE(startFit);

  // Definition message: local 1 -> global 20 (record), little-endian
  // Fields:
  //   253: timestamp (uint32, 4B)
  //     0: position_lat (sint32, 4B)
  //     1: position_long (sint32, 4B)
  //    78: enhanced_altitude (uint32, 4B, scale 5, offset 500)
  //     5: distance (uint32, 4B, scale 100)
  //     3: heart_rate (uint8, 1B)
  //     4: cadence (uint8, 1B, strides per minute)
  //     7: power (uint16, 2B, watts)
  data.u8(0x41); // definition, local 1
  data.u8(0x00); // reserved
  data.u8(0x00); // little-endian
  data.u16LE(20); // global 20: record
  data.u8(8); // 8 fields
  data.u8(253); data.u8(4); data.u8(0x86); // timestamp
  data.u8(0); data.u8(4); data.u8(0x85); // position_lat (sint32)
  data.u8(1); data.u8(4); data.u8(0x85); // position_long (sint32)
  data.u8(78); data.u8(4); data.u8(0x86); // enhanced_altitude (uint32)
  data.u8(5); data.u8(4); data.u8(0x86); // distance (uint32)
  data.u8(3); data.u8(1); data.u8(0x02); // heart_rate (uint8)
  data.u8(4); data.u8(1); data.u8(0x02); // cadence (uint8)
  data.u8(7); data.u8(2); data.u8(0x84); // power (uint16)

  // Synthetic 60-sided loop around a circle of 5 miles' circumference
  const centerLat = 45.51;
  const centerLon = -122.67;
  const pointCount = 60;
  const radius = (5 * 1_609.344) / (2 * Math.PI);
  const metersPerDegLat = (6_371_000 * Math.PI) / 180;
  const metersPerDegLon = metersPerDegLat * Math.cos((centerLat * Math.PI) / 180);
  const segmentMeters = 2 * radius * Math.sin(Math.PI / pointCount);

  let elapsedSeconds = 0;
  let cumulativeMeters = 0;
  // Each mile's first sample: [timestamp, cumulative metres, heart rates].
  const laps: { start: number; startMeters: number; heartRates: number[] }[] = [];
  let lastTimestamp = startFit;

  for (let index = 0; index <= pointCount; index++) {
    const angle = (2 * Math.PI * index) / pointCount;
    const lat = centerLat + (radius * Math.sin(angle)) / metersPerDegLat;
    const lon = centerLon + (radius * Math.cos(angle)) / metersPerDegLon;
    const elevation = 30 + 18 * Math.sin(2 * angle) + 6 * Math.sin(5 * angle);
    if (index > 0) {
      const secondsPerMile = 510 + 14 * Math.sin(3 * angle + 1);
      elapsedSeconds += (segmentMeters / 1_609.344) * secondsPerMile;
      cumulativeMeters += segmentMeters;
    }
    const heartRate = 146 + Math.round((14 * index) / pointCount);
    const cadence = 86 + Math.round(2 * Math.sin(3 * angle));
    const power = 250 + Math.round(30 * Math.sin(2 * angle + 0.5));
    const timestamp = startFit + Math.round(elapsedSeconds);
    const mile = Math.min(4, Math.floor(cumulativeMeters / 1_609.344));
    if (laps.length <= mile) laps.push({ start: timestamp, startMeters: cumulativeMeters, heartRates: [] });
    laps[laps.length - 1]!.heartRates.push(heartRate);
    lastTimestamp = timestamp;

    data.u8(0x01); // data, local 1
    data.u32LE(timestamp);
    data.i32LE(Math.round(lat * DEGREES_TO_SEMICIRCLES));
    data.i32LE(Math.round(lon * DEGREES_TO_SEMICIRCLES));
    data.u32LE(Math.round((elevation + 500) * 5));
    data.u32LE(Math.round(cumulativeMeters * 100));
    data.u8(heartRate);
    data.u8(cadence);
    data.u16LE(power);
  }

  // Definition message: local 2 -> global 19 (lap)
  //   253: timestamp (end), 2: start_time, 7: total_elapsed_time (ms),
  //   8: total_timer_time (ms), 9: total_distance (cm), 15: avg_heart_rate
  data.u8(0x42);
  data.u8(0x00);
  data.u8(0x00);
  data.u16LE(19);
  data.u8(6);
  data.u8(253); data.u8(4); data.u8(0x86);
  data.u8(2); data.u8(4); data.u8(0x86);
  data.u8(7); data.u8(4); data.u8(0x86);
  data.u8(8); data.u8(4); data.u8(0x86);
  data.u8(9); data.u8(4); data.u8(0x86);
  data.u8(15); data.u8(1); data.u8(0x02);
  laps.forEach((lap, index) => {
    const next = laps[index + 1];
    const end = next ? next.start : lastTimestamp;
    const endMeters = next ? next.startMeters : cumulativeMeters;
    const averageHeartRate = Math.round(lap.heartRates.reduce((a, b) => a + b, 0) / lap.heartRates.length);
    data.u8(0x02);
    data.u32LE(end);
    data.u32LE(lap.start);
    data.u32LE((end - lap.start) * 1000);
    data.u32LE((end - lap.start) * 1000);
    data.u32LE(Math.round((endMeters - lap.startMeters) * 100));
    data.u8(averageHeartRate);
  });

  // Definition message: local 3 -> global 18 (session): 253 timestamp, 5 sport (enum)
  data.u8(0x43);
  data.u8(0x00);
  data.u8(0x00);
  data.u16LE(18);
  data.u8(2);
  data.u8(253); data.u8(4); data.u8(0x86);
  data.u8(5); data.u8(1); data.u8(0x00);
  data.u8(0x03);
  data.u32LE(lastTimestamp);
  data.u8(1); // running

  const dataBytes = data.toUint8Array();

  // 14-byte FIT v2.0 header + CRC
  const headerWithoutCrc = new ByteWriter();
  headerWithoutCrc.u8(14); // header size
  headerWithoutCrc.u8(0x20); // protocol version 2.0
  headerWithoutCrc.u16LE(2110); // profile version 21.10
  headerWithoutCrc.u32LE(dataBytes.length);
  headerWithoutCrc.ascii(".FIT");
  const headerPrefix = headerWithoutCrc.toUint8Array();
  const headerCrc = fitCrc16(headerPrefix);

  const file = new ByteWriter();
  file.bytes(headerPrefix);
  file.u16LE(headerCrc);
  file.bytes(dataBytes);
  const bodyBeforeFileCrc = file.toUint8Array();
  const fileCrc = fitCrc16(bodyBeforeFileCrc);
  file.u16LE(fileCrc);

  return file.toUint8Array();
}

mkdirSync(dirname(OUTPUT_PATH), { recursive: true });
const bytes = buildSyntheticFiveMileFit();
writeFileSync(OUTPUT_PATH, bytes);
console.log(`Wrote ${OUTPUT_PATH} (${bytes.length} bytes).`);
