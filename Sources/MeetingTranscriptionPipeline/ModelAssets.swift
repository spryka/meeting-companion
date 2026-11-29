import Foundation
import CryptoKit
import Darwin
import MeetingCompanionCore

public struct ModelFileSpec: Sendable, Equatable {
    public let filename: String
    public let sha256: String

    public init(filename: String, sha256: String) {
        self.filename = filename
        self.sha256 = sha256
    }
}

public struct ModelSpec: Sendable, Equatable {
    public let name: String
    public let repo: String?
    public let revision: String
    public let files: [ModelFileSpec]

    public init(name: String, repo: String?, revision: String, files: [ModelFileSpec]) {
        self.name = name
        self.repo = repo
        self.revision = revision
        self.files = files
    }
}

private final class DownloadResultBox: @unchecked Sendable {
    var result: Result<URL, Error>?
}

public enum ModelAssets {
    public static let voiceSpec = ModelSpec(
        name: "voice",
        repo: "aufklarer/WeSpeaker-ResNet34-LM-MLX",
        revision: "26499ce11ad1b48ac96aacc8d6fa433f941bdc96",
        files: [.init(filename: "model.safetensors", sha256: VoiceEmbeddingProtocol.weightsSHA256)]
    )

    /// Pinned specification for GigaAM v3 MLX (exact SHA-256 for all required assets)
    public static let gigaamSpec = ModelSpec(
        name: "gigaam",
        repo: "kruatech/gigaam-v3-mlx",
        revision: "2478743c1c449a468ee163bc3030170d1a2e81fb",
        files: [
            ModelFileSpec(filename: "manifest.json", sha256: "993c538b6dceffb7b018c633a7cc8e4034e7ca975b5c27ecc8ecd679fa574d16"),
            ModelFileSpec(filename: "weights.fp16.safetensors", sha256: "2ff6d955a61003e0d3cb2155be36c14aa3df69c879713f30880ddd07d71fde21"),
            ModelFileSpec(filename: "tokenizer.model", sha256: "828c12c991019eef952a960661f25a92d6ad279591e2ea466b4aeddf1d20a18a"),
            ModelFileSpec(filename: "tokenizer_vocab.json", sha256: "84e15355333a8eb460b2f899947e9976b8c036f4dd086002e43b987ddf4cc606"),
            ModelFileSpec(filename: "hann_window.f32.bin", sha256: "834a6744851a775dbb1831e9e17f0f702599b4d52c1d97d7638b3f170824419f"),
            ModelFileSpec(filename: "mel_filterbank_mel_freq.f32.bin", sha256: "e9425a25940359fb85efeaf6651f81679971a1c46bec1af3aba943ec8a5fd793")
        ]
    )

    /// Pinned specification for Nemotron-3 Diarization MLX
    public static let nemotronSpec = ModelSpec(
        name: "nemotron",
        repo: "mlx-community/Nemotron-3-Diarization",
        revision: "59ed2dbfc1346dcea9d423c71306a3a2499c568f",
        files: [
            ModelFileSpec(filename: "config.json", sha256: "f215091252bc54f8dcc7d682962a659e03a6bcb26d1c86e4728b8c6730130eb4"),
            ModelFileSpec(filename: "model.safetensors", sha256: "21e8427d1795c9c46c5800f56b16061734ffd0dcadd71d9bcf0b4d6ef7261da5")
        ]
    )

    /// Pinned specification for Parakeet TDT 0.6b v3 MLX 8-bit (optional)
    public static let parakeetSpec = ModelSpec(
        name: "parakeet",
        repo: "craquehouse/parakeet-tdt-0.6b-v3-mlx-8bit",
        revision: "29d291a62b4013d74a24d79fca00883b717d988a",
        files: [
            ModelFileSpec(filename: "config.json", sha256: "6fb1da46eda7c57f3b71294363f396e64c18abbc01a921477bd716a392ec0ebf"),
            ModelFileSpec(filename: "model.safetensors", sha256: "3e9a25e0f1c4cd866868e271601407b5a5c187ac1d4f7324a4867120775204eb"),
            ModelFileSpec(filename: "tokenizer.model", sha256: "eacec2b0a77f336d4a2ca4a25a7047575d3c2b74de47e997f4c205126ed3135e"),
            ModelFileSpec(filename: "tokenizer.vocab", sha256: "41130ff456706304a1adec782ccc9e003c4d417e8e324353d281be958cac4e17"),
            ModelFileSpec(filename: "vocab.txt", sha256: "3cde1409fd78783a79b29ed4d32da57c746993856f7c8263bcb905d2e5839db7")
        ]
    )

