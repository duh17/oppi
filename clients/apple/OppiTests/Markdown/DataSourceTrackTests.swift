import AVFoundation
import Foundation
import Testing
import UIKit
@testable import Oppi

/// A plugin's audio source in a document, `![Jazz](datasource:radio/now.audio)`: the path makes
/// the track card, whose read waits for a tap and whose track is one item wherever it shows.
@MainActor
@Suite("Data source tracks")
struct DataSourceTrackTests {
    private func segments(_ markdown: String) -> [FlatSegment] {
        FlatSegment.build(from: parseCommonMark(markdown), themeID: .dark, serverID: "s1", workspaceID: "w1")
    }

    private func trackEmbed(_ markdown: String) throws -> MarkdownAudioEmbed {
        guard case .audio(let embed)? = segments(markdown).first else {
            throw CocoaError(.featureUnsupported)
        }
        return embed
    }

    @Test func aTrackPathIsAnAudioCardAndNoChartReadsIt() throws {
        let labelled = try trackEmbed("![Jazz](datasource:radio/now.audio?station=jazz)\n")
        let path = try #require(labelled.sourcePath)
        #expect(path.name == "radio/now")
        #expect(path.format == .audio)
        #expect(path.file == "now.audio")
        #expect(path.params == [.init(name: "station", value: "jazz")])
        #expect(labelled.writtenLabel == "Jazz")
        #expect(labelled.reference.sourceServerID == "s1")
        // Unlabelled, the card falls back to the source's name, never the path as written.
        let bare = try trackEmbed("![](datasource:radio/now.audio)\n")
        #expect(bare.writtenLabel == nil)
        #expect(try trackEmbed("![[datasource:radio/now.audio]]\n").sourcePath?.name == "radio/now")

        // A chart, a table or a map refuses a track in words, and a track's card a table.
        #expect(throws: LiveDocumentSourcePath.Problem(
            reason: "`datasource:radio/now.audio` is audio; a chart, table or map reads .csv or .geojson"
        )) { try LiveDocumentSourcePath("datasource:radio/now.audio") }
        #expect(throws: LiveDocumentSourcePath.Problem.self) {
            try LiveDocumentSourcePath("datasource:radio/now.csv", formats: [.audio])
        }
        #expect(throws: LiveDocumentSourcePath.Problem(
            reason: "`datasource:radio/now.mp3` must end in .csv for a table, .geojson for a map or .audio for a track"
        )) { try LiveDocumentSourcePath("datasource:radio/now.mp3") }
        // A path outside the grammar is still the card, which asks nothing.
        #expect(try trackEmbed("![](datasource:../../host/x.audio)\n").sourcePath == nil)
    }

    @Test func aTrackIsOneItemByServerSourceAndParameters() throws {
        let path = try LiveDocumentSourcePath("datasource:radio/now.audio?station=jazz", formats: [.audio])
        let id = { (server: String?, path: LiveDocumentSourcePath, defaults: [String: String]) in
            AudioPlaybackItemID.dataSource(serverID: server, path: path, defaults: defaults)
        }
        let reply = id("s1", path, ["tz": "Europe/Helsinki"])
        // The same read in a reply and on a page, its defaults in any order: one item.
        #expect(id("s1", path, ["tz": "Europe/Helsinki"]) == reply)
        let reordered = try LiveDocumentSourcePath("datasource:radio/now.audio?b=2&a=1", formats: [.audio])
        let ordered = try LiveDocumentSourcePath("datasource:radio/now.audio?a=1&b=2", formats: [.audio])
        #expect(id("s1", reordered, [:]) == id("s1", ordered, [:]))
        // Another server, another parameter value, or a control's value the path does not set: another track.
        #expect(id("s2", path, ["tz": "Europe/Helsinki"]) != reply)
        let news = try LiveDocumentSourcePath("datasource:radio/now.audio?station=news", formats: [.audio])
        #expect(id("s1", news, ["tz": "Europe/Helsinki"]) != reply)
        #expect(id("s1", path, ["tz": "Europe/Helsinki", "mood": "calm"]) != reply)
        // The path's own value wins over a control's, as the read does.
        #expect(id("s1", path, ["tz": "Europe/Helsinki", "station": "news"]) == reply)
        // A file embed of the same name is another item.
        #expect(!reply.hasPrefix("markdown-audio"))
    }

    @Test func aTracksResumePositionIsKeptByItsVersion() throws {
        let url = try #require(URL(string: "https://server.test/data-sources/radio/now.audio?station=jazz"))
        let track = AuthenticatedMediaSource(
            url: url, authorizationHeaderValue: "Bearer t", tlsCertFingerprint: nil,
            contentTypeHint: nil, sourceFileExtension: nil
        )
        // A file's address names one file: its position is kept by the address.
        #expect(track.resumeKey(servedVersion: "\"v1\"") == url.absoluteString)
        let source = AuthenticatedMediaSource(
            url: url, authorizationProvider: { "Bearer t" }, tlsCertFingerprint: nil,
            contentTypeHint: nil, sourceFileExtension: nil, pinsVersion: true
        )
        // A source's names whatever plays now: another recording is another key, and nothing
        // is kept before a response names the version.
        let first = try #require(source.resumeKey(servedVersion: "\"v1\""))
        #expect(first.hasPrefix(url.absoluteString))
        #expect(source.resumeKey(servedVersion: "\"v2\"") != first)
        #expect(source.resumeKey(servedVersion: nil) == nil)

        // The store holds a long recording's place per key, so the new track starts at its top.
        let defaults = try #require(UserDefaults(suiteName: "data-source-track-\(UUID().uuidString)"))
        let store = AudioResumeStore(defaults: defaults)
        store.save(600, duration: 1_800, for: first)
        #expect(store.position(for: first, duration: 1_800) == 600)
        #expect(store.position(for: try #require(source.resumeKey(servedVersion: "\"v2\"")), duration: 1_800) == nil)
    }

    @Test func aTrackCardWaitsForATapThenShowsTheSourcesWords() async throws {
        let embed = try trackEmbed("![Jazz](datasource:radio/now.audio)\n")
        var asked: [(String, [String: String])] = []
        let refusal = LiveDocumentSourceError(status: 422, code: "refused", message: "Nothing is playing.")
        let make: MarkdownResourceAccess.MakeSourceTrack = { path, defaults in
            asked.append((path.name, defaults))
            throw refusal
        }
        let view = NativeMarkdownAudioView()
        view.frame = CGRect(x: 0, y: 0, width: 320, height: NativeAudioTrackCardView.height)
        let player = AudioPlayerService()
        view.apply(
            embed: embed, sourceProvider: nil, audioPlayer: player, renderingMode: .live,
            preferredDisplayWidth: 320, makeSourceTrack: make, liveData: .notLoaded
        )
        view.layoutIfNeeded()
        let all = { timelineAllViews(in: view) }
        let label = { (suffix: String) in
            all().compactMap { $0 as? UILabel }.first { $0.accessibilityIdentifier?.hasSuffix(suffix) == true }
        }
        // Idle: the label the document wrote, and nothing asked.
        #expect(label(".audio.title")?.text == "Jazz")
        #expect(asked.isEmpty)
        let play = try #require(all().compactMap { $0 as? UIButton }.first {
            $0.accessibilityIdentifier?.hasSuffix(".audio.play") == true
        })
        #expect(!play.isHidden)

        // Play is the tap the read waits for; the refusal stands in place of the controls.
        play.sendActions(for: .primaryActionTriggered)
        #expect(await waitForMainActorCondition { label(".audio.unavailable")?.isHidden == false })
        #expect(label(".audio.unavailable")?.text == "Nothing is playing.")
        #expect(play.isHidden)
        #expect(asked.map(\.0) == ["radio/now"])
        #expect(player.loadingItemID == nil && player.playingItemID == nil)

        // A document whose live data is loaded reads it as it shows, with its control values.
        let loaded = NativeMarkdownAudioView()
        loaded.apply(
            embed: embed, sourceProvider: nil, audioPlayer: player, renderingMode: .live,
            preferredDisplayWidth: 320, makeSourceTrack: make,
            liveData: .loaded(defaults: ["station": "news"], refreshes: true)
        )
        #expect(await waitForMainActorCondition { asked.count == 2 })
        #expect(asked.last?.1["station"] == "news")
    }

    /// A `datasource:` path outside the grammar names no source: the card says why in the
    /// grammar's words, and the path is never read as a file.
    @Test(arguments: [
        ("![Jazz](datasource:Radio/now.audio)\n", "datasource:Radio/now.audio names no data source; write datasource:<source>/<dataset>.audio"),
        ("![Jazz](datasource:radio/now.audio?Station=jazz)\n", "datasource:radio/now.audio?Station=jazz has a parameter Station; a parameter is a lowercase name"),
    ])
    func aTrackPathOutsideTheGrammarSaysWhyAndReadsNoFile(_ markdown: String, _ words: String) throws {
        let embed = try trackEmbed(markdown)
        guard case .failure? = embed.sourceTrack else {
            Issue.record("expected the grammar's refusal, got \(String(describing: embed.sourceTrack))")
            return
        }
        var asked = 0
        let view = NativeMarkdownAudioView()
        view.frame = CGRect(x: 0, y: 0, width: 320, height: NativeAudioTrackCardView.height)
        view.apply(
            embed: embed,
            sourceProvider: { _ in
                asked += 1
                throw CocoaError(.fileNoSuchFile)
            },
            audioPlayer: AudioPlayerService(), renderingMode: .live, preferredDisplayWidth: 320,
            makeSourceTrack: { _, _ in
                asked += 1
                throw CocoaError(.fileNoSuchFile)
            },
            liveData: .loaded(defaults: [:], refreshes: false)
        )
        view.layoutIfNeeded()
        let all = timelineAllViews(in: view)
        let label = { (suffix: String) in
            all.compactMap { $0 as? UILabel }.first { $0.accessibilityIdentifier?.hasSuffix(suffix) == true }
        }
        #expect(label(".audio.unavailable")?.text == words)
        #expect(label(".audio.title")?.text == "Jazz")
        #expect(all.compactMap { $0 as? UIButton }.first { $0.accessibilityIdentifier?.hasSuffix(".audio.play") == true }?.isHidden == true)
        #expect(asked == 0)
    }

    @Test func aTapWhileTheTracksReadRunsShowsItLoadingAndDoesNotReadAgain() async throws {
        let embed = try trackEmbed("![Jazz](datasource:radio/now.audio)\n")
        var asked = 0
        var release: CheckedContinuation<Void, Never>?
        let make: MarkdownResourceAccess.MakeSourceTrack = { _, _ in
            asked += 1
            await withCheckedContinuation { release = $0 }
            throw LiveDocumentSourceError(status: 503, code: "busy", message: "radio/now is busy; ask again in a moment")
        }
        let view = NativeMarkdownAudioView()
        view.frame = CGRect(x: 0, y: 0, width: 320, height: NativeAudioTrackCardView.height)
        view.apply(
            embed: embed, sourceProvider: nil, audioPlayer: AudioPlayerService(), renderingMode: .live,
            preferredDisplayWidth: 320, makeSourceTrack: make, liveData: .notLoaded
        )
        view.layoutIfNeeded()
        let play = try #require(timelineAllViews(in: view).compactMap { $0 as? UIButton }.first {
            $0.accessibilityIdentifier?.hasSuffix(".audio.play") == true
        })
        let spinner = try #require(timelineAllViews(in: play).compactMap { $0 as? UIActivityIndicatorView }.first)
        #expect(play.accessibilityLabel == "Play audio" && !spinner.isAnimating)

        play.sendActions(for: .primaryActionTriggered)
        #expect(await waitForMainActorCondition { release != nil })
        #expect(play.accessibilityLabel == "Loading audio")
        #expect(spinner.isAnimating)
        // A second tap waits for the same read.
        play.sendActions(for: .primaryActionTriggered)
        #expect(play.accessibilityLabel == "Loading audio")
        #expect(asked == 1)

        release?.resume()
        let unavailable = { timelineAllViews(in: view).compactMap { $0 as? UILabel }.first {
            $0.accessibilityIdentifier?.hasSuffix(".audio.unavailable") == true
        } }
        #expect(await waitForMainActorCondition { unavailable()?.isHidden == false })
        #expect(unavailable()?.text == "radio/now is busy; ask again in a moment")
        #expect(!spinner.isAnimating)
        #expect(asked == 1)
    }

    /// One track, one state: a card that mounts again while its track plays (the chat was left
    /// and reopened) shows the label, artist and cover that were read for it, as the pill does,
    /// not the document's label, and reads nothing again.
    @Test func aCardThatMountsWhileItsTrackPlaysShowsWhatWasRead() async throws {
        let scope = TestURLProtocol.routeScope { request in
            // The label; the waveform's HEAD of the track is answered as not there.
            let label = request.url?.path.hasSuffix("/media-info") == true
            guard let url = request.url,
                  let response = HTTPURLResponse(url: url, statusCode: label ? 200 : 404, httpVersion: nil, headerFields: nil) else {
                throw TestURLProtocol.UnplannedRoute(route: request.url?.path ?? "no path")
            }
            let body = Data(#"{"durationSeconds":60,"tags":{"title":"Tune in C","artist":"Oppi example"}}"#.utf8)
            return (label ? body : Data(), response)
        }
        defer { scope.end() }
        let configuration = URLSessionConfiguration.ephemeral
        TestURLProtocol.install(in: configuration)
        let session = URLSession(configuration: configuration)
        let base = "https://ready-server.test/data-sources/example/tune.audio?key=c"
        let source = AuthenticatedMediaSource(
            url: try #require(URL(string: base)), authorizationProvider: { "Bearer t" }, tlsCertFingerprint: nil,
            contentTypeHint: nil, sourceFileExtension: nil,
            mediaInfoURL: URL(string: "https://ready-server.test/data-sources/example/tune.audio/media-info?key=c"),
            session: session, pinsVersion: true
        )
        var asked = 0
        let make: MarkdownResourceAccess.MakeSourceTrack = { _, _ in
            asked += 1
            return source
        }
        let embed = try trackEmbed("![Tune](datasource:example/tune.audio?key=c)\n")
        let player = AudioPlayerService()
        let mount = { (liveData: LiveDocumentReads) -> NativeMarkdownAudioView in
            let view = NativeMarkdownAudioView()
            view.frame = CGRect(x: 0, y: 0, width: 320, height: NativeAudioTrackCardView.height)
            view.apply(
                embed: embed, sourceProvider: nil, audioPlayer: player, renderingMode: .live,
                preferredDisplayWidth: 320, makeSourceTrack: make, liveData: liveData
            )
            view.layoutIfNeeded()
            return view
        }
        let text = { (view: UIView, suffix: String) in
            timelineAllViews(in: view).compactMap { $0 as? UILabel }
                .first { $0.accessibilityIdentifier?.hasSuffix(suffix) == true }?.text
        }

        // The first card reads its label.
        let first = mount(.loaded(defaults: [:], refreshes: false))
        #expect(await waitForMainActorCondition { text(first, ".audio.title") == "Tune in C" })
        #expect(asked == 1)
        let itemID = try #require(timelineAllViews(in: first).compactMap { $0 as? NativeAudioTrackCardView }.first?.playbackItemID)

        // Idle elsewhere, a card shows only what its document wrote.
        #expect(text(mount(.notLoaded), ".audio.title") == "Tune")

        // While the track plays, a card mounted again shows what was read for it, with no read.
        player._setPlaybackStateForTesting(playing: itemID, loading: nil)
        defer { player._setPlaybackStateForTesting(playing: nil, loading: nil) }
        let again = mount(.notLoaded)
        #expect(text(again, ".audio.title") == "Tune in C")
        #expect(text(again, ".audio.subtitle") == "Oppi example")
        #expect(asked == 1)
    }

    /// A source whose track changes while it plays: the playback ends with that reason, which
    /// the card shows in place of its scrubber, keeping play to start the new track.
    @Test(.timeLimit(.minutes(1)))
    func aTrackThatChangesWhileItPlaysSaysSo() async throws {
        let server = try AuthenticatedRangeHTTPServer(
            body: Self.wav(seconds: 90), token: "Bearer track", filename: "now.audio",
            contentType: "audio/wav", changesVersionEachRequest: true
        )
        defer { server.stop() }
        let source = AuthenticatedMediaSource(
            url: server.url, authorizationProvider: { "Bearer track" }, tlsCertFingerprint: nil,
            contentTypeHint: nil, sourceFileExtension: nil, pinsVersion: true
        )
        let player = AudioPlayerService()
        defer { player.stop() }
        player.toggleMediaPlayback(source: source, itemID: "source-audio|s1|radio/now|")
        // AVFoundation retries the refused range for a while (about 18 s here) before the item fails.
        #expect(await waitForMainActorCondition(timeout: .seconds(45)) { player.playbackFailure != nil })
        #expect(player.playbackFailure?.reason == "The track changed while it played")

        let card = NativeAudioTrackCardView()
        card.apply(.init(
            itemID: "source-audio|s1|radio/now|", label: AudioTrackLabel(fileName: "Jazz", info: nil),
            artwork: nil, durationSeconds: nil, levels: nil, audioPlayer: player, isUnavailable: false,
            onPlay: {}, onExpand: {}, onSeek: { _ in }
        ))
        let views = timelineAllViews(in: card)
        let words = views.compactMap { $0 as? UILabel }.first { $0.accessibilityIdentifier?.hasSuffix(".audio.unavailable") == true }
        #expect(words?.isHidden == false && words?.text == "The track changed while it played")
        #expect(views.compactMap { $0 as? UIButton }.first { $0.accessibilityIdentifier?.hasSuffix(".audio.play") == true }?.isHidden == false)
    }

    /// The path ends `.audio` and says nothing of the format: AVFoundation takes the track's
    /// type from the response, and every range after the first asks for the version it began on.
    @Test(.timeLimit(.minutes(1)))
    func aTrackPlaysByTheResponsesTypeAndKeepsItsVersion() async throws {
        // Over several ranges, so the first response still leaves later GETs to check.
        let body = Self.wav(seconds: 600)
        let server = try AuthenticatedRangeHTTPServer(
            body: body, token: "Bearer track", filename: "now.audio", contentType: "audio/wav"
        )
        defer { server.stop() }
        let source = AuthenticatedMediaSource(
            url: server.url, authorizationProvider: { "Bearer track" }, tlsCertFingerprint: nil,
            contentTypeHint: nil, sourceFileExtension: nil, pinsVersion: true
        )
        let session = AuthenticatedMediaPlaybackSession(source: source)
        defer { session.teardown() }
        // The first response names the version that later ranges must keep asking for.
        #expect(await waitForMainActorCondition(timeout: .seconds(20), poll: .milliseconds(1)) {
            session.servedVersion != nil
        })
        let rangesBeforeSeek = server.snapshotParsedRanges()
        let ifRangesBeforeSeek = server.snapshotIfRanges()
        let firstGetEnd = try #require(rangesBeforeSeek.first { $0.method == "GET" }?.end)
        #expect(ifRangesBeforeSeek.allSatisfy { $0 == session.servedVersion })
        // Near the end of the track, past the first range: seek there, and once the
        // player is ready preroll there. Preroll calls back once it holds the data to
        // play from, with no audio clock.
        #expect(await session.player.seek(to: CMTime(seconds: 540, preferredTimescale: 600)))
        let ready = await waitForMainActorCondition(timeout: .seconds(20)) {
            session.player.status == .readyToPlay && session.player.currentItem?.status == .readyToPlay
                || session.player.currentItem?.status == .failed
        }
        #expect(ready)
        #expect(session.player.currentItem?.status == .readyToPlay, "\(String(describing: session.player.currentItem?.error))")
        #expect(await session.player.preroll(atRate: 1), "ranges: \(server.snapshotRanges())")
        let rangesAfterPreroll = server.snapshotParsedRanges()
        let newGetsPastFirstRange = rangesAfterPreroll.dropFirst(rangesBeforeSeek.count).filter {
            $0.method == "GET" && ($0.start ?? -1) > firstGetEnd
        }
        #expect(!newGetsPastFirstRange.isEmpty, "later GETs ask past the first range: \(server.snapshotRanges())")
        let ifRangesAfterPreroll = server.snapshotIfRanges()
        #expect(ifRangesAfterPreroll.count > ifRangesBeforeSeek.count,
                "later ranges ask for the first version: \(server.snapshotRanges())")
        #expect(ifRangesAfterPreroll.allSatisfy { $0 == session.servedVersion },
                "every If-Range names the first version: \(server.snapshotIfRanges())")
        let duration = try #require(session.player.currentItem?.duration.seconds)
        #expect(abs(duration - 600) < 0.1)
        #expect(session.servedVersion == "\"test-body-\(body.count)\"")

        // The card's waveform reads the same file by the type its HEAD names, too.
        let head = try await source.loadFileHead()
        #expect(head.contentType == "audio/wav")
        let levels = try await AudioWaveformStore.downloadAndAnalyze(source, contentType: head.contentType)
        #expect(levels.count == AudioWaveformAnalyzer.binCount)
    }

    @Test func stoppingTheServerClosesItsListenerBeforeReturning() throws {
        let server = try AuthenticatedRangeHTTPServer(
            body: Data([0]), token: "Bearer stop", filename: "stop.audio", contentType: "audio/wav"
        )
        let port = try #require(server.url.port)
        server.stop()
        let opened = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        try #require(opened >= 0)
        let fd = opened
        defer { Darwin.close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr = in_addr(s_addr: UInt32(0x7F00_0001).bigEndian)
        addr.sin_port = UInt16(port).bigEndian
        let connected = withUnsafePointer(to: &addr) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        let code = errno
        #expect(connected != 0, "stop() returned while the listener was still accepting")
        #expect(code == ECONNREFUSED, "connect failed with errno \(code)")
    }

    /// `seconds` of a quiet 440 Hz tone: 8 kHz mono 16-bit PCM.
    private static func wav(seconds: Int) -> Data {
        let rate = 8_000
        let samples = rate * seconds
        var data = Data()
        func append<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        data.append(contentsOf: Array("RIFF".utf8)); append(UInt32(36 + samples * 2))
        data.append(contentsOf: Array("WAVEfmt ".utf8)); append(UInt32(16)); append(UInt16(1)); append(UInt16(1))
        append(UInt32(rate)); append(UInt32(rate * 2)); append(UInt16(2)); append(UInt16(16))
        data.append(contentsOf: Array("data".utf8)); append(UInt32(samples * 2))
        let tone = (0..<samples).map { Int16(sin(Double($0) / Double(rate) * 2 * .pi * 440) * 3_000).littleEndian }
        tone.withUnsafeBytes { data.append(contentsOf: $0) }
        return data
    }
}
