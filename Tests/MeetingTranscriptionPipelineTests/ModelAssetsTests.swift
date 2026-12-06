import MeetingCompanionCore
import XCTest
import Foundation
import CryptoKit
import Synchronization
@testable import MeetingTranscriptionPipeline
import MeetingCompanionPlatform

private final class AssetProgressLog: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []
    func append(_ message: String) { lock.withLock { values.append(message) } }
    var messages: [String] { lock.withLock { values } }
}

final class ModelAssetsTests: XCTestCase {
    func testAvailableRecognitionPresets() {
        XCTAssertEqual(RecognitionPipeline.allCases, [.gigaamV3, .gigaamV3Parakeet, .multilingualV2RuEn, .multilingualV2RuEnEDIAR])
    }

    func testEDIARPresetSharesASRAndVoiceSnapshot() throws {
        let pipeline = try XCTUnwrap(RecognitionPipeline(rawValue: "gigaam-multilingual-v2-ru-en-ediar"))
        XCTAssertEqual(pipeline.recognitionModel, RecognitionPipeline.multilingualV2RuEn.recognitionModel)
        XCTAssertEqual(ModelAssets.requiredModels(for: pipeline), [
            ModelAssets.multilingualSpec, ModelAssets.nemotronSpec, ModelAssets.voiceSpec
        ])
        XCTAssertEqual(pipeline.title, "GigaAM Multilingual-v2 ru-en + WeSpeaker")
        XCTAssertEqual(pipeline.diarizationModel.rawValue, "ediar")
        XCTAssertEqual(pipeline.diarizationModel.title, "Nemotron + WeSpeaker")
        XCTAssertEqual(pipeline.modelTitles, ["Nemotron", "WeSpeaker", "GigaAM Multilingual-v2 ru-en"])
        XCTAssertNil(pipeline.diarizationModel.speakerLimit)
        XCTAssertFalse(pipeline.usesParakeet)
    }

    func testEmptyCacheRequiresOnlyEnabledModels() {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let profiles: [(RecognitionPipeline, Set<String>, Int)] = [
            (.gigaamV3, ["gigaam", "nemotron"], 8),
            (.gigaamV3Parakeet, ["gigaam", "nemotron", "parakeet"], 13),
            (.multilingualV2RuEn, ["gigaam-multilingual-v2-ru-en", "nemotron"], 7),
            (.multilingualV2RuEnEDIAR, ["gigaam-multilingual-v2-ru-en", "nemotron", "voice"], 8)
        ]
        for (pipeline, models, count) in profiles {
            let log = AssetProgressLog()
            let result = ModelAssets.checkAvailability(modelRoot: root, pipeline: pipeline, onProgress: { log.append($0) })
            XCTAssertFalse(result.ready)
            let names = Set(result.missingFiles.compactMap { $0.split(separator: "/").first.map(String.init) })
            XCTAssertEqual(names, models)
            XCTAssertEqual(result.missingFiles.count, count)
            XCTAssertEqual(log.messages.count, result.missingFiles.count)
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
        }
    }

    func testNestedModelPreparationRejectsInvalidPackageAndPreservesInstalledSnapshot() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let source = root.appendingPathComponent("source")
        let destination = root.appendingPathComponent("destination")
        let path = "package.mlmodelc/weights/weight.bin"
        let bytes = Data([1, 2, 3])
        let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let spec = ModelSpec(name: "model", repo: nil, revision: "", files: [.init(filename: path, sha256: hash)])
        let input = source.appendingPathComponent(spec.name).appendingPathComponent(path)
        let installed = destination.appendingPathComponent(spec.name).appendingPathComponent(path)
        let weights = input.deletingLastPathComponent()
        try fm.createDirectory(at: weights, withIntermediateDirectories: true)
        try bytes.write(to: input)
        func prepare(_ verify: (ModelSpec, URL) throws -> Void = { _, _ in }) throws {
            try ModelAssets.prepareModels(modelRoot: destination, sourceRoot: source, specs: [spec],
                                          allowDownload: false, verifyStaged: verify)
        }
        func check(_ root: URL) -> [String] {
            ModelAssets.checkAvailability(modelRoot: root, specs: [spec], verifyChecksums: true).missingFiles
        }
        try prepare { _, staging in
            XCTAssertEqual(try Data(contentsOf: staging.appendingPathComponent(path)), bytes)
            XCTAssertFalse(fm.fileExists(atPath: installed.path))
        }
        XCTAssertTrue(check(destination).isEmpty)

