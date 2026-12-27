// What this plugin takes from the Oppi server, bundled into `oppi.js` by `scripts/build-core.mjs`: a Pi Roam plugin is
// built only from its own package's files. One source, so the app gets the frames and the sign-in it gets from Oppi.
import { isSingleEmojiSequence } from "../../../server/src/shared/icon-choice.ts";

export { diffRevisions } from "@earendil-works/chord/delta";
export { calculateContextTokens, estimateMessageTokens } from "@earendil-works/pi-ai/utils/estimate";
export { agentMessageEntry } from "../../../server/src/shared/agent-message.ts";
export { AiSharingRequiredError, modelRecipient, readAiSharing, requireSharing, sharingRefusal } from "../../../server/src/shared/ai-sharing.ts";
export { canonicalJson } from "../../../server/src/shared/canonical-json.ts";
export { compareDirEntryNames } from "../../../server/src/shared/dir-order.ts";
export { errorLine, oneLine } from "../../../server/src/shared/display-line.ts";
export { KeyedMutex } from "../../../server/src/shared/keyed-mutex.ts";
export { redactLogString } from "../../../server/src/shared/log-redact.ts";
export { isPathWithinRoot } from "../../../server/src/shared/path-utils.ts";
export { PROMPT_CONTEXT_MAX_TEXT, promptContextPlace, readPromptContext, userInputEntry, withPromptContext } from "../../../server/src/shared/prompt-context.ts";
export { SEARCH_IGNORE_DIRS, SEARCH_ROOT_IGNORE_DIRS } from "../../../server/src/shared/search-ignore-dirs.ts";
export { requestedGitBlob } from "../../../server/src/shared/git-blobs.ts";
export { getCommitDetail, getCommitFileDiff, getCommitGraph } from "../../../server/src/shared/git-commits.ts";
export { parseNameStatus } from "../../../server/src/shared/git-names.ts";
export { GIT_QUESTION_ENV, GIT_QUESTIONS, gitRead, shadowPlan } from "../../../server/src/shared/git-shadow.ts";
export { getGitStatus, getWorkspaceGitSummary } from "../../../server/src/shared/git-status.ts";
export { HttpStatusError } from "../../../server/src/shared/http-status-error.ts";
export { extractToolMutations } from "../../../server/src/shared/tool-mutations.ts";
export { collectFileMutations, sessionFileDiff } from "../../../server/src/shared/trace-file-mutations.ts";
export { buildWorkspaceReviewDiff } from "../../../server/src/shared/workspace-review-diff.ts";
export { parseWorktreePorcelain } from "../../../server/src/shared/worktree-porcelain.ts";
export {
  liveView,
  previewToolOutput,
  projectEntry,
  queueView,
  renderToolCall,
  toolCallsOf,
} from "../../../server/src/shared/durable-conversation-view.ts";
export { deviceKeyThumbprint, DevicePairing, pairingApprovalMessage } from "../../../server/src/shared/device-pairing.ts";
export { EXTENSION_UI_SURFACE_ICON_NAMES } from "../../../server/src/shared/extension-surface-icons.ts";
export { decodePaneLink, pinLinkProblem } from "../../../server/src/shared/pane-link.ts";
export { screenPageIdProblem, screenPageToSend } from "../../../server/src/shared/plugin-screens.ts";
export { MobileRendererRegistry } from "../../../server/src/shared/mobile-renderer.ts";
export { localClientLabel, PhoneRelay } from "../../../server/src/shared/phone-relay.ts";
export { fitPushBody } from "../../../server/src/shared/push/envelope.ts";
export { PushSender } from "../../../server/src/shared/push/push-sender.ts";
export { checkPushRegistration } from "../../../server/src/shared/push/registration.ts";
export { parseRelayOrigin } from "../../../server/src/shared/push/relay-origin.ts";
export { ensureIdentityMaterial, identityConfigForDataDir } from "../../../server/src/shared/security.ts";
export { isSafeAuthorizationUrl } from "../../../server/src/shared/authorization-url.ts";
export { signInPresentationForProvider } from "../../../server/src/shared/provider-sign-in-presentation.ts";
export { isSuggestedProvider } from "../../../server/src/shared/suggested-providers.ts";
export {
  parseConversationStreamAttach,
  parseConversationStreamOlder,
} from "../../../server/src/shared/conversation-stream-parse.ts";
export { isPlainText, MAX_WORKSPACE_FILE_EDIT_BYTES, workspaceFileEtag } from "../../../server/src/shared/text-version.ts";
export { encodeJson } from "../../../server/src/shared/http-encoding.ts";
export { TelemetryEventWriter } from "../../../server/src/shared/telemetry/event-writer.ts";
export { TelemetryUploads } from "../../../server/src/shared/telemetry/uploads.ts";
export { TraceOutlineRows } from "../../../server/src/shared/trace-outline-rows.ts";
export { SourceRateLimiter } from "../../../server/src/shared/source-rate-limit.ts";
export {
  DeviceAuthStore,
  normalizeDeviceName,
  parseDevicePublicKey,
  verifyDeviceSignature,
} from "../../../server/src/shared/storage/device-auth.ts";

/** Whether `text` is one emoji, as Oppi's server takes one for an icon. */
export const isOneEmoji = (text: string): boolean => isSingleEmojiSequence(Array.from(text));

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
