import Foundation
import SwiftUI
import Combine
import CoreML
import UIKit
import UniformTypeIdentifiers

enum StemModelState: Equatable {
    case notDownloaded
    case downloading(progress: Double)
    case compiling
    case ready
    case failed(String)
}

enum StemModelError: LocalizedError {
    case downloadFailed(String)
    case httpStatus(Int, String)
    case modelNotFound
    case compilationFailed(String)
    case unsupportedFile

    var errorDescription: String? {
        switch self {
        case .downloadFailed(let message):
            return "Could not download the vocal model: \(message)"
        case .httpStatus(let code, let file):
            return "Hugging Face returned HTTP \(code) while downloading \(file)."
        case .modelNotFound:
            return "No HTDemucs model was found."
        case .compilationFailed(let message):
            return "Could not compile the vocal model: \(message)"
        case .unsupportedFile:
            return "Pick an HTDemucs .mlpackage or .mlmodelc file."
        }
    }
}

/// Finds, downloads, imports and compiles the FP32 HTDemucs Core ML model.
/// Downloads come directly from the public Hugging Face repository
/// dexxdean/htdemucs-coreml. The model is stored in
/// Application Support/Models/HTDemucs. Compute units are always CPU + GPU.
@MainActor
final class StemModelManager: NSObject, ObservableObject {
    static let shared = StemModelManager()

    /// Public Hugging Face base URL of the HTDemucs_CoreML.mlpackage folder.
    static let modelBaseURLString = "https://huggingface.co/dexxdean/htdemucs-coreml/resolve/main/HTDemucs_CoreML.mlpackage/"
    static let packageDirectoryName = "HTDemucs_CoreML.mlpackage"
    static let compiledDirectoryName = "HTDemucs_CoreML.mlmodelc"

    struct ModelFileSpec {
        let relativePath: String
        let expectedSize: Int64

        var fileName: String { (relativePath as NSString).lastPathComponent }
    }

    /// The three files that make up HTDemucs_CoreML.mlpackage, in download order.
    static let modelFiles: [ModelFileSpec] = [
        ModelFileSpec(relativePath: "Manifest.json", expectedSize: 617),
        ModelFileSpec(relativePath: "Data/com.apple.CoreML/model.mlmodel", expectedSize: 42_821_996),
        ModelFileSpec(relativePath: "Data/com.apple.CoreML/weights/weight.bin", expectedSize: 378_366_080),
    ]

    static let maxDownloadAttempts = 3

    @Published private(set) var state: StemModelState = .notDownloaded
    @Published private(set) var modelURL: URL?

    private var activeDownloadTask: URLSessionDownloadTask?
    private var activeDelegate: ModelFileDownloadDelegate?
    private var isPreparing = false
    private var cancelRequested = false

    private struct PendingModelFile {
        let relativePath: String
        let fileName: String
        let expectedSize: Int64
        let destination: URL
        var completed: Bool
    }

    override init() {
        super.init()
        refreshStateFromDisk()
    }

    // MARK: Locations