    public static func defaultModelRoot() -> URL {
        if let env = ProcessInfo.processInfo.environment["MEETING_COMPANION_MODELS"], !env.isEmpty {
            return URL(fileURLWithPath: env, isDirectory: true)
        }
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return appSupport.appendingPathComponent("MeetingCompanion/native-models", isDirectory: true)
    }

    /// Swift/MLX export with an FP16 Zapformer encoder and FP32 RNN-T decoder.
    public static let multilingualSpec = ModelSpec(
        name: RecognitionPipeline.multilingualV2RuEn.rawValue,
        repo: "spryka/gigaam-multilingual-v2-mlx-swift",
        revision: "7224a22a04f64db85a6afb05b6b4513033e3a1f0",
        files: [
            .init(filename: "config.json", sha256: "bb3127db3b163865d78dbe9bc63ef47d3b977066309cbaa4e2050dde8086ee6d"),
            .init(filename: "encoder.mlxfn", sha256: "59ed0c252cc9430b9407d4804f34a03e1645cb1497004cdfa1652bb47fcd9daa"),
            .init(filename: "initial.safetensors", sha256: "c6cf1f68551cc314db1d459e1cf2a5943cc52d45fd57b063a3ccff94264b0341"),
            .init(filename: "predictor.mlxfn", sha256: "b2739f1c2a9c419f7927deb952826215c96f095fe2f05c5d6b6a1e88f641b8ca"),
            .init(filename: "score.mlxfn", sha256: "a24db0b4f596fbcbf7976706a61bbc7246a885eb9f01f84b49faccc3675c7100")
        ]
    )

    static func requiredModels(for pipeline: RecognitionPipeline) -> [ModelSpec] {
        switch pipeline {
        case .gigaamV3: [gigaamSpec, nemotronSpec]
        case .gigaamV3Parakeet: [gigaamSpec, nemotronSpec, parakeetSpec]
        case .multilingualV2RuEn: [multilingualSpec, nemotronSpec]
        case .multilingualV2RuEnEDIAR: [multilingualSpec, nemotronSpec, voiceSpec]
        }
    }

    /// Computes the SHA-256 hex string of a file with streaming and cooperative cancellation support.
    public static func computeSHA256(
        at url: URL,
        isCancelled: (@Sendable () -> Bool)? = nil
    ) throws -> String {
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            throw NSError(domain: "ModelAssets", code: -1, userInfo: [NSLocalizedDescriptionKey: "Не удалось открыть файл \(url.path)"])
        }
        defer { try? handle.close() }

        var hasher = SHA256()
        let bufferSize = 1024 * 1024 // 1 MB buffer
        while true {
            if isCancelled?() == true {
                throw PipelineError("cancelled")
            }
            let data = try handle.read(upToCount: bufferSize) ?? Data()
            guard !data.isEmpty else { break }
            hasher.update(data: data)
        }
        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Checks availability and integrity of local models against pinned specifications.
    public static func checkAvailability(
        modelRoot: URL,
        pipeline: RecognitionPipeline,
        verifyChecksums: Bool = true,
        isCancelled: (@Sendable () -> Bool)? = nil,
        onProgress: (@Sendable (String) -> Void)? = nil
    ) -> (ready: Bool, missingFiles: [String]) {
        checkAvailability(modelRoot: modelRoot, specs: requiredModels(for: pipeline),
                          verifyChecksums: verifyChecksums, isCancelled: isCancelled, onProgress: onProgress)
    }

