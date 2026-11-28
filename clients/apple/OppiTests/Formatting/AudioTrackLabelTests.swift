import Testing
@testable import Oppi

@Suite("Audio track label")
struct AudioTrackLabelTests {
    private func info(
        title: String? = nil,
        artist: String? = nil,
        album: String? = nil,
        format: MediaInfo.Format? = nil
    ) -> MediaInfo {
        MediaInfo(
            durationSeconds: 184.5,
            format: format,
            tags: MediaInfo.Tags(title: title, artist: artist, album: album)
        )
    }

    @Test func namesATaggedFileByItsTitleArtistAndAlbum() {
        let label = AudioTrackLabel(
            fileName: "01-harbor-lights.mp3",
            info: info(title: "Harbor Lights", artist: "Mara Ellison", album: "Low Tide Sessions")
        )
        #expect(label.title == "Harbor Lights")
        #expect(!label.titleIsFileName)
        #expect(label.subtitle == "Mara Ellison — Low Tide Sessions")
    }

    @Test func fallsBackToTheFileNameWithoutTags() {
        for info in [nil, MediaInfo(durationSeconds: 12.25, format: nil, tags: nil)] {
            let label = AudioTrackLabel(fileName: "take-4bit-overlap.wav", info: info)
            #expect(label.title == "take-4bit-overlap.wav")
            #expect(label.titleIsFileName)
            #expect(label.subtitle == nil)
            #expect(label.details == nil)
        }
    }

    @Test func aBlankTitleTagIsNoTitle() {
        let label = AudioTrackLabel(fileName: "memo.m4a", info: info(title: "  \n", artist: " "))
        #expect(label.title == "memo.m4a")
        #expect(label.titleIsFileName)
        #expect(label.subtitle == nil)
    }

    @Test func anArtistWithoutATitleKeepsTheFileNameAndShowsTheArtist() {
        let label = AudioTrackLabel(fileName: "ep12.m4a", info: info(artist: "Alex Rivera"))
        #expect(label.title == "ep12.m4a")
        #expect(label.subtitle == "Alex Rivera")
    }

    @Test func anAlbumAloneIsTheSubtitle() {
        let label = AudioTrackLabel(fileName: "ep12.m4a", info: info(title: "Episode 12", album: "Field Notes"))
        #expect(label.subtitle == "Field Notes")
    }

    @Test func detailsNameTheCodecAndBitrate() {
        func details(_ codec: String, _ bitrate: Int?) -> String? {
            AudioTrackLabel(
                fileName: "a",
                info: info(format: MediaInfo.Format(codec: codec, sampleRate: 44_100, channels: 2, bitrate: bitrate))
            ).details
        }
        #expect(details("mp3", 320_000) == "MP3 · 320 kbps")
        #expect(details("aac", 255_800) == "AAC · 256 kbps")
        #expect(details("alac", nil) == "Apple Lossless")
        #expect(details("pcm", 1_411_200) == "PCM · 1411 kbps")
        // A codec this app has no name for still says what the server read.
        #expect(details("dts", 768_000) == "DTS · 768 kbps")
        // Under half a kilobit rounds to nothing worth stating.
        #expect(details("opus", 400) == "Opus")
    }
}