    static var modelsDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Models/HTDemucs", isDirectory: true)
    }

    static var packageDirectoryURL: URL {
        modelsDirectory.appendingPathComponent(packageDirectoryName, isDirectory: true)
    }

    nonisolated static func makeModelConfiguration() -> MLModelConfiguration {
        let config = MLModelConfiguration()
        config.computeUnits = .cpuAndGPU
        return config
    }

    static func remoteURL(for relativePath: String) -> URL? {
        let encoded = relativePath
            .split(separator: "/", omittingEmptySubsequences: true)
            .map { String($0).addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? String($0) }
            .joined(separator: "/")
        return URL(string: modelBaseURLString + encoded)
    }

    private static func fileSize(at url: URL) -> Int64? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              (attributes[.type] as? FileAttributeType) == .typeRegular,
              let size = attributes[.size] as? NSNumber else { return nil }
        return size.int64Value
    }

    func refreshStateFromDisk() {
        if let ready = locateReadyModel() {
            modelURL = ready
            state = .ready
        } else if state != .compiling {
            modelURL = nil
            state = .notDownloaded
        }
    }

    private func bundledModelURL() -> URL? {
        let bundle = Bundle.main
        for ext in ["mlmodelc", "mlpackage"] {
            if let direct = bundle.url(forResource: "htdemucs", withExtension: ext) {
                return direct
            }
            let subdirectories: [String?] = [nil, "Models", "HTDemucs", "Models/HTDemucs"]
            for subdirectory in subdirectories {
                if let urls = bundle.urls(forResourcesWithExtension: ext, subdirectory: subdirectory),
                   let match = urls.first(where: { $0.lastPathComponent.lowercased().hasPrefix("htdemucs") }) ?? urls.first {
                    return match
                }
            }
        }
        return nil
    }

    private func findModel(in directory: URL, extension ext: String) -> URL? {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: directory.path, isDirectory: &isDir), isDir.boolValue else { return nil }
        guard let enumerator = fm.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return nil }
        var candidates: [URL] = []
        for case let url as URL in enumerator {
            if url.pathExtension.lowercased() == ext {
                candidates.append(url)
                if ext == "mlmodelc" {
                    enumerator.skipDescendants()
                }
            }
        }
        if let preferred = candidates.first(where: {
            let name = $0.lastPathComponent.lowercased()
            return name.contains("htdemucs") || name.contains("demucs")
        }) {
            return preferred
        }
        return candidates.first
    }

    private func locateReadyModel() -> URL? {
        let dir = Self.modelsDirectory
        let canonical = dir.appendingPathComponent(Self.compiledDirectoryName, isDirectory: true)
        if FileManager.default.fileExists(atPath: canonical.path) { return canonical }
        if let found = findModel(in: dir, extension: "mlmodelc") { return found }
        if let bundled = bundledModelURL(), bundled.pathExtension.lowercased() == "mlmodelc" {
            return bundled
        }
        return nil
    }

    private func locateLocalPackage() -> URL? {
        let dir = Self.modelsDirectory
        if let found = findModel(in: dir, extension: "mlpackage") { return found }
        if let bundled = bundledModelURL(), bundled.pathExtension.lowercased() == "mlpackage" {
            return bundled
        }
        return nil
    }

    // MARK: Ensure model

    /// Returns a compiled .mlmodelc URL. Uses a cached compiled model first,
    /// then a local .mlpackage (manual import, bundled or a previous download).
    /// Otherwise downloads the three HTDemucs_CoreML.mlpackage files from
    /// Hugging Face, compiles them and caches the compiled model.
    func ensureModel() async throws -> URL {
        if let ready = locateReadyModel() {
            modelURL = ready
            state = .ready
            return ready
        }
        guard !isPreparing else { throw StemModelError.modelNotFound }
        isPreparing = true
        cancelRequested = false
        defer {
            isPreparing = false
            cancelRequested = false
            activeDownloadTask = nil
            activeDelegate = nil
        }

        do {
            let compiled = try await prepareAndCompile()
            modelURL = compiled
            state = .ready
            return compiled
        } catch is CancellationError {
            resetCancelledState()
            throw CancellationError()
        } catch {
            if cancelRequested || Task.isCancelled {
                resetCancelledState()
                throw CancellationError()
            }
            let message = error.localizedDescription
            state = .failed(message)
            throw error
        }
    }

    private func resetCancelledState() {
        if case .downloading = state { state = .notDownloaded }
        if case .compiling = state { state = .notDownloaded }
    }

    private func prepareAndCompile() async throws -> URL {
        let canonicalPackage = Self.packageDirectoryURL
        if let local = locateLocalPackage() {
            let isCanonical = local.standardizedFileURL.path == canonicalPackage.standardizedFileURL.path
            if !isCanonical {
                return try await compileAndCache(packageURL: local, removeSource: false)
            }
        }
        try await downloadMissingFiles(to: canonicalPackage)
        if cancelRequested || Task.isCancelled { throw CancellationError() }
        return try await compileAndCache(packageURL: canonicalPackage, removeSource: false)
    }

    /// Cancels an active download or compilation. Finished files stay on disk
    /// and are reused on the next attempt. A cancelled download never compiles.
    func cancelPreparation() {
        cancelRequested = true
        activeDownloadTask?.cancel()
        activeDelegate?.cancel()
        activeDownloadTask = nil
        activeDelegate = nil
        resetCancelledState()
    }

    // MARK: Download

    private func setDownloadProgress(_ progress: Double) {
        guard !cancelRequested else { return }
        let clamped = max(0, min(1, progress))
        switch state {
        case .notDownloaded, .downloading:
            state = .downloading(progress: clamped)
        case .compiling, .ready, .failed:
            break
        }
    }

    private func downloadMissingFiles(to packageDirectory: URL) async throws {
        let fm = FileManager.default
        var items: [PendingModelFile] = Self.modelFiles.map { file in
            let destination = packageDirectory.appendingPathComponent(file.relativePath)
            let existing = Self.fileSize(at: destination)
            return PendingModelFile(
                relativePath: file.relativePath,
                fileName: file.fileName,
                expectedSize: file.expectedSize,
                destination: destination,
                completed: existing == file.expectedSize
            )
        }
        guard items.contains(where: { !$0.completed }) else { return }

        try fm.createDirectory(at: packageDirectory, withIntermediateDirectories: true)

        var completedBytes = items.filter(\.completed).reduce(Int64(0)) { $0 + $1.expectedSize }
        var totalExpected = items.reduce(Int64(0)) { $0 + $1.expectedSize }
        setDownloadProgress(totalExpected > 0 ? Double(completedBytes) / Double(totalExpected) : 0)

        for index in items.indices where !items[index].completed {
            if cancelRequested || Task.isCancelled { throw CancellationError() }
            let item = items[index]
            guard let url = Self.remoteURL(for: item.relativePath) else {
                throw StemModelError.downloadFailed("The model file URL is not valid.")
            }
            let baseCompleted = completedBytes
            let baseFileExpected = item.expectedSize
            let baseTotal = totalExpected
            let progressHandler: @Sendable (Int64, Int64) -> Void = { [weak self] received, expected in
                Task { @MainActor [weak self] in
                    guard let self, !self.cancelRequested else { return }
                    let fileExpected = expected > 0 ? expected : baseFileExpected
                    let total = baseTotal - baseFileExpected + fileExpected
                    guard total > 0 else { return }
                    let combined = baseCompleted + max(0, min(received, fileExpected))
                    self.setDownloadProgress(Double(combined) / Double(total))
                }
            }
            let tempURL = try await downloadFileWithRetry(url: url, item: item, onProgress: progressHandler)
            if cancelRequested || Task.isCancelled {
                try? fm.removeItem(at: tempURL)
                throw CancellationError()
            }
            let destination = item.destination
            do {
                try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                if fm.fileExists(atPath: destination.path) { try fm.removeItem(at: destination) }
                do {
                    try fm.moveItem(at: tempURL, to: destination)
                } catch {
                    try fm.copyItem(at: tempURL, to: destination)
                    try? fm.removeItem(at: tempURL)
                }
            } catch {
                try? fm.removeItem(at: tempURL)
                throw StemModelError.downloadFailed("Could not save \(item.fileName): \(error.localizedDescription)")
            }
            let actualSize = Self.fileSize(at: destination) ?? item.expectedSize
            completedBytes = baseCompleted + actualSize
            totalExpected = baseTotal - baseFileExpected + actualSize
            items[index].completed = true
            setDownloadProgress(totalExpected > 0 ? Double(completedBytes) / Double(totalExpected) : 0)
        }
    }

    /// Retries one file on network errors only. HTTP status errors fail at once.
    private func downloadFileWithRetry(
        url: URL,
        item: PendingModelFile,
        onProgress: @escaping @Sendable (Int64, Int64) -> Void
    ) async throws -> URL {
        var lastError = StemModelError.downloadFailed("Unknown error.")
        for attempt in 1...Self.maxDownloadAttempts {
            if cancelRequested || Task.isCancelled { throw CancellationError() }
            do {
                return try await downloadFile(url: url, fileName: item.fileName, onProgress: onProgress)
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as StemModelError {
                throw error
            } catch let error as URLError where error.code == .cancelled {
                throw CancellationError()
            } catch {
                lastError = .downloadFailed("\(item.fileName): \(error.localizedDescription)")
                if attempt < Self.maxDownloadAttempts {
                    do {
                        try await Task.sleep(nanoseconds: UInt64(attempt) * 1_500_000_000)
                    } catch {
                        throw CancellationError()
                    }
                    if cancelRequested || Task.isCancelled { throw CancellationError() }
                }
            }
        }
        throw lastError
    }

    private func downloadFile(
        url: URL,
        fileName: String,
        onProgress: @escaping @Sendable (Int64, Int64) -> Void
    ) async throws -> URL {
        try Task.checkCancellation()
        if cancelRequested { throw CancellationError() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL, Error>) in
                let delegate = ModelFileDownloadDelegate(
                    fileName: fileName,
                    onProgress: onProgress,
                    onFinish: { [weak self] result in
                        Task { @MainActor [weak self] in
                            guard let self else {
                                switch result {
                                case .success(let fileURL):
                                    continuation.resume(returning: fileURL)
                                case .failure(let error):
                                    continuation.resume(throwing: error)
                                }
                                return
                            }
                            self.activeDelegate = nil
                            self.activeDownloadTask = nil
                            if self.cancelRequested {
                                if case .success(let fileURL) = result {
                                    try? FileManager.default.removeItem(at: fileURL)
                                }
                                continuation.resume(throwing: CancellationError())
                                return
                            }
                            switch result {
                            case .success(let fileURL):
                                continuation.resume(returning: fileURL)
                            case .failure(let error):
                                continuation.resume(throwing: error)
                            }
                        }
                    }
                )
                self.activeDelegate = delegate
                let request = URLRequest(url: url)
                self.activeDownloadTask = delegate.start(request: request)
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.cancelRequested = true
                self.activeDownloadTask?.cancel()
                self.activeDelegate?.cancel()
            }
        }
    }

    // MARK: Compile and cache

    private func compileAndCache(packageURL: URL, removeSource: Bool) async throws -> URL {
        state = .compiling
        let compiledTemp: URL
        do {
            compiledTemp = try await Task.detached(priority: .userInitiated) {
                try MLModel.compileModel(at: packageURL)
            }.value
        } catch {
            throw StemModelError.compilationFailed(error.localizedDescription)
        }
        defer { try? FileManager.default.removeItem(at: compiledTemp) }
        if cancelRequested || Task.isCancelled { throw CancellationError() }
        let dir = Self.modelsDirectory
        let fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let dest = dir.appendingPathComponent(Self.compiledDirectoryName, isDirectory: true)
        if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
        do {
            try fm.copyItem(at: compiledTemp, to: dest)
        } catch {
            throw StemModelError.compilationFailed(error.localizedDescription)
        }
        let legacy = dir.appendingPathComponent("htdemucs.mlmodelc", isDirectory: true)
        if fm.fileExists(atPath: legacy.path) { try? fm.removeItem(at: legacy) }
        if removeSource { try? fm.removeItem(at: packageURL) }
        return dest
    }

    // MARK: Manual import

    /// Copies a picked HTDemucs .mlpackage or .mlmodelc into
    /// Application Support/Models/HTDemucs, then compiles it if needed.
    @discardableResult
    func importModel(from url: URL) async throws -> URL {
        cancelRequested = false
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let fm = FileManager.default
        let dir = Self.modelsDirectory
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            state = .compiling
            let model: URL
            let ext = url.pathExtension.lowercased()
            if ext == "mlmodelc" {
                let dest = dir.appendingPathComponent(Self.compiledDirectoryName, isDirectory: true)
                if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
                try fm.copyItem(at: url, to: dest)
                model = dest
            } else if ext == "mlpackage" {
                let staged = dir.appendingPathComponent("htdemucs.mlpackage", isDirectory: true)
                if fm.fileExists(atPath: staged.path) { try fm.removeItem(at: staged) }
                try fm.copyItem(at: url, to: staged)
                model = try await compileAndCache(packageURL: staged, removeSource: true)
            } else {
                throw StemModelError.unsupportedFile
            }
            modelURL = model
            state = .ready
            return model
        } catch is CancellationError {
            resetCancelledState()
            throw CancellationError()
        } catch {
            let message = error.localizedDescription
            state = .failed(message)
            throw error
        }
    }
}

