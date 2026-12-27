// The maker of the plugin's names. A module of its own that imports nothing of the plugin's.
import { plugin } from "@earendil-works/pi-roam/v1";

export const oppiMobile = plugin("oppi.mobile");

/** Where every route and socket lives. The paired address must lead here (docs/reference.md, "Reach it from a phone"). */
export const BASE = "/x/oppi.mobile";
