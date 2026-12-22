import type { Session } from "./types.js";

export function mirrorSessionResumeFile(session: Session): string | undefined {
  return session.piSessionFile ?? session.piSessionFiles?.[session.piSessionFiles.length - 1];
}

/**
 * A bridge that left mid-run or went silent (a suspended terminal) may still have its Pi: Oppi
 * waits for its return or a person's Stop and Resume, so the two never run one session file.
 */
export function terminalMayReturn(session: Session): boolean {
  const terminal = session.mirror?.terminal;
  return terminal?.runInterrupted === true || terminal?.disconnectReason === "silent";
}

export function canResumeStoppedMirrorAsOppi(session: Session, mirrorConnected: boolean): boolean {
  return (
    session.runtime === "pi-tui" &&
    (session.status === "stopped" || (session.status === "ready" && !terminalMayReturn(session))) &&
    session.mirror?.status === "disconnected" &&
    !mirrorConnected &&
    mirrorSessionResumeFile(session) !== undefined
  );
}

export function promoteStoppedMirrorToOppi(session: Session): Session {
  const resumeFile = mirrorSessionResumeFile(session);
  session.runtime = "oppi";
  session.mirror = undefined;
  if (resumeFile) {
    session.piSessionFile = resumeFile;
    session.piSessionFiles = Array.from(new Set([...(session.piSessionFiles ?? []), resumeFile]));
  }
  return session;
}
