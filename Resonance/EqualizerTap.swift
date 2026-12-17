import AVFoundation
import AudioToolbox
import MediaToolbox

/// Shared 10-band peaking equalizer DSP state, applied to AVPlayer items via MTAudioProcessingTap.
final class EqualizerState {
    var enabled: Bool = true
    var bands: [Double] = Array(repeating: 0, count: 10)
    var channels: Int = 2
    var sampleRate: Double = 44100

    // Normalized biquad coefficients per band: (b0, b1, b2, a1, a2)
    var coeffs: [(b0: Double, b1: Double, b2: Double, a1: Double, a2: Double)] = Array(repeating: (1, 0, 0, 0, 0), count: 10)
    var z1: [Double] = Array(repeating: 0, count: 20)
    var z2: [Double] = Array(repeating: 0, count: 20)

    func configure(sampleRate: Double, channels: Int) {
        self.sampleRate = sampleRate > 0 ? sampleRate : 44100
        self.channels = max(1, min(2, channels))
        let count = 10 * self.channels
        z1 = Array(repeating: 0, count: count)
        z2 = Array(repeating: 0, count: count)
        recompute()
    }

    func update(enabled: Bool, gains: [Double]) {
        self.enabled = enabled
        bands = gains
        recompute()
    }

    func recompute() {
        let q = 1.41
        for i in 0..<10 {
            let freq = eqFrequencies[i]
            let gain = (i < bands.count) ? max(-12, min(12, bands[i])) : 0
            if !enabled || gain == 0 || freq >= sampleRate / 2 {
                coeffs[i] = (1, 0, 0, 0, 0)
                continue
            }
            let a = pow(10.0, gain / 40.0)
            let w0 = 2.0 * Double.pi * freq / sampleRate
            let alpha = sin(w0) / (2.0 * q)
            let cw = cos(w0)
            let a0 = 1.0 + alpha / a
            coeffs[i] = (
                b0: (1.0 + alpha * a) / a0,
                b1: (-2.0 * cw) / a0,
                b2: (1.0 - alpha * a) / a0,
                a1: (-2.0 * cw) / a0,
                a2: (1.0 - alpha / a) / a0
            )
        }
        for i in z1.indices { z1[i] = 0 }
        for i in z2.indices { z2[i] = 0 }
    }

    func process(buffers: UnsafeMutableAudioBufferListPointer, frames: Int) {
        if !enabled || frames <= 0 { return }
        if coeffs.allSatisfy({ $0.b1 == 0 && $0.b2 == 0 }) { return }
        let channelCount = max(1, channels)
        for bufferIndex in 0..<buffers.count {
            let buf = buffers[bufferIndex]
            guard let raw = buf.mData else { continue }
            let samples = raw.assumingMemoryBound(to: Float.self)
            let channel = bufferIndex % channelCount
            for frame in 0..<frames {
                var sample = Double(samples[frame])
                for b in 0..<10 {
                    let c = coeffs[b]
                    let idx = b * channelCount + channel
                    let y = c.b0 * sample + z1[idx]
                    z1[idx] = c.b1 * sample - c.a1 * y + z2[idx]
                    z2[idx] = c.b2 * sample - c.a2 * y
                    sample = y
                }
                samples[frame] = Float(sample)
            }
        }
    }
}

enum EqualizerTap {
    private static let initCallback: MTAudioProcessingTapInitCallback = { _, clientInfo, tapStorageOut in
        tapStorageOut.pointee = clientInfo
    }

    private static let finalizeCallback: MTAudioProcessingTapFinalizeCallback = { _ in
        // The state object is owned by PlayerEngine and shared between items.
    }

    private static let prepareCallback: MTAudioProcessingTapPrepareCallback = { tap, _, processingFormat in
        let storage = MTAudioProcessingTapGetStorage(tap)
        let state = Unmanaged<EqualizerState>.fromOpaque(storage).takeUnretainedValue()
        let fmt = processingFormat.pointee
        state.configure(sampleRate: fmt.mSampleRate, channels: Int(fmt.mChannelsPerFrame))
    }

    private static let unprepareCallback: MTAudioProcessingTapUnprepareCallback = { _ in }

    private static let processCallback: MTAudioProcessingTapProcessCallback = { tap, numberFrames, _, bufferListInOut, numberFramesOut, flagsOut in
        let status = MTAudioProcessingTapGetSourceAudio(tap, numberFrames, bufferListInOut, flagsOut, nil, numberFramesOut)
        if status != noErr { return }
        let storage = MTAudioProcessingTapGetStorage(tap)
        let state = Unmanaged<EqualizerState>.fromOpaque(storage).takeUnretainedValue()
        let buffers = UnsafeMutableAudioBufferListPointer(bufferListInOut)
        state.process(buffers: buffers, frames: Int(numberFramesOut.pointee))
    }

    static func makeTap(state: EqualizerState) -> MTAudioProcessingTap? {
        var callbacks = MTAudioProcessingTapCallbacks(
            version: kMTAudioProcessingTapCallbacksVersion_0,
            clientInfo: Unmanaged.passUnretained(state).toOpaque(),
            init: initCallback,
            finalize: finalizeCallback,
            prepare: prepareCallback,
            unprepare: unprepareCallback,
            process: processCallback
        )
        var tap: MTAudioProcessingTap?
        let status = MTAudioProcessingTapCreate(kCFAllocatorDefault, &callbacks, kMTAudioProcessingTapCreationFlag_PostEffects, &tap)
        return status == noErr ? tap : nil
    }

    static func makeAudioMix(for asset: AVAsset, state: EqualizerState) async -> AVAudioMix? {
        do {
            let tracks = try await asset.loadTracks(withMediaType: .audio)
            guard let track = tracks.first, let tap = makeTap(state: state) else { return nil }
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
