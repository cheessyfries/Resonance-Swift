import Foundation
import AVFoundation
import CoreML
import Combine
import CryptoKit

/// Chunked on-device HTDemucs stem separation.
/// Runs one Core ML segment at a time with 25% overlap and a linear triangle
/// crossfade window, writes uncompressed Linear PCM Float32 vocals.caf and
/// instrumental.caf to Caches/Stems_v3/<trackHash>/ with -6 dB headroom, and
/// reports progress on the main actor. One shared instance is used by the
/// player and Now Playing.
final class StemSeparatorService: ObservableObject {
    static let shared = StemSeparatorService()

    static let vocalFileName = "vocals.caf"
    static let instrumentalFileName = "instrumental.caf"
    static let minimumStemSize: Int64 = 4096

    struct StemPaths: Equatable {
        let vocals: URL
        let instrumental: URL
        let directory: URL
    }

    @Published private(set) var progress: Double = 0
    @Published private(set) var isSeparating = false
    @Published private(set) var separatingTrackId: String?

    private var currentTask: Task<StemPaths, Error>?

    private init() {
        Self.purgeLegacyStems()
    }

    // MARK: Cache paths

    static var stemsRoot: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return caches.appendingPathComponent("Stems_v3", isDirectory: true)
    }

    /// Startup cleanup: delete the old Caches/Stems and Caches/Stems_v2 folders
    /// from earlier stem mixes, and remove every leftover .m4a stem in the
    /// current root. Current .caf stems stay and go through isValidStemFile first.
    private static func purgeLegacyStems() {
        let root = stemsRoot
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let legacyRoots = ["Stems", "Stems_v2"].map { caches.appendingPathComponent($0, isDirectory: true) }
        Task.detached(priority: .utility) {
            let fm = FileManager.default
            for legacy in legacyRoots where fm.fileExists(atPath: legacy.path) {
                try? fm.removeItem(at: legacy)
            }
            guard let enumerator = fm.enumerator(
                at: root,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles]
            ) else { return }
            for case let url as URL in enumerator where url.pathExtension.lowercased() == "m4a" {
                try? fm.removeItem(at: url)
            }
        }
    }

    func trackHash(for track: Track) -> String {
        let key = "\(track.id)|\(track.fileName)|\(track.fileSize)|\(track.duration)"
        let digest = SHA256.hash(data: Data(key.utf8))
        return digest.map { String(format: "%02x", $0) }.joined().prefix(32).description
    }

    func stemsDirectory(for track: Track) -> URL {
        Self.stemsRoot.appendingPathComponent(trackHash(for: track), isDirectory: true)
    }

    /// Shared stem check used by both the separator and the player. A stem is
    /// valid when it exists, is larger than 4096 bytes, and opens with
    /// AVAudioFile with length > 0. The file is closed right away.
    static func isValidStemFile(at url: URL) -> Bool {
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue else {
            return false
        }
        guard let attributes = try? fm.attributesOfItem(atPath: url.path),
              let size = (attributes[.size] as? NSNumber)?.int64Value,
              size > minimumStemSize else {
            return false
        }
        do {
            let file = try AVAudioFile(forReading: url)
            return file.length > 0
        } catch {
            return false
        }
    }

    /// Returns cached .caf stems only when both pass validation. A missing,
    /// empty, too-small or unreadable stem deletes the whole track stem folder
    /// so separation runs again cleanly.
    func cachedStems(for track: Track) -> StemPaths? {
        let dir = stemsDirectory(for: track)
        let vocals = dir.appendingPathComponent(Self.vocalFileName)
        let instrumental = dir.appendingPathComponent(Self.instrumentalFileName)
        if Self.isValidStemFile(at: vocals) && Self.isValidStemFile(at: instrumental) {
            return StemPaths(vocals: vocals, instrumental: instrumental, directory: dir)
        }
        deleteStemDirectory(dir)
        return nil
    }

    func deleteStemCache(for track: Track) {
        deleteStemDirectory(stemsDirectory(for: track))
    }

    private func deleteStemDirectory(_ directory: URL) {
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        if fm.fileExists(atPath: directory.path, isDirectory: &isDirectory), isDirectory.boolValue {
            try? fm.removeItem(at: directory)
        }
    }

    // MARK: Separation task control

    @discardableResult
    func separate(track: Track, audioURL: URL, modelURL: URL) -> Task<StemPaths, Error> {
        cancel()
        let trackId = track.id
        let destination = stemsDirectory(for: track)
        if let cached = cachedStems(for: track) {
            return Task<StemPaths, Error> { cached }
        }
        progress = 0
        separatingTrackId = trackId
        isSeparating = true

        let task = Task.detached(priority: .userInitiated) { [weak self] () -> StemPaths in
            do {
                let paths = try StemSeparationWorker.separate(
                    audioURL: audioURL,
                    modelURL: modelURL,
                    destination: destination,
                    progress: { [weak self] value in
                        self?.publishProgress(value, trackId: trackId)
                    }
                )
                await MainActor.run {
                    self?.finish(trackId: trackId)
                }
                return paths
            } catch {
                await MainActor.run {
                    self?.finish(trackId: trackId)
                }
                throw error
            }
        }
        currentTask = task
        return task
    }

    func cancel() {
        currentTask?.cancel()
        currentTask = nil
        isSeparating = false
        separatingTrackId = nil
        progress = 0
    }

    func cancelIfTrackChanged(to trackId: String?) {
        guard let separatingTrackId else { return }
        if separatingTrackId != trackId {
            cancel()
        }
    }

    private func publishProgress(_ value: Double, trackId: String) {
        Task { @MainActor [weak self] in
            guard let self, self.separatingTrackId == trackId else { return }
            let clamped = min(1, max(0, value))
            if clamped > self.progress {
                self.progress = clamped
            }
        }
    }

    private func finish(trackId: String) {
        guard separatingTrackId == trackId else { return }
        isSeparating = false
        separatingTrackId = nil
        progress = 1
        currentTask = nil
    }
}

