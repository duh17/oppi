import DictationCore
import DictationRemote
import Foundation

enum VoiceInputError: LocalizedError, Equatable {
    case captureBusy
    case microphoneHeldByLiveVoice
    case audioCaptureUnavailable
    case captureBufferOverflow
    case invalidAudioFormat(String)
    case audioConverterFailed(String)
    case dictationConnectionLost
    case dictationRoutingStopped
    case remoteServerError(String)
    case microphonePermissionDenied
    case localeNotSupported(String)
    case serverNotConnected
    case serverAsrUnavailable
    case remoteRequestTimedOut
    case remoteNetwork(String?)
    case remoteBadResponseStatus(Int)
    case remoteInvalidResponse
    case remoteDecodeFailed
    case internalError(String)

    /// Capture errors thrown by YuwpKit's DictationAudio.
    init(capture error: DictationCaptureError) {
        switch error {
        case .audioCaptureUnavailable:
            self = .audioCaptureUnavailable
        case .captureBufferOverflow:
            self = .captureBufferOverflow
        case .invalidAudioFormat(let message):
            self = .invalidAudioFormat(message)
        case .audioConverterFailed(let message):
            self = .audioConverterFailed(message)
        }
    }

    /// Server take errors raised by YuwpKit's `RemoteDictationEngine` itself.
    init(remote error: RemoteDictationError) {
        switch error {
        case .readyTimedOut:
            self = .remoteRequestTimedOut
        case .stopTimedOut, .transportClosed:
            self = .dictationConnectionLost
        case .alreadyStarted:
            self = .internalError(error.localizedDescription)
        }
    }

    /// A dictation error as the user sees it: YuwpKit's capture and remote engine errors become
    /// their `VoiceInputError`; any other error passes through.
    static func surfacing(_ error: Error) -> Error {
        if let capture = error as? DictationCaptureError { return Self(capture: capture) }
        if let remote = error as? RemoteDictationError { return Self(remote: remote) }
        return error
    }

    var telemetryKind: TelemetryTag.ErrorKind {
        switch self {
        case .audioCaptureUnavailable:
            .engineStopped
        case .captureBufferOverflow:
            .captureBufferOverflow
        case .invalidAudioFormat:
            .invalidFormat
        case .audioConverterFailed:
            .converterFailed
        case .dictationConnectionLost, .dictationRoutingStopped:
            .notConnected
        case .remoteServerError:
            .remoteError
        case .microphonePermissionDenied:
            .auth
        case .localeNotSupported, .serverNotConnected, .serverAsrUnavailable:
            .misconfigured
        case .remoteRequestTimedOut:
            .timeout
        case .remoteNetwork:
            .network
        case .remoteBadResponseStatus:
            .httpStatus
        case .remoteInvalidResponse, .remoteDecodeFailed:
            .decode
        case .captureBusy, .microphoneHeldByLiveVoice, .internalError:
            .other
        }
    }

    var errorDescription: String? {
        switch self {
        case .captureBusy:
            "Voice input is already busy. Stop the current recording and try again."
        case .microphoneHeldByLiveVoice:
            "A Live Voice call is using the microphone. End the call to dictate."
        case .audioCaptureUnavailable:
            "The microphone did not deliver audio. Please try dictation again."
        case .captureBufferOverflow:
            "Dictation couldn’t continue. Please try again."
        case .invalidAudioFormat(let message), .audioConverterFailed(let message), .remoteServerError(let message):
            message
        case .dictationConnectionLost:
            "Dictation connection lost"
        case .dictationRoutingStopped:
            "Dictation routing stopped"
        case .microphonePermissionDenied:
            "Microphone permission denied"
        case .localeNotSupported(let locale):
            "Speech recognition not supported for \(locale)"
        case .serverNotConnected:
            "Server dictation is not connected. Connect to an Oppi server first."
        case .serverAsrUnavailable:
            "Server dictation is unavailable on this server. Check the ASR server and reconnect."
        case .remoteRequestTimedOut:
            "Remote ASR request timed out. Check server load or network latency."
        case .remoteNetwork:
            "Network error while contacting remote ASR."
        case .remoteBadResponseStatus(let statusCode):
            "Remote ASR returned HTTP \(statusCode)."
        case .remoteInvalidResponse:
            "Remote ASR returned an invalid response."
        case .remoteDecodeFailed:
            "Remote ASR response could not be decoded."
        case .internalError(let message):
            message
        }
    }
}
