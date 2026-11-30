import CoreMedia
import Testing
@testable import Oppi

/// The shared clock of a stream with sound, an adaptive jitter buffer: whatever arrives first, a
/// burst, frames late or early, it settles with the latest frame a small margin ahead.
@Suite("LiveStreamPlayoutClock")
struct LiveStreamPlayoutClockTests {
    private func ms(_ value: Int64) -> CMTime { CMTime(value: value, timescale: 1000) }

    /// Runs the clock against frames that arrive at `arrivals` (wall ms from the start) with
    /// stream times `times`, the clock running at its rate between them; the clock's time after.
    private func play(_ clock: inout LiveStreamPlayoutClock, times: [Int64], arrivals: [Int64], audio: Bool = true, soundPlays: Bool = true, from start: CMTime = .zero) -> CMTime {
        var now = start
        var wall: Int64 = 0
        for (time, arrival) in zip(times, arrivals) {
            now = CMTimeAdd(now, CMTimeMultiplyByFloat64(ms(arrival - wall), multiplier: Float64(clock.rate)))
            wall = arrival
            switch clock.arrival(ms(time), now: now, audio: audio, soundPlays: soundPlays) {
            case .jump(let set): now = set
            case .rate, nil: break
            }
        }
        return now
    }

    /// A joiner gets the cached keyframe group at once, frames from two seconds ago up to now:
    /// with no sound yet, the clock ends a little behind the newest, not two seconds behind live.
    @Test func aJoinersBurstEndsAtTheLiveEdge() throws {
        var clock = LiveStreamPlayoutClock()
        let times = Array(stride(from: Int64(10_000), through: 12_000, by: 33))
        let now = play(&clock, times: times, arrivals: times.map { _ in 0 }, audio: false, soundPlays: false)
        let lead = ms(try #require(times.last)) - now
        #expect(lead <= clock.margin + LiveStreamPlayoutClock.startJumpAhead)
        #expect(lead >= clock.margin)
    }

    /// Sound arriving evenly that gets 80 ms faster (a network that cleared up) leaves more
    /// buffer than it needs: the clock runs fast until the latest frame of a second is back
    /// within the band of the margin, then at 1, with no jump, so nothing is cut out.
    @Test func soundThatArrivesEarlierIsTakenUpWithoutJumping() throws {
        var clock = LiveStreamPlayoutClock()
        let jitter: [Int64] = [0, 5, -5, 3]
        let times = (0 ..< 600).map { Int64($0) * 21 }
        let arrivals = times.enumerated().map { index, time in time + jitter[index % jitter.count] + (index < 100 ? 120 : 40) }
        let last = times.count - 48
        let settled = play(&clock, times: Array(times.prefix(last + 1)), arrivals: Array(arrivals.prefix(last + 1)))
        #expect(clock.jumps == 0)
        #expect(clock.rate == 1)
        #expect(clock.rateChanges >= 2, "it ran fast to take up the extra buffer, then at 1")
        // The last second: each frame's lead, the clock running at 1 from where it settled.
        let leads = zip(times.suffix(47), arrivals.suffix(47)).map { time, arrival in
            ms(time) - (settled + ms(arrival - arrivals[last]))
        }
        let least = try #require(leads.min())
        #expect(least >= clock.margin - LiveStreamPlayoutClock.band)
        #expect(least <= clock.margin + LiveStreamPlayoutClock.band)
    }

    /// Sound too late to play sets the clock back behind it with more margin, up to a limit;
    /// a late picture does not.
    @Test func lateSoundBuysMoreMargin() {
        var clock = LiveStreamPlayoutClock()
        _ = clock.arrival(ms(0), now: .zero, audio: true, soundPlays: true)
        #expect(clock.arrival(ms(400), now: ms(395), audio: false, soundPlays: true) == nil)
        let move = clock.arrival(ms(500), now: ms(495), audio: true, soundPlays: true)
        #expect(clock.margin == LiveStreamPlayoutClock.baseMargin + LiveStreamPlayoutClock.lateStep)
        #expect(move == .jump(ms(500) - clock.margin))
        for frame in stride(from: Int64(600), to: 3_000, by: 100) {
            _ = clock.arrival(ms(frame), now: ms(frame), audio: true, soundPlays: true)
        }
        #expect(clock.margin == LiveStreamPlayoutClock.maximumMargin)
    }

    /// A margin one stall grew comes back down while sound keeps arriving in time.
    @Test func aQuietStretchGivesMarginBack() {
        var clock = LiveStreamPlayoutClock()
        _ = clock.arrival(ms(0), now: .zero, audio: true, soundPlays: true)
        _ = clock.arrival(ms(500), now: ms(495), audio: true, soundPlays: true)
        _ = clock.arrival(ms(600), now: ms(595), audio: true, soundPlays: true)
        let grown = clock.margin
        #expect(grown == LiveStreamPlayoutClock.baseMargin + CMTimeMultiply(LiveStreamPlayoutClock.lateStep, multiplier: 2))
        // 45 s of sound in time, each frame the margin ahead.
        for frame in stride(from: Int64(700), through: 45_700, by: 100) {
            _ = clock.arrival(ms(frame), now: ms(frame) - clock.margin, audio: true, soundPlays: true)
        }
        #expect(clock.margin == grown - CMTimeMultiply(LiveStreamPlayoutClock.marginDecayStep, multiplier: 2))
    }

    /// With sound playing, a lead a rate change would take long to absorb (frames that piled up
    /// behind a stalled network) jumps; a smaller one only speeds the clock up.
    @Test func withSoundOnlyAFarLeadJumps() {
        var clock = LiveStreamPlayoutClock()
        _ = clock.arrival(ms(0), now: .zero, audio: true, soundPlays: true)
        #expect(clock.arrival(ms(400), now: ms(100), audio: true, soundPlays: true) == nil)
        if case .jump = clock.arrival(ms(1_000), now: ms(100), audio: true, soundPlays: true) {} else {
            Issue.record("a lead of 900 ms jumps")
        }
    }
}
