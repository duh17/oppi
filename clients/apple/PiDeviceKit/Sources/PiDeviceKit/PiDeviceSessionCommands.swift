/// The session commands `PiDevice.command` runs, by client command type: the server's handlers for
/// them run in the bundle. `PiDevice.commands()` answers the same names; a test pins the two together.
public enum PiDeviceSessionCommands {
    public static let forwarded: Set<String> = ["get_session_stats", "get_prompt_section"]
}
