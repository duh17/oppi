/** A write the setting refuses. Routes answer 400 with the message. */
export class SettingValidationError extends Error {
  constructor(message: string) {
    super(message);
    this.name = "SettingValidationError";
  }
}
