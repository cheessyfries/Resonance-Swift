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
    /// It has a `magnitude` input and `vocalsMask` / `accompanimentMask` outputs.
    static let modelDownloadURL = URL(string: "https://github.com/jiyimeta/swift-spleeter/releases/download/0.4.0/Spleeter2Model.mlmodelc.zip")!
    static let modelFolderName = "Spleeter2Model.mlmodelc"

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
    private var separationTasks: [String: Task<Void, Never>] = [:]

    private override init() {
        super.init()
        try? fm.createDirectory(at: stemModelsDirectory, withIntermediateDirectories: true)
        try? fm.createDirectory(at: separatedStemsDirectory, withIntermediateDirectories: true)
        modelStatus = fm.fileExists(atPath: modelURL.path) ? .ready : .missing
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
        fm.fileExists(atPath: modelURL.path)
    }

    var isDownloading: Bool {
        if case .downloading = modelStatus { return true }
        return false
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
        separatedStemsDirectory.appendingPathComponent(trackId, isDirectory: true)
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

    // MARK: Model download

    func startModelDownload(force: Bool = false) {
        if force, hasModel {
            try? fm.removeItem(at: modelURL)
            onMain { self.modelStatus = .missing }
        }
        onMain {
            self.modelDownloadError = nil
            self.importMessage = nil
        }
        Task { [weak self] in
            guard let self else { return }
            do {
                _ = try await self.ensureModelDownloaded()
            } catch {
                await MainActor.run {
                    self.modelDownloadError = error.localizedDescription
                    self.modelStatus = .failed(error.localizedDescription)
                }
            }
        }
    }

    func ensureModelDownloaded() async throws -> URL {
        if hasModel {
            await MainActor.run {
                if self.modelStatus != .ready { self.modelStatus = .ready }
            }
            return modelURL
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
            await MainActor.run { self.modelStatus = .ready }
            return url
        } catch {
            downloadLock.lock()
            activeDownloadTask = nil
            downloadLock.unlock()
            await MainActor.run { self.modelStatus = .failed(error.localizedDescription) }
            throw error
        }
    }

    private func performDownload() async throws -> URL {
        try fm.createDirectory(at: stemModelsDirectory, withIntermediateDirectories: true)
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
            throw StemSeparationError.downloadFailed("Could not download the AI model: \(error.localizedDescription)")
        }
        defer { try? fm.removeItem(at: zipURL) }

        let extractDir = fm.temporaryDirectory.appendingPathComponent("spleeter-extract-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: extractDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: extractDir) }
        do {
            try ZipExtractor.unzip(zipURL, to: extractDir)
        } catch {
            throw StemSeparationError.downloadFailed("Could not unpack the AI model: \(error.localizedDescription)")
        }
        guard let source = findModelFolder(in: extractDir) else {
            throw StemSeparationError.invalidModel("The downloaded archive did not contain a .mlmodelc folder.")
        }
        try Self.validateModel(at: source)

        let staging = stemModelsDirectory.appendingPathComponent("Downloaded-\(UUID().uuidString).mlmodelc", isDirectory: true)
        try fm.copyItem(at: source, to: staging)
        if fm.fileExists(atPath: modelURL.path) { try fm.removeItem(at: modelURL) }
        try fm.moveItem(at: staging, to: modelURL)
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
        guard let enumerator = fm.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return nil }
        for case let url as URL in enumerator {
            if url.pathExtension.lowercased() == "mlmodelc" { return url }
        }
        return nil
    }

    // MARK: Model import

    func importModel(from url: URL) {
        onMain {
            self.importMessage = "Importing model…"
            self.modelDownloadError = nil
        }
        Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            let didStart = url.startAccessingSecurityScopedResource()
            defer { if didStart { url.stopAccessingSecurityScopedResource() } }
            do {
                try self.fm.createDirectory(at: self.stemModelsDirectory, withIntermediateDirectories: true)
                let ext = url.pathExtension.lowercased()
                let compiled: URL
                if ext == "mlpackage" || ext == "mlmodel" {
                    compiled = try await MLModel.compileModel(at: url)
                } else if ext == "mlmodelc" {
                    compiled = url
                } else {
                    throw StemSeparationError.invalidModel("Choose a .mlmodelc, .mlpackage or .mlmodel file.")
                }
                try Self.validateModel(at: compiled)
                let staging = self.stemModelsDirectory.appendingPathComponent("Imported-\(UUID().uuidString).mlmodelc", isDirectory: true)
                try self.fm.copyItem(at: compiled, to: staging)
                if self.fm.fileExists(atPath: self.modelURL.path) { try self.fm.removeItem(at: self.modelURL) }
                try self.fm.moveItem(at: staging, to: self.modelURL)
                await MainActor.run {
                    self.modelStatus = .ready
                    self.importMessage = "Model imported and validated."
                }
            } catch {
                await MainActor.run {
                    self.importMessage = "Could not import model: \(error.localizedDescription)"
                }
            }
        }
    }

    static func validateModel(at url: URL) throws {
        let model: MLModel
        do {
            model = try MLModel(contentsOf: url)
        } catch {
            throw StemSeparationError.invalidModel("Could not load the Core ML model: \(error.localizedDescription)")
        }
        let description = model.modelDescription
        guard description.inputDescriptionsByName["magnitude"] != nil else {
            throw StemSeparationError.invalidModel("This model has no 'magnitude' input. Use a Spleeter 2-stem Core ML model.")
        }
        guard description.outputDescriptionsByName["vocalsMask"] != nil,
              description.outputDescriptionsByName["accompanimentMask"] != nil else {
            throw StemSeparationError.invalidModel("This model does not have 'vocalsMask' and 'accompanimentMask' outputs. Use the Spleeter2Model.mlmodelc from swift-spleeter 0.4.0.")
        }
    }

    // MARK: Separation

    func separateStems(for track: Track, audioURL: URL) {
        if hasStems(for: track.id) {
            onMain {
                self.readyTracks.insert(track.id)
                self.stemsReadyPublisher.send(track.id)
            }
            return
        }
        if separatingTracks.contains(track.id) { return }
        onMain {
            self.separatingTracks.insert(track.id)
            self.separationErrors[track.id] = nil
            self.separationProgress[track.id] = 0
        }
        let trackId = track.id
        let task = Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            do {
                let modelURL = try await self.ensureModelDownloaded()
                try await self.runSeparation(trackId: trackId, audioURL: audioURL, modelURL: modelURL)
                await MainActor.run {
                    self.separatingTracks.remove(trackId)
                    self.separationTasks[trackId] = nil
                    self.separationProgress[trackId] = 1
                    self.readyTracks.insert(trackId)
                    self.stemsReadyPublisher.send(trackId)
                }
            } catch is CancellationError {
                await MainActor.run {
                    self.separatingTracks.remove(trackId)
                    self.separationTasks[trackId] = nil
                    self.separationProgress[trackId] = nil
                }
            } catch {
                await MainActor.run {
                    self.separatingTracks.remove(trackId)
                    self.separationTasks[trackId] = nil
                    self.separationErrors[trackId] = error.localizedDescription
                }
            }
        }
        separationTasks[trackId] = task
    }

    private func runSeparation(trackId: String, audioURL: URL, modelURL: URL) async throws {
        let staging = fm.temporaryDirectory.appendingPathComponent("stems-\(trackId)-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }

        let inputWAV = staging.appendingPathComponent("input-44k.wav")
        try convertToModelInput(source: audioURL, destination: inputWAV) { [weak self] fraction in
            self?.onMain {
                self?.separationProgress[trackId] = 0.05 * max(0, min(1, fraction))
            }
        }

        let inputSize = ((try? fm.attributesOfItem(atPath: inputWAV.path))?[.size] as? NSNumber)?.int64Value ?? 0
        try checkStorage(requiredBytes: inputSize * 2 + 50 * 1024 * 1024)

        let vocals = staging.appendingPathComponent("vocals.wav")
        let instruments = staging.appendingPathComponent("instruments.wav")
        let separator: AudioSeparator2
        do {
            separator = try AudioSeparator2(modelURL: modelURL)
        } catch {
            throw StemSeparationError.invalidModel("Could not load the Spleeter model: \(error.localizedDescription)")
        }
        let outputs = Stems2(vocals: vocals, accompaniment: instruments)
        do {
            for try await update in separator.separate(from: inputWAV, to: outputs) {
                try Task.checkCancellation()
                let total = max(1, update.total)
                let fraction = min(1, max(0, Double(update.current) / Double(total)))
                await MainActor.run {
                    self.separationProgress[trackId] = 0.05 + 0.95 * fraction
                }
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw StemSeparationError.separationFailed("Stem separation failed: \(error.localizedDescription)")
        }

        guard fm.fileExists(atPath: vocals.path), fm.fileExists(atPath: instruments.path) else {
            throw StemSeparationError.separationFailed("The separator did not write both stem files.")
        }
        let dir = stemsDirectory(for: trackId)
        if fm.fileExists(atPath: dir.path) { try fm.removeItem(at: dir) }
        try fm.createDirectory(at: dir.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.moveItem(at: staging, to: dir)
        try Data("ready".utf8).write(to: dir.appendingPathComponent("complete.marker"), options: .atomic)
    }

    /// Converts any AVAudioFile-readable track to a 44.1 kHz stereo Float32 WAV,
    /// which is the sample rate and layout the Spleeter model expects.
    private func convertToModelInput(source: URL, destination: URL, progress: @escaping (Double) -> Void) throws {
        let inputFile = try AVAudioFile(forReading: source)
        let inputFormat = inputFile.processingFormat
        guard let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 44100,
            channels: 2,
            interleaved: false
        ) else {
            throw StemSeparationError.conversionFailed("Could not create the 44.1 kHz stereo format.")
        }
        let outputFile = try AVAudioFile(
            forWriting: destination,
            settings: targetFormat.settings,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
        let totalFrames = max(1, inputFile.length)
        let chunkFrames: AVAudioFrameCount = 16384

        if inputFormat.sampleRate == 44100,
           inputFormat.channelCount == 2,
           inputFormat.commonFormat == .pcmFormatFloat32 {
            guard let buffer = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: chunkFrames) else {
                throw StemSeparationError.conversionFailed("Could not allocate an audio buffer.")
            }
            while true {
                buffer.frameLength = 0
                try inputFile.read(into: buffer, frameCount: chunkFrames)
                if buffer.frameLength == 0 { break }
                try outputFile.write(from: buffer)
                progress(Double(inputFile.framePosition) / Double(totalFrames))
            }
            return
        }

        guard let stereoInputFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: inputFormat.sampleRate,
            channels: 2,
            interleaved: false
        ),
        let converter = AVAudioConverter(from: stereoInputFormat, to: targetFormat),
        let inputBuffer = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: chunkFrames),
        let stereoBuffer = AVAudioPCMBuffer(pcmFormat: stereoInputFormat, frameCapacity: chunkFrames) else {
            throw StemSeparationError.conversionFailed("Could not create an audio converter for this file.")
        }
        let outputCapacity = AVAudioFrameCount(
            Double(chunkFrames) * targetFormat.sampleRate / max(1, inputFormat.sampleRate)
        ) + 1024
        guard let outputBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outputCapacity) else {
            throw StemSeparationError.conversionFailed("Could not allocate a conversion buffer.")
        }

        while true {
            inputBuffer.frameLength = 0
            try inputFile.read(into: inputBuffer, frameCount: chunkFrames)
            let frames = Int(inputBuffer.frameLength)
            if frames == 0 { break }
            stereoBuffer.frameLength = AVAudioFrameCount(frames)
            if let src = inputBuffer.floatChannelData, let dst = stereoBuffer.floatChannelData {
                let channels = Int(inputFormat.channelCount)
                let byteCount = frames * MemoryLayout<Float>.size
                if channels == 1 {
                    memcpy(dst[0], src[0], byteCount)
                    memcpy(dst[1], src[0], byteCount)
                } else {
                    memcpy(dst[0], src[0], byteCount)
                    memcpy(dst[1], src[1], byteCount)
                }
            }

            var provided = false
            while true {
                var conversionError: NSError?
                let status = converter.convert(to: outputBuffer, error: &conversionError) { _, outStatus in
                    if provided {
                        outStatus.pointee = .noDataNow
                        return nil
                    }
                    provided = true
                    outStatus.pointee = .haveData
                    return stereoBuffer
                }
                if let conversionError { throw conversionError }
                if status == .error {
                    throw StemSeparationError.conversionFailed("Audio conversion failed.")
                }
                if outputBuffer.frameLength > 0 {
                    try outputFile.write(from: outputBuffer)
                }
                if status == .haveData { continue }
                break
            }
            progress(Double(inputFile.framePosition) / Double(totalFrames))
        }

        while true {
            var conversionError: NSError?
            let status = converter.convert(to: outputBuffer, error: &conversionError) { _, outStatus in
                outStatus.pointee = .endOfStream
                return nil
            }
            if let conversionError { throw conversionError }
            if status == .error {
                throw StemSeparationError.conversionFailed("Audio conversion failed.")
            }
            if outputBuffer.frameLength > 0 {
                try outputFile.write(from: outputBuffer)
            }
            if status == .endOfStream || outputBuffer.frameLength == 0 { break }
        }
    }

    private func checkStorage(requiredBytes: Int64) throws {
        let values = try? stemModelsDirectory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        if let available = values?.volumeAvailableCapacityForImportantUsage, available < requiredBytes {
            let needed = ByteCountFormatter.string(fromByteCount: requiredBytes, countStyle: .file)
            throw StemSeparationError.lowStorage("Not enough free storage. About \(needed) is needed.")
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
        let session = URLSession(configuration: .default, delegate: self, delegateQueue: nil)
        self.session = session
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
        if let http = downloadTask.response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            finish(.failure(StemSeparationError.downloadFailed("The model server returned HTTP \(http.statusCode).")))
            return
        }
        let fm = FileManager.default
        let destination = fm.temporaryDirectory.appendingPathComponent("spleeter-model-\(UUID().uuidString).zip")
        do {
            try? fm.removeItem(at: destination)
            try fm.moveItem(at: location, to: destination)
            finish(.success(destination))
        } catch {
            finish(.failure(error))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            finish(.failure(error))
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
        let data = try Data(contentsOf: zipURL)
        let bytes = [UInt8](data)
        guard bytes.count >= 22 else {
            throw StemSeparationError.downloadFailed("The model archive is empty or damaged.")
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
            throw StemSeparationError.downloadFailed("The model archive is not a valid ZIP file.")
        }
        let totalEntries = Int(u16(bytes, eocd + 10))
        let centralSize = Int(u32(bytes, eocd + 12))
        let centralOffset = Int(u32(bytes, eocd + 16))
        guard centralOffset >= 0, centralSize >= 0, centralOffset + centralSize <= bytes.count else {
            throw StemSeparationError.downloadFailed("The model archive directory is damaged.")
        }
        let fm = FileManager.default
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        var position = centralOffset
        for _ in 0..<totalEntries {
            guard position + 46 <= bytes.count, u32(bytes, position) == 0x02014b50 else {
                throw StemSeparationError.downloadFailed("The model archive directory is damaged.")
            }
            let method = Int(u16(bytes, position + 10))
            let compressedSize = Int(u32(bytes, position + 20))
            let uncompressedSize = Int(u32(bytes, position + 24))
            let nameLength = Int(u16(bytes, position + 28))
            let extraLength = Int(u16(bytes, position + 30))
            let commentLength = Int(u16(bytes, position + 32))
            let localOffset = Int(u32(bytes, position + 42))
            guard position + 46 + nameLength + extraLength + commentLength <= bytes.count else {
                throw StemSeparationError.downloadFailed("The model archive directory is damaged.")
            }
            let nameBytes = bytes[(position + 46)..<(position + 46 + nameLength)]
            let name = String(decoding: nameBytes, as: UTF8.self)
            position += 46 + nameLength + extraLength + commentLength

            let components = name.split(separator: "/").map(String.init)
            guard !name.hasPrefix("/"), !components.contains("..") else {
                throw StemSeparationError.downloadFailed("The model archive contains an unsafe path.")
            }
            let target = destination.appendingPathComponent(name)
            if name.hasSuffix("/") {
                try fm.createDirectory(at: target, withIntermediateDirectories: true)
                continue
            }
            guard localOffset >= 0, localOffset + 30 <= bytes.count, u32(bytes, localOffset) == 0x04034b50 else {
                throw StemSeparationError.downloadFailed("The model archive entry is damaged.")
            }
            let localNameLength = Int(u16(bytes, localOffset + 26))
            let localExtraLength = Int(u16(bytes, localOffset + 28))
            let dataStart = localOffset + 30 + localNameLength + localExtraLength
            guard dataStart + compressedSize <= bytes.count else {
                throw StemSeparationError.downloadFailed("The model archive entry is damaged.")
            }
            let compressed = Array(bytes[dataStart..<(dataStart + compressedSize)])
            let output: Data
            if method == 0 {
                output = Data(compressed)
            } else if method == 8 {
                output = try inflate(compressed, expectedSize: uncompressedSize)
            } else {
                throw StemSeparationError.downloadFailed("The model archive uses an unsupported compression method.")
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

    private static func inflate(_ input: [UInt8], expectedSize: Int) throws -> Data {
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
            throw StemSeparationError.downloadFailed("Could not decompress the model archive.")
        }
        return Data(output)
    }
}