    static func checkAvailability(
        modelRoot: URL, specs: [ModelSpec], verifyChecksums: Bool,
        isCancelled: (@Sendable () -> Bool)? = nil, onProgress: (@Sendable (String) -> Void)? = nil
    ) -> (ready: Bool, missingFiles: [String]) {
        let fm = FileManager.default
        var missing: [String] = []
        let totalFiles = specs.reduce(0) { $0 + $1.files.count }
        var currentFile = 0
        for spec in specs {
            if isCancelled?() == true { return (false, missing) }
            guard validPaths(in: spec) else {
                missing.append("\(spec.name) (unsafe manifest path)")
                continue
            }
            let dir = modelRoot.appendingPathComponent(spec.name)
            let directoryStatus = pathStatus(dir, in: modelRoot, leafType: .typeDirectory)
            for file in spec.files {
                if isCancelled?() == true { return (false, missing) }
                currentFile += 1
                onProgress?("Проверка файла \(currentFile)/\(totalFiles): \(spec.name)/\(file.filename)" +
                    (verifyChecksums ? " (SHA-256)…" : "…"))
                let fileURL = dir.appendingPathComponent(file.filename)
                if isCancelled?() == true { return (false, missing) }
                if directoryStatus == .unsafe {
                    missing.append("\(spec.name)/\(file.filename) (unsafe model directory)")
                    continue
                }
                switch pathStatus(fileURL, in: modelRoot, leafType: .typeRegular) {
                case .missing:
                    missing.append("\(spec.name)/\(file.filename)")
                    continue
                case .unsafe:
                    missing.append("\(spec.name)/\(file.filename) (unsafe model file)")
                    continue
                case .valid:
                    break
                }
                guard let attrs = try? fm.attributesOfItem(atPath: fileURL.path),
                      let size = attrs[.size] as? Int64, size > 0 else {
                    missing.append("\(spec.name)/\(file.filename) (empty)")
                    continue
                }
                if verifyChecksums {
                    do {
                        let actual = try computeSHA256(at: fileURL, isCancelled: isCancelled)
                        if actual != file.sha256 {
                            missing.append("\(spec.name)/\(file.filename) (corrupt checksum)")
                        }
                    } catch {
                        if isCancelled?() == true { return (false, missing) }
                        missing.append("\(spec.name)/\(file.filename) (unreadable)")
                    }
                }
            }
            if directoryStatus == .valid {
                missing += unexpectedPackageEntries(spec, directory: dir).map { "\(spec.name)/\($0)" }
            }
        }

        return (isCancelled?() != true && missing.isEmpty, missing)
    }

    private static func validPaths(in spec: ModelSpec) -> Bool {
        func valid(_ path: String) -> Bool {
            !path.contains("\\") && !path.contains("\0") &&
                path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { part in
                    !part.isEmpty && part != "." && part != ".."
                }
        }
        return valid(spec.name) && !spec.name.contains("/") && spec.files.allSatisfy { valid($0.filename) }
    }

    private static func isDirectory(_ directory: URL, in root: URL) -> Bool {
        pathStatus(directory, in: root, leafType: .typeDirectory) == .valid
    }

    private static func isRegularFile(_ file: URL, in root: URL) -> Bool {
        pathStatus(file, in: root, leafType: .typeRegular) == .valid
    }

    private enum PathStatus { case valid, missing, unsafe }

