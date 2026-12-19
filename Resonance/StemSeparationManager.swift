import Foundation
import Combine
import AVFoundation
import CoreML
import Compression
import Darwin
import Spleeter

enum StemSeparationError: LocalizedError {
    case invalidModel(String)
    case lowStorage(String)
    case conversionFailed(String)
    case separationFailed(String)
    case downloadFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidModel(let message),
             .lowStorage(let message),
             .conversionFailed(let message),
             .separationFailed(let message),
             .downloadFailed(let message):
            return message
        }
    }
}

/// Formats errors with a step name, the real localized error, the NSError domain
/// and code, plus the underlying error chain, and logs the same detail to the console.
enum StemErrorReporter {
    private static let lock = NSLock()

    static func log(_ message: String) {
        lock.lock()
        NSLog("[ResonanceStems] %@", message)
        print("[ResonanceStems] \(message)")
        lock.unlock()
    }

    static func describe(_ error: Error) -> String {
        if let stemError = error as? StemSeparationError {
            return stemError.localizedDescription
        }
        if error is CancellationError {
            return "Cancelled"
        }
        let ns = error as NSError
        var pieces: [String] = []
        let base = ns.localizedDescription
        if base.isEmpty {
            pieces.append("\(ns.domain) error \(ns.code)")
        } else {
            pieces.append("\(base) [domain: \(ns.domain), code: \(ns.code)]")
        }
        if let reason = ns.userInfo[NSLocalizedFailureReasonErrorKey] as? String,
           !reason.isEmpty,
           !base.contains(reason) {
            pieces.append("reason: \(reason)")
        }
        if let suggestion = ns.userInfo[NSLocalizedRecoverySuggestionErrorKey] as? String,
           !suggestion.isEmpty,
           !base.contains(suggestion) {
            pieces.append("suggestion: \(suggestion)")
        }
        if let debug = ns.userInfo[NSDebugDescriptionErrorKey] as? String,
           !debug.isEmpty,
           !base.contains(debug) {
            pieces.append("debug: \(debug)")
        }
        if let detail = ns.userInfo["NSDebugDescription"] as? String,
           !detail.isEmpty,
           !base.contains(detail) {
            pieces.append("detail: \(detail)")
        }
        var underlying = ns.userInfo[NSUnderlyingErrorKey] as? NSError
        var depth = 0
        while let current = underlying, depth < 5 {
            let description = current.localizedDescription
            if description.isEmpty {
                pieces.append("underlying: \(current.domain) code \(current.code)")
            } else {
                pieces.append("underlying: \(description) [domain: \(current.domain), code: \(current.code)]")
            }
            underlying = current.userInfo[NSUnderlyingErrorKey] as? NSError
            depth += 1
        }
        return pieces.joined(separator: "; ")
    }

    static func userMessage(for error: Error) -> String {
        if let stemError = error as? StemSeparationError {
            return stemError.localizedDescription
        }
        if error is CancellationError {
            return "Cancelled"
        }
        return describe(error)
    }

    @discardableResult
    static func wrap(step: String, error: Error, context: String? = nil) -> String {
        let location = context.map { " (\($0))" } ?? ""
        let message = "\(step) failed\(location): \(describe(error))"
        logFailure(message)
        return message
    }

    static func logFailure(step: String, error: Error, context: String? = nil) {
        let location = context.map { " (\($0))" } ?? ""
        logFailure("\(step) failed\(location): \(describe(error))")
    }

    static func logFailure(_ message: String) {
        log(message)
    }
}

/// Downloads, validates and caches the Spleeter 2-stem Core ML model, and runs
/// on-device separation into per-track `vocals.wav` and `instruments.wav` files.
final class StemSeparationManager: NSObject, ObservableObject {
    static let shared = StemSeparationManager()

    enum ModelStatus: Equatable {
        case missing
        case downloading(Double)
        case ready
        case failed(String)
    }

    /// The compatible 2-stem model published with swift-spleeter 0.4.0.
    /// Verified archive: HTTP 200, 36,300,938 bytes, contains Spleeter2Model.mlmodelc
    /// with a `magnitude` input [2, 1024, 512] and `vocalsMask` / `accompanimentMask` outputs.
    static let modelDownloadURL = URL(string: "https://github.com/jiyimeta/swift-spleeter/releases/download/0.4.0/Spleeter2Model.mlmodelc.zip")!
    static let modelFolderName = "Spleeter2Model.mlmodelc"
    static let minimumArchiveBytes: Int64 = 1_000_000

    @Published private(set) var modelStatus: ModelStatus = .missing
    @Published private(set) var separationProgress: [String: Double] = [:]
    @Published private(set) var separationErrors: [String: String] = [:]
    @Published private(set) var separatingTracks: Set<String> = []
    @Published private(set) var readyTracks: Set<String> = []
    @Published var modelDownloadError: String?
    @Published var importMessage: String?

    /// Fires on the main queue when a track's stems become ready.
    let stemsReadyPublisher = PassthroughSubject<String, Never>()

    private let fm = FileManager.default
    private let downloadLock = NSLock()
    private var activeDownloadTask: Task<URL, Error>?
    private var validatedModelKey: String?
    private var separationTasks: [String: Task<Void, Never>] = [:]

    private override init() {
        super.init()
        do {
            try fm.createDirectory(at: stemModelsDirectory, withIntermediateDirectories: true)
            try fm.createDirectory(at: separatedStemsDirectory, withIntermediateDirectories: true)
        } catch {
            StemErrorReporter.logFailure(step: "Creating stem storage folders", error: error)
        }
        modelStatus = hasModel ? .ready : .missing
        readyTracks = scanReadyTracks()
    }

    // MARK: Paths

    private var appSupportDirectory: URL {
        fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    }

    var stemModelsDirectory: URL {
        appSupportDirectory.appendingPathComponent("StemModels", isDirectory: true)
    }

    var separatedStemsDirectory: URL {
        appSupportDirectory.appendingPathComponent("SeparatedStems", isDirectory: true)
    }

    var modelURL: URL {
        stemModelsDirectory.appendingPathComponent(Self.modelFolderName, isDirectory: true)
    }

