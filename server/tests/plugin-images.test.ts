import { mkdirSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { afterEach, beforeAll, beforeEach, describe, expect, it, vi } from "vitest";
import { ModelRuntime, SettingsManager } from "@earendil-works/pi-coding-agent";
import { announceViewListings } from "../src/plugin-views.js";
import { ScreensStreamMux } from "../src/screens-stream.js";
import { SERVER_FEATURE_DEFAULTS } from "../src/server-features.js";
import { SessionManager } from "../src/sessions.js";
import { Storage } from "../src/storage.js";
import { bootDurablePlugins, DURABLE_BOOT_TIMEOUT_MS } from "./harness/durable-boot.js";
import { pngFixture } from "./harness/image-fixtures.js";
import { screensClient, type FakeScreensSocket } from "./harness/screens-client.js";
import { makeTempDir } from "./harness/temp-dir.js";

beforeAll(bootDurablePlugins, DURABLE_BOOT_TIMEOUT_MS);

const DAY_MS = 24 * 60 * 60 * 1000;

// An owner plugin that ships `mark.png` and shows it on its one row.
const PLUGIN = `
import { defineImage, definePlugin, defineView, sidebar } from "oppi/v1";
const mark = defineImage(new URL("./mark.png", import.meta.url));
const view = defineView({
  id: "acme.marks",
  title: "Marks",
  icon: "list.bullet",
  placement: sidebar({ order: 1 }),
  load: ({ page }) => (page === "list" ? 1 : undefined),
  page: () => ({
    title: "Marks",
    sections: [{ id: "marks", rows: [{ kind: "item", id: "m", title: "Mark", symbol: "list.bullet", icon: mark.icon }] }],
  }),
});
export default definePlugin({ views: [view], images: [mark] });
`;

const managers: SessionManager[] = [];
const sockets: FakeScreensSocket[] = [];
const previousAgentDir = process.env.PI_CODING_AGENT_DIR;
beforeEach(() => {
  process.env.PI_CODING_AGENT_DIR = makeTempDir("oppi-plugin-images-agent-");
});
afterEach(async () => {
  for (const ws of sockets.splice(0)) ws.terminate();
  announceViewListings(undefined);
  await Promise.all(managers.splice(0).map((manager) => manager.close()));
  vi.restoreAllMocks();
  if (previousAgentDir === undefined) delete process.env.PI_CODING_AGENT_DIR;
  else process.env.PI_CODING_AGENT_DIR = previousAgentDir;
});

async function fixture() {
  const dir = makeTempDir("oppi-plugin-images-test-");
  const models = await ModelRuntime.create({
    authPath: join(dir, "auth.json"),
    modelsPath: null,
    modelsStorePath: join(dir, "models-cache.json"),
    refreshOnCreate: false,
  });
  vi.spyOn(ModelRuntime, "create").mockResolvedValue(models);
  vi.spyOn(SettingsManager, "create").mockImplementation(() => SettingsManager.inMemory({}));
  const plugin = join(process.env.PI_CODING_AGENT_DIR!, "plugins", "acme-marks");
  mkdirSync(plugin, { recursive: true });
  writeFileSync(
    join(plugin, "package.json"),
    JSON.stringify({ name: "acme-marks", type: "module" }),
  );
  writeFileSync(join(plugin, "server.ts"), PLUGIN);
  const storage = new Storage(dir);
  const manager = new SessionManager(storage);
  managers.push(manager);
  const screens = new ScreensStreamMux({
    views: () => manager.pluginViews(),
    features: () => SERVER_FEATURE_DEFAULTS,
    workspaceExists: () => true,
  });
  announceViewListings(() => screens.featuresChanged());
  const app = screensClient(screens);
  sockets.push(app.ws);
  return {
    plugin,
    storage,
    manager,
    app,
    /** The asset the row's icon names on the page the app holds. */
    async shownAsset(): Promise<string> {
      return vi.waitFor(() => {
        const page = app.replica("w1") as
          { sections: { rows: { icon?: { kind: string; assetId: string } }[] }[] } | undefined;
        const icon = page?.sections[0]?.rows[0]?.icon;
        if (icon?.kind !== "image") throw new Error("no image icon yet");
        return icon.assetId;
      });
    },
    /** The icon store's bytes for `assetId`, or undefined once it is gone. */
    stored(assetId: string): Buffer | undefined {
      try {
        return storage.getIconAssetStore().read(assetId).bytes;
      } catch {
        return undefined;
      }
    },
    /** The cleanup a server runs, as it would run two days from now. */
    collectLater(): string[] {
      return storage.cleanupUnreferencedIconAssets(undefined, { now: Date.now() + 2 * DAY_MS });
    },
  };
}

describe("plugin images", () => {
  it("are stored while their plugin is loaded, shown by a row's icon, and replaced on reload", async () => {
    const f = await fixture();
    const first = pngFixture({ width: 4, height: 4 });
    writeFileSync(join(f.plugin, "mark.png"), first);
    // Boot the durable runtime, which loads the plugin, before the app watches: under load that
    // boot outlasts a `waitFor`, and it is not what the waits below check.
    await f.manager.pluginViews();

    // Loading the plugin stores its image; the row on the page names it.
    f.app.send({
      type: "watch",
      watch: "w1",
      entry: "acme.marks",
      scope: "server",
      page: "list",
      v: 1,
    });
    const firstId = await f.shownAsset();
    expect(f.stored(firstId)).toEqual(first);

    // Days later, the cleanup keeps it: the plugin that ships it is loaded.
    expect(f.collectLater()).toEqual([]);
    expect(f.stored(firstId)).toEqual(first);

    // A changed file is a new image after a reload; the old one is collected like any unused icon.
    const second = pngFixture({ width: 8, height: 8 });
    writeFileSync(join(f.plugin, "mark.png"), second);
    expect((await f.manager.reloadDurableExtensions()).errors).toEqual([]);
    await vi.waitFor(async () => expect(await f.shownAsset()).not.toBe(firstId));
    const secondId = await f.shownAsset();
    expect(f.stored(secondId)).toEqual(second);
    expect(f.collectLater()).toEqual([firstId]);
    expect(f.stored(secondId)).toEqual(second);

    // A file that is no PNG or WebP fails the plugin's load, which keeps its last good image.
    writeFileSync(join(f.plugin, "mark.png"), "not an image");
    const broken = await f.manager.reloadDurableExtensions();
    expect(broken.errors).toEqual([
      expect.objectContaining({
        plugin: "acme-marks",
        message: expect.stringContaining("mark.png"),
      }),
    ]);
    expect(f.collectLater()).toEqual([]);

    // Once the plugin is gone, nothing keeps its image.
    rmSync(f.plugin, { recursive: true });
    await f.manager.reloadDurableExtensions();
    expect(f.collectLater()).toEqual([secondId]);
    expect(f.stored(secondId)).toBeUndefined();
  });
});
