import AVFoundation
import CoreMedia
import Darwin
import Foundation
import Synchronization
import Testing
import MeetingCompanionCore
@testable import MeetingCompanionPlatform
@testable import MeetingTranscriptionPipeline

struct EchoCancellationTests {
    private func recording() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let recording = root.appendingPathComponent("2026-12/06/test")
        try FileManager.default.createDirectory(at: recording.appendingPathComponent("raw"), withIntermediateDirectories: true)
        return recording
    }

    private func cleanup(_ recording: URL) {
        let root = recording.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        try? FileManager.default.removeItem(at: root)
    }

    static func writePCM(_ samples: [Int16], to url: URL) throws {
        let format = try #require(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000,
                                                channels: 1, interleaved: true))
        let file = try AVAudioFile(forWriting: url, settings: format.settings,
                                   commonFormat: .pcmFormatInt16, interleaved: true)
        let block = 16_000
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(block)))
        let channel = try #require(buffer.int16ChannelData?[0])
        for offset in stride(from: 0, to: samples.count, by: block) {
            let count = min(block, samples.count - offset)
            buffer.frameLength = AVAudioFrameCount(count)
            samples.withUnsafeBufferPointer { channel.update(from: $0.baseAddress! + offset, count: count) }
            try file.write(from: buffer)
        }
    }

    static func readPCM(_ url: URL) throws -> [Int16] {
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatInt16, interleaved: true)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 16_000))
        var result: [Int16] = []
        while file.framePosition < file.length {
            try file.read(into: buffer, frameCount: AVAudioFrameCount(min(16_000, file.length - file.framePosition)))
            try #require(buffer.frameLength > 0)
            let channel = try #require(buffer.int16ChannelData?[0])
            result.append(contentsOf: UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
        }
        return result
    }

    @Test func delayedMuteIsRecordedOnTheActualHostTimeline() throws {
        let dir = try recording()
        defer { cleanup(dir) }
        let output = dir.appendingPathComponent("test.m4a")
        let writer = try SourceAudioFiles(outputURL: output)
        let time = CMClockGetTime(CMClockGetHostTimeClock())
        writer.start()
        let start = CMTimeAdd(time, CMTime(value: 160, timescale: 16_000))
        writer.setMicrophoneMuted(true, at: CMTimeAdd(start, CMTime(value: 165, timescale: 16_000)))
        writer.setMicrophoneMuted(false, at: CMTimeAdd(start, CMTime(value: 475, timescale: 16_000)))
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 160))
        buffer.frameLength = 160
        let channel = try #require(buffer.floatChannelData?[0])
        channel.initialize(repeating: 0.25, count: 160)
        for frame in stride(from: 0, to: 640, by: 160) {
            let timestamp = CMTimeAdd(start, CMTime(value: Int64(frame), timescale: 16_000))
            writer.append(buffer, timestamp: timestamp, microphone: true)
        }
        try writer.finish(duration: 0.08)
        try StoppedRecording(sourceFiles: writer, outputURL: output, outputKind: .m4a,
                             duration: 0.08, startedAt: time, captureError: nil).saveReport()
        let report = dir.appendingPathComponent("raw/test.capture-report.json")
        let json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: report)) as? [String: Any])
        let host = try Self.readPCM(dir.appendingPathComponent("raw/test.host_record.wav"))
        let first = try #require(host.firstIndex { $0 != 0 })
        let last = try #require(host.lastIndex { $0 != 0 })
        #expect(json["muteSampleRanges"] as? [[String: Int]] == [
            ["startFrame": first + 160, "endFrame": last - 159]
        ])
        #expect(host[(first + 160)..<(last - 159)].allSatisfy { $0 == 0 })
        let originalRemote = dir.appendingPathComponent("raw/test.remote_record.wav")
        #expect(FileManager.default.fileExists(atPath: originalRemote.path))
        let retry = try RecordingSourceResolver.resolve(recordingPath: dir.path)
        #expect(retry.hostMuteSampleRanges == [.init(startFrame: Int64(first + 160), endFrame: Int64(last - 159))])
    }

    @Test(arguments: [false, true], [false, true])
    func stopWhileMutedProtectsPaddedTailThroughRetry(hadMutedBuffer: Bool, toggledDuringTail: Bool) throws {
        let dir = try recording()
        defer { cleanup(dir) }
        let output = dir.appendingPathComponent("test.m4a")
        let writer = try SourceAudioFiles(outputURL: output)
        writer.start()
        let now = CMClockGetTime(CMClockGetHostTimeClock())
        let start = CMTimeAdd(now, CMTime(value: 160, timescale: 16_000))
        let mute = CMTimeAdd(start, CMTime(value: 160, timescale: 16_000))
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 160))
        buffer.frameLength = 160
        let channel = try #require(buffer.floatChannelData?[0])
        channel.initialize(repeating: 0.125, count: 160)
        channel[159] = 0.5
        writer.append(buffer, timestamp: start, microphone: true)
        writer.append(buffer, timestamp: start, microphone: false)
        writer.setMicrophoneMuted(true, at: mute)
        if hadMutedBuffer { writer.append(buffer, timestamp: mute, microphone: true) }
        if toggledDuringTail {
            writer.setMicrophoneMuted(false, at: CMTimeAdd(mute, CMTime(value: 240, timescale: 16_000)))
            writer.setMicrophoneMuted(true, at: CMTimeAdd(mute, CMTime(value: 400, timescale: 16_000)))
        }

        try writer.finish(duration: 0.08)
        try StoppedRecording(sourceFiles: writer, outputURL: output, outputKind: .m4a,
                             duration: 0.08, startedAt: now, captureError: nil).saveReport()
        let retry = try RecordingSourceResolver.resolve(recordingPath: dir.path)
        let host = try Self.readPCM(retry.hostWAV)
        let impulse = try #require(host.lastIndex { $0 != 0 })
        #expect(host[impulse] == 16_384)
        let boundary = impulse + 1
        let muted = toggledDuringTail
            ? [boundary..<(boundary + 240), (boundary + 400)..<host.count]
            : [boundary..<host.count]
        #expect(retry.hostMuteSampleRanges == muted.map {
            .init(startFrame: Int64($0.lowerBound), endFrame: Int64($0.upperBound))
        })

        // Simulate 128 samples of delay and a nonzero residual on every input zero.
        let helper = dir.appendingPathComponent("helper")
        try #"""
        #!/bin/sh
        /bin/dd if=/dev/zero bs=256 count=1 2>/dev/null
        /usr/bin/head -c "$(( ($5 - 128) * 2 ))" "$1" | /usr/bin/od -An -v -tu2 |
            LC_ALL=C /usr/bin/awk '{for (i=1; i<=NF; i++) {x=($i == 0 ? 290 : $i); printf "%c%c", x%256, int(x/256)}}'
        """#.write(to: helper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        let result = try EchoCanceller.process(host: retry.hostWAV, remote: retry.remoteWAV,
                                           destination: dir.appendingPathComponent("host_aec.wav"), mode: .on,
                                           hostMuteSampleRanges: retry.hostMuteSampleRanges, executableURL: helper)
        try #require(result.outcome == .applied)
        let processed = try Self.readPCM(result.audioURL)
        #expect(processed.count == host.count)
        #expect(processed[impulse] == host[impulse])
        for range in muted {
            #expect(processed[range].count(where: { $0 != 0 }) == 0)
        }
        if toggledDuringTail {
            #expect(processed[(boundary + 240)..<(boundary + 400)].allSatisfy { $0 == 290 })
        }
    }

    @Test(arguments: [false, true])
    func helperFailurePreservesExitStatusAndStderrInWarning(trailingNewline: Bool) throws {
        let dir = try recording()
        defer { cleanup(dir) }
        let host = dir.appendingPathComponent("host.wav")
        let remote = dir.appendingPathComponent("remote.wav")
        try Self.writePCM(Array(repeating: 500, count: 320), to: host)
        try Self.writePCM(Array(repeating: 900, count: 320), to: remote)
        let helper = dir.appendingPathComponent("fail")
        let stderr = trailingNewline ? "AEC fixture: invalid reference\\n" : "AEC fixture: invalid reference"
        try "#!/bin/sh\nprintf '\(stderr)' >&2\nexit 23\n"
            .write(to: helper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        let result = try EchoCanceller.process(host: host, remote: remote, destination: dir.appendingPathComponent("host_aec.wav"),
                                           mode: .on, executableURL: helper)
        #expect(result.outcome == .failed)
        #expect(result.audioURL == host)
        #expect(result.warnings.count == 1)
        let warning = try #require(result.warnings.first)
        #expect(warning.code == "aec_fallback")
        #expect(warning.message.contains("код 23"))
        #expect(warning.message.contains("AEC fixture: invalid reference"))
    }

    @Test(arguments: [false, true])
    func cancellingDuringHelperWaitReapsChildAndRemovesTemporaryPCM(closesStderr: Bool) throws {
        let dir = try recording()
        defer { cleanup(dir) }
        let host = dir.appendingPathComponent("host.wav")
        let remote = dir.appendingPathComponent("remote.wav")
        let destination = dir.appendingPathComponent("host_aec.wav")
        let helper = dir.appendingPathComponent("helper")
        let marker = dir.appendingPathComponent("pid")
        try Self.writePCM(Array(repeating: 500, count: 320), to: host)
        try Self.writePCM(Array(repeating: 900, count: 320), to: remote)
        try #"""
        #!/bin/sh
        trap '' TERM
        \#(closesStderr ? "exec 2>&-" : "")
        printf '%s\n' "$$" > "${0%/*}/pid"
        exec /bin/sleep 8
        """#.write(to: helper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)

        let start = ContinuousClock.now
        #expect(throws: CancellationError.self) {
            _ = try EchoCanceller.process(host: host, remote: remote, destination: destination,
                                          mode: .on, executableURL: helper, checkCancel: {
                if FileManager.default.fileExists(atPath: marker.path) { throw CancellationError() }
            })
        }
        let text = try String(contentsOf: marker, encoding: .utf8)
        let pid = try #require(pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)))
        try #require(pid > 0)
        let reaped = kill(pid, 0) == -1 && errno == ESRCH
        #expect(reaped)
        #expect(ContinuousClock.now - start < .seconds(5))
        let files = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        #expect(Set(files) == Set(["raw", "host.wav", "remote.wav", "helper", "pid"]))
    }

    @Test func routeDetectorChecksCancellationBetweenBlocks() throws {
        let dir = try recording()
        defer { cleanup(dir) }
        let host = dir.appendingPathComponent("host.wav")
        let remote = dir.appendingPathComponent("remote.wav")
        let fixture = EchoRouteDetectorTests.fixture()
        try Self.writePCM(fixture.host, to: host)
        try Self.writePCM(fixture.remote, to: remote)
        let checks = Mutex(0)
        #expect(throws: CancellationError.self) {
            _ = try EchoRouteDetector.intervals(host: host, remote: remote, checkCancel: {
                let count = checks.withLock { count in
                    count += 1
                    return count
                }
                if count == 3 { throw CancellationError() }
            })
        }
    }

    @Test func oneShotCancellationErrorEscapesWithoutFallback() throws {
        enum Stop: Error { case requested }
        let dir = try recording()
        defer { cleanup(dir) }
        let host = dir.appendingPathComponent("host.wav")
        let remote = dir.appendingPathComponent("remote.wav")
        let destination = dir.appendingPathComponent("host_aec.wav")
        try Self.writePCM(Array(repeating: 500, count: 320), to: host)
        try Self.writePCM(Array(repeating: 900, count: 320), to: remote)
        let stop = Mutex(true)
        #expect(throws: Stop.requested) {
            _ = try EchoCanceller.process(host: host, remote: remote, destination: destination, mode: .on, checkCancel: {
                if stop.withLock({ pending in
                    defer { pending = false }
                    return pending
                }) { throw Stop.requested }
            })
        }
        #expect(!FileManager.default.fileExists(atPath: destination.path))
    }

    @Test func retryDistinguishesValidEmptyFromMissingOrInvalidMuteMetadata() throws {
        let dir = try recording()
        defer { cleanup(dir) }
        let host = dir.appendingPathComponent("raw/test.host_record.wav")
        let remote = dir.appendingPathComponent("raw/test.remote_record.wav")
        let report = dir.appendingPathComponent("raw/test.capture-report.json")
        for url in [host, remote] { try Self.writePCM(Array(repeating: 0, count: 320), to: url) }
        #expect(try RecordingSourceResolver.resolve(recordingPath: dir.path).hostMuteSampleRanges == nil)
        for json in [
            "{", "{}", #"{"muteSampleRanges":null}"#,
            #"{"muteSampleRanges":[{"startFrame":"1","endFrame":2}]}"#,
            #"{"muteSampleRanges":[{"startFrame":310,"endFrame":321}]}"#,
            #"{"muteSampleRanges":[{"startFrame":10,"endFrame":21},{"startFrame":20,"endFrame":30}]}"#,
            #"{"muteSampleRanges":[{"startFrame":-1,"endFrame":16}]}"#,
            #"{"muteSampleRanges":[{"startFrame":16,"endFrame":16}]}"#
        ] {
            try Data(json.utf8).write(to: report)
            #expect(try RecordingSourceResolver.resolve(recordingPath: dir.path).hostMuteSampleRanges == nil)
        }
        try Data(#"{"muteSampleRanges":[]}"#.utf8).write(to: report)
        #expect(try RecordingSourceResolver.resolve(recordingPath: dir.path).hostMuteSampleRanges == [])
    }

    private func constantHelper(in dir: URL) throws -> URL {
        let url = dir.appendingPathComponent("helper")
        let script = #"""
        #!/bin/sh
        printf '%s\n' "$5" >> "${0%/*}/runs"
        LC_ALL=C /usr/bin/awk -v count="$5" 'BEGIN { for (i=0; i<count; i++) printf "%c%c", 34, 1 }'
        """#
        try Data(script.utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        return url
    }

    @Test func exactMuteRangesAndLegacyZeroRunsOnAlignedTimeline() throws {
        let dir = try recording()
        defer { cleanup(dir) }
        let host = dir.appendingPathComponent("host.wav")
        let remote = dir.appendingPathComponent("remote.wav")
        let helper = try constantHelper(in: dir)
        var dry = [Int16](repeating: 500, count: 32_320)
        let full = 160..<320
        let short = 370..<378
        let fallbackOnly = 31_990..<32_010
        let mute = [full, short].map { MuteSampleRange(startFrame: Int64($0.lowerBound), endFrame: Int64($0.upperBound)) }
        for range in [full, short, fallbackOnly] { dry.replaceSubrange(range, with: repeatElement(0, count: range.count)) }
        try Self.writePCM(dry, to: host)
        try Self.writePCM(Array(repeating: 900, count: dry.count), to: remote)
        for (i, ranges) in [mute, nil, [], [.init(startFrame: -1, endFrame: 3)]].enumerated() {
            let result = try EchoCanceller.process(host: host, remote: remote, destination: dir.appendingPathComponent("out\(i).wav"),
                                               mode: .on, hostMuteSampleRanges: ranges, executableURL: helper)
            try #require(result.outcome == .applied)
            var expected = [Int16](repeating: 290, count: dry.count)
            let zeros = i == 0 ? [full, short] : (i == 2 ? [] : [full, fallbackOnly])
            for range in zeros { expected.replaceSubrange(range, with: repeatElement(0, count: range.count)) }
            let actual = try Self.readPCM(result.audioURL)
            #expect(actual.count == expected.count)
            #expect(zip(actual, expected).count(where: { $0 != $1 }) == 0)
        }
        let original = try Self.readPCM(host)
        #expect(original.count == dry.count)
        #expect(zip(original, dry).count(where: { $0 != $1 }) == 0)
    }

    @Test func autoSkipsEmptyMaskAndRunsContinuousOnceFromPreroll() throws {
        let dir = try recording()
        defer { cleanup(dir) }
        let helper = try constantHelper(in: dir)
        let host = dir.appendingPathComponent("host.wav")
        let remote = dir.appendingPathComponent("remote.wav")
        let output = dir.appendingPathComponent("host_aec.wav")
        let log = dir.appendingPathComponent("runs")
        let fixture = EchoRouteDetectorTests.fixture()
        let prefix = [Int16](repeating: 0, count: 64_000)
        let dry = prefix + fixture.host
        try Self.writePCM(prefix + fixture.remote, to: remote)
        try Self.writePCM(Array(repeating: 500, count: dry.count), to: host)
        let bypass = try EchoCanceller.process(host: host, remote: remote, destination: output, mode: .auto, executableURL: helper)
        #expect(bypass.outcome == .bypassed)
        #expect(bypass.audioURL == host)
        #expect(bypass.warnings.isEmpty)
        #expect(bypass.skipReason == "Эхо не обнаружено")
        #expect(!FileManager.default.fileExists(atPath: log.path))

        try Self.writePCM(dry, to: host)
        let mask = try EchoRouteDetector.intervals(host: host, remote: remote).map { ($0.lowerBound * 160)..<($0.upperBound * 160) }
        let first = try #require(mask.first)
        try #require(first.lowerBound >= 32_000)
        let result = try EchoCanceller.process(host: host, remote: remote, destination: output, mode: .auto, executableURL: helper)
        try #require(result.outcome == .applied)
        let expectedHelperFrames = dry.count - (first.lowerBound - 32_000) + 128
        #expect(try String(contentsOf: log, encoding: .utf8) == "\(expectedHelperFrames)\n")
        let wet = try Self.readPCM(output)
        var outside = 0
        for range in mask {
            #expect(wet[outside..<range.lowerBound] == dry[outside..<range.lowerBound])
            #expect(wet[range.lowerBound] == dry[range.lowerBound])
            #expect(wet[range.lowerBound + 160] == 290)
            #expect(wet[range.upperBound - 1] == dry[range.upperBound - 1])
            outside = range.upperBound
        }
        #expect(wet.count == dry.count)
        #expect(zip(wet[outside...], dry[outside...]).count(where: { $0 != $1 }) == 0)
        let original = try Self.readPCM(host)
        #expect(original.count == dry.count)
        #expect(zip(original, dry).count(where: { $0 != $1 }) == 0)
    }

    @Test func silentRemoteBypassesAECWithoutStartingHelper() throws {
        let dir = try recording()
        defer { cleanup(dir) }
        let host = dir.appendingPathComponent("host.wav")
        let remote = dir.appendingPathComponent("remote.wav")
        let destination = dir.appendingPathComponent("host_aec.wav")
        let samples = (0..<320).map(Int16.init)
        try Self.writePCM(samples, to: host)
        try Self.writePCM(Array(repeating: 0, count: samples.count), to: remote)
        let result = try EchoCanceller.process(host: host, remote: remote, destination: destination,
                                           mode: .on, executableURL: dir.appendingPathComponent("absent"))
        #expect(result.outcome == .bypassed)
        #expect(result.audioURL == host)
        #expect(result.warnings.isEmpty)
        #expect(try Self.readPCM(result.audioURL) == samples)
        #expect(!FileManager.default.fileExists(atPath: destination.path))
    }

    @Test(arguments: [false, true])
    func echoStationReportsSkippedOrFailedWithoutInventingWarnings(invalidReference: Bool) throws {
        let dir = try recording()
        defer { cleanup(dir) }
        let host = dir.appendingPathComponent("raw/test.host_record.wav")
        let remote = dir.appendingPathComponent("raw/test.remote_record.wav")
        try Self.writePCM(Array(repeating: 500, count: 320), to: host)
        try Self.writePCM(Array(repeating: 0, count: invalidReference ? 160 : 320), to: remote)
        let sources = try RecordingSourceResolver.resolve(recordingPath: dir.path)
        let events = Mutex<[TranscriptionProgress]>([])
        let runner = PipelineRunner(modelRoot: dir, echoCancellationMode: .on)
        #expect(throws: CancellationError.self) {
            _ = try runner.run(sources: sources, checkCancel: {
                if events.withLock({ $0.contains { $0.stage == .echo && $0.state != nil && $0.state != .started } }) {
                    throw CancellationError()
                }
            }, onProgress: { event in
                if let decoded = TranscriptionProgress(line: Data(event.formatStdoutLine().utf8)) {
                    events.withLock { $0.append(decoded) }
                }
            })
        }
        let progress = events.withLock { $0 }
        let echo = try #require(progress.last { $0.stage == .echo })
        #expect(echo.state == (invalidReference ? .failed : .skipped))
        #expect(progress.filter { $0.stage == .warning }.count == (invalidReference ? 1 : 0))
        if !invalidReference {
            #expect(echo.skipReason == "Системный звук отсутствует")
            #expect(echo.warning == nil)
        }
    }

    @Test(.enabled(if: EchoCanceller.locateExecutable() != nil))
    func helperAlignmentPreservesPreMuteAndTailImpulses() throws {
        let dir = try recording()
        defer { cleanup(dir) }
        let host = dir.appendingPathComponent("host.wav")
        let remote = dir.appendingPathComponent("remote.wav")
        let destination = dir.appendingPathComponent("host_aec.wav")
        let helper = try #require(EchoCanceller.locateExecutable())
        var signal = [Int16](repeating: 1, count: 1600)
        signal[799] = 15_000
        signal[800..<960] = Array(repeating: 0, count: 160)[...]
        signal[1510] = 15_000
        try Self.writePCM(signal, to: host)
        var far = [Int16](repeating: 0, count: signal.count)
        far[0] = 1
        try Self.writePCM(far, to: remote)
        let result = try EchoCanceller.process(host: host, remote: remote, destination: destination,
                                           mode: .on, executableURL: helper)
        try #require(result.outcome == .applied)
        let samples = try Self.readPCM(result.audioURL)
        #expect(samples.count == signal.count)
        #expect(abs(Int(samples[799])) > 300)
        #expect(samples[800..<960].allSatisfy { $0 == 0 })
        #expect(abs(Int(samples[1510])) > 300)
    }
}
