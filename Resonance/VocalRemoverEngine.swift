import Foundation
import AVFoundation
import AudioToolbox
import MediaToolbox

/// Thread-safe vocal reduction control shared by all audio taps. Owned by PlayerEngine.
/// `vocalReduction` is 0.0 for the normal stereo mix and 1.0 for full center-vocal cancellation.
final class VocalRemoverState {
    private let lock = NSLock()
    private var reductionValue: Double = 0
    private var resetGeneration: UInt64 = 0

    var vocalReduction: Double {
        get {
            lock.lock()
            defer { lock.unlock() }
            return reductionValue
        }
        set {
            let clamped = newValue.isFinite ? max(0, min(1, newValue)) : 0
            lock.lock()
            reductionValue = clamped
            lock.unlock()
        }
    }

    /// Bumps a generation token so every active tap clears its filter state on the next buffer.
    func requestFilterReset() {
        lock.lock()
        resetGeneration &+= 1
        lock.unlock()
    }

    func snapshot() -> (reduction: Double, generation: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        return (reductionValue, resetGeneration)
    }
}

/// Normalized biquad coefficients from the RBJ audio EQ cookbook.
private struct VocalBiquad {
    var b0: Double = 1
    var b1: Double = 0
    var b2: Double = 0
    var a1: Double = 0
    var a2: Double = 0

    static func highPass(cutoff: Double, sampleRate: Double, q: Double = 0.7071067811865476) -> VocalBiquad {
        let fs = max(1, sampleRate)
        let fc = max(10, min(cutoff, fs * 0.45))
        let w0 = 2.0 * Double.pi * fc / fs
        let cw = cos(w0)
        let alpha = sin(w0) / (2.0 * q)
        let a0 = 1.0 + alpha
        let b0 = (1.0 + cw) / 2.0
        let b1 = -(1.0 + cw)
        let b2 = (1.0 + cw) / 2.0
        let a1 = -2.0 * cw
        let a2 = 1.0 - alpha
        return VocalBiquad(b0: b0 / a0, b1: b1 / a0, b2: b2 / a0, a1: a1 / a0, a2: a2 / a0)
    }

    static func lowPass(cutoff: Double, sampleRate: Double, q: Double = 0.7071067811865476) -> VocalBiquad {
        let fs = max(1, sampleRate)
        let fc = max(10, min(cutoff, fs * 0.45))
        let w0 = 2.0 * Double.pi * fc / fs
        let cw = cos(w0)
        let alpha = sin(w0) / (2.0 * q)
        let a0 = 1.0 + alpha
        let b0 = (1.0 - cw) / 2.0
        let b1 = 1.0 - cw
        let b2 = (1.0 - cw) / 2.0
        let a1 = -2.0 * cw
        let a2 = 1.0 - alpha
        return VocalBiquad(b0: b0 / a0, b1: b1 / a0, b2: b2 / a0, a1: a1 / a0, a2: a2 / a0)
    }
}

/// Smooth 220 Hz to 6,500 Hz band filter with independent state for the left and right channels.
/// Low frequencies below the high-pass cutoff and highs above the low-pass cutoff pass untouched.
private struct VocalBandFilter {
    private(set) var highPass = VocalBiquad()
    private(set) var lowPass = VocalBiquad()
    // Direct form II transposed state for each channel and each filter stage.
    private var hpL1: Double = 0
    private var hpL2: Double = 0
    private var hpR1: Double = 0
    private var hpR2: Double = 0
    private var lpL1: Double = 0
    private var lpL2: Double = 0
    private var lpR1: Double = 0
    private var lpR2: Double = 0

    static let lowCutoffHz: Double = 220
    static let highCutoffHz: Double = 6500

    mutating func configure(sampleRate: Double) {
        highPass = VocalBiquad.highPass(cutoff: Self.lowCutoffHz, sampleRate: sampleRate)
        lowPass = VocalBiquad.lowPass(cutoff: Self.highCutoffHz, sampleRate: sampleRate)
        reset()
    }

