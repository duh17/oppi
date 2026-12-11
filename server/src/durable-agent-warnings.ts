/**
 * What a durable session tells its owner about an Agent it could not fully honour.
 *
 * A durable session has no classic extension registry: a plugin or Skill the Agent names may have
 * no version it can load. Saying so is part of the answer, since a session that quietly runs with
 * less than its definition names is worse than one that reports the gap.
 */
import {
  durablePluginNames,
  missingDurablePlugins,
  missingAgentSkillsWarning,
  skippedPluginsWarning,
  type CompiledAgentCapabilities,
} from "./agent-capabilities.js";
import { AgentConfigurationError } from "./agent-launch-errors.js";
import type { PluginRuntime } from "./plugin-runtimes.js";

/**
 * Refuses to start a saved Agent when any plugin it lists in `capabilities.plugins` is held back
 * (off, auto-disabled after a crash, removed, or held by `OPPI_SAFE_MODE`). Throws
 * `AgentConfigurationError` (`agent_plugins_unavailable`) so launches, CLI creates, and schedules
 * record a typed launch failure rather than "prompt not sent".
 */
export function assertDurableAgentPluginsAvailable(input: {
  readonly compiled: CompiledAgentCapabilities | undefined;
  readonly heldBackPlugins: (named: readonly string[]) => readonly string[];
  readonly agentName?: string;
}): void {
  const named = input.compiled?.plugins;
  if (!named?.length) return;
  const held = input.heldBackPlugins(named);
  if (held.length > 0) {
    const noun = held.length === 1 ? "plugin" : "plugins";
    const verb = held.length === 1 ? "is" : "are";
    const subject = input.agentName ? `Agent "${input.agentName}"` : "This Agent";
    const recovery =
      held.length === 1
        ? `Enable it with \`oppi extensions enable ${held[0]}\` first.`
        : "Enable them before starting this Agent.";
    throw new AgentConfigurationError(
      "agent_plugins_unavailable",
      { unavailablePlugins: [...held], heldBack: true },
      `${subject} cannot start because required ${noun} ${held.join(", ")} ${verb} held back (off or disabled). ${recovery}`,
    );
  }
}

/**
 * The plugin names a durable host can load: its packages, plus Oppi's built-in feature plugins for
 * `runtime`, each by plugin and by extension name (`oppi-sql-explorer`, `sql-explorer`).
 */
export function durableLoadablePlugins(
  runtime: {
    readonly loadedPackages: readonly Parameters<typeof durablePluginNames>[0][];
    readonly featureBuiltIns?: readonly (Parameters<typeof durablePluginNames>[0] & {
      readonly runtimes: readonly PluginRuntime[];
    })[];
  },
  which: PluginRuntime,
): string[] {
  return [
    ...runtime.loadedPackages.flatMap(durablePluginNames),
    // The built-ins (`background-jobs`) load from the harness, not from `loadedPackages`, and they
    // are what many Agents name, whether the server turns them on for other sessions or not. A
    // stand-in runtime in a test has no built-ins to report. `secret` is not one of them: it is a
    // classic-only Pi extension, so a durable session naming it rightly warns.
    ...(runtime.featureBuiltIns ?? [])
      .filter((plugin) => plugin.runtimes.includes(which))
      .flatMap(durablePluginNames),
  ];
}

/** The warnings a durable session records for an Agent's compile and the resources it loaded. */
export function durableAgentWarnings(input: {
  readonly compiled: CompiledAgentCapabilities | undefined;
  readonly loadablePlugins: readonly string[];
  readonly missingSkills?: readonly string[];
}): string[] {
  const skipped = skippedPluginsWarning(
    missingDurablePlugins(input.compiled?.plugins, input.loadablePlugins),
  );
  const skills = missingAgentSkillsWarning(input.missingSkills ?? []);
  return [
    ...(input.compiled?.warnings ?? []),
    ...(skipped ? [skipped] : []),
    ...(skills ? [skills] : []),
  ];
}
