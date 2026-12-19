/// The icon a model carries: one of the app's roles, or an SF Symbol name from outside its vocabulary (a server's
/// `ToolDisplay.icon`, a plugin's symbol). `Icons` resolves both through the same set.
enum IconRef: Hashable, Sendable {
    case role(IconRole)
    case symbol(String)
}
