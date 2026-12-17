import resolvePath from "node:path";

import type { SessionCommandsCapability } from "../src/types/protocol.js";
import { PROTOCOL_DIR } from "./protocol-fixtures.js";

/**
 * `protocol/session-commands.json`: `capabilities.sessionCommands` as the in-process device host
 * (This iPhone) reports it. Oppi servers leave the capability out, which means every command.
 *
 * Only this serializer defines the bytes. The server test rebuilds it in memory and compares
 * against the committed file; `npm run protocol:fixtures:update` is what writes it. Apple
 * `DeviceHostTests` requires the device host to report exactly this capability.
 */

export const SESSION_COMMANDS_SNAPSHOT_FILE = resolvePath.join(
  PROTOCOL_DIR,
  "session-commands.json",
);

export const SESSION_COMMANDS_FIXTURE_DESCRIPTION =
  "capabilities.sessionCommands (GET /server/info) as the in-process device host (This iPhone) reports it: the client command types its host answers itself plus those its device runtime runs with the server's own handlers. A client hides what an unlisted command does; Oppi servers leave the capability out, which means every command. Built by server/tests/session-commands-fixtures.ts; server/tests/session-commands-fixtures.test.ts fails when the committed bytes differ, and Apple DeviceHostTests requires the device host to report exactly this capability.";

/** This iPhone's commands, sorted. */
export function buildDeviceHostSessionCommands(): SessionCommandsCapability {
  return {
    version: 1,
    commands: [
      "attach",
      "detach",
      "get_commands",
      "get_prompt_section",
      "get_queue",
      "get_session_stats",
      "get_state",
      "older",
      "prompt",
      "set_model",
      "set_session_name",
      "set_thinking_level",
      "stop",
      "stop_session",
    ],
  };
}

export function serializeSessionCommandsFixture(): string {
  return (
    JSON.stringify(
      {
        _meta: {
          description: SESSION_COMMANDS_FIXTURE_DESCRIPTION,
          source: "server/src/types/protocol.ts",
        },
        deviceHost: buildDeviceHostSessionCommands(),
      },
      null,
      2,
    ) + "\n"
  );
}