    var hasModel: Bool {
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: modelURL.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            return false
        }
        let contents = (try? fm.contentsOfDirectory(atPath: modelURL.path)) ?? []
        return !contents.isEmpty
    }

    var isDownloading: Bool {
        if case .downloading = modelStatus { return true }
        return false
    }

    var modelDownloadProgress: Double {
        if case .downloading(let progress) = modelStatus {
            return max(0, min(1, progress))
        }
        return 0
    }

    var modelStatusText: String {
        switch modelStatus {
        case .missing:
            return "Not downloaded"
        case .downloading(let progress):
            return "Downloading \(Int((progress * 100).rounded()))%"
        case .ready:
            return "Ready"
        case .failed(let message):
            return message
        }
    }

    func stemsDirectory(for trackId: String) -> URL {
        // Cache key is the stable imported track ID only (never a container path or UUID path prefix).
        let trimmed = trackId.trimmingCharacters(in: .whitespacesAndNewlines)
        let safe = trimmed
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "\\", with: "_")
        let key = safe.isEmpty ? "unknown-track" : safe
        return separatedStemsDirectory.appendingPathComponent(key, isDirectory: true)
    }

    func vocalsURL(for trackId: String) -> URL {
        stemsDirectory(for: trackId).appendingPathComponent("vocals.wav")
    }

    func instrumentsURL(for trackId: String) -> URL {
        stemsDirectory(for: trackId).appendingPathComponent("instruments.wav")
    }

    func hasStems(for trackId: String) -> Bool {
        let dir = stemsDirectory(for: trackId)
        return fm.fileExists(atPath: dir.appendingPathComponent("vocals.wav").path)
            && fm.fileExists(atPath: dir.appendingPathComponent("instruments.wav").path)
            && fm.fileExists(atPath: dir.appendingPathComponent("complete.marker").path)
    }

    private func scanReadyTracks() -> Set<String> {
        guard let items = try? fm.contentsOfDirectory(
            at: separatedStemsDirectory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }
        var result = Set<String>()
        for item in items {
            let id = item.lastPathComponent
            if hasStems(for: id) { result.insert(id) }
        }
        return result
    }

    private func cachedModelIsValid() -> Bool {
        let key = modelURL.path
        downloadLock.lock()
        let validatedKey = validatedModelKey
        downloadLock.unlock()
        if validatedKey == key && hasModel {
            return true
        }
        do {
            let frames = try Self.validateModel(at: modelURL)
            downloadLock.lock()
            validatedModelKey = key
            downloadLock.unlock()
            StemErrorReporter.log("Cached model validated: \(key) (magnitude frames: \(frames))")
            return true
        } catch {
            StemErrorReporter.log("Cached model failed validation at \(key): \(StemErrorReporter.userMessage(for: error))")
            return false
        }
    }

    private func removeInstalledModel() {
        downloadLock.lock()
        validatedModelKey = nil
        downloadLock.unlock()
        guard fm.fileExists(atPath: modelURL.path) else { return }
        do {
            try fm.removeItem(at: modelURL)
            StemErrorReporter.log("Removed installed model at \(modelURL.path)")
        } catch {
            StemErrorReporter.logFailure(step: "Removing installed model", error: error, context: modelURL.path)
        }
    }

    // MARK: Model download

    func startModelDownload(force: Bool = false) {
        if force {
            removeInstalledModel()
            onMain { self.modelStatus = .missing }
        }
        onMain {
            self.modelDownloadError = nil
            self.importMessage = nil
        }
        StemErrorReporter.log("Model download requested (force: \(force)) from \(Self.modelDownloadURL.absoluteString)")
        Task { [weak self] in
            guard let self else { return }
            do {
                _ = try await self.ensureModelDownloaded()
            } catch is CancellationError {
                StemErrorReporter.log("Model download task was cancelled")
            } catch {
                let message = StemErrorReporter.userMessage(for: error)
                StemErrorReporter.log("Model download request ended with error: \(message)")
                await MainActor.run {
                    self.modelDownloadError = message
                    self.modelStatus = .failed(message)
                }
            }
        }
    }

    func ensureModelDownloaded() async throws -> URL {
        if hasModel {
            if cachedModelIsValid() {
                await MainActor.run {
                    if self.modelStatus != .ready { self.modelStatus = .ready }
                    self.modelDownloadError = nil
                }
                return modelURL
            }
            StemErrorReporter.log("Installed model at \(modelURL.path) is invalid; removing it before download")
            removeInstalledModel()
        } else if fm.fileExists(atPath: modelURL.path) {
            StemErrorReporter.log("Incomplete model folder found at \(modelURL.path); removing it before download")
            removeInstalledModel()
        }

        let task: Task<URL, Error> = {
            downloadLock.lock()
            defer { downloadLock.unlock() }
            if let existing = activeDownloadTask { return existing }
            let created = Task { try await self.performDownload() }
            activeDownloadTask = created
            return created
        }()
        do {
            let url = try await task.value
            downloadLock.lock()
            activeDownloadTask = nil
            downloadLock.unlock()
            await MainActor.run {
                self.modelStatus = .ready
                self.modelDownloadError = nil
            }
            return url
        } catch {
            downloadLock.lock()
            activeDownloadTask = nil
            downloadLock.unlock()
            if error is CancellationError {
                await MainActor.run { self.modelStatus = hasModel ? .ready : .missing }
                throw error
            }
            let message = StemErrorReporter.userMessage(for: error)
            StemErrorReporter.log("Model download/install failed: \(message)")
            await MainActor.run {
                self.modelStatus = .failed(message)
                self.modelDownloadError = message
            }
            throw error
        }
    }

    private func performDownload() async throws -> URL {
        do {
            try fm.createDirectory(at: stemModelsDirectory, withIntermediateDirectories: true)
        } catch {
            let message = StemErrorReporter.wrap(step: "Creating model folder", error: error, context: stemModelsDirectory.path)
            throw StemSeparationError.downloadFailed(message)
        }
        try checkStorage(requiredBytes: 150 * 1024 * 1024)
        await MainActor.run {
            self.modelStatus = .downloading(0)
            self.modelDownloadError = nil
        }

        let zipURL: URL
        do {
            zipURL = try await downloadFile(from: Self.modelDownloadURL) { [weak self] progress in
                self?.onMain {
                    self?.modelStatus = .downloading(progress)
                }
            }
        } catch {
            let message: String
            if let stemError = error as? StemSeparationError {
                message = stemError.localizedDescription
                StemErrorReporter.log("Model download failed: \(message)")
            } else {
                message = StemErrorReporter.wrap(step: "Model download", error: error, context: Self.modelDownloadURL.absoluteString)
            }
            throw StemSeparationError.downloadFailed(message)
        }
        defer {
            do {
                try fm.removeItem(at: zipURL)
            } catch {
                StemErrorReporter.logFailure(step: "Deleting downloaded model archive", error: error, context: zipURL.path)
            }
        }

        let archiveSize: Int64
        do {
            let attrs = try fm.attributesOfItem(atPath: zipURL.path)
            archiveSize = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        } catch {
            let message = StemErrorReporter.wrap(step: "Reading downloaded model archive", error: error, context: zipURL.path)
            throw StemSeparationError.downloadFailed(message)
        }
        guard archiveSize > Self.minimumArchiveBytes else {
            let message = "Downloaded model archive is empty or too small (\(archiveSize) bytes). The model server may have returned an error page."
            StemErrorReporter.log(message)
            throw StemSeparationError.downloadFailed(message)
        }
        StemErrorReporter.log("Downloaded model archive: \(archiveSize) bytes at \(zipURL.path)")
        await MainActor.run { self.modelStatus = .downloading(1) }

        let extractDir = fm.temporaryDirectory.appendingPathComponent("spleeter-extract-\(UUID().uuidString)", isDirectory: true)
        do {
            try fm.createDirectory(at: extractDir, withIntermediateDirectories: true)
        } catch {
            let message = StemErrorReporter.wrap(step: "Creating model extraction folder", error: error, context: extractDir.path)
            throw StemSeparationError.downloadFailed(message)
        }
        defer {
            do {
                try fm.removeItem(at: extractDir)
            } catch {
                StemErrorReporter.logFailure(step: "Deleting model extraction folder", error: error, context: extractDir.path)
            }
        }

        do {
            try ZipExtractor.unzip(zipURL, to: extractDir)
        } catch {
            let message = StemErrorReporter.wrap(step: "Unpacking model archive", error: error, context: zipURL.lastPathComponent)
            throw StemSeparationError.downloadFailed(message)
        }

        guard let rawModelURL = findModelFolder(in: extractDir) else {
            let found = ((try? fm.contentsOfDirectory(atPath: extractDir.path)) ?? [])
                .prefix(8)
                .joined(separator: ", ")
            let message = "The downloaded archive did not contain a .mlmodelc, .mlpackage or .mlmodel model. Found: \(found.isEmpty ? "nothing" : found)."
            StemErrorReporter.log(message)
            throw StemSeparationError.invalidModel(message)
        }
        StemErrorReporter.log("Found downloaded model at \(rawModelURL.path)")

        let rawExtension = rawModelURL.pathExtension.lowercased()
        let compiledURL: URL
        if rawExtension == "mlmodelc" {
            do {
                compiledURL = try await MLModel.compileModel(at: rawModelURL)
                StemErrorReporter.log("MLModel.compileModel(at:) compiled the downloaded model to \(compiledURL.path)")
            } catch {
                StemErrorReporter.log("MLModel.compileModel(at:) on the precompiled .mlmodelc did not complete (\(StemErrorReporter.describe(error))); validating the precompiled .mlmodelc directly.")
                compiledURL = rawModelURL
            }
        } else {
            do {
                compiledURL = try await MLModel.compileModel(at: rawModelURL)
            } catch {
                let message = StemErrorReporter.wrap(step: "Compiling downloaded Core ML model", error: error, context: rawModelURL.lastPathComponent)
                throw StemSeparationError.invalidModel(message)
            }
            StemErrorReporter.log("MLModel.compileModel(at:) compiled the downloaded model to \(compiledURL.path)")
        }

        let frames: Int
        do {
            frames = try Self.validateModel(at: compiledURL)
        } catch {
            throw error
        }
        StemErrorReporter.log("Downloaded model validated: magnitude frames \(frames)")

        let staging = stemModelsDirectory.appendingPathComponent("Downloaded-\(UUID().uuidString).mlmodelc", isDirectory: true)
        defer {
            do {
                try fm.removeItem(at: staging)
            } catch {
                if fm.fileExists(atPath: staging.path) {
                    StemErrorReporter.logFailure(step: "Deleting staged model", error: error, context: staging.path)
                }
            }
        }
        do {
            try fm.copyItem(at: compiledURL, to: staging)
        } catch {
            let message = StemErrorReporter.wrap(step: "Staging downloaded model", error: error, context: compiledURL.path)
            throw StemSeparationError.downloadFailed(message)
        }
        do {
            _ = try Self.validateModel(at: staging)
        } catch {
            throw error
        }
        do {
            if fm.fileExists(atPath: modelURL.path) {
                try fm.removeItem(at: modelURL)
            }
            try fm.moveItem(at: staging, to: modelURL)
        } catch {
            let message = StemErrorReporter.wrap(step: "Installing downloaded model", error: error, context: modelURL.path)
            try? fm.removeItem(at: modelURL)
            throw StemSeparationError.downloadFailed(message)
        }

        downloadLock.lock()
        validatedModelKey = modelURL.path
        downloadLock.unlock()
        StemErrorReporter.log("Installed model at \(modelURL.path) (magnitude frames: \(frames))")
        return modelURL
    }

    private func downloadFile(from url: URL, progress: @escaping (Double) -> Void) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            let coordinator = DownloadCoordinator(progress: progress) { result in
                continuation.resume(with: result)
            }
            coordinator.start(url: url)
        }
    }

    private func findModelFolder(in directory: URL) -> URL? {
        let direct = directory.appendingPathComponent(Self.modelFolderName, isDirectory: true)
        if fm.fileExists(atPath: direct.path) { return direct }
        let supported: Set<String> = ["mlmodelc", "mlpackage", "mlmodel"]
        guard let enumerator = fm.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return nil }
        for case let url as URL in enumerator {
            if supported.contains(url.pathExtension.lowercased()) {
                return url
            }
        }
        return nil
    }

    // MARK: Model import

    func importModel(from url: URL) {
        onMain {
            self.importMessage = "Importing model…"
            self.modelDownloadError = nil
        }
        StemErrorReporter.log("Importing model from \(url.path)")
        Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            let didStart = url.startAccessingSecurityScopedResource()
            defer { if didStart { url.stopAccessingSecurityScopedResource() } }
            var staging: URL?
            do {
                let ext = url.pathExtension.lowercased()
                guard ext == "mlmodelc" || ext == "mlpackage" || ext == "mlmodel" else {
                    let message = "Choose a .mlmodelc, .mlpackage or .mlmodel file. The selected item has extension '.\(ext)'."
                    throw StemSeparationError.invalidModel(message)
                }
                do {
                    try self.fm.createDirectory(at: self.stemModelsDirectory, withIntermediateDirectories: true)
                } catch {
                    let message = StemErrorReporter.wrap(step: "Creating model folder", error: error, context: self.stemModelsDirectory.path)
                    throw StemSeparationError.invalidModel(message)
                }
                let compiled: URL
                if ext == "mlpackage" || ext == "mlmodel" {
                    do {
                        compiled = try await MLModel.compileModel(at: url)
                    } catch {
                        let message = StemErrorReporter.wrap(step: "Compiling imported Core ML model", error: error, context: url.lastPathComponent)
                        throw StemSeparationError.invalidModel(message)
                    }
                    StemErrorReporter.log("Compiled imported model to \(compiled.path)")
                } else {
                    compiled = url
                }
                let frames = try Self.validateModel(at: compiled)
                StemErrorReporter.log("Imported model validated: magnitude frames \(frames)")

                let stageURL = self.stemModelsDirectory.appendingPathComponent("Imported-\(UUID().uuidString).mlmodelc", isDirectory: true)
                staging = stageURL
                do {
                    try self.fm.copyItem(at: compiled, to: stageURL)
                } catch {
                    let message = StemErrorReporter.wrap(step: "Copying imported model", error: error, context: compiled.path)
                    throw StemSeparationError.invalidModel(message)
                }
                _ = try Self.validateModel(at: stageURL)
                do {
                    if self.fm.fileExists(atPath: self.modelURL.path) {
                        try self.fm.removeItem(at: self.modelURL)
                    }
                    try self.fm.moveItem(at: stageURL, to: self.modelURL)
                } catch {
                    let message = StemErrorReporter.wrap(step: "Installing imported model", error: error, context: self.modelURL.path)
                    try? self.fm.removeItem(at: self.modelURL)
                    throw StemSeparationError.invalidModel(message)
                }
                staging = nil
                self.downloadLock.lock()
                self.validatedModelKey = self.modelURL.path
                self.downloadLock.unlock()
                await MainActor.run {
                    self.modelStatus = .ready
                    self.importMessage = "Model imported and validated."
                    self.modelDownloadError = nil
                }
                StemErrorReporter.log("Imported model installed at \(self.modelURL.path)")
            } catch {
                if let staging, self.fm.fileExists(atPath: staging.path) {
                    try? self.fm.removeItem(at: staging)
                }
                let message = StemErrorReporter.userMessage(for: error)
                StemErrorReporter.log("Model import failed for \(url.path): \(message)")
                await MainActor.run {
                    self.importMessage = "Could not import model: \(message)"
                }
            }
        }
    }

    /// Loads the Core ML model the same way AudioSeparator2 does and checks the
    /// Spleeter 2-stem interface: `magnitude` [2, 1024, frames] with `vocalsMask`
    /// and `accompanimentMask` outputs.
    @discardableResult
    static func validateModel(at url: URL) throws -> Int {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            let message = "The Core ML model folder was not found at \(url.path)."
            StemErrorReporter.log(message)
            throw StemSeparationError.invalidModel(message)
        }
        let model: MLModel
        do {
            model = try MLModel(contentsOf: url, configuration: MLModelConfiguration())
        } catch {
            let message = "Could not load the Core ML model at \(url.path): \(StemErrorReporter.describe(error))"
            StemErrorReporter.log(message)
            throw StemSeparationError.invalidModel(message)
        }
        let description = model.modelDescription
        guard let magnitudeInput = description.inputDescriptionsByName["magnitude"] else {
            let names = description.inputDescriptionsByName.keys.sorted().joined(separator: ", ")
            let message = "This model has no 'magnitude' input (inputs: \(names.isEmpty ? "none" : names)). Use a Spleeter 2-stem Core ML model."
            StemErrorReporter.log(message)
            throw StemSeparationError.invalidModel(message)
        }
        guard let magnitudeConstraint = magnitudeInput.multiArrayConstraint else {
            let message = "The 'magnitude' input is not an MLMultiArray. Use a Spleeter 2-stem Core ML model."
            StemErrorReporter.log(message)
            throw StemSeparationError.invalidModel(message)
        }
        let shape = magnitudeConstraint.shape.map { $0.intValue }
        guard shape.count == 3, shape[0] == 2, shape[1] == 1024, shape[2] > 0 else {
            let message = "The 'magnitude' input has shape \(shape). Expected [2, 1024, frames] (2 channels, 1024 frequency bins). Use Spleeter2Model.mlmodelc from swift-spleeter 0.4.0."
            StemErrorReporter.log(message)
            throw StemSeparationError.invalidModel(message)
        }
        guard magnitudeConstraint.dataType == .float32 else {
            let message = "The 'magnitude' input data type is \(magnitudeConstraint.dataType.rawValue); expected Float32."
            StemErrorReporter.log(message)
            throw StemSeparationError.invalidModel(message)
        }
        guard let vocals = description.outputDescriptionsByName["vocalsMask"],
              vocals.multiArrayConstraint != nil else {
            let names = description.outputDescriptionsByName.keys.sorted().joined(separator: ", ")
            let message = "This model has no 'vocalsMask' output (outputs: \(names.isEmpty ? "none" : names)). Use Spleeter2Model.mlmodelc from swift-spleeter 0.4.0."
            StemErrorReporter.log(message)
            throw StemSeparationError.invalidModel(message)
        }
        guard let accompaniment = description.outputDescriptionsByName["accompanimentMask"],
              accompaniment.multiArrayConstraint != nil else {
            let names = description.outputDescriptionsByName.keys.sorted().joined(separator: ", ")
            let message = "This model has no 'accompanimentMask' output (outputs: \(names.isEmpty ? "none" : names)). Use Spleeter2Model.mlmodelc from swift-spleeter 0.4.0."
            StemErrorReporter.log(message)
            throw StemSeparationError.invalidModel(message)
        }
        return shape[2]
    }

    // MARK: Separation

    private func resolveExistingStemSourceURL(_ providedURL: URL) -> (url: URL?, fallback: URL) {
        let fallback = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Resonance/Audio")
            .appendingPathComponent(providedURL.lastPathComponent)
        var isDirectory: ObjCBool = false
        if fm.fileExists(atPath: providedURL.path, isDirectory: &isDirectory), !isDirectory.boolValue {
            return (providedURL, fallback)
        }
        isDirectory = false
        if fm.fileExists(atPath: fallback.path, isDirectory: &isDirectory), !isDirectory.boolValue {
            return (fallback, fallback)
        }
        return (nil, fallback)
    }

    func reportSeparationError(trackID: String, message: String) {
        StemErrorReporter.log(message)
        onMain {
            self.separatingTracks.remove(trackID)
            self.separationProgress[trackID] = nil
            self.separationErrors[trackID] = message
        }
    }

    func separateStems(url: URL, trackID: String) {
        if hasStems(for: trackID) {
            onMain {
                self.readyTracks.insert(trackID)
                self.stemsReadyPublisher.send(trackID)
            }
            return
        }
        let resolution = resolveExistingStemSourceURL(url)
        guard resolution.url != nil else {
            let message = "AI stem separation failed: audio file is missing. Provided URL: \(url.path). Fallback path: \(resolution.fallback.path). Play the track again or re-import it."
            reportSeparationError(trackID: trackID, message: message)
            return
        }
        if let resolved = resolution.url, resolved.standardizedFileURL != url.standardizedFileURL {
            StemErrorReporter.log("Stem separation source fallback selected: provided=\(url.path), fallback=\(resolved.path)")
        }
        if separatingTracks.contains(trackID) { return }
        onMain {
            self.separatingTracks.insert(trackID)
            self.separationErrors[trackID] = nil
            self.separationProgress[trackID] = 0
        }
        let task = Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            do {
                let modelURL = try await self.ensureModelDownloaded()
                try await self.runSeparation(
                    trackId: trackID,
                    providedURL: url,
                    modelURL: modelURL
                )
                await MainActor.run {
                    self.separatingTracks.remove(trackID)
                    self.separationTasks[trackID] = nil
                    self.separationProgress[trackID] = 1
                    self.readyTracks.insert(trackID)
                    self.stemsReadyPublisher.send(trackID)
                }
            } catch is CancellationError {
                StemErrorReporter.log("Stem separation cancelled for track \(trackID)")
                await MainActor.run {
                    self.separatingTracks.remove(trackID)
                    self.separationTasks[trackID] = nil
                    self.separationProgress[trackID] = nil
                }
            } catch {
                let message = StemErrorReporter.userMessage(for: error)
                StemErrorReporter.log("Stem separation failed for track \(trackID): \(message)")
                await MainActor.run {
                    self.separatingTracks.remove(trackID)
                    self.separationTasks[trackID] = nil
                    self.separationErrors[trackID] = message
                }
            }
        }
        separationTasks[trackID] = task
    }

    private func runSeparation(trackId: String, providedURL: URL, modelURL: URL) async throws {
        let resolution = resolveExistingStemSourceURL(providedURL)
        let fallbackURL = resolution.fallback
        guard let sourceURL = resolution.url else {
            let message = "Source audio file is missing. Provided URL: \(providedURL.path). Fallback path: \(fallbackURL.path). Play the track again or re-import it."
            StemErrorReporter.log(message)
            throw StemSeparationError.conversionFailed(message)
        }
        let usedFallback = sourceURL.standardizedFileURL != providedURL.standardizedFileURL
        StemErrorReporter.log("Separation started: track=\(trackId), source=\(sourceURL.path), provided=\(providedURL.path), fallback=\(fallbackURL.path), usedFallback=\(usedFallback), model=\(modelURL.path)")
        let staging = fm.temporaryDirectory.appendingPathComponent("stems-\(trackId)-\(UUID().uuidString)", isDirectory: true)
        do {
            try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        } catch {
            let message = StemErrorReporter.wrap(step: "Creating separation work folder", error: error, context: staging.path)
            throw StemSeparationError.separationFailed(message)
        }
        defer {
            do {
                try fm.removeItem(at: staging)
            } catch {
                if fm.fileExists(atPath: staging.path) {
                    StemErrorReporter.logFailure(step: "Deleting separation work folder", error: error, context: staging.path)
                }
            }
        }

        let inputWAV = staging.appendingPathComponent("input-44k.wav")
        try await convertToModelInput(source: sourceURL, destination: inputWAV) { [weak self] fraction in
            self?.onMain {
                self?.separationProgress[trackId] = 0.05 * max(0, min(1, fraction))
            }
        }

        let inputSize: Int64
        do {
            let attrs = try fm.attributesOfItem(atPath: inputWAV.path)
            inputSize = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        } catch {
            let message = StemErrorReporter.wrap(step: "Checking converted audio file", error: error, context: inputWAV.path)
            throw StemSeparationError.conversionFailed(message)
        }
        guard inputSize > 44 else {
            let message = "The converted 44.1 kHz stereo WAV is empty (\(inputSize) bytes) at \(inputWAV.path)."
            StemErrorReporter.log(message)
            throw StemSeparationError.conversionFailed(message)
        }
        try checkStorage(requiredBytes: inputSize * 2 + 50 * 1024 * 1024)
        await MainActor.run { self.separationProgress[trackId] = 0.05 }

        let vocals = staging.appendingPathComponent("vocals.wav")
        let instruments = staging.appendingPathComponent("instruments.wav")
        let separator: AudioSeparator2
        do {
            separator = try AudioSeparator2(modelURL: modelURL)
        } catch {
            let message = StemErrorReporter.wrap(step: "Loading Spleeter model with AudioSeparator2", error: error, context: modelURL.path)
            throw StemSeparationError.invalidModel("Could not load the Spleeter model: \(message)")
        }
        StemErrorReporter.log("AudioSeparator2 loaded (window length: \(separator.windowLength) samples)")
        let outputs = Stems2(vocals: vocals, accompaniment: instruments)
        var lastCurrent = 0
        var lastTotal = 0
        do {
            for try await update in separator.separate(from: inputWAV, to: outputs) {
                try Task.checkCancellation()
                lastCurrent = update.current
                lastTotal = update.total
                let total = max(1, update.total)
                let fraction = min(1, max(0, Double(update.current) / Double(total)))
                await MainActor.run {
                    self.separationProgress[trackId] = 0.05 + 0.95 * fraction
                }
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            let message = StemErrorReporter.wrap(
                step: "Stem separation",
                error: error,
                context: "track \(trackId), progress \(lastCurrent)/\(lastTotal), input \(inputWAV.path)"
            )
            throw StemSeparationError.separationFailed(message)
        }

        try await verifyStemFile(vocals, label: "vocals.wav")
        try await verifyStemFile(instruments, label: "instruments.wav")
        do {
            try fm.removeItem(at: inputWAV)
        } catch {
            StemErrorReporter.logFailure(step: "Deleting temporary input WAV", error: error, context: inputWAV.path)
        }

        let dir = stemsDirectory(for: trackId)
        do {
            try fm.createDirectory(at: dir.deletingLastPathComponent(), withIntermediateDirectories: true)
            if fm.fileExists(atPath: dir.path) {
                try fm.removeItem(at: dir)
            }
            try fm.moveItem(at: staging, to: dir)
            try Data("ready".utf8).write(to: dir.appendingPathComponent("complete.marker"), options: .atomic)
        } catch {
            let message = StemErrorReporter.wrap(step: "Saving stems", error: error, context: dir.path)
            throw StemSeparationError.separationFailed(message)
        }
        StemErrorReporter.log("Separation finished for track \(trackId): \(dir.path)")
    }

    private func verifyStemFile(_ url: URL, label: String) async throws {
        var lastMessage = "\(label) was not written at \(url.path)."
        for attempt in 0..<20 {
            if attempt > 0 {
                do {
                    try await Task.sleep(nanoseconds: 50_000_000)
                } catch {
                    throw CancellationError()
                }
            }
            guard fm.fileExists(atPath: url.path) else { continue }
            let size = ((try? fm.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value ?? 0
            guard size > 44 else {
                lastMessage = "\(label) is empty or too small (\(size) bytes) at \(url.path)."
                continue
            }
            do {
                let file = try AVAudioFile(forReading: url)
                let format = file.processingFormat
                if file.length > 0, format.sampleRate > 0, format.channelCount > 0 {
                    StemErrorReporter.log("Verified \(label): \(file.length) frames, \(format.sampleRate) Hz, \(format.channelCount) ch")
                    return
                }
                lastMessage = "\(label) has zero frames or an invalid format at \(url.path)."
            } catch {
                lastMessage = "Could not open \(label) at \(url.path): \(StemErrorReporter.describe(error))"
            }
        }
        let message = "Stem output verification failed: \(lastMessage)"
        StemErrorReporter.log(message)
        throw StemSeparationError.separationFailed(message)
    }

    /// Converts any AVAudioFile-readable track to a 44.1 kHz stereo Float32 WAV,
    /// then closes and reopens it to confirm it is valid for AudioSeparator2.
    private func convertToModelInput(source: URL, destination: URL, progress: @escaping (Double) -> Void) async throws {
        let sourceURL = source
        let fixedURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Resonance/Audio")
            .appendingPathComponent(sourceURL.lastPathComponent)
        if fixedURL.standardizedFileURL != sourceURL.standardizedFileURL {
            StemErrorReporter.log("Using fixed source audio URL: provided=\(sourceURL.path), fixed=\(fixedURL.path)")
        }
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: fixedURL.path, isDirectory: &isDirectory), !isDirectory.boolValue else {
            let message = isDirectory.boolValue
                ? "Source audio path is a folder, not a file: \(fixedURL.path). Provided source: \(sourceURL.path)."
                : "Source audio file is missing at \(fixedURL.path). Provided source: \(sourceURL.path)."
            StemErrorReporter.log(message)
            throw StemSeparationError.conversionFailed(message)
        }
        let sourceSize: Int64
        do {
            let attrs = try fm.attributesOfItem(atPath: fixedURL.path)
            sourceSize = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        } catch {
            let message = StemErrorReporter.wrap(step: "Reading source audio attributes", error: error, context: fixedURL.path)
            throw StemSeparationError.conversionFailed(message)
        }
        guard sourceSize > 0 else {
            let message = "The audio source file is empty (0 bytes) at \(fixedURL.path)."
            StemErrorReporter.log(message)
            throw StemSeparationError.conversionFailed(message)
        }

        let inputFile: AVAudioFile
        do {
            inputFile = try AVAudioFile(forReading: fixedURL)
        } catch {
            let message = StemErrorReporter.wrap(step: "Opening source audio with AVAudioFile", error: error, context: fixedURL.path)
            throw StemSeparationError.conversionFailed(message)
        }
        let inputFormat = inputFile.processingFormat
        let totalFrames = inputFile.length
        StemErrorReporter.log("Opened source audio: \(fixedURL.lastPathComponent), \(inputFormat.sampleRate) Hz, \(inputFormat.channelCount) ch, format \(inputFormat.commonFormat.rawValue), frames \(totalFrames)")
        guard totalFrames > 0 else {
            let message = "The audio file has zero frames: \(fixedURL.path)."
            StemErrorReporter.log(message)
            throw StemSeparationError.conversionFailed(message)
        }
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            let message = "The audio file has an invalid format (\(inputFormat.sampleRate) Hz, \(inputFormat.channelCount) channels) at \(fixedURL.path)."
            StemErrorReporter.log(message)
            throw StemSeparationError.conversionFailed(message)
        }

        guard let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 44100,
            channels: 2,
            interleaved: false
        ) else {
            let message = "Could not create the 44.1 kHz stereo Float32 target format."
            StemErrorReporter.log(message)
            throw StemSeparationError.conversionFailed(message)
        }

        if fm.fileExists(atPath: destination.path) {
            do {
                try fm.removeItem(at: destination)
            } catch {
                let message = StemErrorReporter.wrap(step: "Removing old temporary WAV", error: error, context: destination.path)
                throw StemSeparationError.conversionFailed(message)
            }
        }
        let outputSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 44100.0,
            AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
        let outputFile: AVAudioFile
        do {
            outputFile = try AVAudioFile(
                forWriting: destination,
                settings: outputSettings,
                commonFormat: .pcmFormatFloat32,
                interleaved: false
            )
        } catch {
            let message = StemErrorReporter.wrap(step: "Creating temporary 44.1 kHz stereo WAV", error: error, context: destination.path)
            throw StemSeparationError.conversionFailed(message)
        }

        let sourceChannels = Int(inputFormat.channelCount)
        let needsStereoMapping = sourceChannels != 2
        let feedFormat: AVAudioFormat
        if needsStereoMapping {
            guard let stereoSourceFormat = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: inputFormat.sampleRate,
                channels: 2,
                interleaved: false
            ) else {
                let message = "Could not create a stereo \(inputFormat.sampleRate) Hz input format."
                StemErrorReporter.log(message)
                throw StemSeparationError.conversionFailed(message)
            }
            feedFormat = stereoSourceFormat
        } else {
            feedFormat = inputFormat
        }
        guard let converter = AVAudioConverter(from: feedFormat, to: targetFormat) else {
            let message = "Could not create an AVAudioConverter from \(inputFormat.sampleRate) Hz \(sourceChannels) ch to 44.1 kHz stereo."
            StemErrorReporter.log(message)
            throw StemSeparationError.conversionFailed(message)
        }
        converter.sampleRateConverterQuality = AVAudioQuality.high.rawValue

        let chunkFrames: AVAudioFrameCount = 16384
        guard let rawBuffer = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: chunkFrames) else {
            let message = "Could not allocate the source audio buffer."
            StemErrorReporter.log(message)
            throw StemSeparationError.conversionFailed(message)
        }
        var stereoBuffer: AVAudioPCMBuffer?
        if needsStereoMapping {
            guard let buffer = AVAudioPCMBuffer(pcmFormat: feedFormat, frameCapacity: chunkFrames) else {
                let message = "Could not allocate the stereo mapping buffer."
                StemErrorReporter.log(message)
                throw StemSeparationError.conversionFailed(message)
            }
            stereoBuffer = buffer
        }
        let ratio = targetFormat.sampleRate / max(1, feedFormat.sampleRate)
        let calculatedCapacity = Double(chunkFrames) * ratio + 4096
        let outputCapacity = AVAudioFrameCount(max(4096, min(500_000, calculatedCapacity)))
        guard let outputBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outputCapacity) else {
            let message = "Could not allocate the output audio buffer."
            StemErrorReporter.log(message)
            throw StemSeparationError.conversionFailed(message)
        }

        let feedState = AudioFeedState()
        let inputBlock: AVAudioConverterInputBlock = { requestedFrames, outStatus in
            if feedState.finished {
                outStatus.pointee = .endOfStream
                return nil
            }
            let count = max(1, min(Int(requestedFrames), Int(chunkFrames)))
            do {
                try inputFile.read(into: rawBuffer, frameCount: AVAudioFrameCount(count))
            } catch {
                feedState.readError = error
                feedState.finished = true
                outStatus.pointee = .endOfStream
                return nil
            }
            let frames = Int(rawBuffer.frameLength)
            if frames == 0 {
                feedState.finished = true
                outStatus.pointee = .endOfStream
                return nil
            }
            if let stereoBuffer {
                stereoBuffer.frameLength = AVAudioFrameCount(frames)
                guard let src = rawBuffer.floatChannelData, let dst = stereoBuffer.floatChannelData else {
                    feedState.readError = StemSeparationError.conversionFailed("Audio buffer has no Float32 channel data.")
                    feedState.finished = true
                    outStatus.pointee = .endOfStream
                    return nil
                }
                let byteCount = frames * MemoryLayout<Float>.size
                if sourceChannels == 1 {
                    memcpy(dst[0], src[0], byteCount)
                    memcpy(dst[1], src[0], byteCount)
                } else {
                    memcpy(dst[0], src[0], byteCount)
                    memcpy(dst[1], src[1], byteCount)
                }
                feedState.framesRead += AVAudioFramePosition(frames)
                outStatus.pointee = .haveData
                return stereoBuffer
            } else {
                feedState.framesRead += AVAudioFramePosition(frames)
                outStatus.pointee = .haveData
                return rawBuffer
            }
        }

        var totalOutputFrames: AVAudioFramePosition = 0
        var lastReportedFraction = -1.0
        var iterations = 0
        while true {
            try Task.checkCancellation()
            iterations += 1
            if iterations > 5_000_000 {
                let message = "Audio conversion did not finish after \(iterations) steps for \(fixedURL.lastPathComponent)."
                StemErrorReporter.log(message)
                throw StemSeparationError.conversionFailed(message)
            }
            outputBuffer.frameLength = 0
            var conversionError: NSError?
            let status = converter.convert(to: outputBuffer, error: &conversionError, withInputFrom: inputBlock)
            if let readError = feedState.readError {
                let message = StemErrorReporter.wrap(step: "Reading source audio during conversion", error: readError, context: fixedURL.path)
                throw StemSeparationError.conversionFailed(message)
            }
            if let conversionError {
                let message = StemErrorReporter.wrap(step: "Converting audio to 44.1 kHz stereo", error: conversionError, context: fixedURL.path)
                throw StemSeparationError.conversionFailed(message)
            }
            if status == .error {
                let message = "AVAudioConverter returned an error without an NSError while converting \(fixedURL.path)."
                StemErrorReporter.log(message)
                throw StemSeparationError.conversionFailed(message)
            }
            if outputBuffer.frameLength > 0 {
                do {
                    try outputFile.write(from: outputBuffer)
                } catch {
                    let message = StemErrorReporter.wrap(step: "Writing converted WAV", error: error, context: destination.path)
                    throw StemSeparationError.conversionFailed(message)
                }
                totalOutputFrames += AVAudioFramePosition(outputBuffer.frameLength)
                let fraction = min(1, max(0, Double(feedState.framesRead) / Double(totalFrames)))
                if fraction - lastReportedFraction >= 0.005 {
                    lastReportedFraction = fraction
                    progress(fraction)
                }
            }
            if status == .endOfStream {
                break
            }
            if status == .inputRanDry && outputBuffer.frameLength == 0 && feedState.finished {
                break
            }
        }

        if totalOutputFrames == 0 {
            let message = "Audio conversion produced zero frames for \(fixedURL.lastPathComponent)."
            StemErrorReporter.log(message)
            throw StemSeparationError.conversionFailed(message)
        }
        outputFile.close()
        progress(1.0)

        let checkSize: Int64
        do {
            let attrs = try fm.attributesOfItem(atPath: destination.path)
            checkSize = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        } catch {
            let message = StemErrorReporter.wrap(step: "Checking converted WAV size", error: error, context: destination.path)
            throw StemSeparationError.conversionFailed(message)
        }
        guard checkSize > 44 else {
            let message = "The converted WAV is empty (\(checkSize) bytes) at \(destination.path)."
            StemErrorReporter.log(message)
            throw StemSeparationError.conversionFailed(message)
        }
        let verifiedFile: AVAudioFile
        do {
            verifiedFile = try AVAudioFile(forReading: destination)
        } catch {
            let message = StemErrorReporter.wrap(step: "Reopening converted WAV for verification", error: error, context: destination.path)
            throw StemSeparationError.conversionFailed(message)
        }
        let verifiedFormat = verifiedFile.processingFormat
        guard verifiedFile.length > 0 else {
            let message = "The converted WAV has zero frames at \(destination.path)."
            StemErrorReporter.log(message)
            throw StemSeparationError.conversionFailed(message)
        }
        guard abs(verifiedFormat.sampleRate - 44100) < 0.5,
              verifiedFormat.channelCount == 2,
              verifiedFormat.commonFormat == .pcmFormatFloat32 else {
            let message = "The converted WAV has an unexpected format (\(verifiedFormat.sampleRate) Hz, \(verifiedFormat.channelCount) ch, format \(verifiedFormat.commonFormat.rawValue)) at \(destination.path)."
            StemErrorReporter.log(message)
            throw StemSeparationError.conversionFailed(message)
        }
        StemErrorReporter.log("Converted input verified: \(verifiedFile.length) frames, 44100 Hz, 2 ch, Float32, \(checkSize) bytes")
    }

    private func checkStorage(requiredBytes: Int64) throws {
        let values = try? stemModelsDirectory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        if let available = values?.volumeAvailableCapacityForImportantUsage, available < requiredBytes {
            let needed = ByteCountFormatter.string(fromByteCount: requiredBytes, countStyle: .file)
            let message = "Not enough free storage. About \(needed) is needed."
            StemErrorReporter.log(message)
            throw StemSeparationError.lowStorage(message)
        }
    }

    // MARK: Cache cleanup

    func removeStems(for trackId: String) {
        onMain {
            self.separationTasks[trackId]?.cancel()
            self.separationTasks[trackId] = nil
            self.separatingTracks.remove(trackId)
            self.separationProgress[trackId] = nil
            self.separationErrors[trackId] = nil
            self.readyTracks.remove(trackId)
            try? self.fm.removeItem(at: self.stemsDirectory(for: trackId))
        }
    }

    func removeAllStems() {
        onMain {
            for (_, task) in self.separationTasks { task.cancel() }
            self.separationTasks.removeAll()
            self.separatingTracks.removeAll()
            self.separationProgress.removeAll()
            self.separationErrors.removeAll()
            self.readyTracks.removeAll()
            if let items = try? self.fm.contentsOfDirectory(at: self.separatedStemsDirectory, includingPropertiesForKeys: nil) {
                for item in items { try? self.fm.removeItem(at: item) }
            }
        }
    }

    private func onMain(_ block: @escaping () -> Void) {
        if Thread.isMainThread {
            block()
        } else {
            DispatchQueue.main.async(execute: block)
        }
    }
}