        let unsafe = ModelSpec(name: "model", repo: nil, revision: "", files: [.init(filename: "../weight.bin", sha256: hash)])
        XCTAssertFalse(ModelAssets.checkAvailability(modelRoot: source, specs: [unsafe], verifyChecksums: true).ready)
        XCTAssertThrowsError(try ModelAssets.prepareModels(modelRoot: destination, sourceRoot: source, specs: [unsafe],
                                                         allowDownload: false))

        let previous = Data([9])
        try previous.write(to: installed)
        XCTAssertTrue(check(destination).contains { $0.contains("corrupt checksum") })
        let extra = weights.appendingPathComponent("old.bin")
        try bytes.write(to: extra)
        XCTAssertTrue(check(source).contains { $0.contains("unexpected package entry") })
        XCTAssertThrowsError(try prepare())
        try fm.removeItem(at: extra)

        let outside = root.appendingPathComponent("outside")
        try fm.moveItem(at: input, to: outside)
        try fm.createSymbolicLink(at: input, withDestinationURL: outside)
        XCTAssertTrue(check(source).contains { $0.contains("unsafe model file") })
        XCTAssertThrowsError(try prepare())
        try fm.removeItem(at: input)
        let movedWeights = root.appendingPathComponent("other-weights")
        try fm.moveItem(at: weights, to: movedWeights)
        try fm.moveItem(at: outside, to: movedWeights.appendingPathComponent(input.lastPathComponent))
        try fm.createSymbolicLink(at: weights, withDestinationURL: movedWeights)
        XCTAssertTrue(check(source).contains { $0.contains("unsafe model file") })
        let flat = source.appendingPathComponent(path)
        try fm.createDirectory(at: flat.deletingLastPathComponent(), withIntermediateDirectories: true)
        try bytes.write(to: flat)
        XCTAssertThrowsError(try prepare()) { error in
            XCTAssertTrue(error.localizedDescription.contains(input.path))
        }
        try fm.removeItem(at: weights)
        try fm.moveItem(at: movedWeights, to: weights)