    mutating func reset() {
        hpL1 = 0
        hpL2 = 0
        hpR1 = 0
        hpR2 = 0
        lpL1 = 0
        lpL2 = 0
        lpR1 = 0
        lpR2 = 0
    }

    /// Returns the mid component ((L + R) / 2) of only the 220 Hz to 6,500 Hz band.
    @inline(__always)
    mutating func centerBandMid(left: Double, right: Double) -> Double {
        // Left channel: high-pass then low-pass.
        let lHp = highPass.b0 * left + hpL1
        hpL1 = highPass.b1 * left - highPass.a1 * lHp + hpL2
        hpL2 = highPass.b2 * left - highPass.a2 * lHp
        let lBand = lowPass.b0 * lHp + lpL1
        lpL1 = lowPass.b1 * lHp - lowPass.a1 * lBand + lpL2
        lpL2 = lowPass.b2 * lHp - lowPass.a2 * lBand

        // Right channel: high-pass then low-pass.
        let rHp = highPass.b0 * right + hpR1
        hpR1 = highPass.b1 * right - highPass.a1 * rHp + hpR2
        hpR2 = highPass.b2 * right - highPass.a2 * rHp
        let rBand = lowPass.b0 * rHp + lpR1
        lpR1 = lowPass.b1 * rHp - lowPass.a1 * rBand + lpR2
        lpR2 = lowPass.b2 * rHp - lowPass.a2 * rBand

        return 0.5 * (lBand + rBand)
    }
}

/// Per-deck real-time vocal remover. Filter memory belongs to one tap, so the two
/// crossfade decks never share filter state.
final class VocalRemoverProcessor {
    private let state: VocalRemoverState
    private var filter = VocalBandFilter()
    private var currentReduction: Double = 0
    private var lastGeneration: UInt64 = 0

    init(state: VocalRemoverState) {
        self.state = state
    }

    func configure(sampleRate: Double) {
        let fs = sampleRate > 0 ? sampleRate : 44100
        filter.configure(sampleRate: fs)
        let snap = state.snapshot()
        currentReduction = snap.reduction
        lastGeneration = snap.generation
    }

    func process(buffers: UnsafeMutableAudioBufferListPointer, frames: Int) {
        guard frames > 0 else { return }
        let snap = state.snapshot()
        let target = snap.reduction
        if snap.generation != lastGeneration {
            lastGeneration = snap.generation
            filter.reset()
            currentReduction = target
        }
        // At 0.0 the buffer is left untouched, so the output equals the normal stereo mix.
        if target <= 0.000001 && currentReduction <= 0.000001 {
            currentReduction = 0
            return
        }
        let step = (target - currentReduction) / Double(frames)

        // Non-interleaved stereo (the format AVPlayer taps deliver).
        if buffers.count >= 2,
           buffers[0].mNumberChannels == 1,
           buffers[1].mNumberChannels == 1,
           let lRaw = buffers[0].mData,
           let rRaw = buffers[1].mData {
            let left = lRaw.assumingMemoryBound(to: Float.self)
            let right = rRaw.assumingMemoryBound(to: Float.self)
            var gain = currentReduction
            var f = filter
            for frame in 0..<frames {
                let l = Double(left[frame])
                let r = Double(right[frame])
                let midBand = f.centerBandMid(left: l, right: r)
                left[frame] = Float(l - gain * midBand)
                right[frame] = Float(r - gain * midBand)
                gain += step
            }
            filter = f
            currentReduction = target
            return
        }

        // Interleaved stereo fallback. Mono or other layouts are left untouched.
        if buffers.count >= 1,
           buffers[0].mNumberChannels >= 2,
           let raw = buffers[0].mData {
            let samples = raw.assumingMemoryBound(to: Float.self)
            let channelStride = Int(buffers[0].mNumberChannels)
            var gain = currentReduction
            var f = filter
            for frame in 0..<frames {
                let base = frame * channelStride
                let l = Double(samples[base])
                let r = Double(samples[base + 1])
                let midBand = f.centerBandMid(left: l, right: r)
                samples[base] = Float(l - gain * midBand)
                samples[base + 1] = Float(r - gain * midBand)
                gain += step
            }
            filter = f
            currentReduction = target
        }
    }
}

