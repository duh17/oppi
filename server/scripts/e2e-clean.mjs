#!/usr/bin/env node
// Stops E2E servers that a dead run left behind, and in Docker mode the `oppi-e2e` container.
//
// E2E runs from other sessions share this machine and each owns its server, so a native
// listener is stopped only when it is an Oppi `serve` on an E2E native data dir
// (`oppi-e2e-native-*`, from e2e.sh or server/e2e/harness.ts) whose run is gone: the data dir
// was deleted, or the server was orphaned because the script that spawned it exited. A live
// run's server is never touched, whatever port it holds.
import { execFileSync, spawnSync } from "node:child_process";
import { existsSync } from "node:fs";

const E2E_NATIVE_DATA_DIR = /^(.*\/oppi-e2e-native-[^/]+)(?:\/|$)/;

function lsofLines(args) {
  const result = spawnSync("lsof", args, { encoding: "utf-8" });
  return result.stdout ? result.stdout.split("\n").filter(Boolean) : [];
}

function listenerPids() {
  const pids = lsofLines(["-nP", "-iTCP", "-sTCP:LISTEN", "-Fp"])
    .filter((line) => line.startsWith("p"))
    .map((line) => Number(line.slice(1)))
    .filter((value) => Number.isInteger(value) && value > 0);
  return [...new Set(pids)];
}

function psField(pid, field) {
  const result = spawnSync("ps", ["-ww", "-p", String(pid), "-o", `${field}=`], {
    encoding: "utf-8",
  });
  return result.status === 0 ? result.stdout.trim() : "";
}

/** The E2E native data dir among the files the process has open: its database and local socket. */
function e2eDataDirForPid(pid) {
  for (const line of lsofLines(["-nP", "-a", "-p", String(pid), "-Fn"])) {
    if (!line.startsWith("n")) continue;
    const match = E2E_NATIVE_DATA_DIR.exec(line.slice(1));
    if (match) return match[1];
  }
  return null;
}

function killPid(pid, label) {
  try {
    process.kill(pid, "SIGTERM");
    console.log(`[e2e-clean] SIGTERM ${pid} ${label}`);
  } catch (error) {
    console.warn(`[e2e-clean] could not SIGTERM ${pid}: ${error.message}`);
    return;
  }

  const deadline = Date.now() + 4000;
  while (Date.now() < deadline) {
    try {
      process.kill(pid, 0);
      Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 100);
    } catch {
      return;
    }
  }

  try {
    process.kill(pid, "SIGKILL");
    console.log(`[e2e-clean] SIGKILL ${pid} ${label}`);
  } catch {
    // Already gone.
  }
}

for (const pid of listenerPids()) {
  const command = psField(pid, "command");
  if (!command.includes("dist/src/cli.js serve") && !command.includes("src/cli.ts serve")) continue;
  const dataDir = e2eDataDirForPid(pid);
  if (!dataDir) continue;
  const orphaned = psField(pid, "ppid") === "1";
  const dataDirGone = !existsSync(dataDir);
  if (!orphaned && !dataDirGone) continue;
  const reason = dataDirGone ? "data dir deleted" : "orphaned";
  killPid(pid, `(stale E2E server, ${reason}: ${dataDir}) ${command}`);
}

if (process.env.E2E_NATIVE === "1" || process.env.E2E_SKIP_DOCKER_CLEAN === "1") {
  console.log("[e2e-clean] skipped Docker cleanup for native mode");
} else {
  const docker = spawnSync("docker", ["ps", "-aq", "--filter", "name=^/oppi-e2e$"], {
    encoding: "utf-8",
  });
  const containerIds = docker.status === 0 ? docker.stdout.split(/\s+/).filter(Boolean) : [];
  for (const id of containerIds) {
    try {
      execFileSync("docker", ["rm", "-f", id], { stdio: "inherit" });
      console.log(`[e2e-clean] removed docker container ${id}`);
    } catch (error) {
      console.warn(`[e2e-clean] could not remove docker container ${id}: ${error.message}`);
    }
  }
}
