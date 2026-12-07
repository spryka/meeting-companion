import Foundation
import Darwin
import MeetingCompanionCore

public struct EchoCancelResult: Sendable {
    public let audioURL: URL
    public let outcome: TranscriptDocument.AECOutcome
    public let warnings: [TranscriptDocument.Warning]
    public let skipReason: String?

    public init(audioURL: URL, outcome: TranscriptDocument.AECOutcome, warnings: [TranscriptDocument.Warning],
                skipReason: String? = nil) {
        self.audioURL = audioURL
        self.outcome = outcome
        self.warnings = warnings
        self.skipReason = skipReason
    }
}

public struct EchoCanceller: Sendable {
    public init() {}

    /// Locates the bundled or built meeting-aec executable.
    public static func locateExecutable() -> URL? {
        if let env = ProcessInfo.processInfo.environment["MEETING_AEC_PATH"], !env.isEmpty {
            let url = URL(fileURLWithPath: env)
            if FileManager.default.isExecutableFile(atPath: url.path) { return url }
        }

        let appURL = Bundle.main.bundleURL
        let candidates = [
            Bundle.main.resourceURL?.appendingPathComponent("transcription/aec/meeting-aec"),
            Bundle.main.resourceURL?.appendingPathComponent("aec/meeting-aec"),
            appURL.appendingPathComponent("Contents/Resources/transcription/aec/meeting-aec"),
            appURL.appendingPathComponent("Contents/Resources/aec/meeting-aec"),
            URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().appendingPathComponent("meeting-aec"),
            URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().appendingPathComponent("aec/meeting-aec"),
            URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(".build/aec/meeting-aec")
        ]

        for candidate in candidates {
            if let candidate, FileManager.default.isExecutableFile(atPath: candidate.path) {
                return candidate
            }
        }
        return nil
    }

