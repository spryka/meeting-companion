import Foundation
import Darwin
import MeetingCompanionCore
import MeetingTranscriptionPipeline

nonisolated(unsafe) var interrupted: sig_atomic_t = 0

func checkCancel() throws {
    if interrupted != 0 {
        throw PipelineError("cancelled")
    }
}

func printHelp() {
    let help = """
    Usage: MeetingTranscriptionWorker [options] <recording_path_or_dir>
           MeetingTranscriptionWorker <model_root> <host.wav> <remote.wav> <output_dir> [options]

    Modes:
      --recording --offline   Process recording using platform directory contract
      --check, --availability Check local availability of required model weights and assets
      --prepare               Verify or link verified models into app-owned model directory
      --check-voice           Check the pinned local voice model
      --prepare-voice         Prepare the pinned local voice model
      --voice-embeddings      Read one embeddings request from stdin for a recording directory
      --help, -h              Show this help message

    Options:
      --model-root <path>     Directory containing local assets for the selected pipeline
      --source-root <path>    Source directory with verified models for initial preparation
      --pipeline <id>        Select recognition pipeline (\(RecognitionPipeline.allCases.map(\.rawValue).joined(separator: ", ")))
      --parakeet              Legacy alias for --pipeline gigaam-v3-parakeet
      --echo-cancel           Enable WebRTC AEC3 echo cancellation on microphone
      --result-id <id>        Explicit resultID for the transcript version
    """
    print(help)
}

func emitProgress(_ event: PipelineProgressEvent) {
    let line = event.formatStdoutLine() + "\n"
    if let data = line.data(using: .utf8) {
        FileHandle.standardOutput.write(data)
    }
}

