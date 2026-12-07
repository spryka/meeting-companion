import Foundation
import Darwin
import os
import Testing
import MeetingCompanionCore
import MeetingCompanionPlatform
@testable import MeetingTranscriptionPipeline

struct EchoWorkerTests {
    private static let products = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent(".build/debug")
    private static let worker = products.appendingPathComponent("MeetingTranscriptionWorker")
    private static let cli = products.appendingPathComponent("meeting-companion")
    private static let modelRoot = ProcessInfo.processInfo.environment["MEETING_AEC_TEST_MODEL_ROOT"]

    private func run(_ executable: URL, _ args: [String], log: URL, helper: URL? = nil) throws
        -> (status: Int32, text: String) {
        try Data().write(to: log)
        let output = try FileHandle(forWritingTo: log)
        defer { try? output.close() }
        let process = Process()
        process.executableURL = executable
        process.arguments = args
        process.standardOutput = output
        process.standardError = output
        if let helper {
            var environment = ProcessInfo.processInfo.environment
            environment["MEETING_AEC_PATH"] = helper.path
            process.environment = environment
        }
        try process.run()
        process.waitUntilExit()
        return (process.terminationStatus, try String(contentsOf: log, encoding: .utf8))
    }

    @Test func cliAndWorkerAcceptAllModesAndLegacyAlias() throws {
        let log = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: log) }
        let options = EchoCancellationMode.allCases.map { ["--echo-cancel-mode", $0.rawValue] } + [["--echo-cancel"]]
        for flags in options {
            let cli = try run(Self.cli, flags + ["--help"], log: log)
            #expect(cli.status == 0)
            #expect(cli.text.contains("--echo-cancel-mode <off|auto|on>"))
            let worker = try run(Self.worker, flags, log: log)
            #expect(worker.status == 1)
            #expect(worker.text.contains("No recording path specified."))
        }
        for args in [["--echo-cancel-mode"], ["--echo-cancel-mode", "invalid"]] {
            let cli = try run(Self.cli, args, log: log)
            #expect(cli.status == 1)
            #expect(cli.text.contains("--echo-cancel-mode requires off, auto or on"))
            let worker = try run(Self.worker, args, log: log)
            #expect(worker.status == 2)
            #expect(worker.text.contains("--echo-cancel-mode requires off, auto or on"))
        }
    }

    @Test(.enabled(if: modelRoot != nil))
    func cancellingWorkerReapsSilentHelperAndRemovesStageZeroFiles() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let recording = root.appendingPathComponent("2026-12/06/fixture")
        let raw = recording.appendingPathComponent("raw")
        try FileManager.default.createDirectory(at: raw, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for track in ["host", "remote"] {
            try EchoCancellationTests.writePCM(Array(repeating: 900, count: 320),
                to: raw.appendingPathComponent("fixture.\(track)_record.wav"))
        }
        let helper = root.appendingPathComponent("helper")
        let marker = root.appendingPathComponent("helper.pid")
        try #"""
        #!/bin/sh
        trap '' TERM
        printf '%s\n' "$$" > "$0.pid"
        exec /bin/sleep 10
        """#.write(to: helper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)

        let log = root.appendingPathComponent("worker.log")
        try Data().write(to: log)
        let output = try FileHandle(forWritingTo: log)
        defer { try? output.close() }
        let process = Process()
        process.executableURL = Self.worker
        process.arguments = ["--model-root", try #require(Self.modelRoot), "--echo-cancel-mode", "on", recording.path]
        var environment = ProcessInfo.processInfo.environment
        environment["MEETING_AEC_PATH"] = helper.path
        process.environment = environment
        process.standardOutput = output
        process.standardError = output
        let exited = OSAllocatedUnfairLock(initialState: (done: false, continuation: Optional<CheckedContinuation<Void, Never>>.none))
        process.terminationHandler = { _ in
            let continuation = exited.withLock { state -> CheckedContinuation<Void, Never>? in
                state.done = true
                let waiting = state.continuation
                state.continuation = nil
                return waiting
            }
            continuation?.resume()
        }
        let runner = SubprocessRunner(process: process)
        try runner.start()
        defer {
            if process.isRunning { runner.terminate() }
            runner.cancelTerminationTimer()
            if let pid = Self.readPID(marker), kill(pid, 0) == 0 { kill(pid, SIGKILL) }
        }
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(15)
        while Self.readPID(marker) == nil, process.isRunning, clock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let startupLog = try String(contentsOf: log, encoding: .utf8)
        let pid = try #require(Self.readPID(marker), Comment(rawValue: startupLog))
        try #require(kill(pid, 0) == 0)
        runner.terminate()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let alreadyDone = exited.withLock { state -> Bool in
                if state.done { return true }
                state.continuation = continuation
                return false
            }
            if alreadyDone { continuation.resume() }
        }
        let gone = kill(pid, 0) == -1 && errno == ESRCH
        #expect(gone)
        #expect(process.terminationReason == .exit)
        #expect(process.terminationStatus == 130)
        let text = try String(contentsOf: log, encoding: .utf8)
        #expect(text.contains("Process cancelled by user."))
        #expect(!text.contains("aec_fallback") && !text.contains("откат к исходному микрофону"))
        let staging = try FileManager.default.contentsOfDirectory(atPath: raw.appendingPathComponent("transcripts").path)
        #expect(staging.isEmpty)
    }

    private static func readPID(_ url: URL) -> pid_t? {
        guard let value = try? String(contentsOf: url, encoding: .utf8),
              let pid = pid_t(value.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 0 else { return nil }
        return pid
    }

    @Test(.enabled(if: modelRoot != nil && EchoCanceller.locateExecutable() != nil),
          arguments: ["off", "auto", "on", "alias", "bypassed", "failed"])
    func playbackUsesRecognizedHostForEveryOutcome(variant: String) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let recording = root.appendingPathComponent("2026-12/06/fixture")
        let raw = recording.appendingPathComponent("raw")
        try FileManager.default.createDirectory(at: raw, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let host = raw.appendingPathComponent("fixture.host_record.wav")
        let remote = raw.appendingPathComponent("fixture.remote_record.wav")
        let fixture = EchoRouteDetectorTests.fixture()
        let dry = variant == "bypassed" ? Array(repeating: Int16(0), count: fixture.host.count) : fixture.host
        try EchoCancellationTests.writePCM(dry, to: host)
        try EchoCancellationTests.writePCM(fixture.remote, to: remote)
        let hostBefore = try streamingSHA(host)
        let remoteBefore = try streamingSHA(remote)
        let mode = variant == "off" ? EchoCancellationMode.off : (["on", "alias"].contains(variant) ? .on : .auto)
        let args = variant == "alias" ? ["--echo-cancel"] : ["--echo-cancel-mode", mode.rawValue]
        let helper = try #require(EchoCanceller.locateExecutable())
        let log = root.appendingPathComponent("worker.log")
        let result = try run(Self.worker, args + ["--model-root", try #require(Self.modelRoot), "--result-id", "test", recording.path],
                             log: log, helper: variant == "failed" ? URL(fileURLWithPath: "/usr/bin/false") : helper)
        try #require(result.status == 0, "Worker exit \(result.status): \(result.text.suffix(2000))")

        let store = TranscriptResultStorage(recordingDirectory: recording)
        let document = try #require(try store.currentDocument())
        let expected: TranscriptDocument.AECOutcome = variant == "off" ? .disabled
            : variant == "bypassed" ? .bypassed : variant == "failed" ? .failed : .applied
        #expect(document.aec.mode == mode)
        #expect(document.aec.requested == (mode != .off))
        #expect(document.aec.outcome == expected)
        let source = try #require(document.sources.first { $0.id == .host })
        let original = source.originalAudioPath
        let actualHost = expected == .applied ? "raw/transcripts/test/host_aec.wav" : original
        #expect(source.recognitionAudioPath == actualHost)
        let transcriptRoot = raw.appendingPathComponent("transcripts")
        #expect(try FileManager.default.contentsOfDirectory(atPath: transcriptRoot.path) == ["test"])
        #expect(try streamingSHA(host) == hostBefore)
        #expect(try streamingSHA(remote) == remoteBefore)
        if expected == .applied {
            let changed = try EchoCancellationTests.readPCM(recording.appendingPathComponent(actualHost))
            #expect(zip(changed, dry).contains { $0 != $1 })
        }

        let echo = result.text.split(separator: "\n").compactMap {
            TranscriptionProgress(line: Data($0.utf8))
        }.last { $0.stage == .echo }
        #expect(document.warnings.contains { $0.code == "aec_fallback" } == (expected == .failed))
        if expected == .bypassed {
            #expect(echo?.state == .skipped && echo?.skipReason?.isEmpty == false)
            #expect(echo?.warning == nil)
        } else if expected == .failed {
            #expect(echo?.state == .failed)
        }

        let referenceMix = root.appendingPathComponent("reference.m4a")
        try AudioMixer.prepareMix(host: recording.appendingPathComponent(actualHost), remote: remote, destination: referenceMix)
        let publishedMix = recording.appendingPathComponent(try #require(document.playback.mixPath))
        let actualPCM = try EchoCancellationTests.readPCM(publishedMix)
        let expectedPCM = try EchoCancellationTests.readPCM(referenceMix)
        #expect(actualPCM.count == expectedPCM.count)
        #expect(zip(actualPCM, expectedPCM).count(where: { $0 != $1 }) == 0)
    }
}