    private static func pathStatus(_ url: URL, in root: URL, leafType: FileAttributeType) -> PathStatus {
        let root = root.standardizedFileURL
        let rootComponents = root.pathComponents
        let components = url.standardizedFileURL.pathComponents
        guard components.count > rootComponents.count, components.starts(with: rootComponents) else { return .unsafe }
        let leaf = components.count - 1
        var current = root
        for index in rootComponents.count...leaf {
            current.appendPathComponent(components[index])
            do {
                let type = try FileManager.default.attributesOfItem(atPath: current.path)[.type] as? FileAttributeType
                if type != (index == leaf ? leafType : .typeDirectory) { return .unsafe }
            } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
                return .missing
            } catch {
                return .unsafe
            }
        }
        return .valid
    }

    /// Core ML loads a whole compiled directory. Inspect only its pinned directories.
    private static func unexpectedPackageEntries(_ spec: ModelSpec, directory: URL) -> [String] {
        var childrenByDirectory: [String: Set<String>] = [:]
        for file in spec.files {
            let parts = file.filename.split(separator: "/")
            guard let package = parts.first, package.hasSuffix(".mlmodelc") else { continue }
            for index in 1..<parts.count {
                childrenByDirectory[parts[..<index].joined(separator: "/"), default: []].insert(String(parts[index]))
            }
        }
        var unexpected: [String] = []
        for folder in childrenByDirectory.keys.sorted() {
            let url = directory.appendingPathComponent(folder)
            guard isDirectory(url, in: directory) else { continue } // Missing or unsafe parents are reported by the pinned file checks.
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: url.path) else {
                unexpected.append("\(folder) (unreadable package directory)")
                continue
            }
            for name in names.sorted() where childrenByDirectory[folder]?.contains(name) != true {
                unexpected.append("\(folder)/\(name) (unexpected package entry)")
            }
        }
        return unexpected
    }

    /// Prepares the app-owned native model root.
    /// Checks pinned specifications and verifies integrity.
    /// If assets are missing or corrupted, copies from sourceRoot or downloads via HTTPS with pinned SHA-256.
    /// Uses atomic staging to prevent partial states.
    public static func prepare(
        modelRoot: URL,
        sourceRoot: URL? = nil,
        pipeline: RecognitionPipeline,
        allowDownload: Bool = true,
        isCancelled: (@Sendable () -> Bool)? = nil,
        onProgress: (@Sendable (String) -> Void)? = nil
    ) throws {
        try prepareModels(modelRoot: modelRoot, sourceRoot: sourceRoot, specs: requiredModels(for: pipeline),
                          allowDownload: allowDownload, isCancelled: isCancelled, onProgress: onProgress)
    }

    public static func prepareVoice(
        modelRoot: URL, sourceRoot: URL? = nil, allowDownload: Bool = true,
        isCancelled: (@Sendable () -> Bool)? = nil, onProgress: (@Sendable (String) -> Void)? = nil
    ) throws {
        try prepareModels(modelRoot: modelRoot, sourceRoot: sourceRoot, specs: [voiceSpec],
                          allowDownload: allowDownload, isCancelled: isCancelled, onProgress: onProgress)
    }

    static func prepareModels(
        modelRoot: URL, sourceRoot: URL?, specs: [ModelSpec], allowDownload: Bool,
        isCancelled: (@Sendable () -> Bool)? = nil, onProgress: (@Sendable (String) -> Void)? = nil,
        verifyStaged: (ModelSpec, URL) throws -> Void = { _, _ in }
    ) throws {
        func checkCancellation() throws {
            if isCancelled?() == true { throw PipelineError("cancelled") }
        }
        func localChecksum(at url: URL) throws -> String? {
            let checksum = try? computeSHA256(at: url, isCancelled: isCancelled)
            try checkCancellation()
            return checksum
        }
        try checkCancellation()

        let fm = FileManager.default

        // Path containment check: ensure no directory traversal outside target
        guard !modelRoot.path.contains("/..") else {
            throw NSError(
                domain: "ModelAssets",
                code: 3,
                userInfo: [NSLocalizedDescriptionKey: "Путь к моделям содержит недопустимые переходы: \(modelRoot.path)"]
            )
        }

        guard specs.allSatisfy(validPaths(in:)) else {
            throw PipelineError("Недопустимый относительный путь в манифесте моделей.")
        }
        let standardizedRoot = modelRoot.standardizedFileURL
        let (initialReady, _) = checkAvailability(modelRoot: standardizedRoot, specs: specs, verifyChecksums: true, isCancelled: isCancelled, onProgress: onProgress)
        try checkCancellation()
        if initialReady {
            onProgress?("Все файлы моделей уже проверены.")
            return
        }

        try fm.createDirectory(at: standardizedRoot, withIntermediateDirectories: true)

        for spec in specs {
            if isCancelled?() == true {
                throw PipelineError("cancelled")
            }

            let finalDir = standardizedRoot.appendingPathComponent(spec.name)

            // Reject symlink directories that escape root or point outside
            if (try? fm.attributesOfItem(atPath: finalDir.path)) != nil, !isDirectory(finalDir, in: standardizedRoot) {
                throw NSError(domain: "ModelAssets", code: 3, userInfo: [
                    NSLocalizedDescriptionKey: "Директория модели должна находиться в кэше и не может быть символической ссылкой: \(finalDir.path)"
                ])
            }

            // Check if this model is already 100% complete and valid
            let isComplete = try spec.files.allSatisfy { file in
                let path = finalDir.appendingPathComponent(file.filename)
                guard isRegularFile(path, in: standardizedRoot) else { return false }
                return try localChecksum(at: path) == file.sha256
            }
            try checkCancellation()

            if isComplete, unexpectedPackageEntries(spec, directory: finalDir).isEmpty {
                onProgress?("Модель \(spec.name) проверена.")
                continue
            }

            onProgress?("Подготовка модели \(spec.name)...")

            // Create temporary staging directory within standardizedRoot
            let stagingDir = standardizedRoot.appendingPathComponent(".staging-\(spec.name)-\(UUID().uuidString.prefix(8))")
            try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
            var stagingSucceeded = false
            defer {
                if !stagingSucceeded {
                    try? fm.removeItem(at: stagingDir)
                }
            }

            var verifiedSourceDirectories: Set<URL> = []
            for file in spec.files {
                if isCancelled?() == true {
                    throw PipelineError("cancelled")
                }

                let destFile = stagingDir.appendingPathComponent(file.filename)
                try fm.createDirectory(at: destFile.deletingLastPathComponent(), withIntermediateDirectories: true)
                var fileAcquired = false

                // 1. Try from sourceRoot if provided
                if let source = sourceRoot {
                    for directory in [source.appendingPathComponent(spec.name), source] {
                        let candidate = directory.appendingPathComponent(file.filename)
                        switch pathStatus(candidate, in: source, leafType: .typeRegular) {
                        case .missing: continue
                        case .unsafe:
                            throw PipelineError("Недопустимый путь в источнике модели \(spec.name): \(candidate.path)")
                        case .valid: break
                        }
                        guard try localChecksum(at: candidate) == file.sha256 else { continue }
                        if verifiedSourceDirectories.insert(directory).inserted {
                            let unexpected = unexpectedPackageEntries(spec, directory: directory)
                            guard unexpected.isEmpty else {
                                throw PipelineError("\(spec.name): " + unexpected.joined(separator: ", "))
                            }
                        }
                        try fm.copyItem(at: candidate, to: destFile)
                        fileAcquired = true
                        break
                    }
                }

                // 2. Try from existing destination if present and valid
                if !fileAcquired {
                    let existingFile = finalDir.appendingPathComponent(file.filename)
                    if isRegularFile(existingFile, in: standardizedRoot),
                       try localChecksum(at: existingFile) == file.sha256 {
                        try fm.copyItem(at: existingFile, to: destFile)
                        fileAcquired = true
                    }
                }

                // 3. Download from Hugging Face if allowed
                if !fileAcquired {
                    try checkCancellation()
                    guard allowDownload else {
                        throw NSError(
                            domain: "ModelAssets",
                            code: 1,
                            userInfo: [NSLocalizedDescriptionKey: "Файл \(spec.name)/\(file.filename) отсутствует и скачивание запрещено."]
                        )
                    }
                    guard let repository = spec.repo else {
                        throw PipelineError("Нужен локальный snapshot \(spec.name): отсутствует проверенный \(file.filename).")
                    }
                    guard let downloadURL = URL(string: "https://huggingface.co/\(repository)/resolve/\(spec.revision)/\(file.filename)") else {
                        throw PipelineError("Некорректный URL для \(repository)/\(file.filename)")
                    }
                    onProgress?("Скачивание \(spec.name)/\(file.filename)...")
                    try download(
                        from: downloadURL,
                        to: destFile,
                        expectedSHA256: file.sha256,
                        isCancelled: isCancelled,
                        onProgress: onProgress
                    )
                    fileAcquired = true
                }
            }

            // Verify all files in stagingDir before atomic replace
            for file in spec.files {
                if isCancelled?() == true {
                    throw PipelineError("cancelled")
                }
                let stagedPath = stagingDir.appendingPathComponent(file.filename)
                guard isRegularFile(stagedPath, in: standardizedRoot) else {
                    throw PipelineError("Недопустимый путь файла модели \(spec.name)/\(file.filename).")
                }
                let actual = try computeSHA256(at: stagedPath, isCancelled: isCancelled)
                guard actual == file.sha256 else {
                    throw NSError(
                        domain: "ModelAssets",
                        code: 2,
                        userInfo: [NSLocalizedDescriptionKey: "Ошибка верификации контрольной суммы \(spec.name)/\(file.filename) в staging."]
                    )
                }
            }

            let unexpected = unexpectedPackageEntries(spec, directory: stagingDir)
            guard unexpected.isEmpty else {
                throw PipelineError("\(spec.name): " + unexpected.joined(separator: ", "))
            }
            try verifyStaged(spec, stagingDir)
            if isCancelled?() == true { throw PipelineError("cancelled") }

            // Atomic publication of stagingDir to finalDir
            if fm.fileExists(atPath: finalDir.path) {
                // Use renamex_np with RENAME_SWAP for atomic exchange without crash window
                let swapResult = renamex_np(stagingDir.path, finalDir.path, UInt32(RENAME_SWAP))
                guard swapResult == 0 else {
                    let reason = String(cString: strerror(errno))
                    throw PipelineError("Не удалось атомарно заменить модель \(spec.name): \(reason)")
                }
                stagingSucceeded = true
                try? fm.removeItem(at: stagingDir)
            } else {
                try fm.moveItem(at: stagingDir, to: finalDir)
                stagingSucceeded = true
            }
        }

        let (finalReady, missing) = checkAvailability(modelRoot: standardizedRoot, specs: specs, verifyChecksums: true, isCancelled: isCancelled, onProgress: onProgress)
        try checkCancellation()
        guard finalReady else {
            throw NSError(
                domain: "ModelAssets",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "После подготовки в \(modelRoot.path) отсутствуют или повреждены файлы: \(missing.joined(separator: ", "))"]
            )
        }
    }

    private static func download(
        from url: URL,
        to destination: URL,
        expectedSHA256: String,
        maxRetries: Int = 2,
        isCancelled: (@Sendable () -> Bool)? = nil,
        onProgress: (@Sendable (String) -> Void)? = nil
    ) throws {
        var lastError: Error?
        for attempt in 1...maxRetries {
            if isCancelled?() == true {
                throw PipelineError("cancelled")
            }

            let semaphore = DispatchSemaphore(value: 0)
            let box = DownloadResultBox()

            let config = URLSessionConfiguration.default
            config.timeoutIntervalForRequest = 180.0
            config.timeoutIntervalForResource = 3600.0
            config.connectionProxyDictionary = CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [AnyHashable: Any]
            let session = URLSession(configuration: config)

            let task = session.downloadTask(with: url) { tempURL, response, error in
                if let error = error {
                    box.result = .failure(error)
                } else if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                    box.result = .failure(NSError(
                        domain: "ModelAssets",
                        code: http.statusCode,
                        userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode) при загрузке \(url.absoluteString)"]
                    ))
                } else if let tempURL = tempURL {
                    let tempDest = destination.deletingLastPathComponent().appendingPathComponent(".dl-\(UUID().uuidString.prefix(8))")
                    do {
                        try FileManager.default.moveItem(at: tempURL, to: tempDest)
                        box.result = .success(tempDest)
                    } catch {
                        box.result = .failure(error)
                    }
                } else {
                    box.result = .failure(NSError(domain: "ModelAssets", code: -1, userInfo: nil))
                }
                semaphore.signal()
            }
            task.resume()

            var timedOut = true
            while timedOut {
                if isCancelled?() == true {
                    task.cancel()
                    semaphore.signal()
                    throw PipelineError("cancelled")
                }
                let waitResult = semaphore.wait(timeout: .now() + .milliseconds(100))
                if waitResult == .success {
                    timedOut = false
                }
            }

            switch box.result {
            case .success(let downloadedTemp):
                defer { try? FileManager.default.removeItem(at: downloadedTemp) }
                do {
                    let actualSHA = try computeSHA256(at: downloadedTemp, isCancelled: isCancelled)
                    guard actualSHA == expectedSHA256 else {
                        throw NSError(
                            domain: "ModelAssets",
                            code: 2,
                            userInfo: [NSLocalizedDescriptionKey: "Несовпадение контрольной суммы для \(url.lastPathComponent): ожидалось \(expectedSHA256), получено \(actualSHA)"]
                        )
                    }
                    if FileManager.default.fileExists(atPath: destination.path) {
                        try FileManager.default.removeItem(at: destination)
                    }
                    try FileManager.default.moveItem(at: downloadedTemp, to: destination)
                    return
                } catch {
                    lastError = error
                }
            case .failure(let error):
                lastError = error
            case .none:
                lastError = NSError(domain: "ModelAssets", code: -1, userInfo: nil)
            }

            if attempt < maxRetries {
                onProgress?("Сбой загрузки (\(lastError?.localizedDescription ?? "ошибка")), повтор (попытка \(attempt + 1)/\(maxRetries))...")
                Thread.sleep(forTimeInterval: 1.0)
            }
        }
        throw lastError ?? NSError(domain: "ModelAssets", code: -1, userInfo: [NSLocalizedDescriptionKey: "Не удалось загрузить \(url.absoluteString)"])
    }
}
