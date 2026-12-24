import { editor, obj, plugin } from "@earendil-works/pi-roam/v1";
import { ModelProvider } from "@earendil-works/pi-roam/v1/providers";

export const own = plugin("acme.hives");
export const Hive = own.thing("hive", { implements: ModelProvider, version: 1, make: { atLeast: editor, for: "people" }, ticks: {}, input: obj({}) });
