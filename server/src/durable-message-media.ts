/**
 * The session attachment store of a conversation's media, as the conversation projection uses it
 * (`MessageMediaStore`): user-message and tool-result images and tool audio clips move into it at
 * projection time, so the stream carries references and never the bytes.
 */
import type {
  MessageMediaStore,
  MessageMediaStoreScope,
} from "./shared/durable-conversation-view.js";
import {
  sessionAttachmentMediaDetailsForToolResult,
  storeMessageImages,
  storeToolResultAudio,
} from "./session-attachments.js";

export function messageMediaStore(scope: MessageMediaStoreScope): MessageMediaStore {
  return {
    storeImages: (content, toolCallId) =>
      storeMessageImages({
        dataDir: scope.dataDir,
        sessionId: scope.sessionId,
        content,
        ...(toolCallId ? { toolCallId } : {}),
      }),
    storeToolResultAudio: (toolCallId, details) =>
      storeToolResultAudio({
        dataDir: scope.dataDir,
        sessionId: scope.sessionId,
        toolCallId,
        details,
        ...(scope.trustedSourceRoots ? { trustedSourceRoots: scope.trustedSourceRoots } : {}),
      }),
    toolResultMedia: (toolCallId, content, details) =>
      sessionAttachmentMediaDetailsForToolResult(
        scope.dataDir,
        scope.sessionId,
        toolCallId,
        content,
        details,
      ).media,
  };
}