// MARK: - Worker

/// Runs the heavy PCM conversion, Core ML predictions and file writes away from
/// the main thread. Checks Task cancellation between chunks.
private enum StemSeparationWorker {
    static let sampleRate: Double = 44_100

    enum WorkerError: LocalizedError {
        case emptyAudio
        case missingInput
        case invalidOutput
        case stemWriteFailed(String)
        case stemReadFailed(String)
        case cancelled

        var errorDescription: String? {
            switch self {
            case .emptyAudio: return "The audio track is empty."
            case .missingInput: return "The model has no audio input."
            case .invalidOutput: return "The model output does not contain four stems."
            case .stemWriteFailed(let message):
                return "Could not write the separated stem files: \(message)"
            case .stemReadFailed(let message):
                return "Could not read the audio input for stem separation: \(message)"
            case .cancelled: return "Separation was cancelled."
            }
        }
    }

    private struct StereoChunk {
        var left: [Float]
        var right: [Float]
    }

    static func separate(
        audioURL: URL,
        modelURL: URL,
        destination: URL,
        progress: @escaping (Double) -> Void
    ) throws -> StemSeparatorService.StemPaths {
        try Task.checkCancellation()
        let fm = FileManager.default
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)

        let pcm: (left: [Float], right: [Float])
        do {
            pcm = try readStereoPCM(url: audioURL)
        } catch {
            throw WorkerError.stemReadFailed("\(audioURL.lastPathComponent): \(error.localizedDescription)")
        }
        let total = pcm.left.count
        guard total > 0, pcm.right.count == total else { throw WorkerError.emptyAudio }

