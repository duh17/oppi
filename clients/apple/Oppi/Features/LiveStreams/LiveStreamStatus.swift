import UIKit

/// What a live stream's viewer and embed say about its phase: a word in a pill over a picture
/// that is (or is about to be) there, or a message in place of one. Words only: status is never
/// a color alone, and nothing spins.
struct LiveStreamStatus: Equatable {
    var pill: String?
    var message: String?
    var detail: String?
    /// Pictures are showing.
    var live: Bool
    /// The phase ends on its own: Retry starts it again.
    var retries: Bool
    /// The stream is stopped: Resume takes publishes again.
    var resumes: Bool
    /// The stream is there to stop: neither stopped already, nor gone, nor not this server's.
    var stops: Bool
    /// The words stand in for the picture, which plays elsewhere (Picture in Picture).
    var coversPicture: Bool

    /// `inPictureInPicture`: the stream plays in the Picture in Picture window, which shows its
    /// state; here it says only where the stream went, with no Retry or Resume.
    /// `waitsForAgent`: the view shows while an agent's turn runs (a tool row's live view), so a
    /// publish that ended there comes back with the agent's next step, and its pause says so.
    init(_ phase: LiveStreamPlayer.Phase, name: String, inPictureInPicture: Bool = false, waitsForAgent: Bool = false) {
        pill = nil
        message = nil
        detail = nil
        live = phase == .live
        retries = false
        resumes = false
        stops = false
        coversPicture = inPictureInPicture
        switch phase {
        case .connecting, .waiting, .live, .notLive, .frozen, .reconnecting, .undecodable:
            stops = true
        case .idle, .paused, .ended, .unavailable:
            break
        }
        switch phase {
        case .idle:
            break
        case .connecting:
            pill = String(localized: "Connecting…")
        case .waiting:
            pill = String(localized: "Starting…")
        case .live:
            pill = String(localized: "Live")
        case .reconnecting:
            pill = String(localized: "Reconnecting…")
        case .notLive:
            message = String(localized: "Not live")
            detail = String(localized: "Nothing is publishing to \(name) right now.")
        case .frozen:
            // The last picture stays; only the pill says it is not moving.
            pill = waitsForAgent ? String(localized: "Paused · waiting for the agent") : String(localized: "Paused")
        case .paused:
            message = String(localized: "Stopped")
            detail = String(localized: "Nothing can publish to \(name) until it’s resumed.")
            resumes = true
        case .ended(.removed):
            message = String(localized: "Stream removed")
            detail = String(localized: "This server no longer has a stream named \(name).")
            retries = true
        case .ended(.off):
            message = String(localized: "Live Streams is off")
            detail = String(localized: "Turn it on in this server's Settings, under Features.")
            retries = true
        case .unavailable:
            message = String(localized: "No stream named \(name)")
            detail = String(localized: "Add it on the server with oppi stream add \(name).")
            retries = true
        case .undecodable:
            message = String(localized: "Can't play this stream")
            detail = String(localized: "This device couldn't decode its video.")
            retries = true
        }
        if inPictureInPicture {
            pill = nil
            message = String(localized: "Picture in Picture")
            detail = String(localized: "\(name) is playing in Picture in Picture.")
            live = false
            retries = false
            resumes = false
        }
    }

    /// What the Picture in Picture window draws in place of the picture
    /// (`LiveStreamPictureView.showCard`): a phase's words, and Paused for a frozen picture,
    /// because the window shows no pill. Nil while the picture is all there is to show.
    static func pictureInPictureCard(_ phase: LiveStreamPlayer.Phase, name: String) -> (title: String, detail: String?)? {
        if phase == .frozen {
            return (String(localized: "Paused"), String(localized: "Nothing is publishing to \(name) right now."))
        }
        let status = Self(phase, name: name)
        return status.message.map { ($0, status.detail) }
    }

    /// The phase as a word for accessibility values and test automation.
    static func kind(_ phase: LiveStreamPlayer.Phase) -> String {
        switch phase {
        case .idle: "idle"
        case .connecting: "connecting"
        case .waiting: "waiting"
        case .live: "live"
        case .notLive: "notLive"
        case .frozen: "frozen"
        case .paused: "paused"
        case .reconnecting: "reconnecting"
        case .ended(let reason): "ended.\(reason.rawValue)"
        case .unavailable: "unavailable"
        case .undecodable: "undecodable"
        }
    }
}

extension LiveStreamSummary {
    /// The stream's state in the words its viewer uses, for a place that lists it without
    /// watching it (a pinned stream's row).
    var stateWords: String {
        if paused { return String(localized: "Stopped") }
        return live ? String(localized: "Live") : String(localized: "Not live")
    }
}

/// The status over a stream's picture: the pill at the top leading corner, and the message
/// centered on the dark picture area. `compact` is the Markdown embed's size.
@MainActor
final class LiveStreamStatusOverlay: UIView {
    private let pill = InsetLabel(insets: UIEdgeInsets(top: 3, left: 8, bottom: 3, right: 8), capsule: true)
    private let message = UILabel()
    private let detail = UILabel()
    private let stack = UIStackView()

    init(compact: Bool) {
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        pill.font = .scaled(.caption1, .semibold)
        pill.textColor = .white
        pill.translatesAutoresizingMaskIntoConstraints = false
        message.font = .scaled(compact ? .subheadline : .title3, .semibold)
        message.textColor = .white
        detail.font = .scaled(compact ? .caption1 : .subheadline)
        detail.textColor = UIColor.white.withAlphaComponent(0.7)
        for label in [message, detail] {
            label.textAlignment = .center
            label.numberOfLines = 0
            label.adjustsFontForContentSizeCategory = true
        }
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = compact ? 2 : 6
        stack.addArrangedSubview(message)
        stack.addArrangedSubview(detail)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(pill)
        addSubview(stack)
        let inset: CGFloat = compact ? 8 : 12
        NSLayoutConstraint.activate([
            pill.topAnchor.constraint(equalTo: safeAreaLayoutGuide.topAnchor, constant: inset),
            pill.leadingAnchor.constraint(equalTo: safeAreaLayoutGuide.leadingAnchor, constant: inset),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -16),
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func apply(_ status: LiveStreamStatus, showsDetail: Bool) {
        pill.text = status.pill
        pill.isHidden = status.pill == nil
        // "Live" reads as live in red, every other word on a dark pill; the word is the status.
        pill.backgroundColor = status.live
            ? UIColor.systemRed.withAlphaComponent(0.9) : UIColor.black.withAlphaComponent(0.6)
        message.text = status.message
        message.isHidden = status.message == nil
        detail.text = status.detail
        detail.isHidden = !showsDetail || status.detail == nil
        backgroundColor = status.coversPicture ? .black : nil
    }
}
