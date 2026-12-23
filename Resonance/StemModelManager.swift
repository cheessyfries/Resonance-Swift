import Foundation
import SwiftUI
import Combine
import CoreML
import Compression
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
    case noDownloadURL
    case downloadFailed(String)
    case archiveInvalid
    case modelNotFound
    case compilationFailed(String)
    case unsupportedFile

    var errorDescription: String? {
        switch self {
        case .noDownloadURL:
            return "No vocal model download URL is set."
        case .downloadFailed(let message):
            return "Could not download the vocal model: \(message)"
        case .archiveInvalid:
            return "The vocal model archive is not valid."
        case .modelNotFound:
            return "No HTDemucs model was found in the archive."
        case .compilationFailed(let message):
            return "Could not compile the vocal model: \(message)"
        case .unsupportedFile:
            return "Pick an htdemucs.mlpackage, htdemucs.mlmodelc or zip file."
        }
    }
}

/// Finds, downloads, imports and compiles the FP32 HTDemucs Core ML model.
/// The model is stored in Application Support/Models/HTDemucs. No model file is
/// shipped in the repository. Compute units are always CPU + GPU.
@MainActor
final class StemModelManager: NSObject, ObservableObject {
    static let shared = StemModelManager()

    /// Optional HTTPS URL of a zip archive that contains htdemucs.mlpackage or
    /// htdemucs.mlmodelc. Leave empty to rely on the bundle or manual import.
    static let modelDownloadURLString = ""

    static let maxDownloadAttempts = 3

    @Published private(set) var state: StemModelState = .notDownloaded
    @Published private(set) var modelURL: URL?

    private var downloadTask: URLSessionDownloadTask?
    private var downloadDelegate: ModelDownloadDelegate?
    private var isPreparing = false
    private var cancelRequested = false

    override init() {
        super.init()
        refreshStateFromDisk()
    }

    // MARK: Locations

