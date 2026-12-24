/**
 * The models plugins are set to use beside a chat's own, for `GET /models`: an app asks about
 * each once. Without a permission the plugin takes the chat's own provider (`chooseModel`).
 */
import type { ModelRuntime } from "@earendil-works/pi-coding-agent";
import { parseModelId, readConfig } from "../plugins/auto-name/core.js";
import { CONFIG_FILE as SUGGESTIONS_FILE } from "../plugins/composer-suggestions/contract.js";
import { modelRecipient } from "./shared/ai-sharing.js";
import { safeErrorMessage } from "./log-utils.js";
import { createLogger } from "./logger.js";
import type { PluginListing } from "./plugin-host.js";
import type { SideModel } from "./shared/types/protocol.js";

const log = createLogger({ base: { component: "side_models" } });

/** Each plugin's extension, what it gets the chat's text for, and its setting's file. */
const SIDE_MODEL_PLUGINS: readonly { extension: string; use: SideModel["use"]; file?: string }[] = [
  { extension: "auto-name", use: "titles" },
  { extension: "composer-suggestions", use: "suggestions", file: SUGGESTIONS_FILE },
];

export async function listSideModels(
  models: ModelRuntime,
  plugins: readonly Pick<PluginListing, "extension" | "enabled">[],
  agentDir?: string,
): Promise<SideModel[]> {
  const on = new Set(plugins.flatMap(({ extension, enabled }) => (enabled ? [extension] : [])));
  const listed = await Promise.all(
    SIDE_MODEL_PLUGINS.map(async ({ extension, use, file }): Promise<SideModel[]> => {
      const configured = on.has(extension) ? readConfig(agentDir, file).model : undefined;
      const id = configured ? parseModelId(configured) : undefined;
      const model = id && models.getModel(id.provider, id.model);
      if (!model) return [];
      try {
        return [{ use, ...(await modelRecipient(models, model)) }];
      } catch (error) {
        // Its sign-in is slow: only this one is left out, until the next list.
        log.warn("models.side_model_failed", { use, error: safeErrorMessage(error) });
        return [];
      }
    }),
  );
  return listed.flat();
}
