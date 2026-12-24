/// Why the base is running the page's load now. A page whose store caches its own
/// read (Skills and Extensions, the workspace list, a Tailnet probe) reads it again
/// only for an ask: appearing again is the same page showing again.
enum LoadTrigger {
    /// The page appeared, or its subject changed.
    case appearance
    /// Something asked for a load: a pull to refresh, a Retry, `setNeedsLoad()`.
    case ask
    /// The page keeps up by itself (`setNeedsLoad(.page)`): nobody asked, so a failure says nothing
    /// and the page keeps what it shows.
    case page
}

/// What a page loads, and what starts its load. The kit runs one load at a
/// time (`load()`), cancels it when the page leaves and when its subject
/// changes, and keeps the outcome (`isLoading`, `loadFailure`); a page says
/// which of these it is and what its load asks for.
enum LoadPolicy {
    /// The page loads nothing: no task, and no pull to refresh control.
    case none
    /// A load when the page appears, when its subject changes, on pull to
    /// refresh, and when `setNeedsLoad()` asks (a Retry, a foreground return,
    /// a finished sign-in).
    case eachAppearance
    /// A load when the page first appears, and again only after a load that
    /// succeeded, when its subject changes, or when `setNeedsLoad()` asks: a
    /// page back from a pushed editor keeps what that editor saved, and a page
    /// whose first load failed (or was cancelled) tries again when it appears.
    case onceUntilSubjectChanges
}
