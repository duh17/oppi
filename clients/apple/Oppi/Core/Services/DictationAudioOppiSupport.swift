import AVFoundation
import DictationAudio
import DictationCore
import Foundation
import os

/// Oppi-side helpers for the session streams, route diagnostics and bounded waits around
/// YuwpKit's DictationAudio capture.
extension DictationMicrophone {
    nonisolated static var captureOverflowError: VoiceInputError {
        .captureBufferOverflow
    }

    nonisolated static func enqueueCaptureInput<Element: Sendable>(
        _ input: Element,
        into continuation: AsyncStream<Element>.Continuation,
        events: AsyncThrowingStream<DictationEvent, Error>.Continuation
    ) -> Bool {
        switch continuation.yield(input) {
        case .enqueued:
            return true
        case .dropped:
            // Lost speech cannot be repaired by rebuilding a microphone. Latch
            // the failure now; a consumer that resumes must not revive this take.
            // Publish the error before ending input; otherwise a results task
            // could win the race by finishing events successfully.
            events.finish(throwing: captureOverflowError)
            continuation.finish()
            return false
        case .terminated:
            return false
        @unknown default:
            events.finish(throwing: captureOverflowError)
            continuation.finish()
            return false
        }
    }

    nonisolated static func failCaptureConversion<Element: Sendable>(
        _ error: Error,
        into continuation: AsyncStream<Element>.Continuation,
        events: AsyncThrowingStream<DictationEvent, Error>.Continuation
    ) {
        // Publish before closing input: server finalization must not win with a
        // successful but incomplete transcript. Closing input also prevents a later
        // healthy buffer from restoring this take's delivery heartbeat.
        events.finish(throwing: error)
        continuation.finish()
    }

    /// Port types only: never upload Bluetooth names or hardware identifiers.
    nonisolated static func sessionRouteMetadata() -> [String: String] {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        return [
            "category": session.category.rawValue,
            "mode": session.mode.rawValue,
            "session_hz": String(session.sampleRate),
            "input_ports": session.currentRoute.inputs.map { $0.portType.rawValue }.joined(separator: ","),
            "output_ports": session.currentRoute.outputs.map { $0.portType.rawValue }.joined(separator: ","),
        ]
        #else
        return [:]
        #endif
    }

    /// Port types only, like `sessionRouteMetadata`.
    nonisolated static func preferredInputMetadata() -> [String: String] {
        #if os(iOS)
        var metadata = sessionRouteMetadata()
        metadata["preferred_input_port"] = AVAudioSession.sharedInstance().preferredInput?.portType.rawValue ?? "none"
        return metadata
        #else
        return [:]
        #endif
    }

    nonisolated static func captureMetadata(engine: AVAudioEngine) -> [String: String] {
        let input = engine.inputNode.inputFormat(forBus: 0)
        // Do not access outputNode for diagnostics: it is created on demand
        // and can change this input-only graph. Read session output state instead.
        var metadata = [
            "input_hz": String(input.sampleRate),
            "input_channels": String(input.channelCount),
            "engine_running": String(engine.isRunning),
        ]
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        metadata["category"] = session.category.rawValue
        metadata["mode"] = session.mode.rawValue
        metadata["session_hz"] = String(session.sampleRate)
        metadata["session_output_channels"] = String(session.outputNumberOfChannels)
        metadata["input_ports"] = session.currentRoute.inputs.map { $0.portType.rawValue }.joined(separator: ",")
        metadata["output_ports"] = session.currentRoute.outputs.map { $0.portType.rawValue }.joined(separator: ",")
        #endif
        return metadata
    }
}

/// Runs an operation and waits for it at most `limit`. Nil when the limit passed first: the
/// operation is cancelled and its result dropped, so a caller never waits on a dead engine,
/// socket or converter (work that ignores cancellation, like a blocked call, is left behind).
/// Cancelling the caller cancels the operation. Errors the operation throws in time are rethrown.
enum DictationBoundedWait {
    nonisolated static func waitAtMost<T: Sendable>(
        _ limit: Duration,
        _ operation: @escaping @Sendable () async throws -> T
    ) async throws -> T? {
        let race = DeadlineRace<T>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let work = Task.detached {
                    do {
                        race.finish(.success(try await operation()))
                    } catch {
                        race.finish(.failure(error))
                    }
                }
                let timer = Task.detached {
                    guard (try? await Task.sleep(for: limit)) != nil else { return }
                    race.expire()
                }
                race.arm(continuation, operation: work, timer: timer)
            }
        } onCancel: {
            race.cancelOperation()
        }
    }

    /// False when `operation` did not finish within `limit`.
    nonisolated static func finishes(
        within limit: Duration,
        _ operation: @escaping @Sendable () async -> Void
    ) async -> Bool {
        // `try?` flattens the optional result: nil for a timeout (no error can be thrown).
        (try? await waitAtMost(limit) { await operation() }) != nil
    }
}

/// The first of an operation and its deadline to finish resumes the waiter; the other is
/// ignored. A deadline that wins, or a cancelled waiter, cancels the operation.
private final class DeadlineRace<T: Sendable>: Sendable {
    private struct State {
        var continuation: CheckedContinuation<T?, Error>?
        var operation: Task<Void, Never>?
        var timer: Task<Void, Never>?
        var result: Result<T?, Error>?
        var operationCancelled = false
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func arm(
        _ continuation: CheckedContinuation<T?, Error>,
        operation: Task<Void, Never>,
        timer: Task<Void, Never>
    ) {
        let (early, cancelOperation): (Result<T?, Error>?, Bool) = state.withLock { state in
            state.operation = operation
            state.timer = timer
            guard let result = state.result else {
                state.continuation = continuation
                return (nil, state.operationCancelled)
            }
            return (result, state.operationCancelled)
        }
        if cancelOperation { operation.cancel() }
        if let early {
            timer.cancel()
            continuation.resume(with: early)
        }
    }

    func finish(_ result: Result<T?, Error>) {
        let (continuation, timer): (CheckedContinuation<T?, Error>?, Task<Void, Never>?) = state.withLock { state in
            guard state.result == nil else { return (nil, nil) }
            state.result = result
            defer { state.continuation = nil }
            return (state.continuation, state.timer)
        }
        timer?.cancel()
        continuation?.resume(with: result)
    }

    /// The deadline won: the waiter gets nil and the operation is cancelled.
    func expire() {
        finish(.success(nil))
        cancelOperation()
    }

    func cancelOperation() {
        let operation = state.withLock { state -> Task<Void, Never>? in
            state.operationCancelled = true
            return state.operation
        }
        operation?.cancel()
    }
}
