import ActivityKit
import Foundation

/// Oppi's Live Activity: one card per paired server for all its agents.
///
/// The app starts and updates it while it runs; the server starts, updates, and ends it through
/// the push relay while the phone is away (protocol/push/spec.md "Live Activity"). Apple and the
/// relay can read every Live Activity payload, so the card's counts and timer travel in the
/// clear and its one line of text only sealed: `top` is the Needs you alert of what has waited
/// longest, encrypted to this phone like any alert. The relay's push-to-start template names
/// this type (`attributes-type`) and its one attribute, so renaming either breaks remote starts.
///
/// Shared between the main app (request/update/end) and the widget extension (render).
struct OppiActivityAttributes {
    /// The phone's random name for the server this card counts (22 base64url characters). The
    /// relay copies it into the push-to-start payload, so an activity the server started and
    /// one the app started for the same server are the same card.
    let slot: String

    /// Counts are per thread (a top-level session with its subagents). Field names are the
    /// relay template's `content-state` keys, decoded with ActivityKit's default JSON strategy.
    /// Every key but the two counts is optional both ways: a server or app that predates it
    /// sends none, and an app that predates it ignores it.
    struct ContentState: Codable, Hashable {
        /// Threads running: none of their sessions is blocked, and at least one is working.
        var running: Int
        /// Threads waiting on the person: a session in them is blocked on an approval, a question,
        /// or a sign-in.
        var needsYou: Int
        /// Threads that were on the card and finished since it came up: "All done · 3 finished".
        var finished: Int? = nil
        /// Unix seconds the card's timer counts from: the longest wait while anything needs you,
        /// else the longest-running thread's start.
        var since: Int? = nil
        /// From a push: the sealed Needs you alert (spec §2) of what has waited longest, which
        /// only this phone's push key opens.
        var top: String? = nil
        /// While this app drives the card: what has waited longest, in the clear. A local update
        /// never leaves the phone, and a push never carries it (the relay accepts only `top`).
        var waiting: Waiting? = nil

        /// Nothing running or waiting: the card says "All done" until it ends.
        var isDone: Bool { running + needsYou == 0 }

        var sinceDate: Date? { since.map { Date(timeIntervalSince1970: TimeInterval($0)) } }
    }

    /// A session that waits on the person, as the card's top line names it.
    struct Waiting: Codable, Hashable {
        /// `PairedServer.id`: the server the session runs on.
        let serverId: String
        let workspaceId: String?
        let sessionId: String
        /// The session's name.
        let name: String?
        /// What it waits on: a dialog title's first line or an ask's first question.
        let message: String?
        /// `permission`, `question`, or `auth`.
        let kind: String?
    }
}

// ActivityKit's protocol is unavailable to Mac Catalyst in the SDK the app builds with.
#if !targetEnvironment(macCatalyst)
extension OppiActivityAttributes: ActivityAttributes {}
#endif
