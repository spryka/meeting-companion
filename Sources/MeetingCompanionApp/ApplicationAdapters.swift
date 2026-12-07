import Foundation
import MeetingCompanionCore
import MeetingCompanionApplication
import MeetingCompanionPlatform

/// App/Platform adapter implementing TranscriptionRunnerProtocol using Platform Transcription runner.
public final class PlatformTranscriptionRunner: TranscriptionRunnerProtocol, VoiceEmbeddingRunnerProtocol, Sendable {
    public init() {}

    public func extractVoiceEmbeddings(
        _ request: VoiceEmbeddingProtocol.Request, recordingDirectory: URL
    ) async throws -> VoiceEmbeddingProtocol.Response {
        try await Transcription.extractVoiceEmbeddings(request, recordingDirectory: recordingDirectory)
    }

    public func checkOrPrepareVoiceModel(prepare: Bool) async throws {
        if prepare { try await Transcription.prepareVoiceModel() }
        else { try await Transcription.checkVoiceModel() }
    }

    public func checkDependencies(availability: Bool, pipeline: RecognitionPipeline) async throws -> Bool {
        let result = try await Transcription.checkDependencies(
            availability: availability,
            pipeline: pipeline
        )
        return result.succeeded
    }

    public func checkDependenciesWithOutput(
        prepare: Bool,
        availability: Bool,
        pipeline: RecognitionPipeline,
        onOutput: (@Sendable (String) -> Void)?
    ) async throws -> (output: String, succeeded: Bool) {
        try await Transcription.checkDependencies(
            prepare: prepare,
            availability: availability,
            pipeline: pipeline,
            onOutput: onOutput
        )
    }

    public func run(
        recording: URL,
        pipeline: RecognitionPipeline,
        echoCancellationMode: EchoCancellationMode,
        onProgress: (@Sendable (TranscriptionProgress) -> Void)?
    ) async throws -> URL {
        return try await Transcription.run(
            recording: recording,
            pipeline: pipeline,
            echoCancellationMode: echoCancellationMode,
            onProgress: onProgress
        )
    }
}

/// App/Platform adapter implementing AudioExporterProtocol using Platform exportMixedAudio.
public final class PlatformAudioExporter: AudioExporterProtocol, Sendable {
    public init() {}

    public func exportMixedAudio(from inputs: [URL], to output: URL) async throws {
        try await MeetingCompanionPlatform.exportMixedAudio(from: inputs, to: output)
    }
}

/// App/Platform adapter implementing AudioCaptureControllerProtocol using Recorder.
public final class PlatformAudioCaptureController: AudioCaptureControllerProtocol, @unchecked Sendable {
    private let recorder: Recorder

    public init(recorder: Recorder) {
        self.recorder = recorder
    }

    public func startCapture() async throws {
        try await recorder.start()
    }

    public func stopCapture() async throws -> AudioCaptureStopResult {
        let stopped = try await recorder.stopCapture()
        return AudioCaptureStopResult(
            duration: stopped.duration,
            outputURL: stopped.outputURL,
            warnings: [],
            stoppedCapture: stopped
        )
    }

    public func setMicrophoneMuted(_ muted: Bool) {
        recorder.setMicrophoneMuted(muted)
    }

    public func currentMicrophoneState() -> MicrophoneRecordingState {
        recorder.microphoneState()
    }
}
