// What this plugin takes from the Oppi server, bundled into `oppi.js` by `scripts/build-core.mjs`: a Pi Roam plugin is
// built only from its own package's files. One source, so the app gets the frames and the sign-in it gets from Oppi.
export { diffRevisions } from "@earendil-works/chord/delta";
export { calculateContextTokens, estimateMessageTokens } from "@earendil-works/pi-ai/utils/estimate";
export {
  CONVERSATION_CLIENT_DOCS,
  previewToolOutput,
  projectEntry,
  renderToolCall,
  toolCallsOf,
} from "../../../server/src/durable-conversation-view.ts";
export { MobileRendererRegistry } from "../../../server/src/mobile-renderer.ts";
export { ensureIdentityMaterial, identityConfigForDataDir } from "../../../server/src/security.ts";
export {
  parseConversationStreamAttach,
  parseConversationStreamOlder,
} from "../../../server/src/session-command-parse.ts";
export {
  DeviceAuthStore,
  normalizeDeviceName,
  parseDevicePublicKey,
} from "../../../server/src/storage/device-auth.ts";

declare const OPPI_SERVER_VERSION: string;
/** The Oppi server release this bundle speaks for: the app asks for at least a certain one. */
export const oppiVersion: string = OPPI_SERVER_VERSION;
