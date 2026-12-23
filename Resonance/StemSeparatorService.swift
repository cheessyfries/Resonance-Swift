import Foundation
import AVFoundation
import CoreML
import Combine
import CryptoKit

/// Chunked on-device HTDemucs stem separation.
/// Runs one Core ML segment at a time with 25% overlap and a linear triangle
/// crossfade window, writes vocals.m4a and instrumental.m4a to
/// Caches/Stems/<trackHash>/ with -6 dB headroom, and reports progress on the
/// main actor. One shared instance is used by the player and Now Playing.
final class StemSeparatorService: ObservableObject {
    static let shared = StemSeparatorService()

    struct StemPaths: Equatable {
        let vocals: URL
        let instrumental: URL
        let directory: URL
    }

    @Published private(set) var progress: Double = 0
    @Published private(set) var isSeparating = false
    @Published private(set) var separatingTrackId: String?

    private var currentTask: Task<StemPaths, Error>?

    private init() {}

    // MARK: Cache paths

    static var stemsRoot: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return caches.appendingPathComponent("Stems", isDirectory: true)
    }

    func trackHash(for track: Track) -> String {
        let key = "\(track.id)|\(track.fileName)|\(track.fileSize)|\(track.duration)"
        let digest = SHA256.hash(data: Data(key.utf8))
        return digest.map { String(format: "%02x", $0) }.joined().prefix(32).description
    }

    func stemsDirectory(for track: Track) -> URL {
        Self.stemsRoot.appendingPathComponent(trackHash(for: track), isDirectory: true)
    }

    func cachedStems(for track: Track) -> StemPaths? {
        let dir = stemsDirectory(for: track)
        let fm = FileManager.default
        let candidates: [(String, String)] = [
            ("vocals.m4a", "instrumental.m4a"),
            ("vocals.caf", "instrumental.caf")
        ]
        for (vocalName, instrumentalName) in candidates {
            let vocals = dir.appendingPathComponent(vocalName)
            let instrumental = dir.appendingPathComponent(instrumentalName)
            if fm.fileExists(atPath: vocals.path), fm.fileExists(atPath: instrumental.path) {
                return StemPaths(vocals: vocals, instrumental: instrumental, directory: dir)
            }
        }
        return nil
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
        case audioExportFailed
        case cancelled

        var errorDescription: String? {
            switch self {
            case .emptyAudio: return "The audio track is empty."
            case .missingInput: return "The model has no audio input."
            case .invalidOutput: return "The model output does not contain four stems."
            case .audioExportFailed: return "Could not write the separated stems."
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

        let pcm = try readStereoPCM(url: audioURL)
        let total = pcm.left.count
        guard total > 0, pcm.right.count == total else { throw WorkerError.emptyAudio }

        let configuration = StemModelManager.makeModelConfiguration()
        let model: MLModel
        do {
            model = try MLModel(contentsOf: modelURL, configuration: configuration)
        } catch {
            throw StemModelError.compilationFailed(error.localizedDescription)
        }

        let inputPlan = try readInputPlan(model: model)
        let segment = max(1, inputPlan.segmentSamples)
        let overlap = max(1, segment / 4)
        let step = max(1, segment - overlap)
        let outputPlan = try readOutputPlan(model: model)
        let totalChunks = max(1, Int((Double(total) / Double(step)).rounded(.up)))

        let vocalWriter = try StemAudioWriter(directory: destination, baseName: "vocals")
        let instrumentalWriter = try StemAudioWriter(directory: destination, baseName: "instrumental")
        let padding = max(0, segment - total)
        let paddedLeft = padding > 0 ? pcm.left + [Float](repeating: 0, count: padding) : pcm.left
        let paddedRight = padding > 0 ? pcm.right + [Float](repeating: 0, count: padding) : pcm.right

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
            let inputArray = try makeInputArray(
                plan: inputPlan,
                left: paddedLeft,
                right: paddedRight,
                start: start,
                segment: segment
            )
            let provider = try MLDictionaryFeatureProvider(dictionary: [
                inputPlan.name: MLFeatureValue(multiArray: inputArray)
            ])
            let prediction = try model.prediction(from: provider)
            let frames = try extractStems(
                plan: outputPlan,
                prediction: prediction,
                segment: segment
            )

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
        let vocalURL = vocalWriter.finish()
        let instrumentalURL = instrumentalWriter.finish()
        progress(1)
        if fm.fileExists(atPath: vocalURL.path), fm.fileExists(atPath: instrumentalURL.path) {
            return StemSeparatorService.StemPaths(
                vocals: vocalURL,
                instrumental: instrumentalURL,
                directory: destination
            )
        }
        throw StemModelError.modelNotFound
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

    private struct InputPlan {
        let name: String
        let shape: [Int]
        let dataType: MLMultiArrayDataType
        let channelAxis: Int
        let sampleAxis: Int
        let segmentSamples: Int
    }

    private static func readInputPlan(model: MLModel) throws -> InputPlan {
        let descriptions = model.modelDescription.inputDescriptionsByName
        let entry = descriptions.first(where: { $0.value.type == .multiArray })
            ?? descriptions.first
        guard let entry else { throw WorkerError.missingInput }
        let description = entry.value
        var shape = [1, 2, 343_980]
        var dataType: MLMultiArrayDataType = .float32
        if let constraint = description.multiArrayConstraint {
            shape = constraint.shape.map { max(1, $0.intValue) }
            dataType = constraint.dataType
        }
        if shape.isEmpty { shape = [1, 2, 343_980] }
        let channelAxis: Int
        let sampleAxis: Int
        if shape.count == 1 {
            channelAxis = 0
            sampleAxis = 0
        } else {
            let maxAxis = shape.enumerated().max(by: { $0.element < $1.element })?.offset ?? (shape.count - 1)
            sampleAxis = maxAxis == 0 ? shape.count - 1 : maxAxis
            if let twoAxis = shape.indices.first(where: { $0 != sampleAxis && shape[$0] == 2 }) {
                channelAxis = twoAxis
            } else if shape.count >= 2 {
                channelAxis = sampleAxis == 1 ? 0 : 1
            } else {
                channelAxis = 0
            }
        }
        let segment = shape[sampleAxis]
        return InputPlan(
            name: entry.key,
            shape: shape,
            dataType: dataType,
            channelAxis: channelAxis,
            sampleAxis: sampleAxis,
            segmentSamples: segment
        )
    }

    private struct OutputAccessor {
        let array: MLMultiArray
        let dataType: MLMultiArrayDataType
        let baseOffset: Int
        let channelStride: Int
        let sampleStride: Int
        let hasChannelAxis: Bool

        func value(sample: Int, channel: Int) -> Float {
            let ch = hasChannelAxis ? channel : 0
            let offset = baseOffset + sample * sampleStride + ch * channelStride
            switch dataType {
            case .float32:
                return array.dataPointer.assumingMemoryBound(to: Float.self)[offset]
            case .double:
                return Float(array.dataPointer.assumingMemoryBound(to: Double.self)[offset])
            case .float16:
                return Float(array.dataPointer.assumingMemoryBound(to: Float16.self)[offset])
            case .int32:
                return Float(array.dataPointer.assumingMemoryBound(to: Int32.self)[offset])
            default:
                return 0
            }
        }
    }

    private struct OutputDescriptor {
        let name: String
        let shape: [Int]
        let dataType: MLMultiArrayDataType
    }

    private struct OutputPlan {
        enum Kind {
            case named([String: String])
            case combined(String)
            case ordered([String])
        }
        let kind: Kind
        let descriptors: [String: OutputDescriptor]
    }

    private struct StemFrames {
        let vocal: StereoChunk
        let instrumental: StereoChunk
    }

    private static func readOutputPlan(model: MLModel) throws -> OutputPlan {
        let descriptions = model.modelDescription.outputDescriptionsByName
        var descriptors: [String: OutputDescriptor] = [:]
        var arrayNames: [String] = []
        for (name, description) in descriptions {
            guard let constraint = description.multiArrayConstraint else { continue }
            descriptors[name] = OutputDescriptor(
                name: name,
                shape: constraint.shape.map { max(1, $0.intValue) },
                dataType: constraint.dataType
            )
            arrayNames.append(name)
        }
        guard !descriptors.isEmpty else { throw WorkerError.invalidOutput }

        var namedStems: [String: String] = [:]
        for name in arrayNames {
            let lower = name.lowercased()
            if lower.contains("drum") { namedStems["drums"] = name }
            else if lower.contains("bass") { namedStems["bass"] = name }
            else if lower.contains("other") { namedStems["other"] = name }
            else if lower.contains("vocal") { namedStems["vocals"] = name }
        }
        if namedStems.count == 4 {
            return OutputPlan(kind: .named(namedStems), descriptors: descriptors)
        }

        if let combinedName = arrayNames.first(where: { name in
            descriptors[name]?.shape.contains(4) == true
        }) {
            return OutputPlan(kind: .combined(combinedName), descriptors: descriptors)
        }
        if arrayNames.count >= 4 {
            return OutputPlan(kind: .ordered(Array(arrayNames.prefix(4))), descriptors: descriptors)
        }
        if let only = arrayNames.first, descriptors[only]?.shape.contains(4) == true {
            return OutputPlan(kind: .combined(only), descriptors: descriptors)
        }
        throw WorkerError.invalidOutput
    }

    private static func makeAccessor(
        array: MLMultiArray,
        sourceIndex: Int?
    ) -> OutputAccessor {
        let shape = array.shape.map { $0.intValue }
        let strides = array.strides.map { $0.intValue }
        var sourceAxis: Int? = nil
        var baseOffset = 0
        if let sourceIndex {
            if let axis = shape.indices.first(where: { shape[$0] == 4 }) {
                sourceAxis = axis
                baseOffset = sourceIndex * strides[axis]
            }
        }
        var channelAxis: Int? = nil
        if let axis = shape.indices.first(where: { $0 != sourceAxis && shape[$0] == 2 }) {
            channelAxis = axis
        }
        let sampleAxis = shape.indices
            .filter { $0 != sourceAxis && $0 != channelAxis }
            .max(by: { shape[$0] < shape[$1] }) ?? max(0, shape.count - 1)
        return OutputAccessor(
            array: array,
            dataType: array.dataType,
            baseOffset: baseOffset,
            channelStride: channelAxis.map { strides[$0] } ?? 0,
            sampleStride: strides[sampleAxis],
            hasChannelAxis: channelAxis != nil
        )
    }

    private static func extractStems(
        plan: OutputPlan,
        prediction: MLFeatureProvider,
        segment: Int
    ) throws -> StemFrames {
        func array(named name: String) -> MLMultiArray? {
            prediction.featureValue(for: name)?.multiArrayValue
        }

        let drums: OutputAccessor
        let bass: OutputAccessor
        let other: OutputAccessor
        let vocals: OutputAccessor
        switch plan.kind {
        case .named(let names):
            guard let dName = names["drums"],
                  let bName = names["bass"],
                  let oName = names["other"],
                  let vName = names["vocals"],
                  let dArray = array(named: dName),
                  let bArray = array(named: bName),
                  let oArray = array(named: oName),
                  let vArray = array(named: vName) else {
                throw WorkerError.invalidOutput
            }
            drums = makeAccessor(array: dArray, sourceIndex: nil)
            bass = makeAccessor(array: bArray, sourceIndex: nil)
            other = makeAccessor(array: oArray, sourceIndex: nil)
            vocals = makeAccessor(array: vArray, sourceIndex: nil)
        case .combined(let name):
            guard let combined = array(named: name), combined.shape.contains(where: { $0.intValue == 4 }) else {
                throw WorkerError.invalidOutput
            }
            drums = makeAccessor(array: combined, sourceIndex: 0)
            bass = makeAccessor(array: combined, sourceIndex: 1)
            other = makeAccessor(array: combined, sourceIndex: 2)
            vocals = makeAccessor(array: combined, sourceIndex: 3)
        case .ordered(let names):
            guard names.count >= 4,
                  let dArray = array(named: names[0]),
                  let bArray = array(named: names[1]),
                  let oArray = array(named: names[2]),
                  let vArray = array(named: names[3]) else {
                throw WorkerError.invalidOutput
            }
            drums = makeAccessor(array: dArray, sourceIndex: nil)
            bass = makeAccessor(array: bArray, sourceIndex: nil)
            other = makeAccessor(array: oArray, sourceIndex: nil)
            vocals = makeAccessor(array: vArray, sourceIndex: nil)
        }

        var vocalL = [Float](repeating: 0, count: segment)
        var vocalR = [Float](repeating: 0, count: segment)
        var instL = [Float](repeating: 0, count: segment)
        var instR = [Float](repeating: 0, count: segment)
        for i in 0..<segment {
            let dL = drums.value(sample: i, channel: 0)
            let dR = drums.value(sample: i, channel: 1)
            let bL = bass.value(sample: i, channel: 0)
            let bR = bass.value(sample: i, channel: 1)
            let oL = other.value(sample: i, channel: 0)
            let oR = other.value(sample: i, channel: 1)
            vocalL[i] = vocals.value(sample: i, channel: 0)
            vocalR[i] = vocals.value(sample: i, channel: 1)
            instL[i] = dL + bL + oL
            instR[i] = dR + bR + oR
        }
        return StemFrames(
            vocal: StereoChunk(left: vocalL, right: vocalR),
            instrumental: StereoChunk(left: instL, right: instR)
        )
    }

    // MARK: Audio file writer

    private final class StemAudioWriter {
        private var file: AVAudioFile?
        private let url: URL
        private let format: AVAudioFormat

        init(directory: URL, baseName: String) throws {
            let fm = FileManager.default
            let m4aURL = directory.appendingPathComponent("\(baseName).m4a")
            let cafURL = directory.appendingPathComponent("\(baseName).caf")
            try? fm.removeItem(at: m4aURL)
            try? fm.removeItem(at: cafURL)
            let aacSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 44_100.0,
                AVNumberOfChannelsKey: 2,
                AVEncoderBitRateKey: 256_000
            ]
            if let aacFile = try? AVAudioFile(
                forWriting: m4aURL,
                settings: aacSettings,
                commonFormat: .pcmFormatFloat32,
                interleaved: false
            ) {
                file = aacFile
                url = m4aURL
                format = aacFile.processingFormat
                return
            }
            try? fm.removeItem(at: m4aURL)
            let cafSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: 44_100.0,
                AVNumberOfChannelsKey: 2,
                AVLinearPCMBitDepthKey: 32,
                AVLinearPCMIsFloatKey: true,
                AVLinearPCMIsBigEndianKey: false
            ]
            let cafFile = try AVAudioFile(
                forWriting: cafURL,
                settings: cafSettings,
                commonFormat: .pcmFormatFloat32,
                interleaved: false
            )
            file = cafFile
            url = cafURL
            format = cafFile.processingFormat
        }

        func write(left: [Float], right: [Float]) throws {
            guard let file else { return }
            let frames = min(left.count, right.count)
            guard frames > 0 else { return }
            guard let buffer = AVAudioPCMBuffer(
                pcmFormat: format,
                frameCapacity: AVAudioFrameCount(frames)
            ) else {
                throw WorkerError.audioExportFailed
            }
            buffer.frameLength = AVAudioFrameCount(frames)
            if let channels = buffer.floatChannelData {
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
            }
            try file.write(from: buffer)
        }

        func finish() -> URL {
            file = nil
            return url
        }
    }

    private static func makeInputArray(
        plan: InputPlan,
        left: [Float],
        right: [Float],
        start: Int,
        segment: Int
    ) throws -> MLMultiArray {
        let shapeNS = plan.shape.map { NSNumber(value: $0) }
        let array = try MLMultiArray(shape: shapeNS, dataType: plan.dataType)
        let totalElements = plan.shape.reduce(1, { $0 * $1 })
        let strides = array.strides.map { $0.intValue }
        let channelStride = strides[plan.channelAxis]
        let sampleStride = strides[plan.sampleAxis]
        if array.dataType == .float32 {
            let pointer = array.dataPointer.assumingMemoryBound(to: Float.self)
            pointer.initialize(repeating: 0, count: totalElements)
            for ch in 0..<2 {
                let source = ch == 0 ? left : right
                let channelBase = ch * channelStride
                for i in 0..<segment {
                    let global = start + i
                    let sample: Float = global < source.count ? source[global] : 0
                    pointer[channelBase + i * sampleStride] = sample
                }
            }
        } else if array.dataType == .double {
            let pointer = array.dataPointer.assumingMemoryBound(to: Double.self)
            for ch in 0..<2 {
                let source = ch == 0 ? left : right
                let channelBase = ch * channelStride
                for i in 0..<segment {
                    let global = start + i
                    let sample: Double = global < source.count ? Double(source[global]) : 0
                    pointer[channelBase + i * sampleStride] = sample
                }
            }
        } else {
            for ch in 0..<2 {
                let source = ch == 0 ? left : right
                let channelBase = ch * channelStride
                for i in 0..<segment {
                    let global = start + i
                    let sample: Float = global < source.count ? source[global] : 0
                    let index = channelBase + i * sampleStride
                    let multiIndex = multiArrayIndex(forFlatOffset: index, shape: plan.shape, strides: strides)
                    array[multiIndex] = NSNumber(value: sample)
                }
            }
        }
        return array
    }

    private static func multiArrayIndex(forFlatOffset offset: Int, shape: [Int], strides: [Int]) -> [NSNumber] {
        var remaining = offset
        var indices = [Int](repeating: 0, count: shape.count)
        for axis in 0..<shape.count {
            let stride = max(1, strides[axis])
            indices[axis] = remaining / stride
            remaining %= stride
        }
        return indices.map { NSNumber(value: $0) }
    }
}