// MARK: - Per-file download delegate

private final class ModelFileDownloadDelegate: NSObject, URLSessionDownloadDelegate {
    private let fileName: String
    private let onProgress: @Sendable (Int64, Int64) -> Void
    private let onFinish: @Sendable (Result<URL, Error>) -> Void
    private var session: URLSession?
    private var completed = false
    private let lock = NSLock()

    init(
        fileName: String,
        onProgress: @escaping @Sendable (Int64, Int64) -> Void,
        onFinish: @escaping @Sendable (Result<URL, Error>) -> Void
    ) {
        self.fileName = fileName
        self.onProgress = onProgress
        self.onFinish = onFinish
    }

    func start(request: URLRequest) -> URLSessionDownloadTask {
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 3600
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        self.session = session
        let task = session.downloadTask(with: request)
        task.resume()
        return task
    }

    func cancel() {
        finish(.failure(CancellationError()))
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        onProgress(totalBytesWritten, totalBytesExpectedToWrite)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let response = downloadTask.response as? HTTPURLResponse else {
            finish(.failure(StemModelError.downloadFailed("The server response for \(fileName) was not valid.")))
            return
        }
        guard (200...299).contains(response.statusCode) else {
            finish(.failure(StemModelError.httpStatus(response.statusCode, fileName)))
            return
        }
        let fm = FileManager.default
        let staged = fm.temporaryDirectory.appendingPathComponent("htdemucs-\(UUID().uuidString).part")
        do {
            if fm.fileExists(atPath: staged.path) { try fm.removeItem(at: staged) }
            try fm.moveItem(at: location, to: staged)
            finish(.success(staged))
        } catch {
            finish(.failure(error))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return }
        finish(.failure(error))
    }

    private func finish(_ result: Result<URL, Error>) {
        lock.lock()
        if completed {
            lock.unlock()
            if case .success(let url) = result { try? FileManager.default.removeItem(at: url) }
            return
        }
        completed = true
        lock.unlock()
        session?.invalidateAndCancel()
        session = nil
        onFinish(result)
    }
}

// MARK: - Document picker for manual model import

struct StemModelDocumentPicker: UIViewControllerRepresentable {
    var onPick: (URL) -> Void
    var onCancel: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onPick: onPick, onCancel: onCancel)
    }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        var types: [UTType] = []
        if let mlpackage = UTType(filenameExtension: "mlpackage") { types.append(mlpackage) }
        if let mlmodelc = UTType(filenameExtension: "mlmodelc") { types.append(mlmodelc) }
        types.append(.data)
        types.append(.folder)
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: types, asCopy: true)
        picker.allowsMultipleSelection = false
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPick: (URL) -> Void
        let onCancel: () -> Void

        init(onPick: @escaping (URL) -> Void, onCancel: @escaping () -> Void) {
            self.onPick = onPick
            self.onCancel = onCancel
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            if let url = urls.first {
                onPick(url)
            } else {
                onCancel()
            }
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            onCancel()
        }
    }
}