        XCTAssertThrowsError(try prepare { _, _ in throw CocoaError(.coderReadCorrupt) })
        let cancellation = Mutex(false)
        XCTAssertThrowsError(try ModelAssets.prepareModels(
            modelRoot: destination, sourceRoot: source, specs: [spec], allowDownload: false,
            isCancelled: { cancellation.withLock { $0 } },
            verifyStaged: { _, _ in cancellation.withLock { $0 = true } }
        ))
        XCTAssertEqual(try Data(contentsOf: installed), previous)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: destination.path), [spec.name])

        try fm.removeItem(at: flat)
        try fm.createSymbolicLink(at: flat, withDestinationURL: input)
        try prepare()
        XCTAssertTrue(check(destination).isEmpty)
    }

    func testCheckReportsFileBeforeReadingAndStillRejectsCorruptChecksum() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let directory = root.appendingPathComponent("gigaam")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = directory.appendingPathComponent("manifest.json")
        let log = AssetProgressLog()
        let result = ModelAssets.checkAvailability(modelRoot: root, pipeline: .gigaamV3, onProgress: { message in
            log.append(message)
            if message.hasPrefix("Проверка файла 1/") { try? Data("corrupt synthetic content".utf8).write(to: file) }
        })
        XCTAssertEqual(log.messages.count, 8)
        XCTAssertTrue(log.messages.first?.contains("gigaam/manifest.json (SHA-256)") == true)
        XCTAssertTrue(log.messages.last?.hasPrefix("Проверка файла 8/8:") == true)
        XCTAssertFalse(result.ready)
        XCTAssertTrue(result.missingFiles.contains("gigaam/manifest.json (corrupt checksum)"))
    }

    func testSourcePreparationSkipsUnreadableNestedCandidate() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let source = root.appendingPathComponent("source")
        let nested = source.appendingPathComponent("model/weights.bin")
        let flat = source.appendingPathComponent("weights.bin")
        let destination = root.appendingPathComponent("destination")
        defer { try? fm.removeItem(at: root) }
        let bytes = Data([1, 2, 3])
        try fm.createDirectory(at: nested.deletingLastPathComponent(), withIntermediateDirectories: true)
        try bytes.write(to: nested)
        try bytes.write(to: flat)
        try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: nested.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: nested.path) }
        guard !fm.isReadableFile(atPath: nested.path) else { throw XCTSkip("The test process can read mode 000 files") }
        let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let spec = ModelSpec(name: "model", repo: nil, revision: "", files: [.init(filename: flat.lastPathComponent, sha256: hash)])
        try ModelAssets.prepareModels(modelRoot: destination, sourceRoot: source, specs: [spec], allowDownload: false)
        XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent("model/weights.bin")), bytes)
    }

    func testDanglingNestedAssetIsUnsafe() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let file = "network.mlmodelc/weights/weight.bin"
        let link = root.appendingPathComponent("model/" + file)
        try fm.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: link, withDestinationURL: root.appendingPathComponent("missing"))
        let spec = ModelSpec(name: "model", repo: nil, revision: "", files: [.init(filename: file, sha256: "")])
        let result = ModelAssets.checkAvailability(modelRoot: root, specs: [spec], verifyChecksums: true)
        XCTAssertEqual(result.missingFiles, ["model/\(file) (unsafe model file)"])
    }

    func testCancelledAssetScanStopsBeforeTheSecondFile() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let log = AssetProgressLog()
        let cancelled = Mutex(false)
        let result = ModelAssets.checkAvailability(
            modelRoot: root, pipeline: .multilingualV2RuEnEDIAR,
            isCancelled: { cancelled.withLock { $0 } },
            onProgress: { message in
                log.append(message)
                cancelled.withLock { $0 = true }
            }
        )
        XCTAssertFalse(result.ready)
        XCTAssertEqual(log.messages.count, 1)
    }

    func testPreparationReportsInitialIntegrityCheckBeforePreparingFiles() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let log = AssetProgressLog()
        XCTAssertThrowsError(try ModelAssets.prepare(modelRoot: root, pipeline: .gigaamV3,
            allowDownload: false, onProgress: { log.append($0) }))
        XCTAssertTrue(log.messages.first?.hasPrefix("Проверка файла 1/8:") == true,
            "Initial checksum scan must be visible before preparation: \(log.messages)")
    }

    func testPreparationIgnoresUnrelatedFiles() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        for spec in [ModelAssets.gigaamSpec, ModelAssets.nemotronSpec] {
            let directory = root.appendingPathComponent(spec.name)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            for file in spec.files { try Data([1]).write(to: directory.appendingPathComponent(file.filename)) }
        }
        XCTAssertTrue(ModelAssets.checkAvailability(modelRoot: root, pipeline: .gigaamV3, verifyChecksums: false).ready)
        let unrelated = root.appendingPathComponent("unrelated")
        try FileManager.default.createDirectory(at: unrelated, withIntermediateDirectories: true)
        let marker = unrelated.appendingPathComponent("model.safetensors")
        try Data([42]).write(to: marker)
        let log = AssetProgressLog()
        XCTAssertThrowsError(try ModelAssets.prepare(modelRoot: root, pipeline: .gigaamV3, allowDownload: false, onProgress: { log.append($0) }))
        XCTAssertFalse(log.messages.contains { $0.contains("unrelated/") })
        XCTAssertEqual(try Data(contentsOf: marker), Data([42]))
    }

    func testModelSpecsPinnedIntegrity() {
        let specs = [
            ModelAssets.gigaamSpec,
            ModelAssets.nemotronSpec,
            ModelAssets.parakeetSpec,
            ModelAssets.voiceSpec
        ]

        for spec in specs {
            XCTAssertFalse(spec.name.isEmpty, "Model name should not be empty")
            XCTAssertFalse(spec.repo?.isEmpty ?? true, "Repo should not be empty")
            XCTAssertEqual(spec.revision.count, 40, "Revision should be a 40-char commit SHA: \(spec.revision)")
            XCTAssertFalse(spec.files.isEmpty, "Spec files should not be empty for \(spec.name)")

            for file in spec.files {
                XCTAssertFalse(file.filename.isEmpty)
                XCTAssertEqual(file.sha256.count, 64, "SHA256 should be 64 hex chars for \(file.filename)")
                let isHex = file.sha256.allSatisfy { $0.isHexDigit }
                XCTAssertTrue(isHex, "SHA256 should be valid lowercase hex: \(file.sha256)")
            }
        }
    }

    func testComputeSHA256Streaming() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("sha-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let testFile = tempDir.appendingPathComponent("test.bin")
        let testData = Data("Hello, Meeting Companion native transcription!".utf8)
        try testData.write(to: testFile)

        let expectedSHA = SHA256.hash(data: testData).map { String(format: "%02x", $0) }.joined()
        let actualSHA = try ModelAssets.computeSHA256(at: testFile)

        XCTAssertEqual(actualSHA, expectedSHA)
    }

    func testCheckAvailabilityMissingAndEmpty() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("avail-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // Completely empty directory
        let (emptyReady, emptyMissing) = ModelAssets.checkAvailability(modelRoot: tempDir, pipeline: .gigaamV3)
        XCTAssertFalse(emptyReady)
        XCTAssertFalse(emptyMissing.isEmpty)

        // Create empty file for gigaam manifest
        let gigaDir = tempDir.appendingPathComponent("gigaam")
        try FileManager.default.createDirectory(at: gigaDir, withIntermediateDirectories: true)
        let emptyManifest = gigaDir.appendingPathComponent("manifest.json")
        try Data().write(to: emptyManifest)

        let (_, partialMissing) = ModelAssets.checkAvailability(modelRoot: tempDir, pipeline: .gigaamV3)
        XCTAssertTrue(partialMissing.contains("gigaam/manifest.json (empty)"))
    }

    func testCheckAvailabilityDetectsCorruption() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("corrupt-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let gigaDir = tempDir.appendingPathComponent("gigaam")
        try FileManager.default.createDirectory(at: gigaDir, withIntermediateDirectories: true)
        let corruptManifest = gigaDir.appendingPathComponent("manifest.json")
        try Data("corrupted content".utf8).write(to: corruptManifest)

        let (_, missing) = ModelAssets.checkAvailability(modelRoot: tempDir, pipeline: .gigaamV3, verifyChecksums: true)
        XCTAssertTrue(missing.contains("gigaam/manifest.json (corrupt checksum)"))
    }

    func testPreparePathContainment() {
        let invalidRoot = URL(fileURLWithPath: "/tmp/foo/../bar")
        XCTAssertThrowsError(
            try ModelAssets.prepare(modelRoot: invalidRoot, sourceRoot: nil, pipeline: .gigaamV3, allowDownload: false)
        ) { error in
            let ns = error as NSError
            XCTAssertEqual(ns.domain, "ModelAssets")
            XCTAssertEqual(ns.code, 3)
        }
    }

    func testPrepareFromSourceWithMockFiles() throws {
        let tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent("prep-test-\(UUID().uuidString)")
        let sourceRoot = tempRoot.appendingPathComponent("source")
        let destRoot = tempRoot.appendingPathComponent("destination")
        try FileManager.default.createDirectory(at: sourceRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        // If files are missing from source and download is disabled, it throws error 1
        XCTAssertThrowsError(
            try ModelAssets.prepare(modelRoot: destRoot, sourceRoot: sourceRoot, pipeline: .gigaamV3, allowDownload: false)
        ) { error in
            let ns = error as NSError
            XCTAssertEqual(ns.domain, "ModelAssets")
            XCTAssertEqual(ns.code, 1)
        }
    }

    func testCancellationInPrepare() throws {
        let tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent("cancel-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        XCTAssertThrowsError(
            try ModelAssets.prepare(
                modelRoot: tempRoot,
                sourceRoot: nil,
                pipeline: .gigaamV3,
                allowDownload: false,
                isCancelled: { true }
            )
        ) { error in
            let desc = error.localizedDescription.lowercased()
            XCTAssertTrue(desc.contains("отменено") || desc.contains("cancel"), "Error description should reflect cancellation: \(error)")
        }
    }

    func testSymlinkTraversalRejected() throws {
        let tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent("symlink-test-\(UUID().uuidString)")
        let outsideDir = FileManager.default.temporaryDirectory.appendingPathComponent("outside-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: tempRoot)
            try? FileManager.default.removeItem(at: outsideDir)
        }

        // Create a symlink at destRoot/gigaam pointing outside
        let gigaamSymlink = tempRoot.appendingPathComponent("gigaam")
        try FileManager.default.createSymbolicLink(at: gigaamSymlink, withDestinationURL: outsideDir)

        XCTAssertThrowsError(
            try ModelAssets.prepare(
                modelRoot: tempRoot,
                sourceRoot: nil,
                pipeline: .gigaamV3,
                allowDownload: false
            )
        ) { error in
            let ns = error as NSError
            XCTAssertEqual(ns.domain, "ModelAssets")
            XCTAssertEqual(ns.code, 3)
            XCTAssertTrue(ns.localizedDescription.contains("символической ссылкой"), "Should reject symlink directory: \(ns.localizedDescription)")
        }
    }

    func testAvailabilityRejectsModelDirectoryAndFileSymlinks() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let cache = base.appendingPathComponent("cache")
        let outside = base.appendingPathComponent("outside")
        let spec = ModelAssets.multilingualSpec
        let linkedModel = cache.appendingPathComponent(spec.name)
        let nemotron = cache.appendingPathComponent(ModelAssets.nemotronSpec.name)
        try fm.createDirectory(at: nemotron, withIntermediateDirectories: true)
        try fm.createDirectory(at: outside, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }
        for file in spec.files { try Data([1]).write(to: outside.appendingPathComponent(file.filename)) }
        for file in ModelAssets.nemotronSpec.files { try Data([1]).write(to: nemotron.appendingPathComponent(file.filename)) }
        try fm.createSymbolicLink(at: linkedModel, withDestinationURL: outside)
        let linkedDirectory = ModelAssets.checkAvailability(modelRoot: cache, pipeline: .multilingualV2RuEn, verifyChecksums: false)
        XCTAssertEqual(linkedDirectory.missingFiles.count, spec.files.count)
        XCTAssertTrue(linkedDirectory.missingFiles.allSatisfy { $0.contains("unsafe model directory") })

        try fm.removeItem(at: linkedModel)
        try fm.copyItem(at: outside, to: linkedModel)
        let name = try XCTUnwrap(spec.files.first?.filename)
        let linkedFile = linkedModel.appendingPathComponent(name)
        try fm.removeItem(at: linkedFile)
        try fm.createSymbolicLink(at: linkedFile, withDestinationURL: outside.appendingPathComponent(name))
        let linkedAsset = ModelAssets.checkAvailability(modelRoot: cache, pipeline: .multilingualV2RuEn, verifyChecksums: false)
        XCTAssertEqual(linkedAsset.missingFiles, ["\(spec.name)/\(name) (unsafe model file)"])
    }

    func testOldSnapshotPreservedOnFailure() throws {
        let tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent("preserve-test-\(UUID().uuidString)")
        let destRoot = tempRoot.appendingPathComponent("destination")
        let sourceRoot = tempRoot.appendingPathComponent("source")
        try FileManager.default.createDirectory(at: destRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sourceRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        // Setup existing model folder in destRoot with custom preserved file
        let existingGigaDir = destRoot.appendingPathComponent("gigaam")
        try FileManager.default.createDirectory(at: existingGigaDir, withIntermediateDirectories: true)
        let preservedMarker = existingGigaDir.appendingPathComponent("marker.txt")
        let originalContent = "original-working-model-data"
        try Data(originalContent.utf8).write(to: preservedMarker)

        // Attempt prepare from an incomplete source with downloads disabled (will fail)
        XCTAssertThrowsError(
            try ModelAssets.prepare(
                modelRoot: destRoot,
                sourceRoot: sourceRoot,
                pipeline: .gigaamV3,
                allowDownload: false
            )
        )

        // Verify the existing gigaam directory and its marker are preserved intact
        XCTAssertTrue(FileManager.default.fileExists(atPath: preservedMarker.path), "Existing directory must remain intact upon failure")
        let readContent = try String(contentsOf: preservedMarker, encoding: .utf8)
        XCTAssertEqual(readContent, originalContent, "Existing model contents must not be overwritten or corrupted on failure")
    }

    func testSubprocessRunnerBoundedTermination() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["60"]

        let runner = SubprocessRunner(process: process)
        try process.run()
        XCTAssertTrue(process.isRunning)

        let startTime = Date()
        runner.terminate(timeoutSeconds: 0.2)

        // Wait for process to exit
        process.waitUntilExit()
        let elapsed = Date().timeIntervalSince(startTime)

        XCTAssertFalse(process.isRunning)
        XCTAssertLessThan(elapsed, 3.0, "Subprocess termination must complete within bounded timeout")
    }
}
