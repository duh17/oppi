import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

import { afterEach, beforeEach, describe, expect, it } from "vitest";

import {
  HostResourceProbe,
  parseIOAcceleratorStats,
  parseMeminfoUsedBytes,
  parseVmStatUsedBytes,
} from "../src/host-resource-probe.js";
import { createRouteHelpers } from "../src/routes/http.js";
import { createServerMetricsRoutes } from "../src/routes/server-metrics.js";
import type { RouteContext, ServerMetricsControl } from "../src/routes/types.js";
import {
  readServerMetricsHistory,
  type ServerResourceRecord,
} from "../src/server-metrics-history.js";
import { resourceEventFields } from "../src/server-resource-sampler.js";
import { makeRequest, makeResponse } from "./harness/route-test-helpers.js";

const MINUTE = 60_000;
const HOUR = 60 * MINUTE;
const DAY = 24 * HOUR;
// 2026-10-16T00:00:00Z
const DAY0 = Date.UTC(2026, 9, 16);
const MB = 1024 * 1024;

function record(
  ts: number,
  values: { cpu: number; rss?: number; hostCpu?: number; gpuBusy?: number },
): ServerResourceRecord {
  return {
    ts,
    cpu: { user: values.cpu, system: 0, total: values.cpu },
    memory: { heapUsed: 10, heapTotal: 20, rss: values.rss ?? 100, external: 1 },
    sessions: { busy: 0, ready: 1, starting: 0, total: 1, peak: 1 },
    wsConnections: 2,
    eventLoop: { p50: 1, p95: 2, p99: 3, max: 4 },
    ...(values.hostCpu === undefined && values.gpuBusy === undefined
      ? {}
      : {
          host: {
            scope: "host" as const,
            cpu: values.hostCpu,
            memUsed: 1000,
            gpuBusy: values.gpuBusy,
          },
        }),
  };
}

/** A sample as the sampler writes it: one `server.resources` event line. */
function eventLine(sample: ServerResourceRecord): string {
  return JSON.stringify({
    v: 2,
    ts: sample.ts,
    origin: "server",
    name: "server.resources",
    fields: resourceEventFields(sample, undefined),
    tags: sample.host ? { host_scope: sample.host.scope } : {},
  });
}

/** Other server events share the day file; history must skip them. */
const OTHER_EVENT = JSON.stringify({
  v: 2,
  ts: DAY0,
  origin: "server",
  name: "server.ws_ping",
  fields: { rtt_ms: 999 },
  tags: {},
});

function writeRaw(dir: string, date: string, lines: string[]): void {
  writeFileSync(
    join(dir, `server-events-${date}.jsonl`),
    [OTHER_EVENT, ...lines].join("\n") + "\n",
  );
}

