export type VaultErrorCode =
  | "bad_request"
  | "refused"
  | "not_found"
  | "sign_in_again"
  | "unavailable"
  | "forbidden"
  | "cancelled"
  | "timeout"
  | "failed";

export class VaultError extends Error {
  constructor(
    readonly code: VaultErrorCode,
    message: string,
  ) {
    super(message);
    this.name = "VaultError";
  }
}

const CREDENTIAL_VAULT_UNAVAILABLE = "Credential vault unavailable";

export class VaultUnavailableError extends VaultError {
  constructor(message = CREDENTIAL_VAULT_UNAVAILABLE) {
    super("unavailable", message);
    this.name = "VaultUnavailableError";
  }
}

/** Whether a wrapped model-runtime error was caused by the vault broker being unavailable. */
export function isCredentialVaultUnavailableMessage(message: string | undefined): boolean {
  return typeof message === "string" && message.includes(CREDENTIAL_VAULT_UNAVAILABLE);
}
