import Foundation

/// What the lock screen and Control Center name a playing file: the title,
/// artist and album its tags state (else its file name), and its cover.
struct NowPlayingTrack {
    let title: String
    let artist: String?
    let album: String?
    /// Nil until the file's headers are read; the cover follows once they are.
    let artwork: AudioArtworkRequest?

    init(label: AudioTrackLabel, info: MediaInfo?, artwork: AudioArtworkRequest?) {
        title = label.title
        artist = Self.nonBlank(info?.tags?.artist)
        album = Self.nonBlank(info?.tags?.album)
        self.artwork = artwork
    }

    func isSame(as other: Self?) -> Bool {
        guard let other else { return false }
        return title == other.title && artist == other.artist && album == other.album && hasSameArtwork(as: other)
    }

    func hasSameArtwork(as other: Self?) -> Bool {
        guard let other else { return false }
        if let artwork { return artwork.isSameCover(as: other.artwork) }
        return other.artwork == nil
    }

    private static func nonBlank(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }
}