describe("server metrics history", () => {
  let dir: string;

  beforeEach(() => {
    dir = mkdtempSync(join(tmpdir(), "oppi-server-metrics-history-"));
  });

  afterEach(() => {
    rmSync(dir, { recursive: true, force: true });
  });

  it("buckets samples into avg/max with null gaps and the window's edges", async () => {
    const now = DAY0 + 10 * HOUR + 30 * 1000;
    writeRaw(
      dir,
      "2026-10-16",
      [
        record(now - 2 * HOUR, { cpu: 99 }), // before the 1h window
        record(now - 50 * MINUTE, { cpu: 10, hostCpu: 40 }),
        record(now - 50 * MINUTE + 20_000, { cpu: 30, hostCpu: 60 }),
        record(now - 5 * 1000, { cpu: 5 }), // pre-host sample in the current bucket
      ].map(eventLine),
    );

    const history = await readServerMetricsHistory(dir, "1h", now);

    expect(history.bucketMs).toBe(MINUTE);
    expect(history.ts).toHaveLength(60);
    expect(history.ts.at(-1)).toBe(DAY0 + 10 * HOUR);
    const i = history.ts.indexOf(DAY0 + 9 * HOUR + 10 * MINUTE);
    expect(history.series.cpu.avg[i]).toBe(20);
    expect(history.series.cpu.max[i]).toBe(30);
    // Host series average only the samples that carried host readings.
    expect(history.series.hostCpu.avg[i]).toBe(50);
    expect(history.series.cpu.avg[i + 1]).toBeNull();
    expect(history.series.cpu.avg.at(-1)).toBe(5);
    expect(history.series.hostCpu.avg.at(-1)).toBeNull();
    expect(history.series.cpu.max).not.toContain(99);
  });

  it("buckets the GPU series and leaves hosts without one as gaps", async () => {
    const now = DAY0 + 10 * HOUR + 30 * 1000;
    writeRaw(
      dir,
      "2026-10-16",
      [
        record(now - 50 * MINUTE, { cpu: 10, gpuBusy: 20 }),
        record(now - 50 * MINUTE + 20_000, { cpu: 30, gpuBusy: 60 }),
        // A sample from a host that reported no GPU: absent, never zero.
        record(now - 49 * MINUTE, { cpu: 12, hostCpu: 30 }),
      ].map(eventLine),
    );

    const history = await readServerMetricsHistory(dir, "1h", now);

    const i = history.ts.indexOf(DAY0 + 9 * HOUR + 10 * MINUTE);
    expect(history.series.gpuBusy.avg[i]).toBe(40);
    expect(history.series.gpuBusy.max[i]).toBe(60);
    expect(history.series.gpuBusy.avg[i + 1]).toBeNull();
    expect(history.series.hostCpu.avg[i + 1]).toBe(30);
  });

  it("reads every UTC day file a long range touches, skipping torn lines", async () => {
    const now = DAY0 + 3 * HOUR;
    writeRaw(dir, "2026-09-17", [eventLine(record(DAY0 - 29 * DAY + 5 * MINUTE, { cpu: 8 }))]);
    writeRaw(dir, "2026-10-15", [
      eventLine(record(DAY0 - DAY + HOUR, { cpu: 10 })),
      eventLine(record(DAY0 - DAY + HOUR + 30_000, { cpu: 50 })),
      '{"ts":12', // crash mid-append
    ]);
    writeRaw(dir, "2026-10-16", [eventLine(record(DAY0 + 2 * HOUR, { cpu: 7 }))]);

    const history = await readServerMetricsHistory(dir, "30d", now);

    expect(history.bucketMs).toBe(2 * HOUR);
    expect(history.ts).toHaveLength(360);
    expect(history.series.cpu.avg[history.ts.indexOf(DAY0 - DAY)]).toBe(30);
    expect(history.series.cpu.max[history.ts.indexOf(DAY0 - DAY)]).toBe(50);
    expect(history.series.cpu.avg[history.ts.indexOf(DAY0 - 29 * DAY)]).toBe(8);
    expect(history.series.cpu.avg.at(-1)).toBe(7);
  });
});

describe("GET/PUT /server/metrics", () => {
  let dir: string;

  beforeEach(() => {
    dir = mkdtempSync(join(tmpdir(), "oppi-server-metrics-route-"));
  });

  afterEach(() => {
    rmSync(dir, { recursive: true, force: true });
  });

  function routeWith(control: ServerMetricsControl) {
    const ctx = { serverMetrics: control, serverStartedAt: 1_000 } as unknown as RouteContext;
    const route = createServerMetricsRoutes(ctx, createRouteHelpers());
    return async (method: string, path: string, body?: unknown) => {
      const res = makeResponse();
      const handled = await route({
        method,
        path: path.split("?")[0],
        url: new URL(`http://localhost${path}`),
        req: makeRequest(body),
        res: res as never,
      });
      expect(handled).toBe(true);
      return { status: res.statusCode, json: JSON.parse(res.body) as Record<string, unknown> };
    };
  }

  it("serves history while enabled, nothing while off, and toggles the switch", async () => {
    let enabled = true;
    const latest = record(Date.now(), { cpu: 12, hostCpu: 30 });
    writeRaw(dir, new Date().toISOString().slice(0, 10), [eventLine(latest)]);
    const call = routeWith({
      telemetryDir: dir,
      intervalMs: 30_000,
      isEnabled: () => enabled,
      settings: () => ({ enabled, revision: 0 }),
      apply: (patch) => {
        enabled = patch.enabled;
        return { ok: true, current: { enabled, revision: 0 } };
      },
      latestSample: () => latest,
    });

    const on = await call("GET", "/server/metrics?range=1h");
    expect(on.status).toBe(200);
    expect(on.json).toMatchObject({ enabled: true, intervalMs: 30_000, serverStartedAt: 1_000 });
    expect(on.json.latest).toEqual(latest);
    const history = on.json.history as { series: { cpu: { avg: number[] } } };
    expect(history.series.cpu.avg.at(-1)).toBe(12);

    // A year of samples is not kept; the longest range is 30 days.
    expect((await call("GET", "/server/metrics?range=1y")).status).toBe(400);
    expect((await call("PUT", "/server/metrics/settings", { enabled: "no" })).status).toBe(400);

    expect((await call("PUT", "/server/metrics/settings", { enabled: false })).json).toEqual({
      enabled: false,
      revision: 0,
    });
    expect((await call("GET", "/server/metrics/settings")).json).toEqual({
      enabled: false,
      revision: 0,
    });
    const off = await call("GET", "/server/metrics?range=1h");
    expect(off.json).toMatchObject({ enabled: false, latest: null, history: null });
  });
});