// MARK: - Conversion feed state

private final class AudioFeedState {
    var finished = false
    var readError: Error?
    var framesRead: AVAudioFramePosition = 0
}

// MARK: - Download delegate

private final class DownloadCoordinator: NSObject, URLSessionDownloadDelegate {
    private let progress: (Double) -> Void
    private let completion: (Result<URL, Error>) -> Void
    private var session: URLSession?
    private var finished = false

    init(progress: @escaping (Double) -> Void, completion: @escaping (Result<URL, Error>) -> Void) {
        self.progress = progress
        self.completion = completion
    }

    func start(url: URL) {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 600
        let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        self.session = session
        StemErrorReporter.log("Starting model download from \(url.absoluteString)")
        session.downloadTask(with: url).resume()
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        guard totalBytesExpectedToWrite > 0 else { return }
        progress(min(1, max(0, Double(totalBytesWritten) / Double(totalBytesExpectedToWrite))))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let http = downloadTask.response as? HTTPURLResponse else {
            finish(.failure(StemSeparationError.downloadFailed("The model server returned no HTTP response for \(downloadTask.originalRequest?.url?.absoluteString ?? "unknown URL").")))
            return
        }
        let contentType = http.value(forHTTPHeaderField: "Content-Type") ?? "unknown"
        let finalURL = http.url?.absoluteString ?? "unknown URL"
        guard http.statusCode == 200 else {
            let message = "The model server returned HTTP \(http.statusCode) for \(finalURL)."
            StemErrorReporter.log(message)
            finish(.failure(StemSeparationError.downloadFailed(message)))
            return
        }

        let headerData: Data
        do {
            let handle = try FileHandle(forReadingFrom: location)
            defer { try? handle.close() }
            headerData = try handle.read(upToCount: 200) ?? Data()
        } catch {
            let message = StemErrorReporter.wrap(step: "Inspecting downloaded model file", error: error, context: location.path)
            finish(.failure(StemSeparationError.downloadFailed(message)))
            return
        }
        let magic = Array(headerData.prefix(4))
        guard magic == [0x50, 0x4B, 0x03, 0x04] else {
            let preview = String(data: headerData.prefix(120), encoding: .utf8)?
                .replacingOccurrences(of: "\n", with: " ")
                .replacingOccurrences(of: "\r", with: " ") ?? "<binary>"
            let message = "The model server did not return a ZIP archive (HTTP \(http.statusCode), content-type: \(contentType), starts with: \"\(preview)\"). URL: \(finalURL)"
            StemErrorReporter.log(message)
            finish(.failure(StemSeparationError.downloadFailed(message)))
            return
        }

        let fm = FileManager.default
        let size = ((try? fm.attributesOfItem(atPath: location.path))?[.size] as? NSNumber)?.int64Value ?? 0
        guard size > StemSeparationManager.minimumArchiveBytes else {
            let message = "Downloaded model archive is empty or too small (\(size) bytes) from \(finalURL)."
            StemErrorReporter.log(message)
            finish(.failure(StemSeparationError.downloadFailed(message)))
            return
        }

        let destination = fm.temporaryDirectory.appendingPathComponent("spleeter-model-\(UUID().uuidString).zip")
        do {
            try? fm.removeItem(at: destination)
            try fm.moveItem(at: location, to: destination)
            StemErrorReporter.log("Model download completed: HTTP \(http.statusCode), content-type \(contentType), \(size) bytes, final URL \(finalURL)")
            finish(.success(destination))
        } catch {
            let message = StemErrorReporter.wrap(step: "Moving downloaded model archive", error: error, context: destination.path)
            finish(.failure(StemSeparationError.downloadFailed(message)))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            let message = StemErrorReporter.wrap(
                step: "Model download",
                error: error,
                context: task.originalRequest?.url?.absoluteString ?? "unknown URL"
            )
            finish(.failure(StemSeparationError.downloadFailed(message)))
        }
    }