    /// Finds the byte offset of the data chunk in a standard RIFF/WAVE file.
    public static func findWavDataOffset(url: URL) -> Int? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }

        guard let magic = try? handle.read(upToCount: 12), magic.count == 12,
              String(decoding: magic[0..<4], as: UTF8.self) == "RIFF",
              String(decoding: magic[8..<12], as: UTF8.self) == "WAVE" else {
            return nil
        }

        while let header = try? handle.read(upToCount: 8), header.count == 8 {
            let chunkID = String(decoding: header[0..<4], as: UTF8.self)
            let chunkSize = header[4..<8].withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self)) }
            if chunkID == "data" {
                let offset = (try? handle.offset()) ?? 0
                return Int(offset)
            }
            let paddedSize = (UInt64(chunkSize) + 1) & ~1
            guard let current = try? handle.offset() else { return nil }
            try? handle.seek(toOffset: current + paddedSize)
        }
        return nil
    }

    /// Processes a single continuous suffix, then aligns and applies its output on the host timeline.
    public static func process(
        host: URL,
        remote: URL,
        destination: URL,
        mode: EchoCancellationMode,
        hostMuteSampleRanges: [MuteSampleRange]? = nil,
        executableURL: URL? = nil,
        checkCancel: @escaping @Sendable () throws -> Void = {},
        onProgress: (@Sendable (Int, Int) -> Void)? = nil
    ) throws -> EchoCancelResult {
        guard mode != .off else { return .init(audioURL: host, outcome: .disabled, warnings: []) }
        let checkCancellation: @Sendable () throws -> Void = {
            do { try checkCancel() }
            catch { throw Interrupted(cause: error) }
        }
        do {
            try checkCancellation()
            let hostReader = try PCMReader(host, block: chunkFrames)
            let remoteReader = try PCMReader(remote, block: chunkFrames)
            let frames = hostReader.count
            guard frames == remoteReader.count else {
                throw PipelineAudioError("не совпадают длительности дорожек (host=\(frames), remote=\(remoteReader.count))")
            }
            guard destination.resolvingSymlinksInPath() != host.resolvingSymlinksInPath(),
                  destination.resolvingSymlinksInPath() != remote.resolvingSymlinksInPath() else {
                throw PipelineAudioError("выходная дорожка совпадает с исходной")
            }
            var remoteActive = false
            while true {
                try checkCancellation()
                guard let samples = try remoteReader.next() else { break }
                if samples.contains(where: { $0 != 0 }) {
                    remoteActive = true
                    break
                }
            }
            guard remoteActive else {
                return .init(audioURL: host, outcome: .bypassed, warnings: [],
                             skipReason: "Системный звук пуст — эхоподавление пропущено.")
            }

            let mask: [Range<Int>]
            if mode == .auto {
                mask = try EchoRouteDetector.intervals(host: host, remote: remote, checkCancel: checkCancellation).map {
                    ($0.lowerBound * 160)..<min(frames, $0.upperBound * 160)
                }
                guard !mask.isEmpty else {
                    return .init(audioURL: host, outcome: .bypassed, warnings: [],
                                 skipReason: "Эхо на дорожке микрофона не обнаружено.")
                }
            } else {
                mask = [0..<frames]
            }
            guard let executable = executableURL ?? locateExecutable() else {
                throw PipelineAudioError("исполняемый файл meeting-aec не найден")
            }
            guard let hostOffset = findWavDataOffset(url: host), let remoteOffset = findWavDataOffset(url: remote) else {
                throw PipelineAudioError("не удалось определить смещение PCM в WAV")
            }

            let start = max(0, mask[0].lowerBound - 32_000)
            let work = destination.deletingLastPathComponent().appendingPathComponent(".aec-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: work) }

            let hostInput = work.appendingPathComponent("host.pcm")
            let remoteInput = work.appendingPathComponent("remote.pcm")
            let wet = work.appendingPathComponent("wet.pcm")
            let result = work.appendingPathComponent("host_aec.wav")
            let hostHandle = try FileHandle(forReadingFrom: host)
            let remoteHandle = try FileHandle(forReadingFrom: remote)
            defer { try? hostHandle.close(); try? remoteHandle.close() }

            try copyWithFlush(hostHandle, from: hostOffset + start * 2, count: frames - start, fill: 1,
                              to: hostInput, checkCancel: checkCancellation)
            try copyWithFlush(remoteHandle, from: remoteOffset + start * 2, count: frames - start, fill: 0,
                              to: remoteInput, checkCancel: checkCancellation)
            try runHelper(executable, host: hostInput, remote: remoteInput, output: wet, frames: frames - start,
                          checkCancel: checkCancellation,
                          onProgress: { done, _ in onProgress?(min(frames, start + done), frames) })

            try writeAligned(host: hostHandle, hostOffset: hostOffset, wet: wet, destination: result,
                             frames: frames, start: start, mask: mask, crossfade: mode == .auto,
                             mute: MuteSampleRange.validated(hostMuteSampleRanges, hostFrames: Int64(frames)),
                             checkCancel: checkCancellation)
            try checkCancellation()
            if FileManager.default.fileExists(atPath: destination.path) {
                _ = try FileManager.default.replaceItemAt(destination, withItemAt: result)
            } else {
                try FileManager.default.moveItem(at: result, to: destination)
            }
            return .init(audioURL: destination, outcome: .applied, warnings: [])
        } catch let interruption as Interrupted {
            throw interruption.cause
        } catch {
            // Cancellation also wins if it arrives during a failing I/O operation.
            try checkCancel()
            return .init(audioURL: host, outcome: .failed, warnings: [
                .init(code: "aec_fallback", sourceID: .host,
                      message: "AEC3: \(error.localizedDescription); откат к исходному микрофону")
            ])
        }
    }

    private struct Interrupted: Error { let cause: any Error }

    private static let delay = 128
    private static let chunkFrames = 32_000

    private static func read(_ file: FileHandle, frames: Int) throws -> Data {
        guard let bytes = try file.read(upToCount: frames * 2), bytes.count == frames * 2 else {
            throw PipelineAudioError("неполная дорожка PCM")
        }
        return bytes
    }

    private static func createOutput(_ url: URL) throws -> FileHandle {
        try Data().write(to: url)
        return try FileHandle(forWritingTo: url)
    }

    private static func copyWithFlush(_ file: FileHandle, from offset: Int, count: Int, fill: Int16, to url: URL,
                                      checkCancel: () throws -> Void) throws {
        let output = try createOutput(url)
        defer { try? output.close() }
        try file.seek(toOffset: UInt64(offset))
        for start in stride(from: 0, to: count, by: chunkFrames) {
            try checkCancel()
            try output.write(contentsOf: read(file, frames: min(chunkFrames, count - start)))
        }
        let padding = [Int16](repeating: fill, count: delay)
        try output.write(contentsOf: padding.withUnsafeBytes { Data($0) })
    }

    private static func runHelper(_ executable: URL, host: URL, remote: URL, output: URL, frames: Int,
                                  checkCancel: () throws -> Void,
                                  onProgress: (Int, Int) -> Void) throws {
        let file = try createOutput(output)
        defer { try? file.close() }
        let process = Process()
        let pipe = Pipe()
        process.executableURL = executable
        process.arguments = [host.path, remote.path, "0", "0", String(frames + delay)]
        process.standardOutput = file
        process.standardError = pipe
        try checkCancel()
        try process.run()
        defer {
            if process.isRunning {
                process.terminate()
                let deadline = ContinuousClock.now + .milliseconds(250)
                while process.isRunning, ContinuousClock.now < deadline {
                    Thread.sleep(forTimeInterval: 0.02)
                }
                if process.isRunning { Darwin.kill(process.processIdentifier, SIGKILL) }
            }
            process.waitUntilExit()
        }

        // A quiet or closed stderr must not block worker cancellation.
        let errorFD = pipe.fileHandleForReading.fileDescriptor
        var descriptor = pollfd(fd: errorFD, events: Int16(POLLIN), revents: 0)
        var buffer = [UInt8](repeating: 0, count: 4096)
        var stderrOpen = true
        var pending = Data()
        var tail = ""
        while stderrOpen || process.isRunning {
            try checkCancel()
            guard stderrOpen else {
                Thread.sleep(forTimeInterval: 0.025)
                continue
            }
            let ready = poll(&descriptor, 1, 25)
            if ready == 0 {
                if !process.isRunning { break }
                continue
            }
            if ready < 0 {
                if errno == EINTR { continue }
                throw PipelineAudioError("не удалось дождаться stderr meeting-aec (errno \(errno))")
            }
            let count = buffer.withUnsafeMutableBytes { Darwin.read(errorFD, $0.baseAddress, $0.count) }
            if count == 0 {
                stderrOpen = false
                continue
            }
            if count < 0 {
                if errno == EINTR { continue }
                throw PipelineAudioError("не удалось прочитать stderr meeting-aec (errno \(errno))")
            }
            pending.append(contentsOf: buffer.prefix(count))
            while let newline = pending.firstIndex(of: 10) {
                let line = String(decoding: pending[..<newline], as: UTF8.self)
                pending = Data(pending.dropFirst(pending.distance(from: pending.startIndex, to: newline) + 1))
                let parts = line.split(separator: " ")
                if parts.count == 3, parts[0] == "AEC_PROGRESS", let done = Int(parts[1]), done >= 0 {
                    onProgress(min(done, frames), frames)
                } else {
                    tail = String((tail + line + "\n").suffix(2000))
                }
            }
            if pending.count > 4096 { pending = Data(pending.suffix(4096)) }
        }
        process.waitUntilExit()
        try checkCancel()
        guard process.terminationStatus == 0 else {
            tail = String((tail + String(decoding: pending, as: UTF8.self)).suffix(2000))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            throw PipelineAudioError("сбой процесса meeting-aec (код \(process.terminationStatus)): \(tail)")
        }
        guard try file.offset() == UInt64((frames + delay) * 2) else {
            throw PipelineAudioError("неверное число обработанных отсчётов")
        }
    }

    private static func writeAligned(host: FileHandle, hostOffset: Int, wet: URL, destination: URL,
                                     frames: Int, start: Int, mask: [Range<Int>], crossfade: Bool,
                                     mute: [MuteSampleRange]?, checkCancel: () throws -> Void) throws {
        guard frames <= (Int(UInt32.max) - 36) / 2 else { throw PipelineAudioError("дорожка слишком длинная для WAV") }
        let output = try createOutput(destination)
        let processed = try FileHandle(forReadingFrom: wet)
        defer { try? output.close(); try? processed.close() }
        try processed.seek(toOffset: UInt64(delay * 2))
        try output.write(contentsOf: wavHeader(frames: frames))

        var previousZeros = 0
        var maskIndex = 0
        var muteIndex = 0
        for offset in stride(from: 0, to: frames, by: chunkFrames) {
            try checkCancel()
            let count = min(chunkFrames, frames - offset)
            let lookahead = mute == nil ? min(15, frames - offset - count) : 0
            try host.seek(toOffset: UInt64(hostOffset + offset * 2))
            let dry = samples(try read(host, frames: count + lookahead))
            var result = Array(dry.prefix(count))
            let wetStart = max(start, offset)
            let wetCount = max(0, offset + count - wetStart)
            if wetCount > 0 {
                let chunk = samples(try read(processed, frames: wetCount))
                while maskIndex < mask.count, mask[maskIndex].lowerBound < offset + count {
                    let range = mask[maskIndex]
                    let lower = max(range.lowerBound, wetStart)
                    let upper = min(range.upperBound, offset + count)
                    let fade = crossfade ? min(160, range.count / 2) : 0
                    for frame in lower..<max(lower, upper) {
                        if let mute {
                            while muteIndex < mute.count, mute[muteIndex].endFrame <= Int64(frame) { muteIndex += 1 }
                            if muteIndex < mute.count, mute[muteIndex].startFrame <= Int64(frame) {
                                result[frame - offset] = 0
                                continue
                            }
                        }
                        let distance = min(frame - range.lowerBound, range.upperBound - frame - 1)
                        if distance < fade {
                            let weight = fade == 1 ? 0 : 0.5 - 0.5 * cos(.pi * Double(distance) / Double(fade - 1))
                            let value = Double(chunk[frame - wetStart]) * weight + Double(dry[frame - offset]) * (1 - weight)
                            result[frame - offset] = Int16(value.rounded(.toNearestOrEven))
                        } else {
                            result[frame - offset] = chunk[frame - wetStart]
                        }
                    }
                    if range.upperBound > offset + count { break }
                    maskIndex += 1
                }
            }
            if mute == nil {
                var i = 0
                while i < count {
                    if dry[i] != 0 { previousZeros = 0; i += 1; continue }
                    let from = i
                    while i < dry.count, dry[i] == 0 { i += 1 }
                    if previousZeros + i - from >= 16 {
                        for j in from..<min(i, count) { result[j] = 0 }
                    }
                    previousZeros = min(16, previousZeros + min(i, count) - from)
                }
            }
            try output.write(contentsOf: result.withUnsafeBytes { Data($0) })
        }
    }

    private static func samples(_ data: Data) -> [Int16] {
        data.withUnsafeBytes { bytes in
            stride(from: 0, to: bytes.count, by: 2).map { bytes.loadUnaligned(fromByteOffset: $0, as: Int16.self) }
        }
    }

    private static func wavHeader(frames: Int) -> Data {
        var header = Data("RIFF".utf8)
        func append<T: FixedWidthInteger>(_ x: T) { withUnsafeBytes(of: x.littleEndian) { header.append(contentsOf: $0) } }
        append(UInt32(36 + frames * 2))
        header.append(contentsOf: "WAVEfmt ".utf8)
        append(UInt32(16))
        append(UInt16(1))
        append(UInt16(1))
        append(UInt32(16_000))
        append(UInt32(32_000))
        append(UInt16(2))
        append(UInt16(16))
        header.append(contentsOf: "data".utf8)
        append(UInt32(frames * 2))
        return header
    }
}