describe("host resource probe", () => {
  let root: string;

  beforeEach(() => {
    root = mkdtempSync(join(tmpdir(), "oppi-host-probe-"));
    mkdirSync(join(root, "proc/self"), { recursive: true });
    writeFileSync(
      join(root, "proc/meminfo"),
      "MemTotal:       16000000 kB\nMemFree:  100 kB\nMemAvailable:    4000000 kB\n",
    );
  });

  afterEach(() => {
    rmSync(root, { recursive: true, force: true });
  });

  function writeCgroupV2(files: Record<string, string>): void {
    writeFileSync(join(root, "proc/self/cgroup"), "0::/\n");
    mkdirSync(join(root, "sys/fs/cgroup"), { recursive: true });
    for (const [name, text] of Object.entries(files)) {
      writeFileSync(join(root, "sys/fs/cgroup", name), text);
    }
  }

  it("reports a Docker container's cgroup usage against its limits, not the host's", async () => {
    writeFileSync(join(root, ".dockerenv"), "");
    writeCgroupV2({
      "memory.current": String(900 * MB),
      "memory.stat": `anon 500\ninactive_file ${100 * MB}\nactive_file 5\n`,
      "memory.max": String(2048 * MB),
      "cpu.max": "200000 100000\n",
      "cpu.stat": "usage_usec 1000000\nuser_usec 1\n",
    });
    let clock = 10_000;
    const probe = new HostResourceProbe({
      diskPath: root,
      fsRoot: root,
      platform: "linux",
      env: {},
      now: () => clock,
    });

    const first = await probe.sample();
    expect(first).toMatchObject({
      scope: "container",
      cpuCores: 2,
      cpuLimited: true,
      memUsed: 800,
      memTotal: 2048,
      memLimited: true,
    });
    expect(first.load1).toBeUndefined();
    expect(first.diskTotal).toBeGreaterThan(0);

    // 10 s on a 2-core limit is 20 s of CPU; 5 s used is 25%.
    clock += 10_000;
    writeFileSync(join(root, "sys/fs/cgroup/cpu.stat"), "usage_usec 6000000\n");
    expect((await probe.sample()).cpu).toBe(25);
  });

  it("uses machine memory as the ceiling when a container has no memory limit", async () => {
    writeFileSync(join(root, ".dockerenv"), "");
    writeCgroupV2({
      "memory.current": String(1000 * MB),
      "memory.stat": "inactive_file 0\n",
      "memory.max": "max\n",
      "cpu.max": "max 100000\n",
      "cpu.stat": "usage_usec 0\n",
    });
    const probe = new HostResourceProbe({
      diskPath: root,
      fsRoot: root,
      platform: "linux",
      env: {},
    });

    const sample = await probe.sample();
    expect(sample.scope).toBe("container");
    expect(sample.memTotal).toBeCloseTo(16000000 / 1024, 1);
    expect(sample.memUsed).toBe(1000);
    // The machine's capacity is not the container's limit, so it is not labeled one.
    expect(sample.memLimited).toBeUndefined();
    expect(sample.cpuLimited).toBeUndefined();
  });

  it("reads cgroup v1 controllers in older container runtimes", async () => {
    writeFileSync(join(root, ".dockerenv"), "");
    writeFileSync(join(root, "proc/self/cgroup"), "4:memory:/\n3:cpu,cpuacct:/\n");
    mkdirSync(join(root, "sys/fs/cgroup/memory"), { recursive: true });
    mkdirSync(join(root, "sys/fs/cgroup/cpu,cpuacct"), { recursive: true });
    writeFileSync(join(root, "sys/fs/cgroup/memory/memory.usage_in_bytes"), String(600 * MB));
    writeFileSync(
      join(root, "sys/fs/cgroup/memory/memory.stat"),
      `total_inactive_file ${100 * MB}\n`,
    );
    writeFileSync(join(root, "sys/fs/cgroup/memory/memory.limit_in_bytes"), "9223372036854771712");
    writeFileSync(join(root, "sys/fs/cgroup/cpu,cpuacct/cpuacct.usage"), "0");
    writeFileSync(join(root, "sys/fs/cgroup/cpu,cpuacct/cpu.cfs_quota_us"), "50000");
    writeFileSync(join(root, "sys/fs/cgroup/cpu,cpuacct/cpu.cfs_period_us"), "100000");
    const probe = new HostResourceProbe({
      diskPath: root,
      fsRoot: root,
      platform: "linux",
      env: {},
    });

    expect(await probe.sample()).toMatchObject({
      scope: "container",
      cpuCores: 0.5,
      cpuLimited: true,
      memUsed: 500,
    });
  });

  it("reads cgroup v1 usage and quota when cpu and cpuacct are mounted apart", async () => {
    writeFileSync(join(root, ".dockerenv"), "");
    writeFileSync(join(root, "proc/self/cgroup"), "5:memory:/\n4:cpuacct:/\n3:cpu:/\n");
    for (const dir of ["memory", "cpu", "cpuacct"]) {
      mkdirSync(join(root, "sys/fs/cgroup", dir), { recursive: true });
    }
    writeFileSync(join(root, "sys/fs/cgroup/memory/memory.usage_in_bytes"), String(300 * MB));
    writeFileSync(join(root, "sys/fs/cgroup/memory/memory.stat"), "total_inactive_file 0\n");
    writeFileSync(join(root, "sys/fs/cgroup/memory/memory.limit_in_bytes"), String(1024 * MB));
    writeFileSync(join(root, "sys/fs/cgroup/cpuacct/cpuacct.usage"), "0");
    writeFileSync(join(root, "sys/fs/cgroup/cpu/cpu.cfs_quota_us"), "300000");
    writeFileSync(join(root, "sys/fs/cgroup/cpu/cpu.cfs_period_us"), "100000");
    const probe = new HostResourceProbe({
      diskPath: root,
      fsRoot: root,
      platform: "linux",
      env: {},
    });

    expect(await probe.sample()).toMatchObject({
      scope: "container",
      cpuCores: 3,
      cpuLimited: true,
      memTotal: 1024,
      memLimited: true,
    });
  });

  it("leaves a container's CPU and memory out when its cgroup is unreadable", async () => {
    writeFileSync(join(root, ".dockerenv"), "");
    const probe = new HostResourceProbe({
      diskPath: root,
      fsRoot: root,
      platform: "linux",
      env: {},
    });

    const sample = await probe.sample();
    expect(sample.scope).toBe("container");
    expect(sample.memUsed).toBeUndefined();
    expect(sample.cpuCores).toBeUndefined();
  });

  it("reports a plain Linux host from /proc/meminfo with load average", async () => {
    const probe = new HostResourceProbe({
      diskPath: root,
      fsRoot: root,
      platform: "linux",
      env: {},
    });

    const sample = await probe.sample();
    expect(sample).toMatchObject({
      scope: "host",
      memUsed: 12000000 / 1024,
      memTotal: 16000000 / 1024,
    });
    expect(typeof sample.load1).toBe("number");
  });
});

