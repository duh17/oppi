/// What the app calls the two ways to send into a busy turn, and what they leave in the queue.
/// A server with places (`ServerConnection.hasPlaces`) says Steer and Queue; every other server
/// says Steering and Follow-up.
enum BusySendWords: Equatable, Sendable {
    case followUp
    case queue

    init(hasPlaces: Bool) {
        self = hasPlaces ? .queue : .followUp
    }

    /// The mode's name: the composer's mode button, its picker, and the queue's sections.
    func mode(_ behavior: StreamingBehavior) -> String {
        switch (self, behavior) {
        case (.followUp, .steer): "Steering"
        case (.followUp, .followUp): "Follow-up"
        case (.queue, .steer): "Steer"
        case (.queue, .followUp): "Queue"
        }
    }

    /// The empty composer's placeholder while the agent works.
    func placeholder(_ behavior: StreamingBehavior) -> String {
        switch (self, behavior) {
        case (.followUp, .steer): "Steer agent…"
        case (.followUp, .followUp): "Queue follow-up…"
        case (.queue, .steer): "Steer…"
        case (.queue, .followUp): "Queue…"
        }
    }

    /// The expanded composer's title while the agent works.
    func title(_ behavior: StreamingBehavior) -> String {
        switch (self, behavior) {
        case (.followUp, .steer): "Steer Agent"
        case (.followUp, .followUp): "Queue Follow-up"
        case (.queue, .steer): "Steer"
        case (.queue, .followUp): "Queue"
        }
    }

    /// What a failed send says it was: "Steer failed".
    func action(_ behavior: StreamingBehavior) -> String {
        behavior == .steer ? "Steer" : mode(.followUp)
    }

    func steeringCount(_ count: Int) -> String {
        self == .queue ? "\(count) steer" : "\(count) steering"
    }

    func followUpCount(_ count: Int) -> String {
        if self == .queue { return "\(count) queued" }
        return "\(count) \(count == 1 ? "follow-up" : "follow-ups")"
    }
}
