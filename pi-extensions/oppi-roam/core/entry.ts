// What this plugin takes from the Oppi server, bundled into `oppi.js` by `scripts/build-core.mjs`: a Pi Roam plugin is
// built only from its own package's files. One source, so the app gets the frames and the sign-in it gets from Oppi.
export { diffRevisions } from "@earendil-works/chord/delta";
export { calculateContextTokens, estimateMessageTokens } from "@earendil-works/pi-ai/utils/estimate";
export { canonicalJson } from "../../../server/src/shared/canonical-json.ts";
export { isCredentialPath, type ProtectedRoots } from "../../../server/src/shared/credential-paths.ts";
export { compareDirEntryNames } from "../../../server/src/shared/dir-order.ts";
export { isPathWithinRoot } from "../../../server/src/shared/path-utils.ts";
export {
  liveView,
  previewToolOutput,
  projectEntry,
  queueView,
  renderToolCall,
  toolCallsOf,
} from "../../../server/src/shared/durable-conversation-view.ts";
export { deviceKeyThumbprint, DevicePairing, pairingApprovalMessage } from "../../../server/src/shared/device-pairing.ts";
export { MobileRendererRegistry } from "../../../server/src/shared/mobile-renderer.ts";
export { PushSender } from "../../../server/src/shared/push/push-sender.ts";
export { checkPushRegistration } from "../../../server/src/shared/push/registration.ts";
export { parseRelayOrigin } from "../../../server/src/shared/push/relay-origin.ts";
export { ensureIdentityMaterial, identityConfigForDataDir } from "../../../server/src/shared/security.ts";
export {
  parseConversationStreamAttach,
  parseConversationStreamOlder,
} from "../../../server/src/shared/conversation-stream-parse.ts";
export { SourceRateLimiter } from "../../../server/src/shared/source-rate-limit.ts";
export {
  DeviceAuthStore,
  normalizeDeviceName,
  parseDevicePublicKey,
  verifyDeviceSignature,
} from "../../../server/src/shared/storage/device-auth.ts";

declare const OPPI_SERVER_VERSION: string;
/** The Oppi server release this bundle speaks for: the app asks for at least a certain one. */
export const oppiVersion: string = OPPI_SERVER_VERSION;

/** Oppi's content type of each file extension it knows (`protocol/formats.json`). */
declare const OPPI_FILE_TYPES: Readonly<Record<string, string>>;
const fileTypes = new Map(Object.entries(OPPI_FILE_TYPES));
const TEXT_FILENAMES = new Set([
  "makefile",
  "dockerfile",
  "license",
  "readme",
  "changelog",
  "contributing",
  "authors",
  "codeowners",
  "procfile",
  "gemfile",
  "rakefile",
  "vagrantfile",
  "justfile",
  "brewfile",
]);
/** The type Oppi's server serves a file of this name as. */
export const fileType = (name: string): string => {
  const base = name.slice(name.lastIndexOf("/") + 1);
  const dot = base.lastIndexOf(".");
  if (dot > 0 && dot < base.length - 1) {
    const known = fileTypes.get(base.slice(dot + 1).toLowerCase());
    if (known !== undefined) return known;
  }
  return TEXT_FILENAMES.has(base.toLowerCase()) ? "text/plain; charset=utf-8" : "application/octet-stream";
};
