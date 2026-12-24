// Contributes as another repository's plugin would: by the registry's name alone.
import { defineFacet, plugin } from "@earendil-works/pi-roam/v1";
import { world } from "../world.ts";

const Reporters = plugin("oppi.usage").registry<readonly unknown[], unknown>("reporters", { version: 1 });

export default defineFacet((_host, self) =>
  self.contribute(
    Reporters,
    ["orchard", "greenhouse", "meadow", "brook", "pond", "anthropic"].map((providerType) => ({
      providerType,
      hosts: providerType === "anthropic" ? ["api.anthropic.com"] : [`api.${providerType}.example`, `api.${providerType}-east.example`],
      ...(providerType === "anthropic" ? { signInHosts: ["platform.claude.com"] } : { usageHosts: { [`api.${providerType}-east.example`]: [`usage.${providerType}-east.example`] } }),
      read: async (usage: never) => world.reads[providerType]!(usage),
    })),
  ),
);