/// Per-deck tap context shared by the equalizer and the vocal remover.
final class AudioTapContext {
    let equalizer: EqualizerState
    let vocal: VocalRemoverProcessor

    init(equalizer: EqualizerState, vocal: VocalRemoverProcessor) {
        self.equalizer = equalizer
        self.vocal = vocal
    }
}

/// MTAudioProcessingTap callbacks that process each real-time audio buffer for AVPlayer.
/// Vocal reduction runs first, then the existing 10-band equalizer. If the tap cannot be
/// created, the item has no audio mix and AVPlayer plays the unprocessed audio normally.
enum VocalRemoverTap {
    private static let initCallback: MTAudioProcessingTapInitCallback = { _, clientInfo, tapStorageOut in
        tapStorageOut.pointee = clientInfo
    }

    private static let finalizeCallback: MTAudioProcessingTapFinalizeCallback = { _ in
        // The context is owned by PlayerEngine for the lifetime of the engine.
    }

    private static let prepareCallback: MTAudioProcessingTapPrepareCallback = { tap, _, processingFormat in
        let storage = MTAudioProcessingTapGetStorage(tap)
        let context = Unmanaged<AudioTapContext>.fromOpaque(storage).takeUnretainedValue()
        let format = processingFormat.pointee
        let sampleRate = format.mSampleRate > 0 ? Double(format.mSampleRate) : 44100
        let channels = Int(format.mChannelsPerFrame)
        context.equalizer.configure(sampleRate: sampleRate, channels: channels)
        context.vocal.configure(sampleRate: sampleRate)
    }

    private static let unprepareCallback: MTAudioProcessingTapUnprepareCallback = { _ in }

    private static let processCallback: MTAudioProcessingTapProcessCallback = { tap, numberFrames, _, bufferListInOut, numberFramesOut, flagsOut in
        let status = MTAudioProcessingTapGetSourceAudio(tap, numberFrames, bufferListInOut, flagsOut, nil, numberFramesOut)
        if status != noErr { return }
        let frames = Int(numberFramesOut.pointee)
        if frames <= 0 { return }
        let storage = MTAudioProcessingTapGetStorage(tap)
        let context = Unmanaged<AudioTapContext>.fromOpaque(storage).takeUnretainedValue()
        let buffers = UnsafeMutableAudioBufferListPointer(bufferListInOut)
        context.vocal.process(buffers: buffers, frames: frames)
        context.equalizer.process(buffers: buffers, frames: frames)
    }

    static func makeAudioMix(for asset: AVAsset, context: AudioTapContext) async -> AVAudioMix? {
        do {
            let tracks = try await asset.loadTracks(withMediaType: .audio)
            guard let track = tracks.first else { return nil }
            var callbacks = MTAudioProcessingTapCallbacks(
                version: kMTAudioProcessingTapCallbacksVersion_0,
                clientInfo: Unmanaged.passUnretained(context).toOpaque(),
                init: initCallback,
                finalize: finalizeCallback,
                prepare: prepareCallback,
                unprepare: unprepareCallback,
                process: processCallback
            )
            var tap: MTAudioProcessingTap?
            let status = MTAudioProcessingTapCreate(kCFAllocatorDefault, &callbacks, kMTAudioProcessingTapCreationFlag_PostEffects, &tap)
            guard status == noErr, let tap else { return nil }
            let params = AVMutableAudioMixInputParameters(track: track)
            params.audioTapProcessor = tap
            let mix = AVMutableAudioMix()
            mix.inputParameters = [params]
            return mix
        } catch {
            return nil
        }
    }
}