        let configuration = StemModelManager.makeModelConfiguration()
        let model: MLModel
        do {
            model = try autoreleasepool {
                try MLModel(contentsOf: modelURL, configuration: configuration)
            }
        } catch {
            throw StemModelError.loadFailed(error.localizedDescription)
        }

        let inputPlan = try readInputPlan(model: model)
        let segment = max(1, inputPlan.sampleCount)
        let overlap = max(1, segment / 4)
        let step = max(1, segment - overlap)
        let outputPlan = try readOutputPlan(model: model, fallbackSegment: segment)
        let totalChunks = max(1, Int((Double(total) / Double(step)).rounded(.up)))

        let vocalFinalURL = destination.appendingPathComponent(StemSeparatorService.vocalFileName)
        let instrumentalFinalURL = destination.appendingPathComponent(StemSeparatorService.instrumentalFileName)
        let vocalTempURL = destination.appendingPathComponent("vocals.tmp.caf")
        let instrumentalTempURL = destination.appendingPathComponent("instrumental.tmp.caf")
        try? fm.removeItem(at: vocalTempURL)
        try? fm.removeItem(at: instrumentalTempURL)
        let vocalWriter: StemAudioWriter
        let instrumentalWriter: StemAudioWriter
        do {
            vocalWriter = try StemAudioWriter(directory: destination, baseName: "vocals")
            instrumentalWriter = try StemAudioWriter(directory: destination, baseName: "instrumental")
        } catch {
            try? fm.removeItem(at: vocalTempURL)
            try? fm.removeItem(at: instrumentalTempURL)
            throw error
        }