    private func finish(_ result: Result<URL, Error>) {
        guard !finished else { return }
        finished = true
        session?.invalidateAndCancel()
        session = nil
        completion(result)
    }
}

// MARK: - Minimal ZIP extractor

/// Extracts stored or deflated ZIP entries with Apple's Compression framework.
/// The Spleeter model release is a standard ZIP archive with a single .mlmodelc folder.
private enum ZipExtractor {
    static func unzip(_ zipURL: URL, to destination: URL) throws {
        let data: Data
        do {
            data = try Data(contentsOf: zipURL)
        } catch {
            let message = StemErrorReporter.wrap(step: "Reading model archive", error: error, context: zipURL.path)
            throw StemSeparationError.downloadFailed(message)
        }
        let bytes = [UInt8](data)
        guard bytes.count >= 22 else {
            let message = "The model archive is empty or damaged (\(bytes.count) bytes)."
            StemErrorReporter.log(message)
            throw StemSeparationError.downloadFailed(message)
        }
        var eocd = -1
        let minPosition = max(0, bytes.count - 65557)
        var scan = bytes.count - 22
        while scan >= minPosition {
            if bytes[scan] == 0x50, bytes[scan + 1] == 0x4b, bytes[scan + 2] == 0x05, bytes[scan + 3] == 0x06 {
                eocd = scan
                break
            }
            scan -= 1
        }
        guard eocd >= 0 else {
            let message = "The model archive is not a valid ZIP file."
            StemErrorReporter.log(message)
            throw StemSeparationError.downloadFailed(message)
        }
        let totalEntries = Int(u16(bytes, eocd + 10))
        let centralSize = Int(u32(bytes, eocd + 12))
        let centralOffset = Int(u32(bytes, eocd + 16))
        guard centralOffset >= 0, centralSize >= 0, centralOffset + centralSize <= bytes.count else {
            let message = "The model archive directory is damaged."
            StemErrorReporter.log(message)
            throw StemSeparationError.downloadFailed(message)
        }
        let fm = FileManager.default
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        var position = centralOffset
        for _ in 0..<totalEntries {
            guard position + 46 <= bytes.count, u32(bytes, position) == 0x02014b50 else {
                let message = "The model archive directory is damaged at entry offset \(position)."
                StemErrorReporter.log(message)
                throw StemSeparationError.downloadFailed(message)
            }
            let method = Int(u16(bytes, position + 10))
            let compressedSize = Int(u32(bytes, position + 20))
            let uncompressedSize = Int(u32(bytes, position + 24))
            let nameLength = Int(u16(bytes, position + 28))
            let extraLength = Int(u16(bytes, position + 30))
            let commentLength = Int(u16(bytes, position + 32))
            let localOffset = Int(u32(bytes, position + 42))
            guard position + 46 + nameLength + extraLength + commentLength <= bytes.count else {
                let message = "The model archive directory is damaged: entry name extends past the archive."
                StemErrorReporter.log(message)
                throw StemSeparationError.downloadFailed(message)
            }
            let nameBytes = bytes[(position + 46)..<(position + 46 + nameLength)]
            let name = String(decoding: nameBytes, as: UTF8.self)
            position += 46 + nameLength + extraLength + commentLength

            let components = name.split(separator: "/").map(String.init)
            guard !name.hasPrefix("/"), !components.contains("..") else {
                let message = "The model archive contains an unsafe path: \(name)"
                StemErrorReporter.log(message)
                throw StemSeparationError.downloadFailed(message)
            }
            let target = destination.appendingPathComponent(name)
            if name.hasSuffix("/") {
                try fm.createDirectory(at: target, withIntermediateDirectories: true)
                continue
            }
            guard localOffset >= 0, localOffset + 30 <= bytes.count, u32(bytes, localOffset) == 0x04034b50 else {
                let message = "The model archive entry is damaged: \(name)"
                StemErrorReporter.log(message)
                throw StemSeparationError.downloadFailed(message)
            }
            let localNameLength = Int(u16(bytes, localOffset + 26))
            let localExtraLength = Int(u16(bytes, localOffset + 28))
            let dataStart = localOffset + 30 + localNameLength + localExtraLength
            guard dataStart + compressedSize <= bytes.count else {
                let message = "The model archive entry data is damaged: \(name)"
                StemErrorReporter.log(message)
                throw StemSeparationError.downloadFailed(message)
            }
            let compressed = Array(bytes[dataStart..<(dataStart + compressedSize)])
            let output: Data
            if method == 0 {
                output = Data(compressed)
            } else if method == 8 {
                output = try inflate(compressed, expectedSize: uncompressedSize, name: name)
            } else {
                let message = "The model archive entry \(name) uses unsupported compression method \(method)."
                StemErrorReporter.log(message)
                throw StemSeparationError.downloadFailed(message)
            }
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try output.write(to: target, options: .atomic)
        }
    }

    private static func u16(_ bytes: [UInt8], _ offset: Int) -> UInt16 {
        UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
    }

    private static func u32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        UInt32(bytes[offset])
            | (UInt32(bytes[offset + 1]) << 8)
            | (UInt32(bytes[offset + 2]) << 16)
            | (UInt32(bytes[offset + 3]) << 24)
    }

    private static func inflate(_ input: [UInt8], expectedSize: Int, name: String) throws -> Data {
        if expectedSize == 0 { return Data() }
        var output = [UInt8](repeating: 0, count: expectedSize)
        let decoded = input.withUnsafeBufferPointer { source -> Int in
            output.withUnsafeMutableBufferPointer { destination -> Int in
                guard let sourceBase = source.baseAddress, let destinationBase = destination.baseAddress else { return 0 }
                return compression_decode_buffer(
                    destinationBase,
                    expectedSize,
                    sourceBase,
                    input.count,
                    nil,
                    COMPRESSION_ZLIB
                )
            }
        }
        guard decoded == expectedSize else {
            let message = "Could not decompress the model archive entry \(name): expected \(expectedSize) bytes, got \(decoded)."
            StemErrorReporter.log(message)
            throw StemSeparationError.downloadFailed(message)
        }
        return Data(output)
    }
}