do {
    signal(SIGINT) { _ in interrupted = 1 }
    signal(SIGTERM) { _ in interrupted = 1 }

    let rawArgs = Array(CommandLine.arguments.dropFirst())

    if rawArgs.isEmpty || rawArgs.contains("--help") || rawArgs.contains("-h") {
        printHelp()
        exit(0)
    }

    var modelRoot = ModelAssets.defaultModelRoot()
    var sourceRoot: URL? = {
        if let env = ProcessInfo.processInfo.environment["MEETING_COMPANION_SOURCE_MODELS"], !env.isEmpty {
            return URL(fileURLWithPath: env).resolvingSymlinksInPath().standardizedFileURL
        }
        return nil
    }()

    var legacyParakeet = false
    var selectedPipeline: RecognitionPipeline?
    var echoCancel = false
    var checkOnly = false
    var prepareOnly = false
    var voiceOnly = false
    var checkVoice = false
    var prepareVoice = false
    var explicitResultID: String? = nil
    var positional: [String] = []

    var idx = 0
    while idx < rawArgs.count {
        let arg = rawArgs[idx]
        switch arg {
        case "--recording", "--offline":
            // Standard mode flags passed by platform runner
            idx += 1
        case "--parakeet":
            legacyParakeet = true
            idx += 1
        case "--pipeline":
            guard selectedPipeline == nil, idx + 1 < rawArgs.count,
                  let pipeline = RecognitionPipeline(rawValue: rawArgs[idx + 1]) else {
                FileHandle.standardError.write(Data("Error: --pipeline requires one recognized pipeline ID\n".utf8))
                exit(2)
            }
            selectedPipeline = pipeline
            idx += 2
        case "--echo-cancel":
            echoCancel = true
            idx += 1
        case "--check", "--availability":
            checkOnly = true
            idx += 1
        case "--prepare":
            prepareOnly = true
            idx += 1
        case "--voice-embeddings":
            voiceOnly = true
            idx += 1
        case "--check-voice":
            checkVoice = true
            idx += 1
        case "--prepare-voice":
            prepareVoice = true
            idx += 1
        case "--model-root":
            guard idx + 1 < rawArgs.count else {
                FileHandle.standardError.write(Data("Error: --model-root requires a directory path value\n".utf8))
                exit(2)
            }
            modelRoot = URL(fileURLWithPath: rawArgs[idx + 1]).resolvingSymlinksInPath().standardizedFileURL
            idx += 2
        case "--source-root":
            guard idx + 1 < rawArgs.count else {
                FileHandle.standardError.write(Data("Error: --source-root requires a directory path value\n".utf8))
                exit(2)
            }
            sourceRoot = URL(fileURLWithPath: rawArgs[idx + 1]).resolvingSymlinksInPath().standardizedFileURL
            idx += 2
        case "--result-id":
            guard idx + 1 < rawArgs.count else {
                FileHandle.standardError.write(Data("Error: --result-id requires an identifier value\n".utf8))
                exit(2)
            }
            explicitResultID = rawArgs[idx + 1]
            idx += 2
        default:
            if arg.hasPrefix("-") {
                FileHandle.standardError.write(Data("Error: Unknown option '\(arg)'\n".utf8))
                printHelp()
                exit(2)
            }
            positional.append(arg)
            idx += 1
        }
    }

    if selectedPipeline != nil && legacyParakeet {
        FileHandle.standardError.write(Data("Error: use either --pipeline or --parakeet\n".utf8))
        exit(2)
    }
    let pipeline = selectedPipeline ?? (legacyParakeet ? .gigaamV3Parakeet : .gigaamV3)

    if voiceOnly || checkVoice || prepareVoice {
        guard !prepareOnly, !checkOnly, !legacyParakeet, selectedPipeline == nil, !echoCancel, explicitResultID == nil,
              [voiceOnly, checkVoice, prepareVoice].filter({ $0 }).count == 1,
              positional.count == (voiceOnly ? 1 : 0) else {
            throw VoiceEmbeddingProtocol.Invalid.request
        }
        if checkVoice {
            _ = try VoiceEmbeddingWorker.checkLocalWeights(modelRoot: modelRoot, isCancelled: { interrupted != 0 })
            print("Voice model is ready")
            exit(0)
        }
        if prepareVoice {
            try ModelAssets.prepareVoice(modelRoot: modelRoot, sourceRoot: sourceRoot, isCancelled: { interrupted != 0 })
            print("Voice model prepared")
            exit(0)
        }

        var input = Data()
        let limit = VoiceEmbeddingProtocol.requestByteLimit
        while let chunk = try FileHandle.standardInput.read(upToCount: min(4096, limit - input.count + 1)),
              !chunk.isEmpty {
            try checkCancel()
            input.append(chunk)
            guard input.count <= limit else { throw VoiceEmbeddingProtocol.Invalid.request }
        }
        let request = try VoiceEmbeddingProtocol.decodeRequest(input)
        let recordingDirectory = URL(fileURLWithPath: positional[0], isDirectory: true)
        let response = try VoiceEmbeddingWorker.extract(
            request, recordingDirectory: recordingDirectory, modelRoot: modelRoot, isCancelled: { interrupted != 0 }
        )
        let output = try JSONEncoder().encode(response)
        _ = try VoiceEmbeddingProtocol.decodeResponse(output, for: request)
        try FileHandle.standardOutput.write(contentsOf: output)
        exit(0)
    }

    if prepareOnly {
        do {
            try ModelAssets.prepare(
                modelRoot: modelRoot,
                sourceRoot: sourceRoot,
                pipeline: pipeline,
                allowDownload: true,
                isCancelled: { interrupted != 0 },
                onProgress: { msg in
                    fputs("\(msg)\n", stdout)
                    fflush(stdout)
                }
            )
            try PipelineRunner(modelRoot: modelRoot, pipeline: pipeline).verifyLocalLoad(checkCancel: checkCancel)
            print("Models prepared and verified in \(modelRoot.path)")
            exit(0)
        } catch {
            try checkCancel()
            FileHandle.standardError.write(Data("Error preparing models: \(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }

    if checkOnly {
        let (ready, missing) = ModelAssets.checkAvailability(modelRoot: modelRoot, pipeline: pipeline,
                                                            isCancelled: { interrupted != 0 }, onProgress: { message in
            fputs("\(message)\n", stdout)
            fflush(stdout)
        })
        try checkCancel()
        guard ready else {
            throw PipelineError("\(pipeline.title): missing required model files in \(modelRoot.path): " +
                                missing.joined(separator: ", "))
        }
        try PipelineRunner(modelRoot: modelRoot, pipeline: pipeline).verifyLocalLoad(checkCancel: checkCancel)
        print("All required models are present in \(modelRoot.path)")
        exit(0)
    }

    func requireModels(at root: URL) throws {
        let availability = ModelAssets.checkAvailability(modelRoot: root, pipeline: pipeline,
                                                        isCancelled: { interrupted != 0 })
        try checkCancel()
        guard availability.ready else {
            throw PipelineError("\(pipeline.title): подготовьте модели в настройках. " +
                                availability.missingFiles.joined(separator: ", "))
        }
    }

    if positional.count == 4 {
        // Direct 4-argument invocation: <model_root> <host.wav> <remote.wav> <output_dir>
        let customModelRoot = URL(fileURLWithPath: positional[0]).resolvingSymlinksInPath().standardizedFileURL
        let hostURL = URL(fileURLWithPath: positional[1]).resolvingSymlinksInPath().standardizedFileURL
        let remoteURL = URL(fileURLWithPath: positional[2]).resolvingSymlinksInPath().standardizedFileURL
        let outputDir = URL(fileURLWithPath: positional[3]).resolvingSymlinksInPath().standardizedFileURL

        guard hostURL != remoteURL else {
            FileHandle.standardError.write(Data("Error: Host and remote audio paths must differ\n".utf8))
            exit(1)
        }
        guard FileManager.default.fileExists(atPath: hostURL.path) else {
            FileHandle.standardError.write(Data("Error: Missing host audio: \(hostURL.path)\n".utf8))
            exit(1)
        }
        guard FileManager.default.fileExists(atPath: remoteURL.path) else {
            FileHandle.standardError.write(Data("Error: Missing remote audio: \(remoteURL.path)\n".utf8))
            exit(1)
        }

        try requireModels(at: customModelRoot)
        let customRunner = PipelineRunner(
            modelRoot: customModelRoot,
            pipeline: pipeline,
            echoCancelEnabled: echoCancel
        )

        let stem = hostURL.deletingPathExtension().lastPathComponent
        let sources = RecordingSources(
            recordingDirectory: outputDir,
            stem: stem,
            hostWAV: hostURL,
            remoteWAV: remoteURL,
            hostRelPath: "raw/\(stem).host_record.wav",
            remoteRelPath: "raw/\(stem).remote_record.wav"
        )

        let resultID = explicitResultID ?? ("res_" + UUID().uuidString.prefix(8).lowercased())
        let res = try customRunner.run(
            sources: sources,
            resultID: resultID,
            checkCancel: checkCancel,
            onProgress: emitProgress
        )

        emitProgress(PipelineProgressEvent(stage: .publication, completed: 0, total: 0, state: .started))
        let publisher = TranscriptPublisher(recordingDirectory: outputDir)
        let publishedURL = try publisher.publish(
            document: res.document,
            audioMixURL: res.audioMixURL,
            aecAudioURL: res.aecAudioURL,
            correctionJournalData: res.correctionJournalData,
            voiceQuality: res.voiceQuality,
            recordingStem: stem,
            hostAudioRelPath: sources.hostRelPath,
            remoteAudioRelPath: sources.remoteRelPath,
            checkCancel: checkCancel,
            onWarning: { emitProgress(PipelineProgressEvent(stage: .warning, completed: 0, total: 1, warning: $0)) }
        )
        print("Success: Published transcript to \(publishedURL.path)")
        exit(0)
    }

    guard let recordingArg = positional.first else {
        FileHandle.standardError.write(Data("Error: No recording path specified.\n".utf8))
        printHelp()
        exit(1)
    }

    // Resolve recording sources deterministically matching app contract
    let sources = try RecordingSourceResolver.resolve(recordingPath: recordingArg)
    try requireModels(at: modelRoot)
    let runner = PipelineRunner(
        modelRoot: modelRoot,
        pipeline: pipeline,
        echoCancelEnabled: echoCancel
    )
    let resultID = explicitResultID ?? ("res_" + UUID().uuidString.prefix(8).lowercased())

    let pipelineResult = try runner.run(
        sources: sources,
        resultID: resultID,
        checkCancel: checkCancel,
        onProgress: emitProgress
    )

    emitProgress(PipelineProgressEvent(stage: .publication, completed: 0, total: 0, state: .started))
    let publisher = TranscriptPublisher(recordingDirectory: sources.recordingDirectory)
    let publishedURL = try publisher.publish(
        document: pipelineResult.document,
        audioMixURL: pipelineResult.audioMixURL,
        aecAudioURL: pipelineResult.aecAudioURL,
        correctionJournalData: pipelineResult.correctionJournalData,
        voiceQuality: pipelineResult.voiceQuality,
        recordingStem: sources.stem,
        hostAudioRelPath: sources.hostRelPath,
        remoteAudioRelPath: sources.remoteRelPath,
            checkCancel: checkCancel,
            onWarning: { emitProgress(PipelineProgressEvent(stage: .warning, completed: 0, total: 1, warning: $0)) }
    )

    print("Success: Published transcript version \(resultID) to \(publishedURL.path)")
    exit(0)

} catch {
    if interrupted != 0 {
        FileHandle.standardError.write(Data("Process cancelled by user.\n".utf8))
        exit(130)
    } else {
        FileHandle.standardError.write(Data("Error: \(error.localizedDescription)\n".utf8))
        exit(1)
    }
}