        do {
            var pendingVocalL = [Float]()
            var pendingVocalR = [Float]()
            var pendingInstL = [Float]()
            var pendingInstR = [Float]()
            var didWriteAtLeastOneChunk = false
            progress(0)

            var chunkIndex = 0
            var start = 0
            while start < total {
                try Task.checkCancellation()
                // Keep the input array, the prediction and its large output
                // MLMultiArray plus Metal buffers in one pool so they are freed
                // after every chunk. Only the copied Float stems leave the pool.
                let frames: StemFrames = try autoreleasepool {
                    let inputArray = try makeInputArray(
                        plan: inputPlan,
                        left: pcm.left,
                        right: pcm.right,
                        start: start,
                        segment: segment
                    )
                    let provider = try MLDictionaryFeatureProvider(dictionary: [
                        inputPlan.name: MLFeatureValue(multiArray: inputArray)
                    ])
                    let prediction = try model.prediction(from: provider)
                    return try extractStems(
                        plan: outputPlan,
                        prediction: prediction,
                        segment: segment
                    )
                }

                let isLast = (start + step) >= total
                let finalCount = min(max(0, total - start), isLast ? (total - start) : step)
                guard finalCount > 0 else { break }

                // Finalized output for this chunk: head crossfade with the previous
                // chunk tail, then the chunk middle. Values are exported with -6 dB.
                var outVocalL = [Float](repeating: 0, count: finalCount)
                var outVocalR = [Float](repeating: 0, count: finalCount)
                var outInstL = [Float](repeating: 0, count: finalCount)
                var outInstR = [Float](repeating: 0, count: finalCount)

                for i in 0..<finalCount {
                    var vL = frames.vocal.left[i]
                    var vR = frames.vocal.right[i]
                    var iL = frames.instrumental.left[i]
                    var iR = frames.instrumental.right[i]
                    if start > 0 && i < overlap && pendingVocalL.count == overlap {
                        let wIn = Float(i) / Float(overlap)
                        vL = pendingVocalL[i] + vL * wIn
                        vR = pendingVocalR[i] + vR * wIn
                        iL = pendingInstL[i] + iL * wIn
                        iR = pendingInstR[i] + iR * wIn
                    }
                    let headroom: Float = 0.5 // -6 dB before export
                    outVocalL[i] = vL * headroom
                    outVocalR[i] = vR * headroom
                    outInstL[i] = iL * headroom
                    outInstR[i] = iR * headroom
                }
                try vocalWriter.write(left: outVocalL, right: outVocalR)
                try instrumentalWriter.write(left: outInstL, right: outInstR)
                didWriteAtLeastOneChunk = true

                if !isLast {
                    pendingVocalL = [Float](repeating: 0, count: overlap)
                    pendingVocalR = [Float](repeating: 0, count: overlap)
                    pendingInstL = [Float](repeating: 0, count: overlap)
                    pendingInstR = [Float](repeating: 0, count: overlap)
                    let tailStart = segment - overlap
                    for j in 0..<overlap {
                        let src = tailStart + j
                        guard src < frames.vocal.left.count, src < frames.instrumental.left.count else { continue }
                        let wOut = Float(overlap - j) / Float(overlap)
                        pendingVocalL[j] = frames.vocal.left[src] * wOut
                        pendingVocalR[j] = frames.vocal.right[src] * wOut
                        pendingInstL[j] = frames.instrumental.left[src] * wOut
                        pendingInstR[j] = frames.instrumental.right[src] * wOut
                    }
                } else {
                    pendingVocalL = []
                    pendingVocalR = []
                    pendingInstL = []
                    pendingInstR = []
                }

                chunkIndex += 1
                let fraction = Double(min(total, start + finalCount)) / Double(total)
                progress(min(1, max(0, fraction)))
                start += step
                if chunkIndex > totalChunks + 2 { break }
            }

            guard didWriteAtLeastOneChunk else { throw WorkerError.emptyAudio }

            // Close both AVAudioFiles so headers and audio data are finalized
            // before the temporary files move to their final names.
            vocalWriter.close()
            instrumentalWriter.close()
            try Task.checkCancellation()

            let vocalURL = try commitStem(from: vocalTempURL, to: vocalFinalURL)
            let instrumentalURL: URL
            do {
                instrumentalURL = try commitStem(from: instrumentalTempURL, to: instrumentalFinalURL)
            } catch {
                try? fm.removeItem(at: vocalURL)
                throw error
            }
            progress(1)
            return StemSeparatorService.StemPaths(
                vocals: vocalURL,
                instrumental: instrumentalURL,
                directory: destination
            )
        } catch {
            vocalWriter.close()
            instrumentalWriter.close()
            try? fm.removeItem(at: vocalTempURL)
            try? fm.removeItem(at: instrumentalTempURL)
            try? fm.removeItem(at: vocalFinalURL)
            try? fm.removeItem(at: instrumentalFinalURL)
            throw error
        }
    }

    private static func commitStem(from tempURL: URL, to finalURL: URL) throws -> URL {
        let fm = FileManager.default
        do {
            if fm.fileExists(atPath: finalURL.path) {
                try fm.removeItem(at: finalURL)
            }
            try fm.moveItem(at: tempURL, to: finalURL)
            return finalURL
        } catch {
            throw WorkerError.stemWriteFailed(
                "Could not save \(finalURL.lastPathComponent): \(error.localizedDescription)"
            )
        }
    }

    // MARK: PCM reading

    private static func readStereoPCM(url: URL) throws -> (left: [Float], right: [Float]) {
        let file = try AVAudioFile(forReading: url)
        let sourceFormat = file.processingFormat
        let target = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: 2,
            interleaved: false
        )!
        let direct = abs(sourceFormat.sampleRate - sampleRate) < 0.5
            && sourceFormat.channelCount == 2
            && sourceFormat.commonFormat == .pcmFormatFloat32
            && !sourceFormat.isInterleaved

        if direct {
            var left = [Float]()
            var right = [Float]()
            let capacity: AVAudioFrameCount = 32_768
            guard let buffer = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: capacity) else {
                throw WorkerError.emptyAudio
            }
            left.reserveCapacity(Int(file.length))
            right.reserveCapacity(Int(file.length))
            while true {
                try file.read(into: buffer, frameCount: capacity)
                let frames = Int(buffer.frameLength)
                if frames == 0 { break }
                if let channels = buffer.floatChannelData {
                    left.append(contentsOf: UnsafeBufferPointer(start: channels[0], count: frames))
                    right.append(contentsOf: UnsafeBufferPointer(start: channels[1], count: frames))
                }
                if file.framePosition >= file.length { break }
            }
            return (left, right)
        }

        let sourceCapacity = AVAudioFrameCount(max(1, file.length))
        guard let full = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: sourceCapacity) else {
            throw WorkerError.emptyAudio
        }
        try file.read(into: full)
        guard full.frameLength > 0 else { throw WorkerError.emptyAudio }
        let ratio = sampleRate / max(1, sourceFormat.sampleRate)
        let targetCapacity = AVAudioFrameCount(Double(full.frameLength) * ratio + 4096)
        guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: targetCapacity) else {
            throw WorkerError.emptyAudio
        }
        guard let converter = AVAudioConverter(from: sourceFormat, to: target) else {
            throw WorkerError.emptyAudio
        }
        var provided = false
        var convertError: NSError?
        converter.convert(to: output, error: &convertError) { _, status in
            if provided {
                status.pointee = .endOfStream
                return nil
            }
            provided = true
            status.pointee = .haveData
            return full
        }
        if let convertError { throw convertError }
        let frames = Int(output.frameLength)
        guard frames > 0, let channels = output.floatChannelData else { throw WorkerError.emptyAudio }
        let left = Array(UnsafeBufferPointer(start: channels[0], count: frames))
        let right = Array(UnsafeBufferPointer(start: channels[1], count: frames))
        return (left, right)
    }

    // MARK: Model input/output descriptions

    private static let inputFeatureName = "audio"
    private static let outputFeatureName = "sources"
    private static let defaultSegmentSamples = 441_000

    private struct InputPlan {
        let name: String
        let shape: [Int]
        let sampleCount: Int
    }

    /// Contract: input "audio" with shape [1, 2, 441000] and Float32.
    /// If the model reports a different segment size, use that size.
    private static func readInputPlan(model: MLModel) throws -> InputPlan {
        let descriptions = model.modelDescription.inputDescriptionsByName
        let entry: (key: String, value: MLFeatureDescription)
        if let audio = descriptions[inputFeatureName] {
            entry = (inputFeatureName, audio)
        } else if let first = descriptions.first(where: { $0.value.type == .multiArray }) {
            entry = (first.key, first.value)
        } else {
            throw WorkerError.missingInput
        }
        var segment = defaultSegmentSamples
        if let constraint = entry.value.multiArrayConstraint {
            let reported = constraint.shape.map { $0.intValue }
            if reported.count >= 3 {
                let nonBatchAxes = reported.indices.filter { $0 != 0 && reported[$0] > 0 }
                if let sampleAxis = nonBatchAxes.max(by: { reported[$0] < reported[$1] }) {
                    segment = max(1, reported[sampleAxis])
                }
            } else if let largest = reported.max(), largest > 0 {
                segment = largest
            }
        }
        return InputPlan(
            name: entry.key,
            shape: [1, 2, segment],
            sampleCount: segment
        )
    }

    private struct OutputPlan {
        let name: String
        let shape: [Int]
        let stemAxis: Int
        let channelAxis: Int
        let sampleAxis: Int
    }

    /// Contract: output "sources" with shape [1, 4, 2, 441000] and Float32,
    /// ordered [vocals, drums, bass, other].
    private static func readOutputPlan(model: MLModel, fallbackSegment: Int) throws -> OutputPlan {
        let descriptions = model.modelDescription.outputDescriptionsByName
        let entry: (key: String, value: MLFeatureDescription)
        if let sources = descriptions[outputFeatureName] {
            entry = (outputFeatureName, sources)
        } else if let match = descriptions.first(where: {
            $0.value.multiArrayConstraint?.shape.contains(where: { $0.intValue == 4 }) == true
        }) {
            entry = (match.key, match.value)
        } else {
            throw WorkerError.invalidOutput
        }
        let shape = entry.value.multiArrayConstraint?.shape.map { $0.intValue }
            ?? [1, 4, 2, fallbackSegment]
        guard let stemAxis = shape.firstIndex(of: 4) else { throw WorkerError.invalidOutput }
        guard let channelAxis = shape.indices.first(where: { $0 != stemAxis && shape[$0] == 2 }) else {
            throw WorkerError.invalidOutput
        }
        let sampleAxis = shape.indices
            .filter { $0 != stemAxis && $0 != channelAxis }
            .max(by: { shape[$0] < shape[$1] }) ?? (shape.count - 1)
        return OutputPlan(
            name: entry.key,
            shape: shape,
            stemAxis: stemAxis,
            channelAxis: channelAxis,
            sampleAxis: sampleAxis
        )
    }

    private struct StemFrames {
        let vocal: StereoChunk
        let instrumental: StereoChunk
    }

    /// Reads values with the array's own strides. Stem order is fixed:
    /// 0 = vocals, 1 = drums, 2 = bass, 3 = other.
    private struct StemSampleReader {
        private let base: UnsafeRawPointer
        private let dataType: MLMultiArrayDataType
        private let stemStride: Int
        private let channelStride: Int
        private let sampleStride: Int

        init(array: MLMultiArray, plan: OutputPlan) {
            base = UnsafeRawPointer(array.dataPointer)
            dataType = array.dataType
            let strides = array.strides.map { $0.intValue }
            stemStride = strides[plan.stemAxis]
            channelStride = strides[plan.channelAxis]
            sampleStride = strides[plan.sampleAxis]
        }

        func value(stem: Int, sample: Int, channel: Int) -> Float {
            let offset = stem * stemStride + sample * sampleStride + channel * channelStride
            switch dataType {
            case .float32:
                return base.assumingMemoryBound(to: Float.self)[offset]
            case .double:
                return Float(base.assumingMemoryBound(to: Double.self)[offset])
            case .float16:
                return Float(base.assumingMemoryBound(to: Float16.self)[offset])
            case .int32:
                return Float(base.assumingMemoryBound(to: Int32.self)[offset])
            default:
                return 0
            }
        }
    }

    private static func extractStems(
        plan: OutputPlan,
        prediction: MLFeatureProvider,
        segment: Int
    ) throws -> StemFrames {
        guard let array = prediction.featureValue(for: plan.name)?.multiArrayValue else {
            throw WorkerError.invalidOutput
        }
        let shape = array.shape.map { $0.intValue }
        guard shape.count > plan.sampleAxis,
              shape[plan.stemAxis] == 4,
              shape[plan.channelAxis] == 2,
              shape[plan.sampleAxis] >= segment else {
            throw WorkerError.invalidOutput
        }
        let reader = StemSampleReader(array: array, plan: plan)
        var vocalL = [Float](repeating: 0, count: segment)
        var vocalR = [Float](repeating: 0, count: segment)
        var instL = [Float](repeating: 0, count: segment)
        var instR = [Float](repeating: 0, count: segment)
        // Instrumental is the pure sum drums + bass + other on the raw Float32
        // samples. The vocal stem stays unchanged.
        for i in 0..<segment {
            let vL = reader.value(stem: 0, sample: i, channel: 0)
            let vR = reader.value(stem: 0, sample: i, channel: 1)
            let dL = reader.value(stem: 1, sample: i, channel: 0)
            let dR = reader.value(stem: 1, sample: i, channel: 1)
            let bL = reader.value(stem: 2, sample: i, channel: 0)
            let bR = reader.value(stem: 2, sample: i, channel: 1)
            let oL = reader.value(stem: 3, sample: i, channel: 0)
            let oR = reader.value(stem: 3, sample: i, channel: 1)
            vocalL[i] = vL
            vocalR[i] = vR
            instL[i] = dL + bL + oL
            instR[i] = dR + bR + oR
        }
        return StemFrames(
            vocal: StereoChunk(left: vocalL, right: vocalR),
            instrumental: StereoChunk(left: instL, right: instR)
        )
    }

    // MARK: Audio file writer

    /// Writes uncompressed 44.1 kHz stereo Linear PCM Float32 audio to a
    /// temporary .caf file. The writer never touches the final .caf path.
    private final class StemAudioWriter {
        private var file: AVAudioFile?
        let tempURL: URL
        let finalURL: URL
        private let format: AVAudioFormat

        init(directory: URL, baseName: String) throws {
            let fm = FileManager.default
            let temp = directory.appendingPathComponent("\(baseName).tmp.caf")
            let final = directory.appendingPathComponent("\(baseName).caf")
            try? fm.removeItem(at: temp)
            guard let format = AVAudioFormat(standardFormatWithSampleRate: StemSeparationWorker.sampleRate, channels: 2) else {
                throw WorkerError.stemWriteFailed("Could not create the stem audio format.")
            }
            do {
                let cafFile = try AVAudioFile(
                    forWriting: temp,
                    settings: format.settings,
                    commonFormat: .pcmFormatFloat32,
                    interleaved: false
                )
                self.file = cafFile
                self.format = format
                self.tempURL = temp
                self.finalURL = final
            } catch {
                try? fm.removeItem(at: temp)
                throw WorkerError.stemWriteFailed(
                    "Could not create \(temp.lastPathComponent): \(error.localizedDescription)"
                )
            }
        }

        func write(left: [Float], right: [Float]) throws {
            guard let file else { return }
            let frames = min(left.count, right.count)
            guard frames > 0 else { return }
            guard let buffer = AVAudioPCMBuffer(
                pcmFormat: format,
                frameCapacity: AVAudioFrameCount(frames)
            ) else {
                throw WorkerError.stemWriteFailed("Could not allocate an audio buffer.")
            }
            buffer.frameLength = AVAudioFrameCount(frames)
            guard let channels = buffer.floatChannelData else {
                throw WorkerError.stemWriteFailed("Could not access the audio buffer channels.")
            }
            left.withUnsafeBufferPointer { src in
                if let base = src.baseAddress {
                    channels[0].update(from: base, count: frames)
                }
            }
            right.withUnsafeBufferPointer { src in
                if let base = src.baseAddress {
                    channels[1].update(from: base, count: frames)
                }
            }
            do {
                try file.write(from: buffer)
            } catch {
                throw WorkerError.stemWriteFailed(
                    "Could not write \(tempURL.lastPathComponent): \(error.localizedDescription)"
                )
            }
        }

        /// Releases the AVAudioFile so its header and audio data are finalized.
        func close() {
            file = nil
        }

        deinit {
            file = nil
        }
    }

    /// Builds the input exactly as the contract says: shape [1, 2, segment]
    /// as [NSNumber], dataType .float32, stereo samples at start...
    private static func makeInputArray(
        plan: InputPlan,
        left: [Float],
        right: [Float],
        start: Int,
        segment: Int
    ) throws -> MLMultiArray {
        let shape = [1, 2, segment].map { NSNumber(value: $0) }
        let array = try MLMultiArray(shape: shape, dataType: .float32)
        let strides = array.strides.map { $0.intValue }
        let channelStride = strides[1]
        let sampleStride = strides[2]
        let pointer = array.dataPointer.assumingMemoryBound(to: Float.self)
        let count = left.count
        for i in 0..<segment {
            let global = start + i
            let l: Float = global < count ? left[global] : 0
            let r: Float = global < count ? right[global] : 0
            let offset = i * sampleStride
            pointer[offset] = l
            pointer[offset + channelStride] = r
        }
        return array
    }
}
