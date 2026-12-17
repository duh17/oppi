/**
 * The plugin switches in the server config's `experimental.durableExtensions`: enable or disable
 * an installed extension, remove or restore a built-in plugin, and turn an owner plugin off or on.
 * Each write reads the file as it is now (`mutateConfig`): `oppi config set` writes it from another
 * process.
 */

import type { DurableHarness } from "./durable-harness.js";
import { viewSwitchesChanged } from "./plugin-views.js";
import type { Storage } from "./storage.js";
import type { DurableExtensionSwitches } from "./types.js";

/**
 * `pluginExtensions` recording that plugin `name` provides extension `extension`, when the two
 * differ, so saved Agents naming it by extension name still fail closed while its code is not
 * loaded. Empty when there is nothing to record.
 */
function recordPluginExtension(
  switches: DurableExtensionSwitches,
  name: string,
  extension: string | undefined,
): Pick<DurableExtensionSwitches, "pluginExtensions"> {
  return extension && extension !== name
    ? { pluginExtensions: { ...(switches.pluginExtensions ?? {}), [name]: extension } }
    : {};
}

export interface DurablePluginSwitchesDeps {
  storage: Pick<Storage, "mutateConfig">;
  /** The Harness, loading it first when it has not loaded. */
  harness(): Promise<DurableHarness>;
  /** The Harness once its load has begun; never starts one. */
  startedHarness(): Promise<DurableHarness> | undefined;
}

export class DurablePluginSwitches {
  constructor(private readonly deps: DurablePluginSwitchesDeps) {}

  /**
   * Enable or disable the installed durable extension `name` in the server config: in
   * `experimental.durableExtensions.enabled` for a built-in that ships off, else in `disabled`.
   * New sessions follow at once; a bound session at its next attach or `/reload`. A required built-in stays on
   * whatever the config says.
   */
  async setPluginEnabled(name: string, enabled: boolean): Promise<void> {
    const harness = await this.deps.harness();
    // The plugins say which built-ins ship off.
    await harness.ensureShared();
    const list = harness.offByDefault(name) ? "enabled" : "disabled";
    const listed = list === "enabled" ? enabled : !enabled;
    this.updateSwitches((switches) => {
      const others = (switches[list] ?? []).filter((other) => other !== name);
      // A built-in that ships off has one list, `enabled`: a `disabled` entry left from before
      // it shipped off goes, so the two never disagree.
      const disabled =
        list === "enabled" && switches.disabled
          ? { disabled: switches.disabled.filter((other) => other !== name) }
          : {};
      return { ...switches, ...disabled, [list]: listed ? [...others, name] : others };
    });
    // Its views follow the switch: chats' pills, `/server/info`, and pages watched now.
    viewSwitchesChanged();
  }

  /**
   * Remove the built-in plugin `name` (it no longer loads), or restore it, in the server config's
   * `experimental.durableExtensions.removed`, then reload the plugins so it unloads or loads now.
   * A session that selected it loses it at its next request, as with an uninstalled package.
   */
  async setPluginRemoved(name: string, removed: boolean): Promise<void> {
    const knownExtension = removed ? await this.knownExtensionNameFor(name) : undefined;
    this.updateSwitches((switches) => {
      const others = (switches.removed ?? []).filter((other) => other !== name);
      return {
        ...switches,
        removed: removed ? [...others, name] : others,
        ...recordPluginExtension(switches, name, knownExtension),
      };
    });
    await (await this.deps.harness()).reloadExtensions();
    viewSwitchesChanged();
  }

  /**
   * Turn owner plugin `name` off (unloaded and not imported) or on again in the server config's
   * `experimental.durableExtensions.ownerOff`, separate from built-ins' `removed`, then reload the
   * plugins. Turning it off records its extension name when different so saved Agents naming it by
   * extension name still fail closed. Turning it back on clears any persisted crash-disabled reason
   * and any legacy `disabled` entry of the same name, then lets the reload load it once so
   * `switchOwnerPlugin` can clear a differently named extension entry.
   */
  async setOwnerPluginOff(name: string, off: boolean): Promise<void> {
    const knownExtension = off ? await this.knownExtensionNameFor(name) : undefined;
    this.updateSwitches((switches) => {
      const others = (switches.ownerOff ?? []).filter((other) => other !== name);
      const nextSwitches = { ...switches };
      if (!off) {
        if (nextSwitches.disabled?.includes(name)) {
          nextSwitches.disabled = nextSwitches.disabled.filter((other) => other !== name);
        }
        if (nextSwitches.crashDisabled && name in nextSwitches.crashDisabled) {
          const remaining = { ...nextSwitches.crashDisabled };
          delete remaining[name];
          if (Object.keys(remaining).length > 0) nextSwitches.crashDisabled = remaining;
          else delete nextSwitches.crashDisabled;
        }
      } else Object.assign(nextSwitches, recordPluginExtension(switches, name, knownExtension));
      nextSwitches.ownerOff = off ? [...others, name] : others;
      return nextSwitches;
    });
    await (await this.deps.harness()).reloadExtensions(off ? undefined : { enablingOwner: name });
    viewSwitchesChanged();
  }

  /** Best-known extension name for plugin `name` from the currently loaded catalog, if open. */
  private async knownExtensionNameFor(name: string): Promise<string | undefined> {
    const started = this.deps.startedHarness();
    if (!started) return undefined;
    const listing = (await started).listPlugins().plugins.find((entry) => entry.name === name);
    return listing?.extension ?? listing?.knownExtension;
  }

  /** Replace `experimental.durableExtensions` with `update` of it as the file holds it now. */
  private updateSwitches(
    update: (switches: DurableExtensionSwitches) => DurableExtensionSwitches,
  ): void {
    this.deps.storage.mutateConfig((latest) => {
      const experimental = latest.experimental ?? {};
      return {
        experimental: {
          ...experimental,
          durableExtensions: update(experimental.durableExtensions ?? {}),
        },
      };
    });
  }
}
