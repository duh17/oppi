import { redactCredentialString } from "./credential-redaction.js";

/**
 * How access-log lines name a paired device: the start of its id (`dev_` and six characters),
 * which matches the id `oppi devices list` prints. The `device` and `deviceId` keys are redacted
 * from every log line, so the full id never reaches a log someone may share.
 */
export function deviceLogRef(deviceId: string): string {
  return deviceId.slice(0, 10);
}

/** Extract a safe log-friendly message from an unknown error.
 *  Never logs the full error object — only .message.
 *  This prevents leaking user content, auth tokens, or request bodies
 *  that may be attached as error properties or .cause chains.
 */
export function safeErrorMessage(err: unknown): string {
  if (err instanceof Error) {
    return redactCredentialString(err.message);
  }
  return redactCredentialString(String(err));
}
