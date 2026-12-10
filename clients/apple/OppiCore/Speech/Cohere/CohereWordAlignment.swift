// Cohere Transcribe 2 — CPU word timing alignment algorithms (CTC Viterbi + boundary DP).
//
// Ports of `CohereAsrV2Processor.align_word_timestamps` (transformers, Apache-2.0) via Yuwp:
// - `CohereCTC.forcedAlign`: Viterbi forced alignment matching torchaudio CPU tie-breaking.
// - `CohereCTC.mergeTokens`: merges contiguous non-blank runs into frame ranges.
// - `CohereWordBoundaries.place`: dynamic program moving word starts/ends onto 10 ms boundary
//   frames subject to window, min-duration, and non-overlap constraints.

import Foundation

public enum CohereCTC {
    /// Most likely frame-by-frame CTC path through `targets` (one class index per frame).
    /// `logProbs` is row-major `frames × classes`; `targets` and `blank` index its columns.
    /// Returns `nil` when there are fewer frames than `targets.count + adjacentRepeats`.
    ///
    /// Tie-breaking matches torchaudio's CPU kernel: skip wins only over strictly smaller
    /// stay and step; step wins only over strictly smaller stay.
    public static func forcedAlign(logProbs: [Float], classes: Int, targets: [Int], blank: Int) -> [Int]? {
        let frames = logProbs.count / max(classes, 1)
        let labels = targets.count
        guard labels > 0, frames > 0 else { return nil }
        let states = 2 * labels + 1
        let repeats = zip(targets, targets.dropFirst()).filter { $0 == $1 }.count
        guard frames >= labels + repeats else { return nil }

        @inline(__always) func label(_ state: Int) -> Int { state % 2 == 0 ? blank : targets[state / 2] }
        @inline(__always) func differsFromNext(_ index: Int) -> Bool {
            index + 1 >= labels || targets[index] != targets[index + 1]
        }

        let negativeInfinity = -Float.infinity
        var previous = [Float](repeating: negativeInfinity, count: states)
        var current = previous
        // 0 = stay, 1 = step from state - 1, 2 = skip blank from state - 2.
        var backPointers = [Int8](repeating: -1, count: frames * states)
        var start = frames - (labels + repeats) > 0 ? 0 : 1
        var end = states == 1 ? 1 : 2
        for state in start ..< end {
            previous[state] = logProbs[label(state)]
        }

        for frame in 1 ..< frames {
            if frames - frame <= labels + repeats {
                if start % 2 == 1, differsFromNext(start / 2) { start += 1 }
                start += 1
            }
            if frame <= labels + repeats {
                if end % 2 == 0, end < 2 * labels, targets[end / 2 - 1] != targets[end / 2] { end += 1 }
                end += 1
            }
            for state in 0 ..< states { current[state] = negativeInfinity }
            let row = frame * classes
            var first = start
            if start == 0 {
                current[0] = previous[0] + logProbs[row + blank]
                backPointers[frame * states] = 0
                first += 1
            }
            if first < end {
                for state in first ..< end {
                    let stay = previous[state]
                    let step = previous[state - 1]
                    var skip = negativeInfinity
                    if state % 2 != 0, state != 1, targets[state / 2] != targets[state / 2 - 1] {
                        skip = previous[state - 2]
                    }
                    let best: Float
                    if skip > step, skip > stay {
                        best = skip
                        backPointers[frame * states + state] = 2
                    } else if step > stay, step > skip {
                        best = step
                        backPointers[frame * states + state] = 1
                    } else {
                        best = stay
                        backPointers[frame * states + state] = 0
                    }
                    current[state] = best + logProbs[row + label(state)]
                }
            }
            swap(&previous, &current)
        }

        var state = states == 1 || previous[states - 1] > previous[states - 2] ? states - 1 : states - 2
        var path = [Int](repeating: blank, count: frames)
        for frame in stride(from: frames - 1, through: 0, by: -1) {
            path[frame] = label(state)
            if frame > 0 { state -= Int(backPointers[frame * states + state]) }
        }
        return path
    }

    /// Each contiguous run of a single non-blank class on `path`, as `start ..< end`.
    public static func mergeTokens(_ path: [Int], blank: Int) -> [Range<Int>] {
        var spans: [Range<Int>] = []
        var start = 0
        while start < path.count {
            var end = start + 1
            while end < path.count, path[end] == path[start] { end += 1 }
            if path[start] != blank { spans.append(start ..< end) }
            start = end
        }
        return spans
    }
}

public enum CohereWordBoundaries {
    /// Optimal `(start, end)` frame index per word with `start_1 < end_1 <= start_2 < end_2 <= ...`,
    /// each word at least `minDuration` frames long and each boundary within `window` frames of its
    /// anchor, maximizing boundary score minus `penalty * |position - anchor|`.
    /// Returns `nil` when no feasible placement exists.
    public static func place(
        startScores: [Double],
        endScores: [Double],
        anchors: [(start: Double, end: Double)],
        window: Double,
        penalty: Double,
        minDuration: Int
    ) -> [(start: Int, end: Int)]? {
        guard !anchors.isEmpty else { return [] }
        let positions = startScores.count
        guard positions > 0, endScores.count == positions else { return nil }
        let unreachable = -1e18
        var previousStart = 0
        var previousValues: [Double] = []
        var previousBestIndex: [Int] = []
        var previousBest: [Double] = []
        var backPointers: [(start: Int, index: [Int])] = []

        for boundary in 0 ..< 2 * anchors.count {
            let isEnd = boundary % 2 == 1
            let anchor = isEnd ? anchors[boundary / 2].end : anchors[boundary / 2].start
            let low = Int(max(0, (anchor - window).rounded(.down)))
            let high = Int(min(Double(positions - 1), (anchor + window).rounded(.up)))
            guard low <= high else { return nil }

            let scores = isEnd ? endScores : startScores
            var values = [Double](repeating: unreachable, count: high - low + 1)
            var index = [Int](repeating: 0, count: values.count)
            let gap = isEnd ? minDuration : 0

            for offset in values.indices {
                let position = low + offset
                let score = scores[position] - penalty * abs(Double(position) - anchor)
                guard boundary > 0 else {
                    values[offset] = score
                    continue
                }
                let latest = min(position - gap, previousStart + previousValues.count - 1) - previousStart
                guard latest >= 0 else { continue }
                let best = previousBest[latest]
                if best > unreachable / 2 { values[offset] = score + best }
                index[offset] = previousBestIndex[latest]
            }
            if boundary > 0 { backPointers.append((previousStart, index)) }
            guard let maximum = values.max(), maximum >= unreachable / 2 else { return nil }

            previousStart = low
            previousValues = values
            previousBest = values
            previousBestIndex = [Int](repeating: 0, count: values.count)
            var runningIndex = 0
            for offset in values.indices {
                if offset > 0 { previousBest[offset] = max(previousBest[offset - 1], values[offset]) }
                if values[offset] >= previousBest[offset] { runningIndex = max(runningIndex, offset) }
                previousBestIndex[offset] = runningIndex
            }
        }

        // First of equal maxima (matching numpy argmax).
        var last = 0
        for offset in previousValues.indices where previousValues[offset] > previousValues[last] { last = offset }
        var position = previousStart + last
        var path = [position]
        var windowStart = previousStart
        for boundary in stride(from: 2 * anchors.count - 1, to: 0, by: -1) {
            let (start, index) = backPointers[boundary - 1]
            position = start + index[position - windowStart]
            windowStart = start
            path.append(position)
        }
        path.reverse()
        return anchors.indices.map { (path[2 * $0], path[2 * $0 + 1]) }
    }
}
