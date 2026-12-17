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

export class VaultUnavailableError extends VaultError {
  constructor(message = "Credential vault unavailable") {
    super("unavailable", message);
    this.name = "VaultUnavailableError";
  }
}