    static var modelsDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Models/HTDemucs", isDirectory: true)
    }

    nonisolated static func makeModelConfiguration() -> MLModelConfiguration {
        let config = MLModelConfiguration()
        config.computeUnits = .cpuAndGPU
        return config
    }

    var hasConfiguredDownloadURL: Bool {
        configuredDownloadURL() != nil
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

    private func configuredDownloadURL() -> URL? {
        let raw = Self.modelDownloadURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty, let url = URL(string: raw) else { return nil }
        let scheme = url.scheme?.lowercased() ?? ""
        guard scheme == "https" || scheme == "http" else { return nil }
        return url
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
        let canonical = dir.appendingPathComponent("htdemucs.mlmodelc", isDirectory: true)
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

    /// Returns a compiled .mlmodelc URL. Compiles a local .mlpackage first. If no
    /// model exists and no download URL is set, throws StemModelError.noDownloadURL.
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
        }

        if let package = locateLocalPackage() {
            do {
                let compiled = try await compileAndCache(packageURL: package, removeSource: false)
                modelURL = compiled
                state = .ready
                return compiled
            } catch {
                if configuredDownloadURL() == nil {
                    let message = error.localizedDescription
                    state = .failed(message)
                    throw error
                }
            }
        }

        guard let url = configuredDownloadURL() else {
            state = .notDownloaded
            throw StemModelError.noDownloadURL
        }

        var lastError: Error = StemModelError.downloadFailed("Unknown error.")
        for attempt in 1...Self.maxDownloadAttempts {
            if cancelRequested || Task.isCancelled { throw CancellationError() }
            do {
                let archiveURL = try await downloadArchive(from: url)
                if cancelRequested || Task.isCancelled {
                    try? FileManager.default.removeItem(at: archiveURL)
                    throw CancellationError()
                }
                let model = try await extractAndCompile(archiveURL: archiveURL)
                modelURL = model
                state = .ready
                return model
            } catch is CancellationError {
                state = .notDownloaded
                throw CancellationError()
            } catch {
                lastError = error
                if cancelRequested || Task.isCancelled {
                    state = .notDownloaded
                    throw CancellationError()
                }
                if attempt < Self.maxDownloadAttempts {
                    let delay = UInt64(attempt) * 1_500_000_000
                    try? await Task.sleep(nanoseconds: delay)
                }
            }
        }
        let message = lastError.localizedDescription
        state = .failed(message)
        throw lastError
    }

    /// Cancels an active download or preparation and resets the state.
    func cancelPreparation() {
        cancelRequested = true
        downloadTask?.cancel()
        downloadDelegate?.cancel()
        downloadDelegate = nil
        downloadTask = nil
        if case .downloading = state { state = .notDownloaded }
        if case .compiling = state { state = .notDownloaded }
    }

    // MARK: Download

    private func downloadArchive(from url: URL) async throws -> URL {
        try Task.checkCancellation()
        if cancelRequested { throw CancellationError() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL, Error>) in
                let delegate = ModelDownloadDelegate(
                    onProgress: { [weak self] progress in
                        Task { @MainActor [weak self] in
                            guard let self, case .downloading = self.state, !self.cancelRequested else { return }
                            if progress >= 0 {
                                self.state = .downloading(progress: min(0.98, max(0, progress)))
                            }
                        }
                    },
                    onFinish: { [weak self] result in
                        Task { @MainActor [weak self] in
                            guard let self else {
                                if case .success(let fileURL) = result {
                                    continuation.resume(returning: fileURL)
                                } else if case .failure(let error) = result {
                                    continuation.resume(throwing: error)
                                }
                                return
                            }
                            self.downloadDelegate = nil
                            self.downloadTask = nil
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
                self.downloadDelegate = delegate
                self.state = .downloading(progress: 0)
                self.downloadTask = delegate.start(url: url)
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelRequested = true
                self?.downloadTask?.cancel()
                self?.downloadDelegate?.cancel()
            }
        }
    }

    private func extractAndCompile(archiveURL: URL) async throws -> URL {
        state = .compiling
        let dir = Self.modelsDirectory
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        do {
            _ = try await Task.detached(priority: .userInitiated) {
                try ZipArchiveExtractor.extract(archiveURL: archiveURL, to: dir)
                return dir
            }.value
        } catch {
            try? FileManager.default.removeItem(at: archiveURL)
            throw StemModelError.archiveInvalid
        }
        try? FileManager.default.removeItem(at: archiveURL)
        if cancelRequested || Task.isCancelled { throw CancellationError() }

        if let compiled = findModel(in: dir, extension: "mlmodelc") {
            return try cacheCompiledModel(from: compiled)
        }
        if let package = findModel(in: dir, extension: "mlpackage") {
            return try await compileAndCache(packageURL: package, removeSource: true)
        }
        throw StemModelError.modelNotFound
    }

    private func cacheCompiledModel(from source: URL) throws -> URL {
        let dir = Self.modelsDirectory
        let dest = dir.appendingPathComponent("htdemucs.mlmodelc", isDirectory: true)
        let fm = FileManager.default
        if source.standardizedFileURL.path == dest.standardizedFileURL.path { return dest }
        if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
        do {
            try fm.copyItem(at: source, to: dest)
        } catch {
            throw StemModelError.compilationFailed(error.localizedDescription)
        }
        return dest
    }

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
        if cancelRequested || Task.isCancelled { throw CancellationError() }
        let dir = Self.modelsDirectory
        let fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let dest = dir.appendingPathComponent("htdemucs.mlmodelc", isDirectory: true)
        if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
        do {
            try fm.copyItem(at: compiledTemp, to: dest)
        } catch {
            throw StemModelError.compilationFailed(error.localizedDescription)
        }
        if removeSource { try? fm.removeItem(at: packageURL) }
        return dest
    }

    // MARK: Manual import

    /// Copies a picked htdemucs.mlpackage, htdemucs.mlmodelc or zip archive into
    /// Application Support/Models/HTDemucs, then compiles it if needed.
    @discardableResult
    func importModel(from url: URL) async throws -> URL {
        cancelRequested = false
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let fm = FileManager.default
        let dir = Self.modelsDirectory
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        state = .compiling
        do {
            let model: URL
            let ext = url.pathExtension.lowercased()
            if ext == "mlmodelc" {
                let dest = dir.appendingPathComponent("htdemucs.mlmodelc", isDirectory: true)
                if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
                try fm.copyItem(at: url, to: dest)
                model = dest
            } else if ext == "mlpackage" {
                let staged = dir.appendingPathComponent("htdemucs.mlpackage", isDirectory: true)
                if fm.fileExists(atPath: staged.path) { try fm.removeItem(at: staged) }
                try fm.copyItem(at: url, to: staged)
                model = try await compileAndCache(packageURL: staged, removeSource: true)
            } else if ext == "zip" {
                let staged = fm.temporaryDirectory.appendingPathComponent("htdemucs-import-\(UUID().uuidString).zip")
                if fm.fileExists(atPath: staged.path) { try fm.removeItem(at: staged) }
                try fm.copyItem(at: url, to: staged)
                defer { try? fm.removeItem(at: staged) }
                model = try await extractAndCompile(archiveURL: staged)
            } else {
                throw StemModelError.unsupportedFile
            }
            modelURL = model
            state = .ready
            return model
        } catch {
            let message = error.localizedDescription
            state = .failed(message)
            throw error
        }
    }
}