describe("host memory parsing", () => {
  it("reads Activity Monitor's Memory Used from vm_stat", () => {
    const output = [
      "Mach Virtual Memory Statistics: (page size of 16384 bytes)",
      "Pages free:                                  3492898.",
      "Pages wired down:                            8217591.",
      "Pages purgeable:                               49111.",
      "Anonymous pages:                             5273308.",
      "Pages occupied by compressor:                3457473.",
    ].join("\n");
    expect(parseVmStatUsedBytes(output)).toBe((5273308 - 49111 + 8217591 + 3457473) * 16384);
    expect(parseVmStatUsedBytes("Pages free: 1.")).toBeUndefined();
  });

  it("reads used memory from /proc/meminfo as total minus available", () => {
    const output = "MemTotal:       16000000 kB\nMemFree:  100 kB\nMemAvailable:    4000000 kB\n";
    expect(parseMeminfoUsedBytes(output)).toEqual({
      used: 12000000 * 1024,
      total: 16000000 * 1024,
    });
  });
});

describe("host GPU", () => {
  /**
   * `ioreg -r -d 1 -c IOAccelerator` on an M3 Ultra, trimmed to the accelerator
   * node: the real properties, the real key order, and the driver's own
   * "In use system memory (driver)" beside the GPU's "In use system memory".
   */
  const ACCELERATOR = `+-o AGXAcceleratorG15X  <class AGXAcceleratorG15X, id 0x10000082c, registered, matched, active, busy 0 (48655 ms), retain 101>
    {
      "SchedulerState" = {"Stamps"=(),"BusyWorkQueues"=()}
      "vendor-id" = <6b100000>
      "AGCInfo" = {"fLastSubmissionPID"=57297,"fSubmissionsSinceLastCheck"=0,"fBusyCount"=0}
      "IONameMatched" = "gpu,t6032"
      "MetalPluginName" = "AGXMetalG15X_M2"
      "PerformanceStatistics" = {"In use system memory (driver)"=0,"Alloc system memory"=288142442496,"Tiler Utilization %"=1,"recoveryCount"=0,"lastRecoveryTime"=0,"Renderer Utilization %"=1,"TiledSceneBytes"=2359296,"Device Utilization %"=96,"SplitSceneCount"=0,"Allocated PB Size"=303562752,"In use system memory"=937213952}
      "IOPowerManagement" = {"CurrentPowerState"=1,"CapabilityFlags"=2,"MaxPowerState"=1,"DriverPowerState"=1}
      "model" = "Apple M3 Ultra"
      "gpu-core-count" = 80
      "IONameMatch" = ("gpu,t8015","gpu,t8027","gpu,t8030","gpu,t8103","gpu,t6031","gpu,t6032","gpu,t6034")
      "IOClass" = "AGXAcceleratorG15X"
      "GPUConfigurationVariable" = {"num_gps"=32,"gpu_gen"=15,"is_sksm"=0,"usc_gen"=3,"num_cores"=80,"num_mgpus"=8,"gpu_var"="D","core_mask_list"=(1023,1023,1023,1023,1023,1023,1023,1023),"num_frags"=80}
      "IOReportLegend" = ({"IOReportChannels"=((1,6442450945,"Alloc system memory"),(2,6442450945,"In use system memory"),(3,6442450945,"GPU Restart Count"),(4,6442450945,"In use system memory (driver)"),(5,6442450945,"Last GPU Restart")),"IOReportGroupName"="GPU Stats"})
      "IOMatchCategory" = "IOAccelerator"
      "SurfaceList" = ()
    }`;

  it("reads utilization, in-use memory, and cores from PerformanceStatistics", () => {
    expect(parseIOAcceleratorStats(ACCELERATOR)).toEqual({
      busy: 96,
      cores: 80,
      memUsedBytes: 937213952,
    });
  });

  it("reports the busier GPU, never one device's use beside another's memory", () => {
    const second = ACCELERATOR.replace("AGXAcceleratorG15X", "AGXAcceleratorG14X")
      .replace('"Device Utilization %"=96', '"Device Utilization %"=7')
      .replace('"In use system memory"=937213952', '"In use system memory"=1048576')
      .replace('"gpu-core-count" = 80', '"gpu-core-count" = 16');
    expect(parseIOAcceleratorStats(`${second}\n${ACCELERATOR}`)).toEqual({
      busy: 96,
      cores: 80,
      memUsedBytes: 937213952,
    });
  });

  it("has no reading without an accelerator, or without utilization", () => {
    expect(parseIOAcceleratorStats("")).toBeUndefined();
    expect(
      parseIOAcceleratorStats('+-o AGXAcceleratorG15X\n    {\n      "gpu-core-count" = 80\n    }'),
    ).toBeUndefined();
  });

  let root: string;

  beforeEach(() => {
    root = mkdtempSync(join(tmpdir(), "oppi-host-gpu-"));
  });

  afterEach(() => {
    rmSync(root, { recursive: true, force: true });
  });

  it("samples a macOS host's GPU readings from ioreg", async () => {
    const probe = new HostResourceProbe({
      diskPath: root,
      platform: "darwin",
      ioregOutput: async () => ACCELERATOR,
    });

    expect(await probe.sample()).toMatchObject({ gpuBusy: 96, gpuCores: 80, gpuMemUsed: 893.8 });
  });

  it("leaves the GPU out when ioreg cannot answer, and on hosts that have none", async () => {
    const failing = new HostResourceProbe({
      diskPath: root,
      platform: "darwin",
      ioregOutput: async () => {
        throw new Error("ioreg failed");
      },
    });
    expect((await failing.sample()).gpuBusy).toBeUndefined();

    let read = false;
    const linux = new HostResourceProbe({
      diskPath: root,
      platform: "linux",
      fsRoot: root,
      env: {},
      ioregOutput: async () => {
        read = true;
        return ACCELERATOR;
      },
    });
    const sample = await linux.sample();
    expect(sample.gpuBusy).toBeUndefined();
    expect(read).toBe(false);
  });
});
