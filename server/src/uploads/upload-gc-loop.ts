import { safeErrorMessage } from "../log-utils.js";
import { createLogger } from "../logger.js";
import type { ServerConfig } from "../types.js";
import {
  garbageCollectUploadStore,
  resolveUploadStoreConfig,
  type UploadStoreConfigResolved,
} from "./local-upload-store.js";

const MIN_UPLOAD_GC_INTERVAL_MS = 5 * 60 * 1000;
const MAX_UPLOAD_GC_INTERVAL_MS = 60 * 60 * 1000;

const log = createLogger({ base: { component: "server" } });

function uploadGcIntervalMs(config: UploadStoreConfigResolved): number {
  const ttlFloor = Math.min(config.unusedTtlMs, config.retainedTtlMs);
  return Math.max(
    MIN_UPLOAD_GC_INTERVAL_MS,
    Math.min(MAX_UPLOAD_GC_INTERVAL_MS, Math.max(1, Math.floor(ttlFloor / 2))),
  );
}

export class UploadGcLoop {
  private timer: ReturnType<typeof setInterval> | null = null;
  /** The upload GC pass in flight; stop() waits for it so nothing writes after stop(). */
  private inFlight: Promise<void> | undefined;

  constructor(private readonly getConfig: () => ServerConfig) {}

  start(): void {
    const config = resolveUploadStoreConfig(this.getConfig());
    const pass = async (): Promise<void> => {
      try {
        const result = await garbageCollectUploadStore(resolveUploadStoreConfig(this.getConfig()));
        if (result.removedRecords || result.removedTmpFiles || result.removedBlobs) {
          log.info("upload_store.gc.completed", {
            removedRecords: result.removedRecords,
            removedTmpFiles: result.removedTmpFiles,
            removedBlobs: result.removedBlobs,
          });
        }
      } catch (err: unknown) {
        log.warn("upload_store.gc.failed", {
          error: safeErrorMessage(err),
        });
      }
    };
    // One pass at a time, tracked: a pass creates the store's directories, so one that
    // outlived stop() would write into a data directory the owner is already removing.
    const run = (): void => {
      if (this.inFlight) return;
      const inFlight = pass().finally(() => {
        if (this.inFlight === inFlight) this.inFlight = undefined;
      });
      this.inFlight = inFlight;
    };

    run();
    this.timer = setInterval(run, uploadGcIntervalMs(config));
    this.timer.unref?.();
  }

  stop(): void {
    if (!this.timer) {
      return;
    }
    clearInterval(this.timer);
    this.timer = null;
  }

  async drain(): Promise<void> {
    await this.inFlight;
  }
}