// MARK: - Download delegate

private final class ModelDownloadDelegate: NSObject, URLSessionDownloadDelegate {
    private let onProgress: (Double) -> Void
    private let onFinish: (Result<URL, Error>) -> Void
    private var session: URLSession?
    private var completed = false
    private let lock = NSLock()

    init(onProgress: @escaping (Double) -> Void, onFinish: @escaping (Result<URL, Error>) -> Void) {
        self.onProgress = onProgress
        self.onFinish = onFinish
    }

    func start(url: URL) -> URLSessionDownloadTask {
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 3600
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        self.session = session
        let task = session.downloadTask(with: url)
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
        guard totalBytesExpectedToWrite > 0 else {
            onProgress(-1)
            return
        }
        onProgress(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        if let response = downloadTask.response as? HTTPURLResponse,
           !(200...299).contains(response.statusCode) {
            finish(.failure(StemModelError.downloadFailed("Server returned status \(response.statusCode).")))
            return
        }
        let fm = FileManager.default
        let staged = fm.temporaryDirectory.appendingPathComponent("htdemucs-download-\(UUID().uuidString).zip")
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

// MARK: - Small Process-free ZIP extractor

/// Reads a ZIP archive with Foundation and Apple's Compression framework.
/// Supports stored (method 0) and deflated (method 8) entries. Rejects unsafe paths.
enum ZipArchiveExtractor {
    enum ZipError: LocalizedError {
        case invalidArchive
        case unsupportedMethod(Int)
        case corruptEntry(String)
        case inflateFailed(String)

        var errorDescription: String? {
            switch self {
            case .invalidArchive: return "The zip archive is not valid."
            case .unsupportedMethod(let method): return "Unsupported zip compression method \(method)."
            case .corruptEntry(let name): return "The zip entry \(name) is corrupt."
            case .inflateFailed(let name): return "Could not decompress \(name)."
            }
        }
    }

    static func extract(archiveURL: URL, to destination: URL) throws {
        let data = try Data(contentsOf: archiveURL)
        let bytes = [UInt8](data)
        guard bytes.count >= 22 else { throw ZipError.invalidArchive }
        let fm = FileManager.default
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)

        guard let eocd = findEndOfCentralDirectory(bytes) else { throw ZipError.invalidArchive }
        let entryCount = Int(readUInt16(bytes, eocd + 10))
        let centralOffset = Int(readUInt32(bytes, eocd + 16))
        guard centralOffset >= 0, centralOffset < bytes.count else { throw ZipError.invalidArchive }

        var cursor = centralOffset
        for _ in 0..<entryCount {
            guard cursor + 46 <= bytes.count, readUInt32(bytes, cursor) == 0x02014b50 else {
                throw ZipError.invalidArchive
            }
            let method = Int(readUInt16(bytes, cursor + 10))
            let compressedSize = Int(readUInt32(bytes, cursor + 20))
            let uncompressedSize = Int(readUInt32(bytes, cursor + 24))
            let nameLength = Int(readUInt16(bytes, cursor + 28))
            let extraLength = Int(readUInt16(bytes, cursor + 30))
            let commentLength = Int(readUInt16(bytes, cursor + 32))
            let localOffset = Int(readUInt32(bytes, cursor + 42))
            guard cursor + 46 + nameLength <= bytes.count else { throw ZipError.invalidArchive }
            let nameData = Data(bytes[(cursor + 46)..<(cursor + 46 + nameLength)])
            let name = String(data: nameData, encoding: .utf8)
                ?? String(data: nameData, encoding: .isoLatin1)
                ?? ""
            cursor += 46 + nameLength + extraLength + commentLength
            guard !name.isEmpty else { continue }

            let safeComponents = name
                .replacingOccurrences(of: "\\", with: "/")
                .split(separator: "/")
                .map(String.init)
                .filter { !$0.isEmpty && $0 != "." && $0 != ".." }
            guard !safeComponents.isEmpty else { continue }
            if name.hasPrefix("/") { continue }
            let isDirectory = name.hasSuffix("/")
            let outputURL = safeComponents.reduce(destination) { $0.appendingPathComponent($1) }
            if isDirectory {
                try fm.createDirectory(at: outputURL, withIntermediateDirectories: true)
                continue
            }

            guard localOffset >= 0, localOffset + 30 <= bytes.count,
                  readUInt32(bytes, localOffset) == 0x04034b50 else { throw ZipError.invalidArchive }
            let localNameLength = Int(readUInt16(bytes, localOffset + 26))
            let localExtraLength = Int(readUInt16(bytes, localOffset + 28))
            let dataStart = localOffset + 30 + localNameLength + localExtraLength
            guard dataStart + compressedSize <= bytes.count else { throw ZipError.corruptEntry(name) }
            let payload = Array(bytes[dataStart..<(dataStart + compressedSize)])
            let output: [UInt8]
            if method == 0 {
                output = payload
            } else if method == 8 {
                output = try inflateRaw(payload, expectedSize: uncompressedSize, name: name)
            } else {
                throw ZipError.unsupportedMethod(method)
            }
            try fm.createDirectory(at: outputURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(output).write(to: outputURL, options: .atomic)
        }
    }

    private static func findEndOfCentralDirectory(_ bytes: [UInt8]) -> Int? {
        guard bytes.count >= 22 else { return nil }
        let minimum = max(0, bytes.count - 22 - 65_535)
        var index = bytes.count - 22
        while index >= minimum {
            if readUInt32(bytes, index) == 0x06054b50 { return index }
            index -= 1
        }
        return nil
    }

    private static func readUInt16(_ bytes: [UInt8], _ offset: Int) -> UInt16 {
        guard offset >= 0, offset + 2 <= bytes.count else { return 0 }
        return UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
    }

    private static func readUInt32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        guard offset >= 0, offset + 4 <= bytes.count else { return 0 }
        return UInt32(bytes[offset])
            | (UInt32(bytes[offset + 1]) << 8)
            | (UInt32(bytes[offset + 2]) << 16)
            | (UInt32(bytes[offset + 3]) << 24)
    }

    private static func inflateRaw(_ payload: [UInt8], expectedSize: Int, name: String) throws -> [UInt8] {
        if expectedSize == 0 { return [] }
        guard !payload.isEmpty else { throw ZipError.corruptEntry(name) }
        let destination = UnsafeMutablePointer<UInt8>.allocate(capacity: expectedSize)
        defer { destination.deallocate() }
        let decoded: Int = payload.withUnsafeBufferPointer { source in
            guard let base = source.baseAddress else { return 0 }
            return compression_decode_buffer(
                destination,
                expectedSize,
                base,
                payload.count,
                nil,
                COMPRESSION_ZLIB
            )
        }
        guard decoded > 0 else { throw ZipError.inflateFailed(name) }
        return Array(UnsafeBufferPointer(start: destination, count: decoded))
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
        types.append(.zip)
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
